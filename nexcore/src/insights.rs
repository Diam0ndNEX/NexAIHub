//! What happened (timeline), how much was used (usage), is all well (checkup).

use crate::util::*;
use serde_json::json;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

pub struct Timeline {
    path: PathBuf,
    items: Mutex<(Vec<J>, u64, bool)>, // events, next number, not yet written
}
impl Timeline {
    pub fn new(path: PathBuf) -> Timeline {
        let items: Vec<J> = read_json(&path).and_then(|v| v.as_array().cloned()).unwrap_or_default().into_iter().filter(|i| i["n"].is_u64()).collect();
        let next = items.iter().filter_map(|i| i["n"].as_u64()).max().unwrap_or(0) + 1;
        Timeline { path, items: Mutex::new((items, next, false)) }
    }
    /// `level` is info, good, warn or bad.
    pub fn add(&self, kind: &str, text: &str, level: &str) {
        let mut s = self.items.lck();
        let n = s.1;
        s.0.push(json!({"n": n, "t": now(), "kind": kind, "level": level, "text": cut(text, 300)}));
        s.1 += 1;
        let extra = s.0.len().saturating_sub(1000);
        s.0.drain(..extra);
        s.2 = true;
    }
    /// Written by a worker every second, so that ten events at once are one
    /// write and nobody waits for the disk.
    pub fn save(&self) {
        let mut s = self.items.lck();
        if s.2 {
            s.2 = write_json(&self.path, &json!(s.0)).is_err();
        }
    }
    pub fn recent(&self, most: usize) -> J {
        self.items.lck().0.iter().rev().take(most).cloned().collect()
    }
    pub fn clear(&self) {
        let mut s = self.items.lck();
        s.0.clear();
        s.2 = true;
    }
    pub fn on_event(&self, event: &str, data: &J) {
        if let Some((kind, text, level)) = describe(event, data) {
            self.add(&kind, &text, level);
        }
    }
}
fn describe(event: &str, p: &J) -> Option<(String, String, &'static str)> {
    let name = |a: &str, b: &str| Some(txt(p, a)).filter(|n| !n.is_empty()).unwrap_or_else(|| txt(p, b));
    let percent = p["percent"].as_f64().map(|n| format!(" ({n:.0}%)")).unwrap_or_default();
    let (kind, text, level) = match event {
        "service_state" => {
            let who = name("name", "id");
            let (what, level) = match (flag(p, "running"), p["state"].as_str()) {
                (true, Some("loading")) => ("is loading its model", "good"),
                (true, _) => ("started", "good"),
                (false, Some("crashed")) => ("crashed", "bad"),
                (false, _) => ("stopped", "info"),
            };
            ("service", format!("{who} {what}"), level)
        }
        "battery" => match p["why"].as_str()? {
            "low_battery" => ("battery", format!("Battery is low{percent}"), "bad"),
            "plugged_in" => ("battery", format!("Plugged in{percent}"), "good"),
            "on_battery" => ("battery", format!("Running on battery{percent}"), "warn"),
            _ => return None,
        },
        "schedule_run" if flag(p, "ok") => ("schedule", format!("Scheduled: {} finished", name("command_name", "command_id")), "good"),
        "schedule_run" => ("schedule", format!("Scheduled: {} failed (exit {})", name("command_name", "command_id"), p["exit_code"]), "bad"),
        "terminal_done" if p["watching"] == 0 => {
            let ok = p["exit_code"] == 0;
            ("command", format!("Terminal {}: {}", txt(p, "name"), if ok { "a command is done".into() } else { format!("a command failed (exit {})", p["exit_code"]) }), if ok { "good" } else { "bad" })
        }
        "watchdog" => ("watchdog", txt(p, "message"), "warn"),
        "automation" => ("automation", txt(p, "message"), if flag(p, "ok") { "good" } else { "bad" }),
        "ram_low" => ("memory", format!("Only {:.1} GB of RAM left", p["ram_available_mb"].as_f64().unwrap_or(0.0) / 1024.0), "bad"),
        "alert" => return Some((Some(txt(p, "kind")).filter(|k| !k.is_empty()).unwrap_or("alert".into()), txt(p, "message"), "bad")),
        _ => return None,
    };
    Some((kind.into(), text, level))
}

// ------------------------------------------------------------------- usage

const FIELDS: [&str; 12] = ["requests", "prompt_tokens", "output_tokens", "gpu_wh", "cpu_wh", "tps_sum", "tps_count", "on_s", "battery_s", "max_temp_c", "down_bytes", "up_bytes"];
struct Days {
    days: BTreeMap<String, [f64; 12]>,
    last_request: f64,
    last_sample: Option<f64>,
    saved: f64,
}
pub struct Usage {
    path: PathBuf,
    inner: Mutex<Days>,
}
impl Usage {
    pub fn new(path: &Path) -> Usage {
        let data = read_json(path).unwrap_or(J::Null);
        let days = data["days"].as_object().into_iter().flatten()
            .map(|(k, d)| (k.clone(), FIELDS.map(|f| d[f].as_f64().unwrap_or(0.0)))).collect();
        Usage { path: path.into(), inner: Mutex::new(Days { days, last_request: data["last_request"].as_f64().unwrap_or(0.0), last_sample: None, saved: now() }) }
    }
    /// After a restart the server still lists old requests, so anything not
    /// newer than the last one counted is skipped.
    pub fn requests(&self, entries: &[J]) {
        let mut s = self.inner.lck();
        let before = s.last_request;
        for e in entries {
            let when = e["t"].as_f64().unwrap_or(0.0);
            if when <= before {
                continue;
            }
            s.last_request = s.last_request.max(when);
            let day = s.days.entry(day_of(when)).or_default();
            day[0] += 1.0;
            day[1] += e["prompt_tokens"].as_f64().unwrap_or(0.0);
            day[2] += e["output_tokens"].as_f64().unwrap_or(0.0);
            if let Some(speed) = e["tg_tps"].as_f64().filter(|n| *n > 0.0) {
                day[5] += speed;
                day[6] += 1.0;
            }
        }
        self.write(&mut s);
    }
    /// Adds up power over time.
    pub fn sample(&self, sample: &J) {
        let t = sample["t"].as_f64().unwrap_or_else(now);
        let mut s = self.inner.lck();
        // A gap means sleep or a restart: nothing was measured then.
        let Some(gap) = s.last_sample.replace(t).map(|last| t - last).filter(|g| *g > 0.0 && *g < 30.0) else { return };
        let day = s.days.entry(day_of(t)).or_default();
        for (i, power) in [(3, &sample["gpu"]["power_w"]), (4, &sample["cpu_power_w"])] {
            day[i] += power.as_f64().unwrap_or(0.0) * gap / 3600.0;
        }
        day[7] += gap;
        if sample["battery"]["on_ac"] == false {
            day[8] += gap;
        }
        day[9] = day[9].max(sample["gpu"]["temp_c"].as_f64().unwrap_or(0.0));
        for (i, flow) in [(10, "down_bps"), (11, "up_bps")] {
            day[i] += sample["net"][flow].as_f64().unwrap_or(0.0) * gap;
        }
        if now() - s.saved > 60.0 {
            self.write(&mut s);
        }
    }
    fn write(&self, s: &mut Days) {
        s.saved = now();
        while s.days.len() > 400 {
            s.days.pop_first();
        }
        let days: Map = s.days.iter().map(|(k, d)| (k.clone(), J::Object(FIELDS.iter().zip(d).map(|(f, n)| (f.to_string(), json!(n))).collect()))).collect();
        let _ = write_json(&self.path, &json!({"days": days, "last_request": s.last_request}));
    }
    pub fn save(&self) {
        self.write(&mut self.inner.lck());
    }
    /// Newest day last, with empty days filled in for the chart.
    pub fn public(&self, count: u64) -> J {
        let s = self.inner.lck();
        let today = chrono::Local::now().date_naive();
        let days: Vec<J> = (0..count).rev().map(|back| {
            let key = (today - chrono::Days::new(back)).format("%Y-%m-%d").to_string();
            let d = s.days.get(&key).copied().unwrap_or_default();
            json!({"day": key, "requests": d[0] as i64, "prompt_tokens": d[1] as i64, "output_tokens": d[2] as i64,
                   "gpu_wh": r1(d[3]), "cpu_wh": r1(d[4]), "avg_tps": (d[6] > 0.0).then(|| r1(d[5] / d[6])),
                   "on_s": d[7].round(), "battery_s": d[8].round(), "max_temp_c": (d[9] > 0.0).then_some(d[9]), "down_bytes": d[10].round(), "up_bytes": d[11].round()})
        }).collect();
        json!({"days": days})
    }
}

// ----------------------------------------------------------------- checkup

pub struct Facts<'a> {
    pub cards: &'a [J],
    pub sample: &'a J,
    pub stack: &'a [String],
    pub slowdown: &'a J,
    /// Windows' firewall keeps phones at home out.
    pub home_blocked: bool,
    /// What keeps Tailscale from being connected.
    pub tailscale: Option<&'static str>,
    pub issues: &'a [String],
    pub uptime: Option<f64>,
    pub startup: &'a J,
    pub watching: bool,
    pub guarded: bool,
}
/// Worst first. `fix` is something the app can do with one tap.
pub fn checkup(f: &Facts) -> J {
    let mut checks: Vec<(u8, J)> = vec![];
    let mut add = |id: &str, level: u8, title: String, detail: String, fix: J| {
        checks.push((level, json!({"id": id, "level": (["bad", "warn", "ok"][level as usize]), "title": title, "detail": detail, "fix": fix})));
    };
    const BAD: u8 = 0;
    const WARN: u8 = 1;
    const OK: u8 = 2;
    let none = J::Null;
    let card = |id: &str| f.cards.iter().find(|c| c["id"] == id).unwrap_or(&none);
    if !f.stack.is_empty() && f.stack.iter().all(|i| !flag(card(i), "running")) {
        add("stack", BAD, "Nothing is running".into(), "The model and the Hermes services are all off.".into(), json!({"kind": "stack"}));
    } else {
        for id in f.stack {
            let c = card(id);
            let name = Some(txt(c, "name")).filter(|n| !n.is_empty()).unwrap_or(id.clone());
            let state = txt(c, "state");
            let key = format!("service-{id}");
            if matches!(state.as_str(), "loading" | "starting" | "stopping" | "restarting" | "checking") {
                let what = if state == "checking" { "being checked" } else { &state };
                add(&key, WARN, format!("{name} is {what}"), "Give it a moment.".into(), J::Null);
            } else if !flag(c, "running") {
                let crashed = state == "crashed";
                add(&key, BAD, format!("{name} is {}", if crashed { "crashed" } else { "off" }),
                    if crashed { "Its log usually says why." } else { "Start it to use it from your phone." }.into(),
                    json!({"kind": "service", "id": id, "action": "start"}));
            } else {
                add(&key, OK, format!("{name} is running"), String::new(), J::Null);
            }
        }
    }
    let tailscale = card("tailscale");
    if tailscale.is_object() && !flag(tailscale, "running") {
        add("tailscale", BAD, "Tailscale is off".into(), "Away from home the app can't reach the laptop without it.".into(), json!({"kind": "tailscale"}));
    } else if let Some(why) = f.tailscale {
        add("tailscale", BAD, "Tailscale is not connected".into(), format!("{why}{} Away from home the app can't reach the laptop without it.", if why.ends_with('.') { "" } else { "." }), json!({"kind": "tailscale"}));
    }
    if f.home_blocked {
        add("home", WARN, "At home it only works with Tailscale".into(),
            "Windows still has to allow connections from your own Wi-Fi. Tap Allow, then click Yes on the laptop's screen.".into(), json!({"kind": "home"}));
    }
    let old = card("hermes-dashboard");
    if flag(old, "running") && old["part_of"].is_null() && flag(card("hermes-gateway"), "running") {
        add("hermes-dashboard", WARN, "The Hermes dashboard is outdated".into(),
            "Since Hermes 1.0 the gateway has its own web page, which the Hermes phone app uses too. The dashboard is one more program in memory. In a terminal, \"hermes gateway migrate --backends\" shows how to move; it changes nothing by itself.".into(), J::Null);
    }
    if f.slowdown.is_object() {
        let model = f.stack.iter().find(|i| card(i)["port"] == 8080);
        add("slowdown", WARN, "The model is slower than usual".into(), txt(f.slowdown, "message"),
            model.map_or(J::Null, |m| json!({"kind": "service", "id": m, "action": "restart"})));
    }
    if let Some(mb) = f.sample["ram_available_mb"].as_f64() {
        let low = mb < 1024.0;
        add("ram", if low { BAD } else { OK }, if low { "RAM is nearly full" } else { "RAM is fine" }.into(), format!("{:.1} GB available", mb / 1024.0), J::Null);
    }
    if let Some(temp) = f.sample["gpu"]["temp_c"].as_f64() {
        let hot = temp >= 87.0;
        add("gpu-temp", if hot { BAD } else { OK }, if hot { "The GPU is hot" } else { "GPU temperature is fine" }.into(), format!("{temp:.0} °C"), J::Null);
    }
    if f.sample["disk"].is_object() {
        let (free, total) = (f.sample["disk"]["free_gb"].as_f64().unwrap_or(0.0), f.sample["disk"]["total_gb"].as_f64().unwrap_or(0.0));
        let level = if free < 5.0 { BAD } else if free < 15.0 { WARN } else { OK };
        add("disk", level, if level == OK { "Disk space is fine" } else { "The disk is nearly full" }.into(), format!("{free:.0} GB free of {total:.0} GB"), J::Null);
    }
    if f.sample["battery"]["on_ac"] == false {
        let left = f.sample["battery"]["percent"].as_f64().map(|p| format!(" ({p:.0}% left)")).unwrap_or_default();
        add("power", WARN, "The laptop is on battery".into(), format!("The model runs slower and the battery drains fast{left}."), J::Null);
    }
    if let Some(days) = f.uptime.map(|u| u / 86400.0).filter(|d| *d > 7.0) {
        add("uptime", WARN, format!("No restart for {days:.0} days"), "A laptop restart often clears up slowdowns.".into(), J::Null);
    }
    if f.startup["mode"] != "scheduled-task" && !flag(f.startup, "task_installed") {
        add("startup", WARN, "Starts only after you log in".into(),
            "After a restart the laptop waits at the login screen. Run ops\\install-startup-task.ps1 once as admin to fix that.".into(), J::Null);
    }
    if !f.watching {
        add("watchdog", WARN, "Crashed services stay off".into(),
            "Turn on Settings > Watchdog, and Basalt and the Hermes gateway are started again after a crash or when they hang.".into(), J::Null);
    }
    if !f.guarded {
        add("guard", WARN, "Nobody restarts the bridge after a crash".into(), "Restart Nex Bridge once under Laptop > Services to fix that.".into(), J::Null);
    }
    for (i, issue) in f.issues.iter().enumerate() {
        add(&format!("issue-{i}"), WARN, "Bridge setup".into(), issue.clone(), J::Null);
    }
    checks.sort_by_key(|c| c.0);
    checks.into_iter().map(|c| c.1).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn usage_counts_once() {
        let path = std::env::temp_dir().join(format!("nex-usage-{}.json", hex(&random(6))));
        let t = now();
        let entries = [json!({"t": t, "prompt_tokens": 10, "output_tokens": 5, "tg_tps": 50.0})];
        let u = Usage::new(&path);
        u.requests(&entries);
        u.requests(&entries);
        for i in 0..3 {
            u.sample(&json!({"t": t + i as f64 * 10.0, "gpu": {"power_w": 360.0}, "cpu_power_w": null}));
        }
        u.sample(&json!({"t": t + 5000.0, "gpu": {"power_w": 360.0}}));
        u.save();
        let again = Usage::new(&path);
        again.requests(&entries);
        let all = again.public(14);
        let sum = |k: &str| list(&all, "days").iter().filter_map(|d| d[k].as_f64()).sum::<f64>();
        assert_eq!((sum("requests"), sum("output_tokens"), sum("gpu_wh"), sum("avg_tps")), (1.0, 5.0, 2.0, 50.0));
        assert_eq!(list(&all, "days").len(), 14);
        std::fs::remove_file(path).unwrap();
    }
    #[test]
    fn worst_first() {
        let cards = [json!({"id": "a", "name": "A", "running": true, "state": "ready", "port": 8080}), json!({"id": "b", "name": "B", "running": false, "state": "crashed"})];
        let stack = ["a".to_string(), "b".into()];
        let facts = Facts { cards: &cards, sample: &json!({"ram_available_mb": 500, "disk": {"free_gb": 10, "total_gb": 100}}), stack: &stack,
            slowdown: &json!({"message": "slow"}), home_blocked: false, tailscale: None, issues: &[], uptime: Some(9.0 * 86400.0), startup: &json!({"mode": "scheduled-task"}), watching: true, guarded: true };
        let c = checkup(&facts);
        let ids: Vec<&str> = c.as_array().unwrap().iter().map(|c| c["id"].as_str().unwrap()).collect();
        assert_eq!(ids, ["service-b", "ram", "slowdown", "disk", "uptime", "service-a"]);
        assert_eq!(c[2]["fix"]["id"], "a");
    }
}
