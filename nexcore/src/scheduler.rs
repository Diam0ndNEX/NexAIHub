//! Saved commands on a clock: every N minutes, daily or weekly.

use crate::events::Hub;
use crate::shell;
use crate::util::*;
use chrono::{Datelike, Days, Local, NaiveTime, TimeZone};
use serde_json::json;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

/// When it is due next, in seconds. The time of day is the one on the wall,
/// also on the days the clocks change.
pub fn next_run(s: &J, now: f64) -> f64 {
    if s["mode"] == "interval" {
        let minutes = int_of(&s["every_minutes"]).unwrap_or(60).max(1) as f64;
        return match s["last_run"].as_f64() {
            Some(last) => last + minutes * 60.0,
            None => s["created"].as_f64().unwrap_or(now),
        };
    }
    let (h, m) = crate::speed::parse_hhmm(&txt(s, "at")).unwrap_or((9, 0));
    let at = NaiveTime::from_hms_opt(h, m, 0).unwrap_or_default();
    let today = Local.timestamp_opt(now as i64, 0).earliest().unwrap_or_else(Local::now).date_naive();
    let weekly = (s["mode"] == "weekly").then(|| int_of(&s["day"]).unwrap_or(0).rem_euclid(7) as u32);
    for ahead in 0..=8 {
        let day = today + Days::new(ahead);
        if weekly.is_some_and(|w| day.weekday().num_days_from_sunday() != w) {
            continue;
        }
        // An hour that is left out in spring: a little later that day.
        let when = Local.from_local_datetime(&day.and_time(at)).earliest().or_else(|| Local.from_local_datetime(&(day.and_time(at) + chrono::Duration::hours(1))).earliest());
        if let Some(t) = when.map(|t| t.timestamp() as f64).filter(|t| *t > now) {
            return t;
        }
    }
    now + 86400.0
}
pub struct Scheduler {
    dir: PathBuf,
    hub: Arc<Hub>,
    all: Mutex<Vec<J>>,
}
pub type Checked = Result<J, String>;
impl Scheduler {
    pub fn new(dir: PathBuf, hub: Arc<Hub>) -> Scheduler {
        let s = Scheduler { dir, hub, all: Default::default() };
        *s.all.lck() = s.read();
        s
    }
    fn path(&self) -> PathBuf {
        self.dir.join("schedules.json")
    }
    pub fn read(&self) -> Vec<J> {
        let data = read_json(&self.path()).unwrap_or(J::Null);
        let items = data.as_array().cloned().unwrap_or_else(|| list(&data, "schedules").to_vec());
        items.into_iter().filter(|i| flag(i, "id") && flag(i, "command_id")).collect()
    }
    fn save(&self, all: &[J]) {
        if let Err(e) = write_json_pretty(&self.path(), &json!({"schedules": all})) {
            eprintln!("schedules.json was not saved: {e}");
        }
    }
    /// From a backup. Its run times are from the past: without new ones every
    /// schedule in it would fire at once, a shutdown included.
    pub fn replace(&self, items: Vec<J>) {
        let t = now();
        let mut all = self.all.lck();
        *all = items.into_iter().filter(|i| flag(i, "id") && flag(i, "command_id")).map(|mut s| {
            let mut fresh = s.clone();
            fresh["last_run"] = json!(t);
            s["next_run"] = json!(next_run(&fresh, t));
            s
        }).collect();
        self.save(&all);
    }
    pub fn tick(&self) {
        let t = now();
        let due: Vec<J> = self.all.lck().iter().filter(|s| flag(s, "enabled") && t >= s["next_run"].as_f64().unwrap_or(0.0)).cloned().collect();
        for s in due {
            self.run(&s);
        }
    }
    fn change(&self, id: &J, f: impl FnOnce(&mut J)) -> Option<J> {
        let mut all = self.all.lck();
        let s = all.iter_mut().find(|s| s["id"] == *id)?;
        f(s);
        let new = s.clone();
        self.save(&all);
        Some(new)
    }
    fn run(&self, s: &J) {
        let (commands, _) = shell::load(&self.dir);
        let id = txt(s, "command_id");
        let Some(c) = commands.iter().find(|c| c["id"] == id) else {
            // The command was deleted: go on to the next time, silently.
            self.change(&s["id"], |s| {
                let mut later = s.clone();
                later["last_run"] = json!(now());
                s["next_run"] = json!(next_run(&later, now()));
            });
            return;
        };
        say(&format!("[schedule] {id} ({}) running", txt(c, "name")));
        // Not under the lock: a command can take minutes.
        let r = shell::run(&txt(c, "command"), c["cwd"].as_str(), int_of(&c["timeout_s"]).unwrap_or(60), false);
        self.change(&s["id"], |s| {
            s["last_run"] = json!(now());
            s["last_ok"] = r["ok"].clone();
            s["last_exit"] = r["exit_code"].clone();
            s["next_run"] = json!(next_run(s, now()));
        });
        say(&format!("[schedule] {id} -> exit {} ({}s){}", r["exit_code"], r["seconds"], if flag(&r, "timed_out") { " TIMED OUT" } else { "" }));
        self.hub.publish("schedule_run", json!({"id": s["id"], "command_id": id, "command_name": c["name"], "ok": r["ok"], "exit_code": r["exit_code"], "seconds": r["seconds"]}));
    }
    pub fn public(&self) -> J {
        let (commands, _) = shell::load(&self.dir);
        let all: Vec<J> = self.all.lck().iter().map(|s| {
            let mut s = s.clone();
            let name = commands.iter().find(|c| c["id"] == s["command_id"]).map(|c| c["name"].clone());
            s["missing_command"] = json!(name.is_none());
            s["command_name"] = name.unwrap_or(json!(""));
            if s["next_run"].is_null() {
                s["next_run"] = json!(next_run(&s, now()));
            }
            s
        }).collect();
        json!({"schedules": all, "config_error": null})
    }
    pub fn create(&self, body: &J) -> Checked {
        let id = txt(body, "command_id");
        if id.is_empty() {
            return Err("command_id is required".into());
        }
        if !shell::load(&self.dir).0.iter().any(|c| c["id"] == id) {
            return Err(format!("no such command: {id}"));
        }
        let mode = txt(body, "mode").to_lowercase();
        let (mut every, mut at, mut day) = (J::Null, J::Null, J::Null);
        match mode.as_str() {
            "interval" => {
                let n = if body.get("every_minutes").is_none() { 60 } else { int_of(&body["every_minutes"]).ok_or("every_minutes must be a whole number")? };
                if !(1..=10080).contains(&n) {
                    return Err("every_minutes must be 1..10080".into());
                }
                every = json!(n);
            }
            "daily" | "weekly" => {
                let (h, m) = crate::speed::parse_hhmm(&txt(body, "at")).ok_or("at must look like HH:MM (24 h)")?;
                at = json!(format!("{h:02}:{m:02}"));
                if mode == "weekly" {
                    let d = int_of(&body["day"]).filter(|d| (0..7).contains(d)).ok_or("weekly schedules need day, 0 (Sunday) .. 6 (Saturday)")?;
                    day = json!(d);
                }
            }
            _ => return Err("mode must be interval, daily or weekly".into()),
        }
        let mut s = json!({"id": hex(&random(6)), "command_id": id, "mode": mode, "every_minutes": every, "day": day, "at": at,
            "enabled": body.get("enabled").is_none_or(truthy), "created": now(), "last_run": null, "last_ok": null, "last_exit": null});
        s["next_run"] = json!(next_run(&s, now()));
        let mut all = self.all.lck();
        all.push(s.clone());
        self.save(&all);
        Ok(s)
    }
    pub fn toggle(&self, id: &str, on: bool) -> Option<J> {
        self.change(&json!(id), |s| {
            s["enabled"] = json!(on);
            if on {
                s["next_run"] = json!(next_run(s, now()));
            }
        })
    }
    pub fn delete(&self, id: &str) -> bool {
        let mut all = self.all.lck();
        let before = all.len();
        all.retain(|s| s["id"] != id);
        if all.len() < before {
            self.save(&all);
        }
        all.len() < before
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn at(text: &str) -> f64 {
        Local.from_local_datetime(&chrono::NaiveDateTime::parse_from_str(text, "%Y-%m-%d %H:%M").unwrap()).earliest().unwrap().timestamp() as f64
    }
    #[test]
    fn clock() {
        let now = at("2026-12-30 21:00"); // a Wednesday
        let daily = |t: &str| next_run(&json!({"mode": "daily", "at": t}), now);
        assert_eq!(daily("22:15"), at("2026-12-30 22:15"));
        assert_eq!(daily("21:00"), at("2026-12-31 21:00"));
        assert_eq!(daily("09:00"), at("2026-12-31 09:00"));
        let weekly = |d: i64, t: &str| next_run(&json!({"mode": "weekly", "day": d, "at": t}), now);
        assert_eq!(weekly(0, "08:00"), at("2027-01-03 08:00"));
        assert_eq!(weekly(3, "08:00"), at("2027-01-06 08:00"));
        assert_eq!(weekly(3, "23:00"), at("2026-12-30 23:00"));
        assert_eq!(next_run(&json!({"mode": "interval", "every_minutes": 30, "last_run": 1000.0}), now), 2800.0);
        assert_eq!(next_run(&json!({"mode": "interval", "created": 5.0}), now), 5.0);
    }
    #[test]
    fn an_old_backup_does_not_fire() {
        let dir = std::env::temp_dir().join(format!("nex-sched-{}", hex(&random(6))));
        std::fs::create_dir_all(&dir).unwrap();
        let s = Scheduler::new(dir.clone(), Arc::new(Hub::default()));
        s.replace(vec![json!({"id": "a", "command_id": "x", "mode": "interval", "every_minutes": 60, "enabled": true, "last_run": 5.0, "next_run": 6.0}), json!("x")]);
        assert!(s.all.lck()[0]["next_run"].as_f64().unwrap() > now() + 3000.0);
        assert_eq!(s.read().len(), 1);
        assert!(s.create(&json!({"command_id": "x", "mode": "interval"})).is_err());
        assert!(s.delete("a") && !s.delete("a"));
        std::fs::remove_dir_all(dir).unwrap();
    }
}
