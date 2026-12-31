//! GPU, CPU, RAM, battery, disk and network every two seconds; 30 minutes in
//! detail and 24 hours at 30-second steps.

use crate::os;
use crate::util::*;
use serde_json::json;
use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Instant;

pub const EVERY_S: f64 = 2.0;
const FINE_S: f64 = 1800.0;
const DAY_S: f64 = 86400.0;
const COARSE_EVERY: u32 = 15;

/// What holds the GPU back, from the driver's bits: "heat", "power" (its
/// limit, normal under full load) or nothing.
pub fn slowed_by(bits: u64) -> Option<&'static str> {
    if bits & (0x20 | 0x40) != 0 {
        Some("heat")
    } else if bits & (0x04 | 0x80) != 0 {
        Some("power")
    } else {
        None
    }
}
fn parse_smi(line: &str) -> Option<J> {
    let p: Vec<&str> = line.split(',').map(str::trim).collect();
    if p.len() < 6 {
        return None;
    }
    let n = |i: usize| p.get(i).and_then(|v| v.parse::<f64>().ok());
    let bits = p.get(7).and_then(|b| u64::from_str_radix(b.trim_start_matches("0x"), 16).ok());
    Some(json!({"name": p[0], "util_pct": n(1), "vram_used_mb": n(2), "vram_total_mb": n(3), "temp_c": n(4), "power_w": n(5),
                "clock_mhz": n(6), "slowed_by": bits.and_then(slowed_by)}))
}
struct Collector {
    cpu: Option<(u64, u64)>,
    net: Option<(Instant, u64, u64)>,
    power: os::Counter,
    read: os::Counter,
    write: os::Counter,
    smi: Smi,
}
enum Smi {
    Full,
    Short,
    Missing(Instant),
}
impl Collector {
    fn gpu(&mut self) -> Option<J> {
        if let Some(gpu) = os::gpu() {
            return Some(gpu);
        }
        const FIELDS: &str = "--query-gpu=name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw";
        if let Smi::Missing(since) = self.smi {
            // Looking for a program that is not there every two seconds costs
            // more than it is worth.
            if since.elapsed().as_secs() < 300 {
                return None;
            }
            self.smi = Smi::Full;
        }
        let ask = |fields: String| {
            let text = output("nvidia-smi", &[&fields, "--format=csv,noheader,nounits"], 3.0);
            text.lines().next().and_then(parse_smi)
        };
        if matches!(self.smi, Smi::Full) {
            if let Some(gpu) = ask(format!("{FIELDS},clocks.sm,clocks_throttle_reasons.active")) {
                return Some(gpu);
            }
            // Older drivers don't know the last two.
            self.smi = Smi::Short;
        }
        let gpu = ask(FIELDS.into());
        if gpu.is_none() {
            self.smi = Smi::Missing(Instant::now());
        }
        gpu
    }
    fn cpu_pct(&mut self) -> Option<f64> {
        let new = os::cpu_times()?;
        let old = self.cpu.replace(new)?;
        let all = new.1.checked_sub(old.1).filter(|d| *d > 0)? as f64;
        Some(r1((100.0 * (1.0 - new.0.saturating_sub(old.0) as f64 / all)).clamp(0.0, 100.0)))
    }
    fn traffic(&mut self) -> Option<J> {
        let Some((down, up)) = os::network() else {
            self.net = None;
            return None;
        };
        let (t, d, u) = self.net.replace((Instant::now(), down, up))?;
        let s = t.elapsed().as_secs_f64();
        // Less than before: an adapter was unplugged.
        let (d, u) = (down.checked_sub(d)?, up.checked_sub(u)?);
        (s > 0.0).then(|| json!({"down_bps": (d as f64 / s).round() as u64, "up_bps": (u as f64 / s).round() as u64}))
    }
    fn sample(&mut self) -> J {
        const MB: f64 = 1048576.0;
        let ram = os::memory();
        let mb = |f: fn(&os::Memory) -> u64| ram.as_ref().map(|m| (f(m) as f64 / MB).round() as i64);
        let battery = os::battery().map(|b| {
            if b.none {
                return json!({"percent": b.percent.unwrap_or(100), "charging": false, "on_ac": true});
            }
            let left = b.seconds_left.filter(|_| b.on_ac == Some(false)).map(|s| s / 60);
            json!({"percent": b.percent, "charging": b.charging, "on_ac": b.on_ac, "minutes_left": left})
        });
        let drive = std::env::var("SystemDrive").map(|d| d + "\\").unwrap_or_else(|_| "/".into());
        let gb = |n: u64| r1(n as f64 / (1u64 << 30) as f64);
        let disk = os::disk(Path::new(&drive)).map(|(free, total)| json!({"free_gb": gb(free), "total_gb": gb(total)}));
        let (read, write) = (self.read.read(), self.write.read());
        let io = (read.is_some() || write.is_some()).then(|| json!({"read_bps": read.unwrap_or(0.0).round() as u64, "write_bps": write.unwrap_or(0.0).round() as u64}));
        // A chip that is on never uses nothing: 0 means "not measured".
        let cpu_w = self.power.read().filter(|mw| *mw > 0.0 && *mw < 1e6).map(|mw| r1(mw / 1000.0));
        json!({"t": now(), "gpu": self.gpu(), "cpu_pct": self.cpu_pct(), "cpu_power_w": cpu_w,
               "ram_used_mb": mb(|m| m.total - m.free), "ram_total_mb": mb(|m| m.total), "ram_available_mb": mb(|m| m.free),
               "battery": battery, "disk": disk, "net": self.traffic(), "disk_io": io})
    }
}
/// A sample is kept as JSON text: the graph of a whole day is then only put
/// together, not written anew for each request.
type Kept = (f64, Arc<str>);
struct Rings {
    fine: VecDeque<Kept>,
    coarse: VecDeque<Kept>,
    latest: J,
    count: u32,
    saved: Instant,
}
pub struct Sampler {
    path: PathBuf,
    rings: Mutex<Rings>,
    collector: Mutex<Collector>,
}
impl Sampler {
    pub fn new(path: PathBuf) -> Sampler {
        let (mut fine, mut coarse) = (VecDeque::new(), VecDeque::new());
        let t = now();
        // One sample at a time: the whole day at once would take 35 MB.
        let data = std::fs::read(&path).unwrap_or_default();
        for raw in serde_json::from_slice::<Vec<&serde_json::value::RawValue>>(&data).unwrap_or_default() {
            let taken = serde_json::from_str::<J>(raw.get()).ok().and_then(|s| s["t"].as_f64());
            let Some(age) = taken.map(|s| t - s).filter(|a| (0.0..=DAY_S).contains(a)) else { continue };
            let kept: Kept = (t - age, raw.get().into());
            if age <= FINE_S {
                fine.push_back(kept.clone());
            }
            coarse.push_back(kept);
        }
        let counter = os::Counter::new;
        Sampler {
            path,
            rings: Mutex::new(Rings { fine, coarse, latest: J::Null, count: 0, saved: Instant::now() }),
            collector: Mutex::new(Collector {
                cpu: None, net: None, smi: Smi::Full,
                // Windows' own meters, in milliwatts. No driver, no admin.
                power: counter(&[r"\Energy Meter(RAPL_Package0_PKG)\Power", r"\Energy Meter(Socket Power)\Power", r"\Energy Meter(Apu Power)\Power"]),
                read: counter(&[r"\PhysicalDisk(_Total)\Disk Read Bytes/sec"]),
                write: counter(&[r"\PhysicalDisk(_Total)\Disk Write Bytes/sec"]),
            }),
        }
    }
    pub fn take(&self) -> J {
        let sample = self.collector.lck().sample();
        let kept: Kept = (sample["t"].as_f64().unwrap_or(0.0), sample.to_string().into());
        let mut r = self.rings.lck();
        r.latest = sample.clone();
        r.count = r.count.wrapping_add(1);
        if r.count % COARSE_EVERY == 0 {
            r.coarse.push_back(kept.clone());
        }
        r.fine.push_back(kept);
        let old = now() - FINE_S;
        while r.fine.front().is_some_and(|s| s.0 < old) {
            r.fine.pop_front();
        }
        while r.coarse.front().is_some_and(|s| s.0 < old - DAY_S + FINE_S) {
            r.coarse.pop_front();
        }
        let due = r.saved.elapsed().as_secs() > 300;
        drop(r);
        if due {
            self.save();
        }
        sample
    }
    pub fn latest(&self) -> J {
        self.rings.lck().latest.clone()
    }
    fn text(ring: &VecDeque<Kept>, since: f64) -> String {
        let from = ring.partition_point(|s| s.0 < since);
        let parts: Vec<&str> = ring.range(from..).map(|s| &*s.1).collect();
        format!("[{}]", parts.join(","))
    }
    /// The answer as JSON text.
    pub fn history(&self, seconds: f64) -> String {
        let r = self.rings.lck();
        let ring = if seconds > FINE_S { &r.coarse } else { &r.fine };
        format!("{{\"samples\":{}}}", Self::text(ring, now() - seconds))
    }
    pub fn save(&self) {
        let text = {
            let mut r = self.rings.lck();
            r.saved = Instant::now();
            Self::text(&r.coarse, 0.0)
        };
        let _ = write_atomic(&self.path, text.as_bytes(), false);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn nvidia_smi() {
        let g = parse_smi("NVIDIA GeForce RTX 5060 Laptop GPU, 87, 7480, 8151, 71, 78.50, 2100, 0x0000000000000004").unwrap();
        assert_eq!((g["temp_c"].as_f64(), g["slowed_by"].as_str(), g["power_w"].as_f64()), (Some(71.0), Some("power"), Some(78.5)));
        let g = parse_smi("X, [N/A], 1, 2, 3, 4").unwrap();
        assert!(g["util_pct"].is_null() && g["clock_mhz"].is_null());
        assert_eq!(slowed_by(0x24), Some("heat"));
        assert_eq!(slowed_by(1), None);
    }
    #[test]
    fn the_day_survives_a_restart() {
        let path = std::env::temp_dir().join(format!("nex-graph-{}.json", hex(&random(6))));
        let t = now();
        write_json(&path, &json!([{"t": t - 90000.0}, {"t": t - 7200.0, "a": 1}, {"t": t - 60.0}, "x"])).unwrap();
        let s = Sampler::new(path.clone());
        let n = |sec: f64| serde_json::from_str::<J>(&s.history(sec)).unwrap()["samples"].as_array().unwrap().len();
        assert_eq!((n(86400.0), n(600.0), n(3600.0)), (2, 1, 1));
        assert!(s.latest().is_null());
        s.take();
        assert_eq!(n(600.0), 2);
        s.save();
        assert_eq!(read_json(&path).unwrap().as_array().unwrap().len(), 2);
        std::fs::remove_file(path).unwrap();
    }
}
