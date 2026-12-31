//! How fast the model is: Basalt's own numbers for each request, and the
//! speed test with its warning when things get slow.

use crate::client;
use crate::config::Cfg;
use crate::engine::Engine;
use crate::events::Ntfy;
use crate::util::*;
use regex::Regex;
use serde_json::json;
use std::collections::{HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Instant;

const KEEP: usize = 500;

/// One "done" line of Basalt's log.
pub fn parse_line(line: &str) -> Option<J> {
    static PARTS: LazyLock<[Regex; 3]> = LazyLock::new(|| [r"(?i)pp=([0-9]+(?:\.[0-9]+)?)\s*t/s", r"(?i)tg=([0-9]+(?:\.[0-9]+)?)\s*t/s", r"(?i)acc=([0-9]+(?:\.[0-9]+)?)\s*%"].map(|r| Regex::new(r).unwrap()));
    if !line.to_ascii_lowercase().contains("done") {
        return None;
    }
    let [pp, tg, acc] = [0, 1, 2].map(|i| PARTS[i].captures(line).and_then(|c| c[1].parse::<f64>().ok()));
    (pp.is_some() || tg.is_some() || acc.is_some()).then(|| json!({"pp_tps": pp, "tg_tps": tg, "acc_pct": acc}))
}
/// Finished requests of GET /metrics that are not in `seen` yet.
pub fn parse_metrics(payload: &J, seen: &mut HashSet<String>) -> Vec<J> {
    let mut found = vec![];
    for r in list(payload, "requests").iter().filter(|r| r.is_object()) {
        let time = r["time"].as_f64().filter(|t| *t >= 1e9);
        let mut id = txt(r, "id");
        // Numbers can start again when Basalt restarts, times don't.
        if let (false, Some(t)) = (id.is_empty(), time) {
            id = format!("{id}@{}", t as i64);
        }
        let n = |k: &str| r[k].as_f64().unwrap_or(0.0);
        if seen.contains(&id) || (n("decode_tok_s") <= 0.0 && n("output_tokens") <= 0.0) {
            continue;
        }
        // Only what was not in the cache was really read.
        let fresh = n("prompt_tokens") - n("reused");
        let pp = (fresh > 0.0 && n("prompt_ms") > 0.0).then(|| r1(fresh / n("prompt_ms") * 1000.0));
        let acc = (n("drafts_offered") > 0.0).then(|| r1(100.0 * n("drafts_accepted") / n("drafts_offered")));
        found.push(json!({"t": time.unwrap_or_else(now), "pp_tps": pp, "tg_tps": Some(r1(n("decode_tok_s"))).filter(|s| *s > 0.0), "acc_pct": acc,
            "prompt_tokens": n("prompt_tokens") as i64, "output_tokens": n("output_tokens") as i64, "request_id": Some(&id).filter(|i| !i.is_empty())}));
        if !id.is_empty() {
            seen.insert(id);
        }
    }
    found
}
#[derive(Default)]
struct Seen {
    history: VecDeque<J>,
    ids: HashSet<String>,
    log: Option<PathBuf>,
    at: u64,
}
pub struct SpeedMonitor {
    path: PathBuf,
    inner: Mutex<Seen>,
}
impl SpeedMonitor {
    pub fn new(path: PathBuf) -> SpeedMonitor {
        let history: VecDeque<J> = read_json(&path).and_then(|v| v.as_array().cloned()).unwrap_or_default().into_iter().filter(|e| e["t"].is_number()).collect();
        let ids = history.iter().map(|e| txt(e, "request_id")).filter(|i| !i.is_empty()).collect();
        SpeedMonitor { path, inner: Mutex::new(Seen { history, ids, ..Default::default() }) }
    }
    /// Asks /metrics; when nobody answers there, reads on in the log.
    /// Returns the new requests.
    pub fn poll(&self, metrics: Option<&str>, log: Option<&Path>) -> Vec<J> {
        if let Some(data) = metrics.and_then(|url| client::get_json(url, 1.5).ok()).filter(|d| d["requests"].is_array()) {
            let mut s = self.inner.lck();
            if s.ids.len() > 5000 {
                s.ids = s.history.iter().map(|e| txt(e, "request_id")).collect();
            }
            let new = parse_metrics(&data, &mut s.ids);
            self.keep(&mut s, &new);
            return new;
        }
        if let Some(log) = log {
            self.read_log(log);
        }
        vec![]
    }
    fn keep(&self, s: &mut Seen, new: &[J]) {
        if new.is_empty() {
            return;
        }
        s.history.extend(new.iter().cloned());
        let extra = s.history.len().saturating_sub(KEEP);
        s.history.drain(..extra);
        let _ = write_json(&self.path, &json!(s.history));
    }
    fn read_log(&self, log: &Path) {
        use std::io::{Read, Seek, SeekFrom};
        let Ok(mut file) = std::fs::File::open(log) else { return };
        let size = file.metadata().map(|m| m.len()).unwrap_or(0);
        let mut s = self.inner.lck();
        if s.log.as_deref() != Some(log) || size < s.at {
            // Another log, or it began anew: its end is enough.
            s.log = Some(log.into());
            s.at = size.saturating_sub(256 * 1024);
        }
        if size == s.at || file.seek(SeekFrom::Start(s.at)).is_err() {
            return;
        }
        let mut data = vec![];
        let _ = file.take(4 << 20).read_to_end(&mut data);
        // The last line may still be being written.
        let Some(end) = data.iter().rposition(|b| *b == b'\n') else { return };
        s.at += end as u64 + 1;
        let found: Vec<J> = String::from_utf8_lossy(&data[..end]).lines().filter_map(parse_line).map(|mut e| {
            e["t"] = json!(now());
            e
        }).collect();
        // The log has no request numbers, so it is not kept over a restart.
        s.history.extend(found);
        let extra = s.history.len().saturating_sub(KEEP);
        s.history.drain(..extra);
    }
    pub fn public(&self, most: usize, log: &str) -> J {
        let s = self.inner.lck();
        let from = s.history.len().saturating_sub(most);
        json!({"latest": s.history.back(), "history": s.history.range(from..).collect::<Vec<_>>(), "log": log})
    }
}

// -------------------------------------------------------------- speed test

const PROMPT: &str = "Name the capital of France, then the capital of Japan. One short sentence each.";
pub const MAX_TOKENS: i64 = 96;

/// The usual speed: the middle of the last ten, from three runs on.
fn usual(entries: &[J]) -> Option<f64> {
    let all: Vec<f64> = entries.iter().filter_map(|e| e["gen_tps"].as_f64()).filter(|n| *n > 0.0).collect();
    if all.len() < 3 {
        return None;
    }
    let mut last = all[all.len().saturating_sub(10)..].to_vec();
    last.sort_by(f64::total_cmp);
    let m = last.len() / 2;
    Some(if last.len() % 2 == 1 { last[m] } else { (last[m - 1] + last[m]) / 2.0 })
}
fn slowdown(latest: Option<f64>, usual: Option<f64>) -> J {
    let (Some(l), Some(u)) = (latest.filter(|n| *n > 0.0), usual.filter(|n| *n > 0.0)) else { return J::Null };
    if l / u >= 0.7 {
        return J::Null;
    }
    json!({"ratio": round(l / u, 2), "latest_tps": r1(l), "baseline_tps": r1(u), "suggest_restart": true,
           "message": format!("Generation speed is {:.0}% of its usual value ({l:.0} vs {u:.0} tok/s). After a day or more of uptime this usually means a Basalt restart is due.", l / u * 100.0)})
}
pub fn parse_hhmm(text: &str) -> Option<(u32, u32)> {
    let (h, m) = text.trim().split_once(':')?;
    let (h, m) = (h.parse().ok()?, m.parse().ok()?);
    (h < 24 && m < 60).then_some((h, m))
}
#[derive(Default)]
struct Tests {
    running: bool,
    latest: J,
    error: Option<String>,
    history: Vec<J>,
    last_daily: String,
}
pub struct SpeedTest {
    engine: Arc<Engine>,
    cfg: Arc<Cfg>,
    ntfy: Arc<Ntfy>,
    path: PathBuf,
    inner: Mutex<Tests>,
}
impl SpeedTest {
    pub fn new(engine: Arc<Engine>, cfg: Arc<Cfg>, ntfy: Arc<Ntfy>, path: PathBuf) -> SpeedTest {
        let data = read_json(&path).unwrap_or(J::Null);
        let history = if data.is_array() { data.as_array().cloned().unwrap() } else { list(&data, "history").to_vec() };
        SpeedTest { engine, cfg, ntfy, path, inner: Mutex::new(Tests { history, last_daily: txt(&data, "last_daily"), ..Default::default() }) }
    }
    pub fn state(&self) -> J {
        let s = self.inner.lck();
        let earlier = if s.latest.is_null() { &s.history[..] } else { &s.history[..s.history.len().saturating_sub(1)] };
        let base = usual(earlier).or_else(|| usual(&s.history));
        json!({"running": s.running, "latest": s.latest, "error": s.error, "history": s.history, "baseline_tps": base.map(r1),
               "baseline_runs": s.history.len().min(10), "slowdown": slowdown(s.latest["gen_tps"].as_f64(), base), "prompt": PROMPT, "max_tokens": MAX_TOKENS,
               "daily": {"enabled": self.cfg.on("speedtest_daily"), "at": self.cfg.text("speedtest_daily_at")}})
    }
    pub fn start(self: &Arc<Self>, prompt: String, tokens: i64, metrics: Option<String>) -> bool {
        {
            let mut s = self.inner.lck();
            if s.running {
                return false;
            }
            s.running = true;
            s.latest = J::Null;
            s.error = None;
        }
        let me = self.clone();
        once("speedtest", move || {
            let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| me.run(&prompt, tokens, metrics.as_deref()))).unwrap_or_else(|_| Err("internal error".into()));
            let mut s = me.inner.lck();
            s.running = false;
            s.error = result.err();
        });
        true
    }
    fn run(&self, prompt: &str, tokens: i64, metrics: Option<&str>) -> Result<(), String> {
        let prompt = if prompt.is_empty() { PROMPT } else { prompt };
        let (t, began) = (now(), Instant::now());
        let model = json!(self.engine.default_model());
        let (mut first, mut last, mut chunks) = (None, None, 0);
        let (mut usage, mut timings) = (J::Null, J::Null);
        self.engine.chat(&model, &[json!({"role": "user", "content": prompt})], &json!({"max_tokens": tokens, "temperature": 0.0}), &|| false, &mut |c| {
            if let Some(u) = c.usage {
                usage = u;
            }
            if let Some(t) = c.timings {
                timings = t;
            }
            if !c.c.is_empty() || !c.r.is_empty() {
                last = Some(began.elapsed().as_secs_f64());
                first = first.or(last);
                chunks += 1;
            }
        })?;
        let mut speed = timings["predicted_per_second"].as_f64().filter(|n| *n > 0.0).or_else(|| {
            let span = last? - first?;
            (span > 0.0).then(|| chunks as f64 / span)
        });
        let mut reading = first.filter(|f| *f > 0.0).and_then(|f| Some(usage["prompt_tokens"].as_f64().filter(|n| *n > 0.0)? / f));
        let mut source = "wall";
        // Basalt's own numbers win when this request shows up there.
        let theirs = metrics.and_then(|url| client::get_json(url, 5.0).ok());
        let mine = theirs.as_ref().and_then(|d| list(d, "requests").iter().filter(|r| r["time"].as_f64().is_some_and(|x| x >= t - 5.0))
            .max_by(|a, b| a["time"].as_f64().unwrap().total_cmp(&b["time"].as_f64().unwrap())));
        if let Some(r) = mine {
            if let (Some(ms), Some(n)) = (r["prompt_ms"].as_f64().filter(|n| *n > 0.0), r["prompt_tokens"].as_f64().filter(|n| *n > 0.0)) {
                reading = Some(n / ms * 1000.0);
                source = "metrics";
            }
            if let Some(n) = r["decode_tok_s"].as_f64().filter(|n| *n > 0.0) {
                speed = Some(n);
                source = "metrics";
            }
        }
        let completion = if usage["completion_tokens"].is_null() { json!(chunks) } else { usage["completion_tokens"].clone() };
        let entry = json!({"t": t, "ok": true, "model": model, "ttft_ms": first.map(|f| r1(f * 1000.0)), "prompt_tps": reading.map(r1), "gen_tps": speed.map(r1),
            "prompt_tokens": usage["prompt_tokens"], "completion_tokens": completion, "source": source, "prompt": cut(prompt, 200)});
        let mut s = self.inner.lck();
        let warning = slowdown(speed, usual(&s.history));
        s.history.push(entry.clone());
        let extra = s.history.len().saturating_sub(100);
        s.history.drain(..extra);
        s.latest = entry;
        self.save(&s);
        drop(s);
        say(&format!("[speedtest] gen {:.1} tok/s ({source})", speed.unwrap_or(0.0)));
        if warning.is_object() {
            self.ntfy.send("NexCore: model is slowing down", &txt(&warning, "message"), "high", "turtle,warning");
        }
        Ok(())
    }
    fn save(&self, s: &Tests) {
        let _ = write_json(&self.path, &json!({"history": s.history, "last_daily": s.last_daily}));
    }
    /// Once a minute: is it time for the daily run?
    pub fn daily(self: &Arc<Self>, metrics: impl Fn() -> Option<String>) {
        use chrono::Timelike;
        let Some(at) = parse_hhmm(&self.cfg.text("speedtest_daily_at")).filter(|_| self.cfg.on("speedtest_daily")) else { return };
        let t = chrono::Local::now();
        let today = t.format("%Y-%m-%d").to_string();
        {
            let mut s = self.inner.lck();
            if (t.hour(), t.minute()) < at || s.last_daily == today {
                return;
            }
            // Written down first: a restart must not run it twice.
            s.last_daily = today;
            self.save(&s);
        }
        say("[speedtest] daily run");
        self.start(String::new(), MAX_TOKENS, metrics());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn log_lines() {
        let e = parse_line("2026 done: pp=123.4t/s TG=45 t/s acc=87.5%").unwrap();
        assert_eq!((e["pp_tps"].as_f64(), e["tg_tps"].as_f64(), e["acc_pct"].as_f64()), (Some(123.4), Some(45.0), Some(87.5)));
        assert!(parse_line("pp=1t/s").is_none() && parse_line("done").is_none());
    }
    #[test]
    fn metrics() {
        let mut seen = HashSet::new();
        let data = json!({"requests": [
            {"id": 1, "time": 1766000000.5, "decode_tok_s": 78.94, "output_tokens": 300, "prompt_tokens": 1000, "reused": 600, "prompt_ms": 200, "drafts_offered": 200, "drafts_accepted": 150},
            {"id": 2, "output_tokens": 0}, {"id": 3, "decode_tok_s": 5, "prompt_tokens": 10, "reused": 10, "prompt_ms": 5}, "x"]});
        let new = parse_metrics(&data, &mut seen);
        assert_eq!(new.len(), 2);
        assert_eq!((new[0]["pp_tps"].as_f64(), new[0]["tg_tps"].as_f64(), new[0]["acc_pct"].as_f64(), new[0]["request_id"].as_str()), (Some(2000.0), Some(78.9), Some(75.0), Some("1@1766000000")));
        assert!(new[1]["pp_tps"].is_null());
        assert!(parse_metrics(&data, &mut seen).is_empty());
    }
    #[test]
    fn slow() {
        let runs: Vec<J> = [50.0, 60.0, 70.0].map(|n| json!({"gen_tps": n})).into();
        assert_eq!(usual(&runs), Some(60.0));
        assert_eq!(usual(&runs[..2]), None);
        assert!(slowdown(Some(43.0), Some(60.0)).is_null());
        assert_eq!(slowdown(Some(30.0), Some(60.0))["ratio"], 0.5);
        assert_eq!(parse_hhmm("09:30"), Some((9, 30)));
        assert!(parse_hhmm("25:00").is_none() && parse_hhmm("9").is_none());
    }
    #[test]
    fn follows_a_log() {
        use std::io::Write;
        let base = std::env::temp_dir().join(format!("nex-speed-{}", hex(&random(6))));
        let log = base.with_extension("log");
        let m = SpeedMonitor::new(base.with_extension("json"));
        std::fs::write(&log, "done tg=1t/s\ndone tg=2t").unwrap();
        m.poll(None, Some(&log));
        assert_eq!(list(&m.public(9, ""), "history").len(), 1);
        std::fs::OpenOptions::new().append(true).open(&log).unwrap().write_all(b"/s\n").unwrap();
        m.poll(None, Some(&log));
        m.poll(None, Some(&log));
        assert_eq!(m.public(9, "")["latest"]["tg_tps"], 2.0);
        assert_eq!(list(&m.public(9, ""), "history").len(), 2);
        std::fs::remove_file(log).unwrap();
    }
}
