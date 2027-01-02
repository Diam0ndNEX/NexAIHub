//! Pairing: devices and their tokens, the PIN, and the brake on guessing.

use crate::util::*;
use regex::Regex;
use serde_json::json;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

const DAY: f64 = 86400.0;
const TOKEN_DAYS: f64 = 365.0; // after the last use
const SAVE_EVERY_S: f64 = 300.0;

/// pairings.json holds a hash of each token, never the token.
pub struct Store {
    path: PathBuf,
    inner: Mutex<(Map, f64)>,
}
impl Store {
    pub fn new(folder: &Path) -> std::io::Result<Store> {
        std::fs::create_dir_all(folder)?;
        let path = folder.join("pairings.json");
        let mut pairings = match read_json(&path) {
            Some(J::Object(m)) => m,
            _ => Map::new(),
        };
        let hashed = Regex::new("^[0-9a-f]{64}$").unwrap();
        let old: Vec<String> = pairings.keys().filter(|k| !hashed.is_match(k)).cloned().collect();
        for key in &old {
            if let Some(entry) = pairings.remove(key) {
                pairings.insert(sha256(key.as_bytes()), entry);
            }
        }
        let store = Store { path, inner: Mutex::new((pairings, now())) };
        if !old.is_empty() {
            store.flush();
        }
        Ok(store)
    }
    fn save(&self, inner: &mut (Map, f64)) {
        inner.1 = now();
        if let Err(e) = write_atomic(&self.path, &serde_json::to_vec_pretty(&inner.0).unwrap_or_default(), true) {
            eprintln!("pairings.json was not saved: {e}");
        }
    }
    pub fn flush(&self) {
        let mut inner = self.inner.lck();
        self.save(&mut inner);
    }
    /// The only place where the token itself exists.
    pub fn issue(&self, name: &str, ip: &str) -> String {
        let mut inner = self.inner.lck();
        let fresh = token(32);
        let name = if name.is_empty() { "iPhone" } else { name };
        inner.0.insert(sha256(fresh.as_bytes()), json!({"name": name, "ip": ip, "created": now(), "last_used": null, "expires": now() + TOKEN_DAYS * DAY}));
        self.save(&mut inner);
        fresh
    }
    pub fn check(&self, given: &str) -> bool {
        let want = sha256(given.as_bytes());
        let mut inner = self.inner.lck();
        // Every entry is compared, so the time does not tell which one it is.
        let mut found = None;
        for key in inner.0.keys() {
            if same_secret(key, &want) {
                found = Some(key.clone());
            }
        }
        let Some(key) = found else { return false };
        let t = now();
        let expires = inner.0[&key]["expires"].as_f64().unwrap_or(0.0);
        if expires > 0.0 && expires < t {
            inner.0.remove(&key);
            self.save(&mut inner);
            return false;
        }
        let entry = &mut inner.0[&key];
        entry["last_used"] = json!(t);
        if expires > 0.0 && expires < t + (TOKEN_DAYS - 1.0) * DAY {
            // A device in use never has to pair again.
            entry["expires"] = json!(t + TOKEN_DAYS * DAY);
            self.save(&mut inner);
        } else if t - inner.1 > SAVE_EVERY_S {
            self.save(&mut inner);
        }
        true
    }
    /// Only the start of the hash leaves the laptop.
    pub fn devices(&self, current: &str) -> J {
        let mine = sha256(current.as_bytes());
        let mut found: Vec<J> = self.inner.lck().0.iter().map(|(k, d)| {
            json!({"id": &k[..12.min(k.len())], "name": if flag(d, "name") { d["name"].clone() } else { json!("iPhone") },
                   "ip": text_of(&d["ip"]), "created": d["created"], "last_used": d["last_used"],
                   "rights": if d["rights"] == "look" { "look" } else { "all" }, "expires": d["expires"], "current": same_secret(k, &mine)})
        }).collect();
        found.sort_by(|a, b| b["last_used"].as_f64().unwrap_or(0.0).total_cmp(&a["last_used"].as_f64().unwrap_or(0.0)));
        json!({"devices": found})
    }
    pub fn name(&self, given: &str) -> String {
        self.inner.lck().0.get(&sha256(given.as_bytes())).map(|d| txt(d, "name")).unwrap_or_default()
    }
    /// May this one only look?
    pub fn only_looks(&self, given: &str) -> bool {
        self.inner.lck().0.get(&sha256(given.as_bytes())).is_some_and(|d| d["rights"] == "look")
    }
    /// Another device gets full rights or may only look. Its name, or None
    /// when there is no such device. A device never changes itself: the last
    /// one with full rights would lock everybody out.
    pub fn set_rights(&self, prefix: &str, look: bool, current: &str) -> Result<Option<String>, String> {
        let mine = sha256(current.as_bytes());
        let mut inner = self.inner.lck();
        let found: Vec<String> = inner.0.keys().filter(|k| prefix.len() >= 8 && k.starts_with(prefix)).cloned().collect();
        let [key] = found.as_slice() else { return Ok(None) };
        if *key == mine {
            return Err("A device can't change its own rights. Do it from another one.".into());
        }
        inner.0[key]["rights"] = json!(if look { "look" } else { "all" });
        self.save(&mut inner);
        Ok(Some(text_of(&inner.0[key]["name"])))
    }
    pub fn remove(&self, prefix: &str) -> Option<String> {
        let mut inner = self.inner.lck();
        let found: Vec<String> = inner.0.keys().filter(|k| !prefix.is_empty() && k.starts_with(prefix)).cloned().collect();
        let [key] = found.as_slice() else { return None };
        let gone = inner.0.remove(key)?;
        self.save(&mut inner);
        Some(text_of(&gone["name"]))
    }
    /// A fresh token for the caller; everybody else is signed out.
    pub fn rotate(&self, current: &str) -> (String, usize) {
        let mine = sha256(current.as_bytes());
        let (name, removed) = {
            let mut inner = self.inner.lck();
            let kept = inner.0.remove(&mine);
            let removed = inner.0.len();
            inner.0.clear();
            (kept.map(|k| text_of(&k["name"])).unwrap_or_default(), removed)
        };
        (self.issue(&name, ""), removed)
    }
}

// --------------------------------------------------------------------- PIN

struct PinState {
    pin: String,
    expires: f64,
    wrong: u32,
    locked_until: f64,
}
pub struct Pin(Mutex<PinState>);
#[derive(PartialEq, Debug)]
pub enum PinAnswer {
    Right,
    Wrong,
    Rotated,
    Locked(f64),
}
pub fn pin_box(pin: &str) -> String {
    let lines = ["Nex Bridge pairing PIN", "", pin, ""];
    let width = lines.iter().map(|l| l.len()).max().unwrap_or(0) + 4;
    let edge = format!("+{}+", "-".repeat(width));
    let body: Vec<String> = lines.iter().map(|l| format!("|{l:^width$}|")).collect();
    format!("{edge}\n{}\n{edge}", body.join("\n"))
}
impl Pin {
    pub fn new() -> Pin {
        let pin = Pin(Mutex::new(PinState { pin: String::new(), expires: 0.0, wrong: 0, locked_until: 0.0 }));
        pin.rotate();
        say(&pin_box(&pin.0.lck().pin));
        pin
    }
    pub fn rotate(&self) {
        Self::fresh(&mut self.0.lck());
    }
    fn fresh(state: &mut PinState) {
        // Numbers above the last full million are thrown away: every PIN is
        // equally likely.
        let n = loop {
            let b = random(4);
            let n = u32::from_le_bytes([b[0], b[1], b[2], b[3]]);
            if n < 4_294_000_000 {
                break n % 1_000_000;
            }
        };
        state.pin = format!("{n:06}");
        state.expires = now() + 600.0;
        state.wrong = 0;
    }
    pub fn check(&self, given: &str) -> PinAnswer {
        let mut s = self.0.lck();
        let t = now();
        if t < s.locked_until {
            return PinAnswer::Locked(s.locked_until - t);
        }
        if t >= s.expires {
            Self::fresh(&mut s);
        }
        if same_secret(given.trim(), &s.pin) {
            return PinAnswer::Right;
        }
        s.wrong += 1;
        if s.wrong >= 5 {
            s.locked_until = t + 60.0;
            Self::fresh(&mut s);
            return PinAnswer::Rotated;
        }
        PinAnswer::Wrong
    }
    pub fn now(&self) -> (String, f64) {
        let mut s = self.0.lck();
        if now() >= s.expires {
            Self::fresh(&mut s);
        }
        (s.pin.clone(), s.expires - now())
    }
}
/// The newest PIN in the text of bridge.log.
pub fn latest_pin(log: &str) -> Option<String> {
    let line = Regex::new(r"^\|\s*(\d{6})\s*\|$").unwrap();
    let (mut pin, mut inside) = (None, false);
    for raw in log.lines().map(str::trim) {
        if raw.starts_with('+') && raw.ends_with('+') {
            inside = false;
        } else if raw.contains("Nex Bridge pairing PIN") {
            inside = true;
        } else if inside {
            if let Some(c) = line.captures(raw) {
                pin = Some(c[1].to_string());
                inside = false;
            }
        }
    }
    pin
}

// ------------------------------------------------------------------- brake

/// Wrong tokens and PINs: 1 s, 2 s, 4 s ... 60 s until the next try, for
/// each client on its own.
#[derive(Default)]
pub struct Brake(Mutex<HashMap<String, (u32, f64)>>);
impl Brake {
    pub fn blocked(&self, key: &str) -> f64 {
        self.0.lck().get(key).map_or(0.0, |(_, until)| (until - now()).max(0.0))
    }
    pub fn fail(&self, key: &str) -> f64 {
        let mut all = self.0.lck();
        if all.len() > 2000 {
            all.retain(|_, (_, until)| *until > now());
        }
        let slot = all.entry(key.into()).or_insert((0, 0.0));
        slot.0 = (slot.0 + 1).min(30);
        let wait = 2f64.powi(slot.0 as i32 - 1).min(60.0);
        slot.1 = now() + wait;
        wait
    }
    pub fn reset(&self, key: &str) {
        self.0.lck().remove(key);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn folder() -> PathBuf {
        std::env::temp_dir().join(format!("nex-store-{}", hex(&random(6))))
    }
    #[test]
    fn tokens() {
        let dir = folder();
        let store = Store::new(&dir).unwrap();
        let (a, b) = (store.issue("iPad", ""), store.issue("", ""));
        assert!(store.check(&a) && store.check(&b) && !store.check("x") && !store.check(""));
        assert!(!std::fs::read_to_string(dir.join("pairings.json")).unwrap().contains(&a));
        let (c, removed) = store.rotate(&a);
        assert_eq!(removed, 1);
        assert!(store.check(&c) && !store.check(&a) && !store.check(&b));
        let list = store.devices(&c);
        assert_eq!((list["devices"][0]["name"].as_str(), list["devices"][0]["current"].as_bool()), (Some("iPad"), Some(true)));
        assert_eq!(store.remove(""), None);
        assert_eq!(store.remove(list["devices"][0]["id"].as_str().unwrap()).as_deref(), Some("iPad"));
        assert!(!store.check(&c));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn python_pairings_go_on_working() {
        let dir = folder();
        std::fs::create_dir_all(&dir).unwrap();
        let soon = now() + 100.0;
        let old = json!({sha256(b"phone"): {"name": "iPhone", "ip": "", "created": 1.5, "last_used": null, "expires": soon},
                         sha256(b"late"): {"name": "Old", "expires": 5.0}, "plain": {"name": "Plain", "expires": soon}});
        std::fs::write(dir.join("pairings.json"), old.to_string()).unwrap();
        let store = Store::new(&dir).unwrap();
        assert!(store.check("phone") && store.check("plain") && !store.check("late"));
        // Renewed by using it.
        let saved = read_json(&dir.join("pairings.json")).unwrap();
        assert!(saved[sha256(b"phone")]["expires"].as_f64().unwrap() > soon + 300.0 * DAY);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn pins() {
        let pin = Pin::new();
        let right = pin.now().0;
        let wrong = if right == "111111" { "222222" } else { "111111" };
        assert_eq!(pin.check(&format!(" {right} ")), PinAnswer::Right);
        for _ in 0..4 {
            assert_eq!(pin.check(wrong), PinAnswer::Wrong);
        }
        assert_eq!(pin.check(wrong), PinAnswer::Rotated);
        assert!(matches!(pin.check(&right), PinAnswer::Locked(_)));
        let log = format!("x\n{}\n999999\n{}\n", pin_box("123456"), pin_box("654321"));
        assert_eq!(latest_pin(&log).as_deref(), Some("654321"));
        assert_eq!(latest_pin("| 123456 |"), None);
    }
    #[test]
    fn brake_grows() {
        let brake = Brake::default();
        let waits: Vec<f64> = (0..8).map(|_| brake.fail("a")).collect();
        assert_eq!(waits, [1.0, 2.0, 4.0, 8.0, 16.0, 32.0, 60.0, 60.0]);
        assert!(brake.blocked("a") > 50.0 && brake.blocked("b") == 0.0);
        brake.reset("a");
        assert_eq!(brake.blocked("a"), 0.0);
    }
}
