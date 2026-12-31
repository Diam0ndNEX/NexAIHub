//! "When this happens, do that": new in 5.0.
//!
//! When: a service stops, crashes, starts; the battery is low, the charger is
//! unplugged or plugged in; the GPU is hot; RAM or disk is low; the model got
//! slow. Do: a saved command, an action on a service, stop everything, a push,
//! or sleep.

use crate::util::*;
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
];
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
}
impl Automations {
    pub fn new(path: PathBuf) -> Automations {
        let all = read_json(&path).map(|d| list(&d, "automations").to_vec()).unwrap_or_default();
        Automations { path, all: Mutex::new(all) }
    }
    fn save(&self, all: &[J]) {
        if let Err(e) = write_json_pretty(&self.path, &json!({"automations": all})) {
            eprintln!("automations.json was not saved: {e}");
        }
    }
    pub fn public(&self) -> J {
        json!({"automations": *self.all.lck(),
               "when": WHEN.iter().map(|w| json!({"id": w.0, "name": w.1, "needs_service": w.2})).collect::<Vec<_>>(),
               "then": THEN.iter().map(|t| json!({"id": t.0, "name": t.1})).collect::<Vec<_>>()})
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
