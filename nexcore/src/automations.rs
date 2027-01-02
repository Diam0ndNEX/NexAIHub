//! "When this happens, do that": new in 5.0.
//!
//! When: a service stops, crashes, starts; the battery is low, the charger is
//! unplugged or plugged in; the GPU is hot; RAM or disk is low; the model got
//! slow. Do: a saved command, an action on a service, stop everything, a push,
//! or sleep.

use crate::util::*;
use std::collections::HashMap;
use serde_json::json;
use std::path::PathBuf;
use std::sync::Mutex;

/// (name, what it means, needs a service)
pub const WHEN: &[(&str, &str, bool)] = &[
    ("service_stopped", "a service stops", true),
    ("service_crashed", "a service crashes", true),
    ("service_started", "a service starts", true),
    ("battery_low", "the battery is low", false),
    ("on_battery", "the charger is unplugged", false),
    ("plugged_in", "the charger is plugged in", false),
    ("gpu_hot", "the GPU is hot", false),
    ("ram_low", "RAM is low", false),
    ("disk_low", "the disk is nearly full", false),
    ("terminal_done", "a long command in a terminal is done", false),
    ("terminal_failed", "a long command in a terminal fails", false),
    ("number", "a number goes too high or too low", false),
];
/// (id, name, unit, lowest and highest that make sense)
pub const NUMBERS: &[(&str, &str, &str, f64, f64)] = &[
    ("gpu_temp", "GPU temperature", "°C", 30.0, 110.0),
    ("gpu_load", "GPU load", "%", 0.0, 100.0),
    ("vram", "Video memory used", "%", 0.0, 100.0),
    ("cpu", "CPU load", "%", 0.0, 100.0),
    ("ram_free", "Free RAM", "GB", 0.0, 128.0),
    ("battery", "Battery", "%", 0.0, 100.0),
    ("disk_free", "Free space on the system drive", "GB", 0.0, 10000.0),
    ("download", "Download", "MB/s", 0.0, 1000.0),
];
/// "GPU temperature over 85 °C", for a rule about a number.
pub fn limit(rule: &J) -> Option<String> {
    let n = NUMBERS.iter().find(|n| rule["metric"] == n.0)?;
    Some(format!("{} {} {} {}", n.1, if flag(rule, "above") { "over" } else { "under" }, rule["value"].as_f64()?, n.2))
}
fn number(sample: &J, id: &str) -> Option<f64> {
    let gpu = &sample["gpu"];
    match id {
        "gpu_temp" => gpu["temp_c"].as_f64(),
        "gpu_load" => gpu["util_pct"].as_f64(),
        "vram" => Some(gpu["vram_used_mb"].as_f64()? / gpu["vram_total_mb"].as_f64().filter(|t| *t > 0.0)? * 100.0),
        "cpu" => sample["cpu_pct"].as_f64(),
        "ram_free" => sample["ram_available_mb"].as_f64().map(|m| m / 1024.0),
        "battery" => sample["battery"]["percent"].as_f64(),
        "disk_free" => sample["disk"]["free_gb"].as_f64(),
        "download" => sample["net"]["down_bps"].as_f64().map(|b| b / 1e6),
        _ => None,
    }
}
pub const THEN: &[(&str, &str)] = &[
    ("command", "run a saved command"),
    ("service", "start, stop or restart a service"),
    ("stop_everything", "stop everything"),
    ("notify", "send a push"),
    ("sleep", "put the laptop to sleep"),
    ("shutdown", "shut the laptop down (after a minute)"),
];
/// Which rule names fit a live event, and the service it is about.
pub fn meaning(event: &str, p: &J) -> Option<(&'static str, String)> {
    let id = txt(p, "id");
    Some(match (event, p["why"].as_str(), p["kind"].as_str()) {
        ("service_state", ..) if flag(p, "running") => ("service_started", id),
        ("service_state", ..) if p["state"] == "crashed" => ("service_crashed", id),
        ("service_state", ..) => ("service_stopped", id),
        ("battery", Some("low_battery"), _) => ("battery_low", id),
        ("battery", Some("on_battery"), _) => ("on_battery", id),
        ("battery", Some("plugged_in"), _) => ("plugged_in", id),
        ("alert", _, Some("temperature")) => ("gpu_hot", id),
        ("alert", _, Some("disk")) => ("disk_low", id),
        ("ram_low", ..) => ("ram_low", id),
        // Not the id of the terminal: a rule is for all of them.
        ("terminal_done", ..) => (if p["exit_code"] == 0 { "terminal_done" } else { "terminal_failed" }, String::new()),
        _ => return None,
    })
}
pub struct Automations {
    path: PathBuf,
    all: Mutex<Vec<J>>,
    /// For rules about numbers: since when it is so, and whether it was said.
    since: Mutex<(f64, HashMap<String, (f64, bool)>)>,
}
impl Automations {
    pub fn new(path: PathBuf) -> Automations {
        let all = read_json(&path).map(|d| list(&d, "automations").to_vec()).unwrap_or_default();
        Automations { path, all: Mutex::new(all), since: Default::default() }
    }
    fn save(&self, all: &[J]) {
        if let Err(e) = write_json_pretty(&self.path, &json!({"automations": all})) {
            eprintln!("automations.json was not saved: {e}");
        }
    }
    pub fn public(&self) -> J {
        json!({"automations": *self.all.lck(),
               "when": WHEN.iter().map(|w| json!({"id": w.0, "name": w.1, "needs_service": w.2})).collect::<Vec<_>>(),
               "then": THEN.iter().map(|t| json!({"id": t.0, "name": t.1})).collect::<Vec<_>>(),
               "numbers": NUMBERS.iter().map(|n| json!({"id": n.0, "name": n.1, "unit": n.2, "low": n.3, "high": n.4})).collect::<Vec<_>>()})
    }
    /// The rules about numbers that are due. Each speaks once, and again only
    /// after the number was fine in between.
    pub fn watch(&self, sample: &J, t: f64) -> Vec<J> {
        let rules: Vec<J> = self.all.lck().iter().filter(|r| r["when"] == "number" && flag(r, "enabled")).cloned().collect();
        let mut s = self.since.lck();
        // The laptop slept: nobody knows what was in between.
        if (t - s.0).abs() > 30.0 {
            s.1.clear();
        }
        s.0 = t;
        s.1.retain(|id, _| rules.iter().any(|r| r["id"] == id.as_str()));
        let mut due = vec![];
        for r in rules {
            let id = txt(&r, "id");
            let limit = r["value"].as_f64().unwrap_or(f64::NAN);
            let hit = number(sample, &txt(&r, "metric")).is_some_and(|v| if flag(&r, "above") { v > limit } else { v < limit });
            if !hit {
                s.1.remove(&id);
                continue;
            }
            let e = s.1.entry(id.clone()).or_insert((t, false));
            if !e.1 && t - e.0 >= r["minutes"].as_f64().unwrap_or(0.0) * 60.0 {
                e.1 = true;
                due.push(id);
            }
        }
        drop(s);
        // Those that rest stay quiet, as with every other rule.
        let mut all = self.all.lck();
        let mut ready = vec![];
        for r in all.iter_mut().filter(|r| due.iter().any(|d| r["id"] == d.as_str())) {
            if r["last_run"].as_f64().is_none_or(|l| t - l >= r["wait_minutes"].as_f64().unwrap_or(5.0) * 60.0) {
                r["last_run"] = json!(t);
                ready.push(r.clone());
            }
        }
        ready
    }
    pub fn raw(&self) -> Vec<J> {
        self.all.lck().clone()
    }
    /// A rule in its one valid shape, or what is wrong with it.
    pub fn check(body: &J, services: &[String], commands: &[String]) -> Result<J, String> {
        let (when, then) = (txt(body, "when"), txt(body, "then"));
        let w = WHEN.iter().find(|w| w.0 == when).ok_or("unknown \"when\"")?;
        THEN.iter().find(|t| t.0 == then).ok_or("unknown \"then\"")?;
        let known = |all: &[String], key: &str, what: &str| -> Result<J, String> {
            let id = txt(body, key);
            if all.contains(&id) { Ok(json!(id)) } else { Err(format!("no such {what}: {id}")) }
        };
        let mut rule = json!({"name": cut(&txt(body, "name"), 80), "when": when, "then": then, "enabled": body.get("enabled").is_none_or(truthy)});
        if w.2 {
            rule["service"] = known(services, "service", "service")?;
        }
        if when == "number" {
            let metric = txt(body, "metric");
            let n = NUMBERS.iter().find(|n| n.0 == metric).ok_or("unknown number")?;
            let value = body["value"].as_f64().filter(|v| (n.3..=n.4).contains(v)).ok_or_else(|| format!("the limit must be between {} and {} {}", n.3, n.4, n.2))?;
            rule["metric"] = json!(metric);
            rule["above"] = json!(flag(body, "above"));
            rule["value"] = json!(value);
            rule["minutes"] = json!(int_of(&body["minutes"]).unwrap_or(1).clamp(0, 240));
        }
        match then.as_str() {
            "command" => rule["command_id"] = known(commands, "command_id", "command")?,
            "service" => {
                rule["target"] = known(services, "target", "service")?;
                let action = txt(body, "action");
                if !matches!(action.as_str(), "start" | "stop" | "restart") {
                    return Err("action must be start, stop or restart".into());
                }
                // It would answer itself for ever.
                let echo = rule["target"] == rule["service"] && match action.as_str() {
                    "stop" => when != "service_started",
                    "restart" => true,
                    _ => when == "service_started",
                };
                if echo {
                    return Err("that rule would set itself off again".into());
                }
                rule["action"] = json!(action);
            }
            "notify" => rule["message"] = json!(cut(&txt(body, "message"), 300)),
            _ => {}
        }
        rule["wait_minutes"] = json!(int_of(&body["wait_minutes"]).unwrap_or(5).clamp(1, 1440));
        Ok(rule)
    }
    pub fn create(&self, mut rule: J) -> J {
        rule["id"] = json!(hex(&random(6)));
        rule["last_run"] = J::Null;
        rule["last_ok"] = J::Null;
        let mut all = self.all.lck();
        all.push(rule.clone());
        self.save(&all);
        rule
    }
    pub fn change(&self, id: &str, f: impl FnOnce(&mut J)) -> Option<J> {
        let mut all = self.all.lck();
        let rule = all.iter_mut().find(|r| r["id"] == id)?;
        f(rule);
        let new = rule.clone();
        self.save(&all);
        Some(new)
    }
    pub fn delete(&self, id: &str) -> bool {
        let mut all = self.all.lck();
        let before = all.len();
        all.retain(|r| r["id"] != id);
        let gone = all.len() < before;
        if gone {
            self.save(&all);
        }
        gone
    }
    /// The rules an event sets off. Each rests for `wait_minutes` after a
    /// run, so nothing can go round in circles.
    pub fn due(&self, when: &str, service: &str) -> Vec<J> {
        let t = now();
        let mut all = self.all.lck();
        let mut due = vec![];
        for r in all.iter_mut() {
            let rests = r["last_run"].as_f64().is_some_and(|l| t - l < r["wait_minutes"].as_f64().unwrap_or(5.0) * 60.0);
            if flag(r, "enabled") && r["when"] == when && !rests && (r["service"].is_null() || r["service"] == service) {
                r["last_run"] = json!(t);
                due.push(r.clone());
            }
        }
        if !due.is_empty() {
            self.save(&all);
        }
        due
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn ids(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }
    #[test]
    fn rules() {
        let (s, c) = (ids(&["basalt", "gw"]), ids(&["hello"]));
        let ok = |b: J| Automations::check(&b, &s, &c).is_ok();
        assert!(ok(json!({"when": "gpu_hot", "then": "service", "target": "basalt", "action": "stop"})));
        assert!(ok(json!({"when": "service_crashed", "service": "basalt", "then": "command", "command_id": "hello"})));
        assert!(ok(json!({"when": "service_started", "service": "basalt", "then": "service", "target": "gw", "action": "start"})));
        for bad in [json!({"when": "x", "then": "sleep"}), json!({"when": "gpu_hot", "then": "command", "command_id": "rm"}), json!({"when": "service_stopped", "then": "sleep"}),
            json!({"when": "service_stopped", "service": "basalt", "then": "service", "target": "basalt", "action": "restart"}), json!({"when": "gpu_hot", "then": "service", "target": "basalt", "action": "explode"})] {
            assert!(!ok(bad.clone()), "{bad}");
        }
    }
    #[test]
    fn each_rests_after_a_run() {
        let path = std::env::temp_dir().join(format!("nex-auto-{}.json", hex(&random(6))));
        let a = Automations::new(path.clone());
        let rule = Automations::check(&json!({"when": "service_stopped", "service": "gw", "then": "notify", "message": "x"}), &ids(&["gw"]), &[]).unwrap();
        let id = txt(&a.create(rule), "id");
        assert!(a.due("service_stopped", "basalt").is_empty());
        assert_eq!(a.due("service_stopped", "gw").len(), 1);
        assert!(a.due("service_stopped", "gw").is_empty());
        a.change(&id, |r| { r["last_run"] = J::Null; r["enabled"] = json!(false); });
        assert!(Automations::new(path.clone()).due("service_stopped", "gw").is_empty());
        assert!(a.delete(&id) && !a.delete(&id));
        let (w, who) = meaning("service_state", &json!({"id": "gw", "running": false, "state": "crashed"})).unwrap();
        assert_eq!((w, who.as_str()), ("service_crashed", "gw"));
        assert!(meaning("watchdog", &json!({})).is_none());
        std::fs::remove_file(path).unwrap();
    }
}
#[cfg(test)]
mod numbers {
    use super::*;
    #[test]
    fn a_number_has_to_stay_there() {
        let a = Automations::new(std::env::temp_dir().join(format!("nex-auto-{}.json", hex(&random(6)))));
        let body = |metric: &str, value: f64| json!({"when": "number", "metric": metric, "above": true, "value": value, "minutes": 1, "then": "stop_everything", "wait_minutes": 1});
        assert!(Automations::check(&body("nope", 1.0), &[], &[]).is_err() && Automations::check(&body("gpu_temp", 500.0), &[], &[]).is_err());
        a.create(Automations::check(&body("gpu_temp", 85.0), &[], &[]).unwrap());
        let at = |t: f64, c: f64| a.watch(&json!({"gpu": {"temp_c": c}}), t).len();
        let step = |from: i64, to: i64, c: f64| (from..to).step_by(10).map(|t| at(1000.0 + t as f64, c)).sum::<usize>();
        assert_eq!(step(0, 60, 90.0), 0);
        assert_eq!(step(60, 400, 90.0), 1, "once, not every time");
        assert_eq!(step(400, 420, 70.0), 0);
        assert_eq!(step(420, 480, 90.0), 0);
        assert_eq!(step(480, 500, 90.0), 1, "again after it was fine");
        // Asleep for an hour: the time does not count.
        step(500, 520, 70.0);
        step(520, 560, 90.0);
        assert_eq!(at(5000.0, 90.0), 0);
        assert!(a.watch(&json!({"gpu": null}), 5010.0).is_empty());
        let _ = std::fs::remove_file(&a.path);
    }
}
