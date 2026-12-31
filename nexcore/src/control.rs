//! One place for "do something with a service", so the watchdog always knows
//! what was done on purpose. The big button (start or stop everything) too.

use crate::config::Cfg;
use crate::insights::Timeline;
use crate::services::{Def, Problem, Services};
use crate::util::*;
use crate::watchdog::Watchdog;
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub struct Control {
    pub cfg: Arc<Cfg>,
    pub services: Arc<Services>,
    pub watchdog: Arc<Watchdog>,
    pub timeline: Arc<Timeline>,
    run: Mutex<Run>,
    cancel: AtomicBool,
}
#[derive(Default)]
struct Run {
    running: bool,
    action: Option<&'static str>,
    steps: Vec<J>,
    started: Option<f64>,
    finished: Option<f64>,
}
/// Everything with a start command; the first one for each port.
fn automatic(defs: &[Def]) -> Vec<String> {
    let mut ports = HashSet::new();
    defs.iter().filter(|d| d.controllable() && d.port.is_none_or(|p| ports.insert(p))).map(|d| d.id.clone()).collect()
}
impl Control {
    pub fn new(cfg: Arc<Cfg>, services: Arc<Services>, watchdog: Arc<Watchdog>, timeline: Arc<Timeline>) -> Arc<Control> {
        Arc::new(Control { cfg, services, watchdog, timeline, run: Default::default(), cancel: AtomicBool::new(false) })
    }
    pub fn act(&self, id: &str, action: &str, stop_conflicts: bool) -> Result<J, Problem> {
        self.watchdog.begin(id);
        let result = (|| {
            if stop_conflicts {
                // Those that make room were stopped on purpose too.
                for other in self.services.conflicts(&self.services.find(id)?) {
                    self.watchdog.hold(&other.id);
                }
            }
            self.services.action(id, action, stop_conflicts)
        })();
        self.watchdog.end(id, action);
        result
    }
    pub fn cards(&self) -> Vec<J> {
        self.services.cards().0
    }
    pub fn card(&self, id: &str) -> J {
        self.cards().into_iter().find(|c| c["id"] == id).unwrap_or(J::Null)
    }
    pub fn defs(&self) -> Vec<Def> {
        self.services.definitions().0
    }

    // ---------------------------------------------------------- everything

    pub fn selected(&self) -> Vec<String> {
        let defs = self.defs();
        let saved: Vec<String> = self.cfg.get("stack_services").as_array().into_iter().flatten().map(text_of).collect();
        if saved.is_empty() {
            return automatic(&defs).into_iter().filter(|i| self.services.part_of(i).is_none()).collect();
        }
        saved.into_iter().filter(|i| defs.iter().any(|d| d.id == *i && d.controllable()) && self.services.part_of(i).is_none()).collect()
    }
    pub fn select(&self, body: &J) -> Result<J, String> {
        let wanted: Vec<String> = body["services"].as_array().ok_or("services must be a list of ids")?.iter().map(text_of).collect();
        let defs: HashMap<String, Def> = self.defs().into_iter().filter(|d| d.controllable()).map(|d| (d.id.clone(), d)).collect();
        let unknown: Vec<&str> = wanted.iter().filter(|i| !defs.contains_key(*i)).map(|i| i.as_str()).collect();
        if !unknown.is_empty() {
            return Err(format!("cannot start: {}", unknown.join(", ")));
        }
        let mut ports: HashMap<u16, &str> = HashMap::new();
        for id in &wanted {
            if let Some(port) = defs[id].port {
                if let Some(other) = ports.insert(port, &defs[id].name) {
                    return Err(format!("{other} and {} both use port {port} - pick one", defs[id].name));
                }
            }
        }
        self.cfg.put("stack_services", json!(wanted));
        Ok(self.state())
    }
    pub fn state(&self) -> J {
        let selected = self.selected();
        let options: Vec<J> = self.defs().iter().filter(|d| d.controllable()).map(|d| json!({"id": d.id, "name": d.name, "port": d.port, "included": selected.contains(&d.id)})).collect();
        let r = self.run.lck();
        let ok = (!r.running && !r.steps.is_empty()).then(|| r.steps.iter().all(|s| s["state"] != "failed"));
        json!({"running": r.running, "action": r.action, "steps": r.steps, "started": r.started, "finished": r.finished, "ok": ok, "services": options})
    }
    /// Err = it is already busy.
    pub fn everything(self: &Arc<Self>, start: bool) -> Result<J, String> {
        let mut ids = self.selected();
        if !start {
            ids.reverse();
        }
        let names: HashMap<String, String> = self.defs().into_iter().map(|d| (d.id, d.name)).collect();
        {
            let mut r = self.run.lck();
            if r.running {
                return Err(format!("already busy: {} everything", r.action.unwrap_or("start")));
            }
            self.cancel.store(false, Ordering::Relaxed);
            let steps = ids.iter().map(|i| json!({"id": i, "name": names.get(i).unwrap_or(i), "state": "pending", "message": ""})).collect();
            *r = Run { running: true, action: Some(if start { "start" } else { "stop" }), steps, started: Some(now()), finished: None };
        }
        let me = self.clone();
        once("stack", move || {
            for id in &ids {
                if me.cancel.load(Ordering::Relaxed) {
                    me.step(id, "skipped", "cancelled");
                    continue;
                }
                me.step(id, "working", "");
                let done = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| if start { me.start_one(id) } else { me.stop_one(id) }));
                match done.unwrap_or_else(|_| Err("internal error, see the bridge's log".into())) {
                    Ok(text) => me.step(id, "done", &text),
                    Err(text) => me.step(id, "failed", &cut(&text, 300)),
                }
            }
            let failed: Vec<String> = {
                let mut r = me.run.lck();
                r.running = false;
                r.finished = Some(now());
                r.steps.iter().filter(|s| s["state"] == "failed").map(|s| txt(s, "name")).collect()
            };
            let word = if start { "Started" } else { "Stopped" };
            let trouble = if failed.is_empty() { String::new() } else { format!(" - problem with {}", failed.join(", ")) };
            me.timeline.add("stack", &format!("{word} everything{trouble}"), "info");
        });
        Ok(self.state())
    }
    /// Skip what has not been started yet.
    pub fn cancel(&self) -> J {
        self.cancel.store(true, Ordering::Relaxed);
        self.state()
    }
    fn step(&self, id: &str, state: &str, message: &str) {
        for s in self.run.lck().steps.iter_mut().filter(|s| s["id"] == id) {
            s["state"] = json!(state);
            s["message"] = json!(message);
        }
    }
    fn start_one(&self, id: &str) -> Result<String, String> {
        let result = self.act(id, "start", false).map_err(|p| p.text())?;
        let mut seen = String::new();
        let up = self.until_ready(id, 240.0, |card| {
            seen = card["state_elapsed_s"].as_f64().map_or("loading".into(), |s| format!("loading {s:.0} s"));
            self.step(id, "working", &seen);
        });
        match up {
            Some(true) => Ok(if flag(&result, "already") { "was already running" } else { "running" }.into()),
            Some(false) => Err(Some(txt(&result, "message")).filter(|m| !m.is_empty()).unwrap_or("it stopped right after starting - open its log".into())),
            None => Err("still not ready after 240 s".into()),
        }
    }
    fn stop_one(&self, id: &str) -> Result<String, String> {
        let result = self.act(id, "stop", false).map_err(|p| p.text())?;
        if !flag(&result, "ok") {
            return Err("it is still running".into());
        }
        Ok(if flag(&result, "was_running") { "stopped" } else { "was not running" }.into())
    }
    /// Waits until a service is really ready. Some(false) = it died.
    pub fn until_ready(&self, id: &str, seconds: f64, mut progress: impl FnMut(&J)) -> Option<bool> {
        let end = Instant::now() + Duration::from_secs_f64(seconds);
        loop {
            let card = self.card(id);
            match card["state"].as_str() {
                Some("ready") => return Some(true),
                Some("crashed" | "stopped") => return Some(false),
                _ if Instant::now() >= end => return None,
                _ => progress(&card),
            }
            sleep(0.5);
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn one_service_per_port() {
        let defs: Vec<Def> = [json!({"id": "a", "port": 1, "start": {"command": "x"}}), json!({"id": "b", "port": 1, "start": {"command": "x"}}),
            json!({"id": "c", "start": {"command": "x"}}), json!({"id": "d", "port": 2})].iter().map(Def::new).collect();
        assert_eq!(automatic(&defs), ["a", "c"]);
    }
}
