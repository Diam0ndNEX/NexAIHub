//! Keeps the important services alive and warns about heat, disk and RAM.
//!
//! - A service that stops and was not stopped by the owner is started again,
//!   at most so many times an hour. A start that fails is tried again later.
//! - One that runs but has not answered its health address for four minutes
//!   hangs and is restarted. It must have answered before, so a wrong address
//!   never gets a healthy service killed.

use crate::config::Cfg;
use crate::util::*;
use serde_json::json;
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex};

const RETRY_S: [f64; 3] = [60.0, 180.0, 600.0];
const HANGS_S: f64 = 240.0;
const HANGS_CHECKS: u32 = 6;
const GAP_S: f64 = 120.0; // a longer pause between checks: the laptop slept

/// What the watchdog can do and say; tests put in their own.
pub trait World {
    fn cards(&self) -> Vec<J>;
    fn help(&self, id: &str, action: &str) -> Result<(), String>;
    fn sample(&self) -> J;
    fn tell(&self, event: &str, data: J);
    /// Seconds that never jump.
    fn clock(&self) -> f64;
}
#[derive(Default)]
struct Trouble {
    next: f64,
    tries: usize,
    told: bool,
    full: bool,
}
#[derive(Default)]
struct Memory {
    wanted: HashSet<String>, // seen running, nobody stopped it
    held: HashSet<String>,   // stopped by the owner
    busy: HashMap<String, u32>,
    trouble: HashMap<String, Trouble>,
    answered: HashSet<String>,
    silent: HashMap<String, (f64, u32)>,
    restarts: HashMap<String, VecDeque<f64>>,
    last: Option<f64>,
    hot: bool,
    disk: bool,
    ram: bool,
}
pub struct Watchdog {
    cfg: Arc<Cfg>,
    m: Mutex<Memory>,
}
enum Why {
    Fine,
    Stopped,
    Hangs,
}
struct Todo {
    id: String,
    name: String,
    why: Why,
    used: usize,
    limit: usize,
}
impl Watchdog {
    pub fn new(cfg: Arc<Cfg>) -> Arc<Watchdog> {
        Arc::new(Watchdog { cfg, m: Default::default() })
    }
    pub fn settings(&self) -> J {
        let services = self.cfg.get("watchdog_services");
        json!({"enabled": self.cfg.on("watchdog_enabled"), "services": if services.is_object() { services } else { json!({}) },
               "ram_alert_mb": self.cfg.int("watchdog_ram_alert_mb", 1024), "gpu_alert_c": self.cfg.int("watchdog_gpu_alert_c", 87),
               "disk_alert_gb": self.cfg.int("watchdog_disk_alert_gb", 10)})
    }
    pub fn update(&self, body: &J) -> J {
        if body.get("enabled").is_some() {
            self.cfg.set("watchdog_enabled", json!(flag(body, "enabled")));
        }
        if let Some(services) = body["services"].as_object() {
            let mut all = self.cfg.get("watchdog_services");
            if !all.is_object() {
                all = json!({});
            }
            for (id, entry) in services.iter().filter(|(_, e)| e.is_object()) {
                if !all[id].is_object() {
                    all[id] = json!({"enabled": true, "max_restarts_per_hour": 3});
                }
                if entry.get("enabled").is_some() {
                    all[id]["enabled"] = json!(flag(entry, "enabled"));
                }
                if let Some(n) = int_of(&entry["max_restarts_per_hour"]) {
                    all[id]["max_restarts_per_hour"] = json!(n.clamp(1, 20));
                }
            }
            self.cfg.set("watchdog_services", all);
        }
        for (key, low, high) in [("ram_alert_mb", 128, 8192), ("gpu_alert_c", 60, 100), ("disk_alert_gb", 1, 500)] {
            if let Some(n) = int_of(&body[key]) {
                self.cfg.set(&format!("watchdog_{key}"), json!(n.clamp(low, high)));
            }
        }
        self.cfg.save();
        self.settings()
    }

    /// The owner stopped this one: leave it alone until it runs again.
    pub fn hold(&self, id: &str) {
        self.m.lck().held.insert(id.into());
    }
    pub fn begin(&self, id: &str) {
        *self.m.lck().busy.entry(id.into()).or_insert(0) += 1;
    }
    pub fn end(&self, id: &str, action: &str) {
        let mut m = self.m.lck();
        if let Some(n) = m.busy.get_mut(id) {
            *n -= 1;
            if *n == 0 {
                m.busy.remove(id);
            }
        }
        if action == "stop" {
            m.held.insert(id.into());
        } else {
            m.held.remove(id);
        }
    }

    /// Compares with the last check: what has to be done?
    fn look(&self, m: &mut Memory, cards: &[J], now: f64) -> Vec<Todo> {
        let rules = self.cfg.get("watchdog_services");
        let mut todo = vec![];
        for card in cards {
            let id = txt(card, "id");
            if id == "bridge" || card["state"] == "checking" {
                continue;
            }
            if m.busy.contains_key(&id) {
                m.silent.remove(&id);
                continue; // look again when the action is over
            }
            let rule = &rules[&id];
            let watched = flag(rule, "enabled");
            let answers = card["answers"].as_bool();
            let mut why = None;
            if flag(card, "running") {
                m.held.remove(&id);
                m.wanted.insert(id.clone());
                if answers == Some(false) {
                    if m.answered.contains(&id) {
                        let s = m.silent.entry(id.clone()).or_insert((now, 0));
                        s.1 += 1;
                        if s.1 >= HANGS_CHECKS && now - s.0 >= HANGS_S {
                            why = Some(Why::Hangs);
                        }
                    }
                } else {
                    m.silent.remove(&id);
                    if answers == Some(true) {
                        m.answered.insert(id.clone());
                    }
                    // A model that is still loading may crash again.
                    if matches!(card["state"].as_str(), None | Some("ready")) && m.trouble.remove(&id).is_some_and(|t| t.told) {
                        why = Some(Why::Fine);
                    }
                }
            } else {
                m.silent.remove(&id);
                m.answered.remove(&id);
                if m.held.contains(&id) {
                    m.wanted.remove(&id);
                    m.trouble.remove(&id);
                } else if m.wanted.contains(&id) && !matches!(card["state"].as_str(), Some("starting" | "loading")) {
                    why = Some(Why::Stopped);
                }
            }
            let Some(why) = why.filter(|_| watched) else { continue };
            if !matches!(why, Why::Fine) && now < m.trouble.entry(id.clone()).or_default().next {
                continue;
            }
            let hour = m.restarts.entry(id.clone()).or_default();
            while hour.front().is_some_and(|t| now - t > 3600.0) {
                hour.pop_front();
            }
            let name = Some(txt(card, "name")).filter(|n| !n.is_empty()).unwrap_or(id.clone());
            todo.push(Todo { used: hour.len(), limit: int_of(&rule["max_restarts_per_hour"]).unwrap_or(3).max(1) as usize, id, name, why });
        }
        todo
    }
    fn help(&self, t: Todo, world: &dyn World) {
        let tell = |text: String| {
            say(&format!("[watchdog] {text}"));
            world.tell("watchdog", json!({"id": t.id, "message": text}));
        };
        let (what, action) = match t.why {
            Why::Fine => return tell(format!("{} is running again.", t.name)),
            Why::Stopped => ("stopped unexpectedly", "start"),
            Why::Hangs => ("does not answer", "restart"),
        };
        {
            let mut m = self.m.lck();
            // The owner may have stopped it while this check was going on.
            if m.held.contains(&t.id) || m.busy.contains_key(&t.id) {
                return;
            }
            let Some(trouble) = m.trouble.get_mut(&t.id) else { return };
            if t.used >= t.limit {
                let known = std::mem::replace(&mut trouble.full, true);
                trouble.told = true;
                drop(m);
                if !known {
                    tell(format!("{} {what}, and it was already restarted {} time{} this hour. The next try is within the hour; its log may say why.", t.name, t.limit, if t.limit == 1 { "" } else { "s" }));
                }
                return;
            }
            trouble.full = false;
            m.restarts.entry(t.id.clone()).or_default().push_back(world.clock());
        }
        let result = world.help(&t.id, action);
        let mut tell_failure = false;
        {
            let mut m = self.m.lck();
            if result.is_ok() {
                // A new process: watch it from the start.
                m.silent.remove(&t.id);
                m.answered.remove(&t.id);
            }
            let Some(trouble) = m.trouble.get_mut(&t.id) else { return }; // stopped meanwhile
            trouble.next = world.clock() + RETRY_S[trouble.tries.min(2)];
            trouble.tries += 1;
            if result.is_err() {
                tell_failure = !std::mem::replace(&mut trouble.told, true);
            }
        }
        match result {
            Ok(()) => tell(format!("{} {what} and was restarted automatically ({} of {} per hour).", t.name, t.used + 1, t.limit)),
            Err(e) => {
                say(&format!("[watchdog] {action} {} failed: {e}", t.id));
                if tell_failure {
                    tell(format!("{} {what} and could not be started again ({}). It will be tried again.", t.name, cut(&e, 200)));
                }
            }
        }
    }
    fn limits(&self, world: &dyn World) {
        let sample = world.sample();
        let s = self.settings();
        let limit = |k: &str| s[k].as_f64().unwrap_or(0.0);
        let mut news = vec![];
        let mut m = self.m.lck();
        // Once for each crossing; armed again a bit away from the line.
        let mut crossed = |value: Option<f64>, over: &dyn Fn(f64) -> bool, back: &dyn Fn(f64) -> bool, told: &mut bool, event: &'static str, data: &dyn Fn(f64) -> J| {
            let Some(v) = value else { return };
            if over(v) && !*told {
                *told = true;
                news.push((event, data(v)));
            } else if back(v) {
                *told = false;
            }
        };
        let (gpu, disk, ram) = (limit("gpu_alert_c"), limit("disk_alert_gb"), limit("ram_alert_mb"));
        crossed(sample["gpu"]["temp_c"].as_f64(), &|v| v >= gpu, &|v| v < gpu - 5.0, &mut m.hot, "alert", &|v| json!({"kind": "temperature", "message": format!("The GPU is at {v:.0} °C")}));
        crossed(sample["disk"]["free_gb"].as_f64(), &|v| v < disk, &|v| v > disk * 1.2, &mut m.disk, "alert", &|v| json!({"kind": "disk", "message": format!("Only {v:.0} GB of disk space left")}));
        crossed(sample["ram_available_mb"].as_f64(), &|v| v < ram, &|v| v >= ram * 1.5, &mut m.ram, "ram_low", &|v| json!({"ram_available_mb": v, "threshold_mb": ram as i64}));
        drop(m);
        for (event, data) in news {
            say(&format!("[watchdog] {event} {data}"));
            world.tell(event, data);
        }
    }
    pub fn tick(&self, world: &dyn World) {
        if !self.cfg.on("watchdog_enabled") {
            return;
        }
        let cards = world.cards();
        let now = world.clock();
        let todo = {
            let mut m = self.m.lck();
            if m.last.is_some_and(|l| now - l > GAP_S) {
                m.silent.clear(); // it slept: that silence was not the service's
            }
            self.look(&mut m, &cards, now)
        };
        for t in todo {
            self.help(t, world);
        }
        self.m.lck().last = Some(world.clock());
        self.limits(world);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::{Cell, RefCell};
    struct Fake {
        card: RefCell<J>,
        sample: RefCell<J>,
        time: Cell<f64>,
        works: Cell<bool>,
        did: RefCell<Vec<String>>,
        said: RefCell<Vec<String>>,
    }
    impl World for Fake {
        fn cards(&self) -> Vec<J> { vec![self.card.borrow().clone()] }
        fn help(&self, id: &str, action: &str) -> Result<(), String> {
            self.did.borrow_mut().push(format!("{action} {id}"));
            if self.works.get() { Ok(()) } else { Err("no".into()) }
        }
        fn sample(&self) -> J { self.sample.borrow().clone() }
        fn tell(&self, event: &str, data: J) { self.said.borrow_mut().push(format!("{event}: {}", txt(&data, "message"))) }
        fn clock(&self) -> f64 { self.time.get() }
    }
    impl Fake {
        fn new() -> (Fake, Arc<Watchdog>) {
            let f = Fake { card: json!({}).into(), sample: J::Null.into(), time: 1000.0.into(), works: true.into(), did: vec![].into(), said: vec![].into() };
            (f, Watchdog::new(Arc::new(Cfg::test(json!({"watchdog_enabled": true})))))
        }
        fn see(&self, w: &Watchdog, running: bool, state: &str, answers: J) {
            *self.card.borrow_mut() = json!({"id": "basalt", "name": "Basalt", "running": running, "state": state, "answers": answers});
            self.time.set(self.time.get() + 30.0);
            w.tick(self);
        }
        fn count(&self) -> usize { self.did.borrow().len() }
    }
    #[test]
    fn restarts_a_crash_but_not_an_owner_stop() {
        let (f, w) = Fake::new();
        f.see(&w, false, "stopped", J::Null); // never seen running
        assert_eq!(f.count(), 0);
        f.see(&w, true, "ready", J::Null);
        f.see(&w, false, "crashed", J::Null);
        assert_eq!(*f.did.borrow(), ["start basalt"]);
        f.see(&w, true, "ready", J::Null);
        w.begin("basalt");
        f.see(&w, false, "stopped", J::Null); // in the middle of it
        w.end("basalt", "stop");
        f.see(&w, false, "stopped", J::Null);
        assert_eq!(f.count(), 1);
        f.see(&w, true, "ready", J::Null); // started by hand
        f.see(&w, false, "stopped", J::Null);
        assert_eq!(f.count(), 2);
    }
    #[test]
    fn a_failed_start_is_tried_again_and_told_once() {
        let (f, w) = Fake::new();
        f.works.set(false);
        f.see(&w, true, "ready", J::Null);
        for _ in 0..40 {
            f.see(&w, false, "crashed", J::Null); // 20 minutes
        }
        assert_eq!(f.count(), 3, "three an hour, later each time");
        assert_eq!(f.said.borrow().len(), 2, "{:?}", f.said.borrow());
        f.see(&w, true, "ready", J::Null);
        assert!(f.said.borrow().last().unwrap().contains("running again"));
    }
    #[test]
    fn a_service_that_hangs() {
        let (f, w) = Fake::new();
        for _ in 0..20 {
            f.see(&w, true, "ready", json!(false)); // never answered: a wrong address
        }
        assert_eq!(f.count(), 0);
        f.see(&w, true, "ready", json!(true));
        for _ in 0..8 {
            f.see(&w, true, "ready", json!(false));
        }
        assert_eq!(f.count(), 0);
        f.time.set(f.time.get() + 3600.0); // sleep: starts counting again
        for _ in 0..8 {
            f.see(&w, true, "ready", json!(false));
        }
        assert_eq!(f.count(), 0);
        f.see(&w, true, "ready", json!(false));
        assert_eq!(*f.did.borrow(), ["restart basalt"]);
    }
    #[test]
    fn limits_once_per_crossing() {
        let (f, w) = Fake::new();
        for temp in [80, 90, 91, 85, 90, 70, 88] {
            *f.sample.borrow_mut() = json!({"gpu": {"temp_c": temp}, "ram_available_mb": 5000, "disk": {"free_gb": 50}});
            w.tick(&f);
        }
        assert_eq!(f.said.borrow().len(), 2);
        *f.sample.borrow_mut() = json!({"ram_available_mb": 500, "disk": {"free_gb": 5}});
        w.tick(&f);
        w.tick(&f);
        assert_eq!(f.said.borrow().len(), 4);
    }
}
