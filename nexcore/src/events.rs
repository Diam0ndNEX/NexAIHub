//! The live stream, the watcher that feeds it, and push alerts.

use crate::client;
use crate::config::Cfg;
use crate::util::*;
use serde_json::json;
use std::collections::HashMap;
use std::sync::mpsc::{sync_channel, Receiver, SyncSender, TrySendError};
use std::sync::{Arc, Mutex};

const MAX_QUEUE: usize = 200;

type Observer = Box<dyn Fn(&str, &J) + Send + Sync>;
/// Everybody who listens gets every event. A phone that does not read any
/// more is dropped and starts again with a fresh snapshot.
#[derive(Default)]
pub struct Hub {
    listeners: Mutex<Vec<SyncSender<Arc<str>>>>,
    observers: Mutex<Vec<Arc<Observer>>>,
}
impl Hub {
    pub fn observe(&self, f: impl Fn(&str, &J) + Send + Sync + 'static) {
        self.observers.lck().push(Arc::new(Box::new(f)));
    }
    pub fn subscribe(&self) -> Receiver<Arc<str>> {
        let (to, from) = sync_channel(MAX_QUEUE);
        self.listeners.lck().push(to);
        from
    }
    pub fn count(&self) -> usize {
        self.listeners.lck().len()
    }
    /// To the listeners only: numbers that change all the time.
    pub fn stream(&self, event: &str, data: &J) {
        let mut listeners = self.listeners.lck();
        if listeners.is_empty() {
            return;
        }
        let text: Arc<str> = crate::jobs::sse(event, data).into();
        listeners.retain(|l| !matches!(l.try_send(text.clone()), Err(TrySendError::Full(_) | TrySendError::Disconnected(_))));
    }
    pub fn publish(&self, event: &str, data: J) {
        self.stream(event, &data);
        let observers: Vec<_> = self.observers.lck().clone();
        for f in observers {
            // One broken observer must not silence the others.
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| f(event, &data)));
        }
    }
}

/// Compares with the last look and tells what changed.
#[derive(Default)]
pub struct Watcher {
    running: HashMap<String, bool>,
    battery: Option<J>,
}
impl Watcher {
    pub fn services(&mut self, cards: &[J], hub: &Hub) {
        for card in cards {
            let id = txt(card, "id");
            if id.is_empty() || card["state"] == "checking" {
                continue;
            }
            let running = flag(card, "running");
            let before = self.running.insert(id.clone(), running);
            if before.is_some_and(|b| b != running) {
                hub.publish("service_state", json!({"id": id, "name": card["name"], "running": running, "pid": card["pid"], "state": card["state"]}));
            }
        }
    }
    /// Only when a line is crossed: every sample would flood the phone.
    pub fn power(&mut self, now: &J, hub: &Hub) {
        if !now.is_object() {
            return;
        }
        let Some(before) = self.battery.replace(now.clone()) else { return };
        let tell = |why: &str| hub.publish("battery", json!({"percent": now["percent"], "charging": now["charging"], "on_ac": now["on_ac"], "why": why}));
        if let (Some(a), Some(b)) = (before["on_ac"].as_bool(), now["on_ac"].as_bool()) {
            if a != b {
                tell(if b { "plugged_in" } else { "on_battery" });
            }
        }
        if flag(now, "charging") {
            if before["charging"] == false {
                tell("charging_resumed");
            }
            return;
        }
        let level = |b: &J| match b["percent"].as_f64() {
            Some(p) if p <= 10.0 => 0,
            Some(p) if p <= 20.0 => 1,
            _ => 2,
        };
        if level(now) < level(&before) {
            tell("low_battery");
        }
    }
}

/// Alerts through ntfy.sh. Off by default. The topic acts like a password: it
/// is made once, long and random, and never written to the log. ntfy.sh sees
/// the text, so it stays short and free of secrets.
pub struct Ntfy {
    cfg: Arc<Cfg>,
}
impl Ntfy {
    pub fn new(cfg: Arc<Cfg>) -> Ntfy {
        Ntfy { cfg }
    }
    pub fn state(&self) -> J {
        let topic = self.cfg.text("ntfy_topic");
        json!({"enabled": self.cfg.on("ntfy_enabled"), "configured": !topic.is_empty(), "topic": topic,
               "honesty": "ntfy.sh is an outside server: it sees the alert text. Keep alert texts short and free of secrets."})
    }
    pub fn enable(&self, on: bool) -> J {
        if on && self.cfg.text("ntfy_topic").is_empty() {
            self.cfg.set("ntfy_topic", json!(token(24)));
        }
        self.cfg.put("ntfy_enabled", json!(on));
        self.state()
    }
    pub fn send(&self, title: &str, message: &str, priority: &str, tags: &str) -> bool {
        let topic = self.cfg.text("ntfy_topic");
        if topic.is_empty() || !self.cfg.on("ntfy_enabled") {
            return false;
        }
        // Headers are plain ASCII; everything else would be refused.
        let title: String = title.chars().map(|c| if c.is_ascii() { c } else { '?' }).take(200).collect();
        let mut headers = vec![("Title", title.as_str()), ("Priority", priority)];
        if !tags.is_empty() {
            headers.push(("Tags", tags));
        }
        match client::fetch("POST", &format!("https://ntfy.sh/{}", client::escape(&topic)), &headers, Some(cut(message, 4000).as_bytes()), 10.0) {
            Ok((200, _)) => true,
            Ok((code, _)) => {
                say(&format!("[ntfy] send failed: HTTP {code}"));
                false
            }
            Err(e) => {
                say(&format!("[ntfy] send failed: {}", e.to_string().replace(&topic, "***")));
                false
            }
        }
    }
    pub fn test(&self) -> J {
        if !self.cfg.on("ntfy_enabled") {
            return failed("ntfy is off — turn it on first");
        }
        let ok = self.send("NexCore test", "If you can read this, ntfy alerts work.", "default", "wave");
        json!({"ok": ok, "message": if ok { "test alert sent — subscribe to the topic in the ntfy app to receive it" }
            else { "the test alert did not go through (check the laptop's internet)" }})
    }
    /// The events worth a push.
    pub fn alert(&self, event: &str, p: &J) {
        let name = |a: &str, b: &str, other: &str| [txt(p, a), txt(p, b), other.into()].into_iter().find(|n| !n.is_empty()).unwrap();
        let message = cut(&txt(p, "message"), 300);
        match event {
            "service_state" => self.send("NexCore: service", &format!("{} {}.", name("name", "id", "service"), if flag(p, "running") { "started" } else { "stopped" }), "default", ""),
            "battery" => match p["why"].as_str() {
                Some("low_battery") => self.send("NexCore: battery low", &format!("Battery is at {}%.", p["percent"]), "high", "battery"),
                Some("plugged_in") => self.send("NexCore: power", "Laptop plugged in.", "default", ""),
                Some("on_battery") => self.send("NexCore: power", "Laptop on battery.", "default", ""),
                _ => false,
            },
            "schedule_run" => {
                let ok = flag(p, "ok");
                let how = if ok { "ok".into() } else { format!("exit {}", p["exit_code"]) };
                self.send("NexCore: schedule", &format!("{} finished ({how}).", name("command_name", "command_id", "scheduled command")), if ok { "default" } else { "high" }, "")
            }
            "watchdog" => self.send("NexCore watchdog", &message, "high", "dog,warning"),
            "alert" => self.send("NexCore alert", &message, "high", "warning"),
            // No names: ntfy.sh can read along.
            "sent" => self.send("NexCore: from your laptop", "Something is waiting for you in the app.", "default", "inbox_tray"),
            "automation" => self.send("NexCore automation", &message, "default", "gear"),
            // The command stays on the laptop: it can hold a password.
            "terminal_done" if p["watching"].as_i64() == Some(0) => {
                let how = if p["exit_code"] == 0 { "is done".into() } else { format!("failed (exit {})", p["exit_code"]) };
                self.send("NexCore terminal", &format!("A command in {} {how} after {}.", txt(p, "name"), span(p["seconds"].as_f64().unwrap_or(0.0))), "default", "")
            }
            "ram_low" => match p["ram_available_mb"].as_f64() {
                Some(mb) => self.send("NexCore: RAM is low", &format!("Available RAM is {:.1} GB, under the {} MB limit.", mb / 1024.0, p["threshold_mb"]), "high", "hourglass"),
                None => false,
            },
            _ => false,
        };
    }
}

/// 75.3 -> "1 min 15 s"
fn span(seconds: f64) -> String {
    let s = seconds as i64;
    if s < 60 { format!("{s} s") } else if s < 3600 { format!("{} min {} s", s / 60, s % 60) } else { format!("{} h {} min", s / 3600, s / 60 % 60) }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn heard(hub: &Hub) -> Arc<Mutex<Vec<String>>> {
        let all: Arc<Mutex<Vec<String>>> = Default::default();
        let to = all.clone();
        hub.observe(move |e, p| to.lck().push(format!("{e}:{}", if p["why"].is_null() { &p["running"] } else { &p["why"] })));
        all
    }
    #[test]
    fn only_changes_are_told() {
        let hub = Hub::default();
        let all = heard(&hub);
        let mut w = Watcher::default();
        let card = |r: bool, s: &str| vec![json!({"id": "a", "name": "A", "running": r, "state": s})];
        w.services(&card(false, "stopped"), &hub);
        w.services(&card(true, "loading"), &hub);
        w.services(&card(false, "checking"), &hub);
        w.services(&card(true, "ready"), &hub);
        w.services(&card(false, "stopped"), &hub);
        assert_eq!(*all.lck(), ["service_state:true", "service_state:false"]);
    }
    #[test]
    fn battery_lines() {
        let hub = Hub::default();
        let all = heard(&hub);
        let mut w = Watcher::default();
        for (p, c, ac) in [(50, false, true), (50, false, false), (30, false, false), (20, false, false), (19, false, false), (9, false, false), (9, true, true), (15, true, true)] {
            w.power(&json!({"percent": p, "charging": c, "on_ac": ac}), &hub);
        }
        assert_eq!(*all.lck(), ["on_battery", "low_battery", "low_battery", "plugged_in", "charging_resumed"].map(|w| format!("battery:\"{w}\"")));
    }
    #[test]
    fn a_listener_who_does_not_read_is_dropped() {
        let hub = Hub::default();
        let slow = hub.subscribe();
        let fast = hub.subscribe();
        for n in 0..MAX_QUEUE + 5 {
            hub.publish("x", json!(n));
            assert!(fast.try_recv().is_ok());
        }
        assert_eq!(hub.count(), 1);
        drop(slow);
    }
    #[test]
    fn ntfy_topic() {
        let n = Ntfy::new(Arc::new(Cfg::test(json!({}))));
        assert_eq!(n.state()["topic"], "");
        let topic = n.enable(true)["topic"].clone();
        assert!(topic.as_str().unwrap().len() >= 32);
        assert_eq!(n.enable(false)["topic"], topic);
        assert!(!n.send("a", "b", "default", ""));
    }
}
