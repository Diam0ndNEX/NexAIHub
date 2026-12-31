//! The laptop's services: what runs, and start, stop, restart.
//!
//! The list is services.json next to the config, read again for each request.
//! A service counts as running by its open port, its process name, or what
//! its `status_command` says (the Hermes gateway). Services run detached with
//! their output in their log, so they survive a restart of the bridge.

use crate::client;
use crate::config::Places;
use crate::os;
use crate::util::*;
use regex::Regex;
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};

const TABLE_TTL: Duration = Duration::from_millis(700);
const PORT_WAIT: f64 = 10.0; // the answer to "start" waits this long at most
const STATUS_TTL: f64 = 8.0;
/// The status command of Hermes starts a whole Python each time. While the
/// process it named is alive, the answer is known without asking.
const STATUS_ALIVE_TTL: f64 = 900.0;
const HEALTH_TTL: Duration = Duration::from_secs(5);
const EXAMPLE: &str = include_str!("../../bridge/services.example.json");

/// services.json, or commands.json; the example when it is missing.
pub fn load_list(dir: &Path, key: &str) -> (Vec<J>, Option<String>) {
    for (name, example) in [(format!("{key}.json"), false), (format!("{key}.example.json"), true)] {
        let path = dir.join(&name);
        let data = match std::fs::read(&path) {
            Ok(d) => d,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => return (vec![], Some(format!("{name} could not be read: {e}"))),
        };
        return match parse_json(&data) {
            Err(e) => (vec![], Some(format!("{name} could not be read: {e}"))),
            Ok(v) => match v[key].as_array() {
                Some(items) => (items.clone(), example.then(|| format!("{key}.json is missing; using {name}"))),
                None => (vec![], Some(format!("{name} has no list under \"{key}\""))),
            },
        };
    }
    (vec![], None)
}
pub fn example() -> &'static str {
    EXAMPLE
}

#[derive(Clone, Default, Debug)]
pub struct Def {
    pub id: String,
    pub name: String,
    pub port: Option<u16>,
    process: Option<String>,
    log: Option<PathBuf>,
    health_url: String,
    status_command: Option<String>,
    status_only: bool,
    pub start_command: Option<String>,
    pub start_cwd: Option<String>,
    stop_command: Option<String>,
    restart_command: Option<String>,
    restart_warning: String,
    stop_warning: String,
}
impl Def {
    pub fn new(raw: &J) -> Def {
        let some = |v: &J, k: &str| Some(txt(v, k)).filter(|s| !s.is_empty());
        let id = txt(raw, "id");
        Def {
            name: some(raw, "name").unwrap_or(id.clone()),
            id,
            port: int_of(&raw["port"]).and_then(|p| u16::try_from(p).ok()).filter(|p| *p > 0),
            process: some(raw, "process"),
            log: some(raw, "log").map(PathBuf::from),
            health_url: txt(raw, "health_url"),
            status_command: some(raw, "status_command").or_else(|| some(&raw["status"], "command")),
            status_only: flag(raw, "status_only"),
            start_command: some(&raw["start"], "command"),
            start_cwd: some(&raw["start"], "cwd"),
            stop_command: some(&raw["stop"], "command"),
            restart_command: some(&raw["restart"], "command"),
            restart_warning: txt(raw, "restart_warning"),
            stop_warning: txt(raw, "stop_warning"),
        }
    }
    pub fn controllable(&self) -> bool {
        self.start_command.is_some() && !self.status_only
    }
    /// `log` is also where the output of what the bridge starts goes, so a
    /// file Hermes writes by itself is only shown, never put there.
    fn shown_log(&self) -> Option<PathBuf> {
        self.log.clone().or_else(|| {
            let line = self.status_command.as_ref().or(self.start_command.as_ref())?;
            line.to_lowercase().contains("hermes gateway").then(hermes_log)?
        })
    }
}
/// The gateway.log written to last is the one in use.
fn hermes_log() -> Option<PathBuf> {
    let env = |k: &str| std::env::var_os(k).filter(|v| !v.is_empty()).map(PathBuf::from);
    [env("HERMES_HOME"), env("LOCALAPPDATA").map(|p| p.join("hermes")), Some(crate::chatfiles::user_folder().join(".hermes"))].into_iter().flatten()
        .map(|h| h.join("logs").join("gateway.log")).filter(|p| p.is_file())
        .max_by_key(|p| p.metadata().and_then(|m| m.modified()).ok())
}

pub enum Problem {
    Missing,
    Conflict { target: Def, others: Vec<Def> },
}
impl Problem {
    pub fn text(&self) -> String {
        match self {
            Problem::Missing => "no such service".into(),
            Problem::Conflict { target, others } => {
                let names: Vec<&str> = others.iter().map(|o| o.name.as_str()).collect();
                format!("{} is already using port {} ({}). Stop {} first, or start {} with stop_conflicts.", names.join(", "), target.port.unwrap_or(0), target.id,
                        if others.len() == 1 { "it" } else { "them" }, target.name)
            }
        }
    }
}
type Answer = Result<J, Problem>;

#[derive(Clone, Copy, PartialEq, Debug)]
struct Spawned {
    pid: u32,
    at: f64,
}
#[derive(Default)]
struct Status {
    answer: Option<(f64, bool, Option<u32>)>, // when, running, pid
    asking: bool,
    round: u32, // tells an answer apart that was asked for before an action
    took: f64,
}
#[derive(Default)]
struct Known {
    spawned: HashMap<String, Spawned>,
    first_seen: HashMap<String, (Option<u32>, f64)>,
    was_ready: HashSet<String>,
    health: HashMap<String, (Instant, J, bool)>, // when, answer, said anything
    status: HashMap<String, Status>,
    acting: HashMap<String, (&'static str, f64)>,
    locks: HashMap<String, Arc<Mutex<()>>>,
}
pub struct Services {
    dir: PathBuf,
    moved: Mutex<HashMap<String, String>>, // service -> the one that does its job now
    known: Mutex<Known>,
    procs: Mutex<Option<(Instant, Arc<os::Procs>)>>,
    ports: Mutex<Option<(Instant, Arc<HashMap<u16, u32>>)>>,
    last_list: Mutex<(Option<Instant>, Vec<J>)>,
}
/// Is one of the two programs the other one's parent (or grandparent)?
fn related(a: Option<i64>, b: Option<i64>) -> bool {
    let (Some(a), Some(b)) = (a.map(|p| p as u32), b.map(|p| p as u32)) else { return false };
    let parents = os::parents();
    let above = |mut pid: u32, wanted: u32| (0..3).any(|_| {
        pid = parents.get(&pid).copied().unwrap_or(0);
        pid == wanted && pid != 0
    });
    above(a, b) || above(b, a)
}
fn cached<T>(slot: &Mutex<Option<(Instant, Arc<T>)>>, make: impl FnOnce() -> T) -> Arc<T> {
    let mut slot = slot.lck();
    if let Some((_, v)) = slot.as_ref().filter(|(t, _)| t.elapsed() < TABLE_TTL) {
        return v.clone();
    }
    let v = Arc::new(make());
    *slot = Some((Instant::now(), v.clone()));
    v
}
fn wait_until(seconds: f64, mut ready: impl FnMut() -> bool) -> bool {
    let end = Instant::now() + Duration::from_secs_f64(seconds);
    let mut pause = 0.02;
    loop {
        if ready() {
            return true;
        }
        if Instant::now() >= end {
            return false;
        }
        sleep(pause);
        pause = f64::min(pause * 1.5, 0.3);
    }
}
fn ask_shell(line: &str, seconds: f64) -> String {
    match capture(&mut shell(line), seconds) {
        Ok((Some(_), text)) => text,
        _ => String::new(),
    }
}

impl Services {
    pub fn new(places: &Places) -> Arc<Services> {
        Self::at(&places.cfg_dir)
    }
    fn at(dir: &Path) -> Arc<Services> {
        let moved = read_json(&dir.join("moved-services.json")).and_then(|d| serde_json::from_value(d).ok()).unwrap_or_default();
        Arc::new(Services { dir: dir.into(), moved: Mutex::new(moved), known: Default::default(), procs: Default::default(), ports: Default::default(), last_list: Default::default() })
    }
    pub fn definitions(&self) -> (Vec<Def>, Option<String>) {
        let (items, mut error) = load_list(&self.dir, "services");
        let mut seen = HashSet::new();
        let mut wrong = vec![];
        let mut defs = vec![];
        for raw in &items {
            let def = Def::new(raw);
            if def.id.is_empty() {
                wrong.push("service entry without an id was skipped".to_string());
            } else if !seen.insert(def.id.clone()) {
                wrong.push(format!("duplicate service id '{}' was skipped", def.id));
            } else {
                defs.push(def);
            }
        }
        if error.is_none() && !wrong.is_empty() {
            error = Some(wrong.join("; "));
        }
        (defs, error)
    }
    pub fn find(&self, id: &str) -> Result<Def, Problem> {
        self.definitions().0.into_iter().find(|d| d.id == id).ok_or(Problem::Missing)
    }
    pub fn log_of(&self, id: &str) -> Option<PathBuf> {
        self.find(id).ok()?.log
    }

    // ----------------------------------------------------------- detection

    fn table(&self) -> Arc<os::Procs> {
        cached(&self.procs, os::processes)
    }
    fn forget_tables(&self) {
        *self.procs.lck() = None;
        *self.ports.lck() = None;
    }
    fn pid_of_port(&self, port: u16) -> Option<u32> {
        cached(&self.ports, os::listeners).get(&port).copied().filter(|p| *p > 0)
    }
    fn pid_of_process(&self, name: &str) -> Option<u32> {
        let table = self.table();
        let low = name.to_lowercase();
        // "basalt" and "basalt.exe" mean the same.
        table.by_name.get(&low).or_else(|| table.by_name.get(&format!("{low}.exe"))).and_then(|p| p.first()).copied()
    }
    /// The bridge or its guard: nothing here may ever end those.
    fn is_us(&self, pid: u32) -> bool {
        pid == std::process::id() || self.table().by_name.iter().any(|(name, pids)| matches!(name.as_str(), "nexcore" | "nexcore.exe") && pids.contains(&pid))
    }
    pub fn port_open(port: u16) -> bool {
        client::listening("127.0.0.1", port, Duration::from_millis(400))
    }
    /// What `health_url` says, and whether it says anything at all.
    fn health(&self, def: &Def) -> (J, bool) {
        if def.health_url.is_empty() {
            return (J::Null, false);
        }
        if let Some((_, v, any)) = self.known.lck().health.get(&def.id).filter(|h| h.0.elapsed() < HEALTH_TTL) {
            return (v.clone(), *any);
        }
        let mut answer = (J::Null, false);
        if def.port.is_none_or(Self::port_open) {
            if let Ok((status, data)) = client::fetch("GET", &def.health_url, &[("Accept", "application/json")], None, 2.5) {
                let value = (200..300).contains(&status).then(|| parse_json(&data).ok()).flatten().filter(|v| v.is_object());
                answer = (value.unwrap_or(J::Null), true);
            }
        }
        self.known.lck().health.insert(def.id.clone(), (Instant::now(), answer.0.clone(), answer.1));
        answer
    }
    /// Asks the status command and waits for it.
    fn probe(&self, def: &Def, fresh: bool) -> Option<(bool, Option<u32>)> {
        static UP: LazyLock<Regex> = LazyLock::new(|| Regex::new("(?i)gateway process running|running manually").unwrap());
        static PID: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"PID:?\s*(\d+)").unwrap());
        let line = def.status_command.as_ref()?;
        let round = {
            let mut k = self.known.lck();
            let s = k.status.entry(def.id.clone()).or_default();
            if let Some((_, r, p)) = s.answer.filter(|a| !fresh && now() - a.0 < STATUS_TTL) {
                return Some((r, p));
            }
            s.round
        };
        let began = Instant::now();
        let out = ask_shell(line, 30.0);
        let mut k = self.known.lck();
        let s = k.status.entry(def.id.clone()).or_default();
        s.took = began.elapsed().as_secs_f64();
        if out.trim().is_empty() {
            if let Some((_, r, p)) = s.answer {
                // It said nothing (too slow): that is not "stopped".
                s.answer = Some((now(), r, p));
                return Some((r, p));
            }
        }
        let result = (UP.is_match(&out), PID.captures(&out).and_then(|c| c[1].parse().ok()));
        if round == s.round {
            s.answer = Some((now(), result.0, result.1));
        }
        Some(result)
    }
    /// The last answer, at once; an old one is renewed in the background. A
    /// slow command (the Hermes CLI) must never hold up the list.
    fn probe_soon(self: &Arc<Self>, def: &Def) -> Option<(bool, Option<u32>)> {
        let first = {
            let mut k = self.known.lck();
            let s = k.status.entry(def.id.clone()).or_default();
            let ttl = STATUS_TTL.max(3.0 * s.took);
            let known = s.answer.filter(|a| {
                // Older than the answer, or it is another program that got
                // the same number.
                let alive = a.1 && a.2.is_some_and(|pid| os::alive(pid) && os::started(pid).is_some_and(|t| t < a.0 + 2.0));
                now() - a.0 < if alive { STATUS_ALIVE_TTL } else if a.1 { ttl } else { ttl.max(20.0) }
            });
            if let Some((_, r, p)) = known {
                return Some((r, p));
            }
            if !std::mem::replace(&mut s.asking, true) {
                let (me, def) = (self.clone(), def.clone());
                once("status", move || {
                    me.probe(&def, true);
                    me.known.lck().status.entry(def.id).or_default().asking = false;
                });
            }
            s.answer.is_none()
        };
        let read = || self.known.lck().status.get(&def.id).and_then(|s| s.answer).map(|a| (a.1, a.2));
        if first {
            wait_until(2.5, || read().is_some());
        }
        read()
    }
    fn forget_status(&self, id: &str) {
        let mut k = self.known.lck();
        let s = k.status.entry(id.into()).or_default();
        s.round += 1;
        s.answer = None;
    }
    fn running(self: &Arc<Self>, def: &Def, soon: bool) -> bool {
        if def.status_command.is_some() {
            return if soon { self.probe_soon(def) } else { self.probe(def, false) }.is_some_and(|a| a.0);
        }
        if let Some(port) = def.port {
            if !Self::port_open(port) {
                return false;
            }
            // Basalt and llama-server share a port: it may belong to the
            // other one, started from here.
            if let Some(pid) = self.pid_of_port(port) {
                if self.known.lck().spawned.iter().any(|(id, s)| *id != def.id && s.pid == pid) {
                    return false;
                }
            }
        }
        match &def.process {
            Some(name) => self.pid_of_process(name).is_some(),
            None => def.port.is_some(),
        }
    }

    // --------------------------------------------------------------- state

    fn state(&self, def: &Def, running: bool, spawned: Option<Spawned>, health: &J) -> (&'static str, Option<f64>) {
        if def.status_command.is_some() {
            return (if running { "ready" } else { "stopped" }, None);
        }
        let elapsed = spawned.map(|s| (now() - s.at).max(0.0));
        if running {
            // Basalt opens its port before the model is in memory.
            if health.get("loaded").is_some_and(|l| *l != true) {
                return ("loading", elapsed);
            }
            self.known.lck().was_ready.insert(def.id.clone());
            return ("ready", None);
        }
        let Some(spawned) = spawned else { return ("stopped", None) };
        if elapsed.unwrap_or(0.0) > 1.0 && !os::alive(spawned.pid) {
            // It ran for a while, then ended: a stop, not a crash.
            return if self.known.lck().was_ready.contains(&def.id) { ("stopped", None) } else { ("crashed", elapsed) };
        }
        (if def.health_url.is_empty() { "starting" } else { "loading" }, elapsed)
    }
    fn public(self: &Arc<Self>, def: &Def, soon: bool) -> J {
        let spawned = self.known.lck().spawned.get(&def.id).copied();
        let running = self.running(def, soon);
        let (mut pid, mut uptime, mut source) = (None, None, J::Null);
        if running {
            source = json!("external");
            if def.status_command.is_some() {
                pid = if soon { self.probe_soon(def) } else { self.probe(def, false) }.and_then(|a| a.1);
            } else if let Some(s) = spawned.filter(|s| os::alive(s.pid)) {
                pid = Some(s.pid);
                uptime = Some(now() - s.at);
                source = json!("bridge");
            } else {
                pid = def.port.and_then(|p| self.pid_of_port(p)).or_else(|| def.process.as_ref().and_then(|n| self.pid_of_process(n)));
            }
            let mut k = self.known.lck();
            let seen = k.first_seen.entry(def.id.clone()).or_insert((pid, now()));
            if seen.0 != pid {
                *seen = (pid, now());
            }
            let since = seen.1;
            drop(k);
            uptime = uptime.or_else(|| Some(now() - pid.and_then(os::started).unwrap_or(since))).map(|u| r1(u.max(0.0)));
        } else {
            self.known.lck().first_seen.remove(&def.id);
        }
        let (health, answers) = if running || spawned.is_some() { self.health(def) } else { (J::Null, false) };
        let (mut state, elapsed) = self.state(def, running, spawned, &health);
        if soon && def.status_command.is_some() && self.known.lck().status.get(&def.id).is_none_or(|s| s.answer.is_none()) {
            state = "checking";
        }
        if !running && state == "stopped" {
            // Only the record this answer is based on: a start on another
            // thread may have written a new one in the meantime.
            let mut k = self.known.lck();
            if k.spawned.get(&def.id).copied() == spawned {
                k.spawned.remove(&def.id);
                k.was_ready.remove(&def.id);
            }
        }
        let details: Map = ["model", "max_context", "loaded", "loading", "percent", "service"].iter().filter_map(|k| Some((k.to_string(), health.get(*k)?.clone()))).collect();
        let log = def.shown_log();
        let tail = log.as_ref().and_then(|l| read_tail(l, 65536).ok()).map(|t| last_lines(&t, 40)).unwrap_or_default();
        json!({"id": def.id, "name": def.name, "running": running, "state": state,
               "answers": (running && !def.health_url.is_empty()).then_some(answers), "state_elapsed_s": elapsed.map(r1),
               "port": def.port, "pid": pid, "uptime_s": uptime, "started_by": source, "controllable": def.controllable(), "status_only": def.status_only,
               "actions": if def.controllable() { json!(["start", "stop", "restart"]) } else { json!([]) },
               "details": if details.is_empty() { J::Null } else { J::Object(details) },
               "restart_warning": def.restart_warning, "stop_warning": def.stop_warning, "has_log": log.is_some(), "log_tail": tail})
    }
    /// All cards. Services are looked at side by side, and several screens
    /// that ask at the same moment share one look.
    pub fn cards(self: &Arc<Self>) -> (Vec<J>, Option<String>) {
        let (defs, error) = self.definitions();
        let asked = Instant::now();
        let mut last = self.last_list.lck();
        if last.0.is_none_or(|t| t < asked) {
            let began = Instant::now();
            let cards = std::thread::scope(|scope| {
                let all: Vec<_> = defs.iter().map(|d| scope.spawn(|| self.public(d, true))).collect();
                all.into_iter().filter_map(|t| t.join().ok()).collect()
            });
            *last = (Some(began), cards);
        }
        let mut cards = last.1.clone();
        drop(last);
        self.notice_moved(&cards);
        let moved = self.moved.lck().clone();
        for card in &mut cards {
            let Some(owner) = moved.get(card["id"].as_str().unwrap_or("")) else { continue };
            card["part_of"] = json!(owner);
            card["controllable"] = json!(false);
            card["status_only"] = json!(true);
            card["actions"] = json!([]);
            card["stop_warning"] = json!(format!("This is part of {owner} now. Stop or restart that one."));
        }
        let k = self.known.lck();
        for card in &mut cards {
            if let Some((doing, since)) = k.acting.get(card["id"].as_str().unwrap_or("")) {
                card["state"] = json!(match *doing {
                    "start" => "starting",
                    "stop" => "stopping",
                    _ => "restarting",
                });
                card["state_elapsed_s"] = json!(r1(now() - since));
            }
        }
        (cards, error)
    }
    /// Since Hermes 1.0 the gateway itself can answer on the port of the old
    /// dashboard. It is one program then: stopping "the dashboard" would end
    /// the gateway, and starting it could take the port away. This is kept on
    /// the disk, because after a restart of the laptop the gateway may come up
    /// later than "Start everything".
    fn notice_moved(&self, cards: &[J]) {
        let programs: Vec<(&J, String)> = cards.iter().filter(|c| c["port"].is_null() && !c["pid"].is_null() && flag(c, "controllable")).map(|c| (&c["pid"], txt(c, "name"))).collect();
        let mut moved = self.moved.lck();
        let before = moved.clone();
        for card in cards.iter().filter(|c| !c["port"].is_null() && !c["pid"].is_null()) {
            let id = txt(card, "id");
            // Hermes names the program that was started, and the one that
            // answers can be its child.
            let mine = int_of(&card["pid"]);
            match programs.iter().find(|(pid, _)| int_of(pid) == mine || related(int_of(pid), mine)) {
                Some((_, owner)) => {
                    moved.insert(id, owner.clone());
                }
                // A program of its own again: it was moved back.
                None if !programs.is_empty() => {
                    moved.remove(&id);
                }
                None => {}
            }
        }
        if *moved != before {
            let _ = write_json(&self.dir.join("moved-services.json"), &json!(*moved));
        }
    }
    pub fn part_of(&self, id: &str) -> Option<String> {
        self.moved.lck().get(id).cloned()
    }
    /// Every log there is: (id, name, path). For the search.
    pub fn logs(&self) -> Vec<(String, String, PathBuf)> {
        self.definitions().0.into_iter().filter_map(|d| Some((d.id.clone(), d.name.clone(), d.shown_log()?))).collect()
    }
    pub fn log_lines(&self, id: &str, lines: usize) -> Answer {
        let def = self.find(id)?;
        let log = def.shown_log();
        let text = log.as_ref().and_then(|l| read_tail(l, 4 << 20).ok()).unwrap_or_default();
        let all = text.lines().count();
        Ok(json!({"id": def.id, "name": def.name, "log": log.map(|l| l.to_string_lossy().into_owned()), "lines": last_lines(&text, lines), "truncated": all > lines}))
    }

    // ------------------------------------------------------------- actions

    pub fn conflicts(self: &Arc<Self>, def: &Def) -> Vec<Def> {
        if def.port.is_none() {
            return vec![];
        }
        self.definitions().0.into_iter().filter(|o| o.id != def.id && o.port == def.port && self.running(o, false)).collect()
    }
    /// One action at a time for a service; two on the same port count as one.
    pub fn action(self: &Arc<Self>, id: &str, action: &str, stop_conflicts: bool) -> Answer {
        let def = self.find(id)?;
        if let Some(owner) = self.part_of(id) {
            let mut card = self.public(&def, false);
            card["part_of"] = json!(owner);
            return Ok(json!({"ok": action == "start", "already": true, "service": card, "message": format!("{} is part of {owner} now. Use that one.", def.name)}));
        }
        let action = match action {
            "start" => "start",
            "stop" => "stop",
            _ => "restart",
        };
        let key = def.port.map_or(def.id.clone(), |p| format!("port-{p}"));
        let lock = self.known.lck().locks.entry(key).or_default().clone();
        let _one = lock.lck();
        struct Acting<'a>(&'a Services, &'a str);
        impl Drop for Acting<'_> {
            fn drop(&mut self) {
                self.0.known.lck().acting.remove(self.1);
            }
        }
        self.known.lck().acting.insert(id.into(), (action, now()));
        let _over = Acting(self, id);
        self.forget_tables();
        match action {
            "start" => self.start(&def, stop_conflicts),
            "stop" => {
                let was = self.running(&def, false);
                let gone = self.end(&def);
                Ok(json!({"ok": gone, "was_running": was, "service": self.public(&def, false)}))
            }
            _ => self.restart(&def, stop_conflicts),
        }
    }
    fn by_command(self: &Arc<Self>, def: &Def, what: &str, line: &str, seconds: f64, up: bool, wait: f64) -> bool {
        say(&format!("[services] {what} {} via its {what} command", def.id));
        ask_shell(line, seconds);
        self.forget_status(&def.id);
        // Asking runs a program each time, so not too often.
        let end = Instant::now() + Duration::from_secs_f64(wait);
        loop {
            if self.probe(def, true).is_some_and(|a| a.0) == up {
                return true;
            }
            if Instant::now() > end {
                return false;
            }
            sleep(0.4);
        }
    }
    fn start(self: &Arc<Self>, def: &Def, stop_conflicts: bool) -> Answer {
        if self.running(def, false) {
            return Ok(json!({"ok": true, "already": true, "service": self.public(def, false)}));
        }
        let others = self.conflicts(def);
        if !others.is_empty() && !stop_conflicts {
            return Err(Problem::Conflict { target: def.clone(), others });
        }
        for other in &others {
            self.end(other);
            wait_until(15.0, || !other.port.is_some_and(Self::port_open));
        }
        let bad = |text: String| Ok(json!({"ok": false, "message": text, "service": self.public(def, false)}));
        let Some(line) = &def.start_command else {
            return bad(format!("{} has no start command configured (edit {}).", def.name, self.dir.join("services.json").display()));
        };
        if def.status_command.is_some() {
            let up = self.by_command(def, "start", line, 60.0, true, 30.0);
            let mut card = self.public(def, false);
            if !up {
                card["note"] = json!(format!("{} is not reporting running yet after its start command - check it in a moment", def.name));
            }
            return Ok(json!({"ok": true, "already": false, "service": card}));
        }
        let spawned = match self.spawn(def, line) {
            Ok(s) => s,
            Err(e) => return bad(format!("could not start {}: {e}", def.name)),
        };
        // A process that ends right away does not need the whole wait.
        let dead = || now() - spawned.at > 1.0 && !os::alive(spawned.pid);
        let up = if let Some(port) = def.port {
            wait_until(PORT_WAIT, || Self::port_open(port) || dead());
            let up = Self::port_open(port);
            if up {
                // The shell's pid was noted; the port belongs to the program.
                self.forget_tables();
                if let Some(pid) = self.pid_of_port(port) {
                    self.known.lck().spawned.insert(def.id.clone(), Spawned { pid, at: spawned.at });
                }
            }
            up
        } else if let Some(name) = &def.process {
            wait_until(8.0, || {
                *self.procs.lck() = None;
                self.pid_of_process(name).is_some() || dead()
            });
            self.pid_of_process(name).is_some()
        } else {
            true
        };
        let mut card = self.public(def, false);
        let mut ok = up;
        if !up {
            let coming = matches!(card["state"].as_str(), Some("starting" | "loading"));
            card["note"] = json!(if coming { format!("started (pid {}) - it is not answering yet; the card shows its state", spawned.pid) }
                else { format!("started (pid {}) but it did not come up within the wait - check its log", spawned.pid) });
            ok = coming;
        }
        Ok(json!({"ok": ok, "already": false, "service": card}))
    }
    fn spawn(&self, def: &Def, line: &str) -> std::io::Result<Spawned> {
        let mut cmd = shell(line);
        cmd.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        if let Some(log) = &def.log {
            if let Some(dir) = log.parent() {
                std::fs::create_dir_all(dir)?;
            }
            let file = std::fs::OpenOptions::new().create(true).append(true).open(log)?;
            cmd.stdout(file.try_clone()?).stderr(file);
        }
        if let Some(cwd) = &def.start_cwd {
            cmd.current_dir(cwd);
        }
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            // A new group. Not DETACHED_PROCESS: that breaks the log.
            cmd.creation_flags(0x200);
        }
        #[cfg(unix)]
        quiet(&mut cmd);
        let child = cmd.spawn()?;
        let spawned = Spawned { pid: child.id(), at: now() };
        let mut k = self.known.lck();
        k.spawned.insert(def.id.clone(), spawned);
        k.was_ready.remove(&def.id);
        k.health.remove(&def.id);
        drop(k);
        self.forget_tables();
        say(&format!("[services] start {} (pid {})", def.id, spawned.pid));
        Ok(spawned)
    }
    /// True when it is gone afterwards.
    fn end(self: &Arc<Self>, def: &Def) -> bool {
        let gone = if def.status_command.is_some() {
            // The CLI owns it: never kill a pid we do not track.
            match &def.stop_command {
                Some(line) => self.by_command(def, "stop", line, 30.0, false, 20.0),
                None => !self.running(def, false),
            }
        } else {
            let spawned = self.known.lck().spawned.get(&def.id).map(|s| s.pid).filter(|p| os::alive(*p));
            // Only a port that is really this service's own.
            let by_port = || self.running(def, false).then(|| def.port.and_then(|p| self.pid_of_port(p))).flatten();
            let pid = spawned.or_else(by_port).or_else(|| def.process.as_ref().and_then(|n| self.pid_of_process(n))).filter(|p| !self.is_us(*p));
            if let Some(line) = &def.stop_command {
                say(&format!("[services] stop {} via its stop command", def.id));
                ask_shell(line, 30.0);
            }
            let me = self.clone();
            // "Gone" means the process too: a service that is still loading
            // has no open port yet, but it is very much alive.
            let stopped = || {
                me.forget_tables();
                !me.running(def, false) && !pid.is_some_and(os::alive)
            };
            match pid {
                Some(pid) => {
                    os::end_nicely(pid);
                    wait_until(6.0, stopped) || {
                        os::end_now(pid);
                        wait_until(5.0, stopped)
                    }
                }
                None => wait_until(2.0, stopped),
            }
        };
        let mut k = self.known.lck();
        k.spawned.remove(&def.id);
        k.first_seen.remove(&def.id);
        k.was_ready.remove(&def.id);
        k.health.remove(&def.id);
        drop(k);
        say(&format!("[services] stop {} ({})", def.id, if gone { "gone" } else { "still up" }));
        gone
    }
    fn restart(self: &Arc<Self>, def: &Def, stop_conflicts: bool) -> Answer {
        if let (Some(_), Some(line)) = (&def.status_command, &def.restart_command) {
            let up = self.by_command(def, "restart", line, 60.0, true, 30.0);
            let mut card = self.public(def, false);
            if !up {
                card["note"] = json!(format!("{} is not reporting running yet after its restart", def.name));
            }
            return Ok(json!({"ok": up, "restarted": true, "service": card}));
        }
        if !self.end(def) {
            // Starting a second one next to it would only make it worse.
            return Ok(json!({"ok": false, "restarted": false, "message": format!("{} did not stop", def.name), "service": self.public(def, false)}));
        }
        let mut result = self.start(def, stop_conflicts)?;
        result["restarted"] = json!(true);
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn setup(services: J) -> (Arc<Services>, PathBuf) {
        let dir = std::env::temp_dir().join(format!("nex-svc-{}", hex(&random(6))));
        std::fs::create_dir_all(&dir).unwrap();
        write_json(&dir.join("services.json"), &json!({"services": services})).unwrap();
        (Services::at(&dir), dir)
    }
    #[test]
    fn definitions() {
        let (s, dir) = setup(json!([{"id": "a", "port": "8080", "start": {"command": "x"}}, {"name": "no id"}, {"id": "a"}, {"id": "t", "status_only": true, "start": {"command": "x"}}]));
        let (defs, error) = s.definitions();
        assert_eq!((defs.len(), defs[0].port, defs[0].controllable(), defs[1].controllable()), (2, Some(8080), true, false));
        assert!(error.unwrap().contains("duplicate"));
        std::fs::write(dir.join("services.json"), "{").unwrap();
        assert!(s.definitions().1.unwrap().contains("could not be read"));
        std::fs::remove_file(dir.join("services.json")).unwrap();
        assert_eq!(s.definitions().1, None);
        std::fs::write(dir.join("services.example.json"), example()).unwrap();
        assert!(s.definitions().0.len() == 5 && s.definitions().1.unwrap().contains("missing"));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[cfg(unix)]
    #[test]
    fn crash_and_stop_are_told_apart() {
        let (s, dir) = setup(json!([{"id": "bad", "port": 1, "log": std::env::temp_dir().join("nex-bad.log"), "start": {"command": "echo broken; exit 1"}}]));
        let began = Instant::now();
        let r = s.action("bad", "start", false).ok().unwrap();
        assert!(began.elapsed().as_secs_f64() < 4.0, "does not wait for a dead one");
        assert_eq!((r["ok"].as_bool(), r["service"]["state"].as_str()), (Some(false), Some("crashed")));
        let r = s.action("bad", "stop", false).ok().unwrap();
        assert_eq!((r["ok"].as_bool(), r["service"]["state"].as_str()), (Some(true), Some("stopped")));
        assert!(matches!(s.action("nope", "start", false), Err(Problem::Missing)));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[cfg(target_os = "linux")]
    #[test]
    fn parents_and_children() {
        let me = std::process::id();
        let mut child = std::process::Command::new("sleep").arg("20").spawn().unwrap();
        assert!(related(Some(me as i64), Some(child.id() as i64)) && !related(Some(child.id() as i64), Some(child.id() as i64)));
        child.kill().unwrap();
        child.wait().unwrap();
    }
    #[cfg(target_os = "linux")]
    #[test]
    fn one_program_behind_two_entries() {
        let server = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let (port, me) = (server.local_addr().unwrap().port(), std::process::id());
        let (s, dir) = setup(json!([{"id": "dash", "port": port, "start": {"command": "x"}},
            {"id": "gw", "name": "Gateway", "status_command": format!("echo 'Gateway process running (PID: {me})'"), "start": {"command": "x"}}]));
        let cards = s.cards().0;
        assert_eq!((cards[0]["part_of"].as_str(), cards[0]["controllable"].as_bool(), cards[1]["controllable"].as_bool()), (Some("Gateway"), Some(false), Some(true)));
        // Not even a direct order hits the other one, also after a restart
        // while nobody answers on the port yet.
        assert!(!flag(&s.action("dash", "stop", false).ok().unwrap(), "ok"));
        drop(server);
        let again = Services::at(&dir);
        assert!(flag(&again.action("dash", "start", false).ok().unwrap(), "already"));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[cfg(target_os = "linux")]
    #[test]
    fn a_living_process_is_not_asked_about_again() {
        let mut gateway = std::process::Command::new("sleep").arg("60").spawn().unwrap();
        let count = std::env::temp_dir().join(format!("nex-count-{}", hex(&random(6))));
        let line = format!("echo x >> {}; echo 'Gateway process running (PID: {})'", count.display(), gateway.id());
        let (s, dir) = setup(json!([{"id": "gw", "status_command": line}]));
        let asked = || std::fs::read_to_string(&count).unwrap_or_default().lines().count();
        assert_eq!(s.cards().0[0]["running"], true);
        // Long ago, but it still runs.
        s.known.lck().status.get_mut("gw").unwrap().answer.as_mut().unwrap().0 -= 300.0;
        gateway.kill().unwrap();
        gateway.wait().unwrap();
        s.cards();
        wait_until(3.0, || asked() == 2);
        assert_eq!(asked(), 2, "dead: asked at once");
        std::fs::remove_file(count).unwrap();
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[cfg(unix)]
    #[test]
    fn a_slow_status_command_never_holds_up_the_list() {
        let (s, dir) = setup(json!([{"id": "gw", "status_command": "sleep 4; echo 'Gateway process running (PID: 7)'"}]));
        let began = Instant::now();
        assert_eq!(s.cards().0[0]["state"], "checking");
        assert!(began.elapsed().as_secs_f64() < 3.5);
        sleep(2.5);
        let card = s.cards().0[0].clone();
        assert_eq!((card["running"].as_bool(), card["pid"].as_i64(), card["state"].as_str()), (Some(true), Some(7), Some("ready")));
        std::fs::remove_dir_all(dir).unwrap();
    }
}
