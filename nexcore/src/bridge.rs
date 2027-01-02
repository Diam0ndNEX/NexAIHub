//! The bridge itself: puts the parts together and answers the app.
//! docs/BRIDGE_API.md is the contract.

use crate::automations::{self, Automations};
use crate::chatfiles::{self, LaptopFolders, Workspace};
use crate::chats::{Chats, SharedSettings};
use crate::chattools::{ChatTools, ScriptPython};
use crate::config::{exe, Cfg, Places};
use crate::control::Control;
use crate::deeds::{self, Deeds};
use crate::engine::Engine;
use crate::events::{Hub, Ntfy, Watcher};
use crate::files::{Files, Trouble};
use crate::guard;
use crate::engines::Engines;
use crate::home::Home;
use crate::live::{self, LIVE};
use crate::http::{bad, err, ok, ApiError, App, Out, Reply, Req, Send};
use crate::inside::Inside;
use crate::insights::{checkup, Facts, Timeline, Usage};
use crate::jobs::{sse, Jobs};
use crate::keeps::Keeps;
use crate::outbox::Outbox;
use crate::logs;
use crate::laptop::{self, Addresses, KeepAwake, Processes};
use crate::os;
use crate::projects::Projects;
use crate::sampler::{Sampler, EVERY_S};
use crate::scheduler::Scheduler;
use crate::screen::{Screen, Wish};
use crate::security::{Brake, Pin, PinAnswer, Store};
use crate::services::{load_list, Problem, Services};
use crate::shell::{self, Refused};
use crate::terminals::{self, Part, Terminals};
use crate::speed::{parse_hhmm, SpeedMonitor, SpeedTest, MAX_TOKENS};
use crate::updates::Updates;
use crate::util::*;
use crate::watchdog::{Watchdog, World};
use crate::windows;
use serde_json::json;
use std::collections::{HashMap, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

pub struct Options {
    pub port: Option<u16>,
    pub data_dir: Option<String>,
    pub fake: bool,
}
#[derive(Default)]
struct Numbers {
    count: AtomicU64,
    micros: AtomicU64,
    slowest: Mutex<HashMap<String, (u64, f64)>>, // path -> times, longest in ms
}
pub struct Bridge {
    options: Options,
    places: Places,
    port: u16,
    cfg: Arc<Cfg>,
    began: Instant,
    engine: Arc<Engine>,
    timeline: Arc<Timeline>,
    usage: Usage,
    sampler: Sampler,
    live: Hub, // the numbers every two seconds
    hub: Arc<Hub>,
    chats: Chats,
    settings: SharedSettings,
    files: PathBuf,
    folders: LaptopFolders,
    all_files: Arc<Files>,
    keeps: Arc<Keeps>,
    outbox: Outbox,
    projects: Projects,
    screen: Arc<Screen>,
    inside: Inside,
    python: Arc<ScriptPython>,
    jobs: Arc<Jobs>,
    store: Store,
    deeds: Deeds,
    pin: Pin,
    brake: Brake,
    awake: Arc<KeepAwake>,
    addresses: Addresses,
    home: Home,
    services: Arc<Services>,
    watchdog: Arc<Watchdog>,
    control: Arc<Control>,
    scheduler: Scheduler,
    automations: Automations,
    terminal_jobs: shell::Terminals,
    terminals: Arc<Terminals>,
    speed: SpeedMonitor,
    speedtest: Arc<SpeedTest>,
    ntfy: Arc<Ntfy>,
    processes: Processes,
    updates: OnceLock<Arc<Updates>>,
    engines: Arc<Engines>,
    history: Mutex<VecDeque<J>>,
    numbers: Numbers,
}

impl World for Bridge {
    fn cards(&self) -> Vec<J> {
        self.control.cards()
    }
    fn help(&self, id: &str, action: &str) -> Result<(), String> {
        // Not through `control`: this is the watchdog's own doing.
        let r = self.services.action(id, action, false).map_err(|p| p.text())?;
        if flag(&r, "ok") { Ok(()) } else { Err(Some(txt(&r, "message")).filter(|m| !m.is_empty()).unwrap_or("it did not come up".into())) }
    }
    fn sample(&self) -> J {
        self.sampler.latest()
    }
    fn tell(&self, event: &str, data: J) {
        self.hub.publish(event, data);
    }
    fn clock(&self) -> f64 {
        self.began.elapsed().as_secs_f64()
    }
}

fn refused(what: &str, r: Refused) -> ApiError {
    match r {
        Refused::Bad(text) => bad(text),
        Refused::Missing => err(404, "not_found", format!("no such command: {what}")),
    }
}
fn missing(what: &str) -> ApiError {
    err(404, "not_found", format!("no such {what}"))
}
fn trouble(t: Trouble) -> ApiError {
    let status = match t.0 {
        "not_found" => 404,
        "changed" | "exists" | "encoding" => 409,
        _ => 400,
    };
    err(status, t.0, t.1)
}
fn file_problem(text: String) -> ApiError {
    err(400, "file", text)
}
const TERMINAL_OFF: &str = "The terminal is off. Run \"nexcore terminal --on\" on the laptop (in the folder bridge), or set \"terminal_enabled\": true in bridge/config.json and restart the bridge.";

impl Bridge {
    pub fn new(options: Options, places: Places, cfg: Arc<Cfg>) -> std::io::Result<Arc<Bridge>> {
        let data = places.data.clone();
        std::fs::create_dir_all(&data)?;
        let port = options.port.unwrap_or_else(|| cfg.int("port", 8765).clamp(1, 65535) as u16);
        let engine = Arc::new(Engine::new(&cfg, options.fake));
        let timeline = Arc::new(Timeline::new(data.join("timeline.json")));
        let all_files = Arc::new(Files::new(&[&data, &places.cfg_dir.join("config.json")], timeline.clone(), data.join("undo")));
        let hub = Arc::new(Hub::default());
        let services = Services::new(&places);
        let watchdog = Watchdog::new(cfg.clone());
        let control = Control::new(cfg.clone(), services.clone(), watchdog.clone(), timeline.clone());
        let ntfy = Arc::new(Ntfy::new(cfg.clone()));
        let files = data.join("chat-files");
        let bridge = Arc::new(Bridge {
            port, began: Instant::now(),
            usage: Usage::new(&data.join("usage.json")),
            sampler: Sampler::new(data.join("graphs.json")),
            live: Hub::default(),
            chats: Chats::new(data.join("chats"), files.clone()),
            settings: SharedSettings::new(&data.join("app-settings.json")),
            folders: LaptopFolders::new(cfg.clone(), &[&data, &places.home]),
            outbox: Outbox::new(data.join("outbox.json")),
            keeps: Arc::new(Keeps::new(data.join("keeps.json"), all_files.clone(), timeline.clone())),
            all_files,
            projects: Projects::new(cfg.clone(), timeline.clone()),
            screen: Arc::new(Screen::new(options.fake)),
            inside: Inside::new(options.fake),
            python: Arc::new(ScriptPython::new(data.join("chat-python"), options.fake)),
            jobs: Arc::new(Jobs::new(engine.clone())),
            store: Store::new(&data)?,
            deeds: Deeds::new(data.join("deeds.json")),
            pin: Pin::new(),
            brake: Brake::default(),
            awake: Arc::new(KeepAwake::new(cfg.clone())),
            addresses: Addresses::default(),
            home: Home::new(&places.data.join("home.json"), cfg.int("home_port", crate::home::PORT)).map_err(std::io::Error::other)?,
            scheduler: Scheduler::new(places.cfg_dir.clone(), hub.clone()),
            automations: Automations::new(places.cfg_dir.join("automations.json")),
            terminal_jobs: Default::default(),
            terminals: Default::default(),
            speed: SpeedMonitor::new(data.join("speeds.json")),
            speedtest: Arc::new(SpeedTest::new(engine.clone(), cfg.clone(), ntfy.clone(), data.join("speedtests.json"))),
            processes: Processes::default(),
            updates: OnceLock::new(),
            engines: Arc::new(Engines::new(&places.cfg_dir, &data, control.clone(), timeline.clone(), hub.clone())),
            history: Mutex::new(VecDeque::new()),
            numbers: Numbers::default(),
            options, places, cfg, engine, timeline, hub, files, services, watchdog, control, ntfy,
        });
        let weak = Arc::downgrade(&bridge);
        let restart = Box::new(move || {
            if let Some(b) = weak.upgrade() {
                let _ = b.own_action("restart");
            }
        });
        let updates = Updates::new(bridge.control.clone(), &bridge.places.cfg_dir, &data, bridge.guarded(), restart);
        let note = guard::note();
        if note["kind"] == "rollback" {
            updates.went_back(&txt(&note, "text"), &txt(&note, "commit"));
        }
        let _ = bridge.updates.set(updates);
        Ok(bridge)
    }
    fn updates(&self) -> &Arc<Updates> {
        self.updates.get().expect("set in new()")
    }
    fn guarded(&self) -> bool {
        guard::running(&self.places.data)
    }

    // ------------------------------------------------------------- workers

    pub fn start(self: &Arc<Self>) {
        let me = || self.clone();
        let every = |name: &'static str, seconds: f64, first: f64, f: fn(&Arc<Bridge>)| {
            let b = me();
            let mut wait = first;
            worker(name, move || loop {
                sleep(std::mem::replace(&mut wait, seconds));
                f(&b);
            });
        };
        let b = me();
        let _ = self.jobs.on_change.set(Box::new({
            let weak = Arc::downgrade(&b);
            move || if let Some(b) = weak.upgrade() { b.awake.job(b.jobs.running() > 0) }
        }));
        let ntfy = self.ntfy.clone();
        let _ = self.jobs.on_waiting.set(Box::new(move || {
            let ntfy = ntfy.clone();
            once("push", move || {
                ntfy.send("NexCore: a script is waiting", "Open the chat to allow or refuse it.", "default", "");
            });
        }));
        let timeline = self.timeline.clone();
        self.hub.observe(move |event, data| timeline.on_event(event, data));
        let ntfy = self.ntfy.clone();
        self.hub.observe(move |event, data| {
            // ntfy.sh being slow must not hold up the live stream.
            let (ntfy, event, data) = (ntfy.clone(), event.to_string(), data.clone());
            once("push", move || ntfy.alert(&event, &data));
        });
        let weak = Arc::downgrade(self);
        self.hub.observe(move |event, data| {
            if let Some(b) = weak.upgrade() {
                b.set_off(event, data);
            }
        });

        let hub = self.hub.clone();
        let _ = self.terminals.tell.set(Box::new(move |event, data| hub.publish(event, data)));
        if self.cfg.on("terminal_enabled") {
            // Looking for WSL takes a moment, so it is done before anybody asks.
            once("shells", || {
                terminals::shells();
            });
        }

        every("sampler", EVERY_S, 0.0, |b| {
            let sample = b.sampler.take();
            b.usage.sample(&sample);
            LIVE.tick(EVERY_S);
            b.live.stream("system", &b.system());
            for rule in b.automations.watch(&sample, now()) {
                let b = b.clone();
                once("automation", move || {
                    b.carry_out(&rule);
                });
            }
        });
        every("weigh", 15.0, 3.0, |_| LIVE.weigh());
        every("deeds", 30.0, 30.0, |b| b.deeds.save());
        every("keeps", 20.0, 60.0, |b| b.keeps.tick());
        every("addresses", 60.0, 0.0, |b| b.addresses.refresh());
        every("tailscale", 60.0, 5.0, |b| {
            let was = b.home.tailscale_problem().is_some();
            b.home.keep(&b.cfg, b.uptime() < 60.0);
            if was && b.home.tailscale_problem().is_none() {
                b.addresses.refresh();
            }
        });
        every("speed", 2.0, 0.0, |b| {
            let new = b.speed.poll(b.metrics_url().as_deref(), b.speed_log().as_deref());
            if !new.is_empty() {
                b.usage.requests(&new);
            }
        });
        every("scheduler", 5.0, 5.0, |b| b.scheduler.tick());
        every("watchdog", 30.0, 30.0, |b| b.watchdog.tick(&**b));
        every("daily", 60.0, 60.0, |b| b.speedtest.daily(|| b.metrics_url()));
        every("updates", 1800.0, 120.0, |b| b.updates().daily());
        every("pin", 600.0, 600.0, |b| b.pin.rotate());
        every("timeline", 1.0, 1.0, |b| b.timeline.save());
        let b = me();
        let mut watcher = Watcher::default();
        worker("watcher", move || loop {
            watcher.services(&b.control.cards(), &b.hub);
            watcher.power(&b.sampler.latest()["battery"], &b.hub);
            sleep(5.0);
        });
        let awake = self.awake.clone();
        worker("awake", move || awake.work());

        let note = guard::note();
        if note.is_object() {
            // The reason stays on the laptop and in the app: it can hold
            // file names, which are nothing for a push.
            self.hub.publish("alert", json!({"kind": "bridge", "message": note["text"]}));
            if flag(&note, "detail") {
                self.timeline.add("bridge", &format!("The reason: {}", txt(&note, "detail")), "bad");
            }
        }
    }
    /// Everything that is only in memory goes to the disk.
    pub fn save(&self) {
        self.store.flush();
        self.deeds.save();
        self.timeline.save();
        self.usage.save();
        self.sampler.save();
    }
    fn leave(self: &Arc<Self>, code: i32) {
        let b = self.clone();
        once("exit", move || {
            sleep(0.4); // the answer goes out first
            b.awake.stop();
            b.terminals.close_all();
            b.save();
            std::process::exit(code);
        });
    }

    // --------------------------------------------------------- automations

    fn set_off(self: &Arc<Self>, event: &str, data: &J) {
        let Some((when, service)) = automations::meaning(event, data) else { return };
        for rule in self.automations.due(when, &service) {
            let b = self.clone();
            once("automation", move || {
                b.carry_out(&rule);
            });
        }
    }
    fn carry_out(self: &Arc<Self>, rule: &J) -> (bool, String) {
        let done = (|| -> Result<String, String> {
            match rule["then"].as_str() {
                Some("command") => {
                    let r = self.run_command(&txt(rule, "command_id"), &J::Null).map_err(|e| e.message)?;
                    if flag(&r, "ok") { Ok(format!("ran {}", txt(&r, "name"))) } else { Err(format!("{} failed", txt(&r, "name"))) }
                }
                Some("service") => {
                    let (id, action) = (txt(rule, "target"), txt(rule, "action"));
                    let r = self.control.act(&id, &action, false).map_err(|p| p.text())?;
                    if flag(&r, "ok") { Ok(format!("{action} {id}")) } else { Err(format!("{action} {id} did not work")) }
                }
                Some("stop_everything") => self.control.everything(false).map(|_| "stopping everything".into()),
                Some(what @ ("sleep" | "shutdown")) => {
                    // A minute to say no to it.
                    let r = laptop::power(what, if what == "sleep" { 0 } else { 60 }, false);
                    if flag(&r, "ok") { Ok(if what == "sleep" { "going to sleep" } else { "shutting down in a minute" }.into()) } else { Err(txt(&r, "message")) }
                }
                _ => Ok(Some(txt(rule, "message")).filter(|m| !m.is_empty()).unwrap_or("it happened".into())),
            }
        })();
        let what = automations::WHEN.iter().find(|w| rule["when"] == w.0).map_or("", |w| w.1);
        let name = Some(txt(rule, "name")).filter(|n| !n.is_empty()).unwrap_or_else(|| automations::limit(rule).unwrap_or(format!("When {what}")));
        let good = done.is_ok();
        let text = format!("{name}: {}", done.unwrap_or_else(|e| e));
        say(&format!("[automation] {text}"));
        self.automations.change(&txt(rule, "id"), |r| r["last_ok"] = json!(good));
        self.hub.publish("automation", json!({"id": rule["id"], "ok": good, "message": text}));
        (good, text)
    }
    fn automation_rule(&self, body: &J) -> Result<J, ApiError> {
        let services: Vec<String> = self.control.defs().iter().map(|d| d.id.clone()).collect();
        let commands: Vec<String> = shell::load(&self.places.cfg_dir).0.iter().map(|c| txt(c, "id")).collect();
        Automations::check(body, &services, &commands).map_err(bad)
    }

    // ---------------------------------------------------------------- facts

    fn speed_log(&self) -> Option<PathBuf> {
        Some(self.cfg.text("basalt_log")).filter(|p| !p.is_empty()).map(PathBuf::from).or_else(|| self.services.log_of("basalt"))
    }
    /// Basalt's numbers are on the model's port, above /v1.
    fn metrics_url(&self) -> Option<String> {
        let own = self.cfg.text("basalt_metrics_url");
        if !own.is_empty() {
            return Some(own);
        }
        let url = self.cfg.text("llamacpp_url");
        let (scheme, rest) = url.split_once("://")?;
        Some(format!("{scheme}://{}/metrics", rest.split('/').next().filter(|h| !h.is_empty())?))
    }
    fn can_edit(&self) -> bool {
        self.cfg.on("terminal_enabled") || self.cfg.on("commands_editable")
    }
    fn need_edit(&self) -> Result<(), ApiError> {
        if self.can_edit() {
            return Ok(());
        }
        Err(err(403, "forbidden", "Command editing is off. Set \"terminal_enabled\" or \"commands_editable\" to true in bridge/config.json and restart the bridge. Running saved commands still works."))
    }
    fn issues(&self) -> Vec<String> {
        let mut found = vec![];
        let bind = self.cfg.text("bind_host").to_lowercase();
        if matches!(bind.as_str(), "" | "127.0.0.1" | "localhost" | "::1") && self.cfg.text("public_url").is_empty() {
            found.push("The bridge listens only on this laptop and \"public_url\" is empty, so a phone away from the laptop cannot reach it yet. Run \"nexcore doctor\" on the laptop: it adds the tailscale serve entry (https on port 8443) and fills \"public_url\".".into());
        }
        if !self.engine.reachable() {
            found.push("The model server at 127.0.0.1:8080 is not answering. Start Basalt or llama-server from the Services screen (only one of them can run at a time - they share port 8080).".into());
        }
        found
    }
    fn access(&self) -> J {
        let mut v = self.home.public(&self.cfg);
        v["addresses"] = self.home.complete(&self.cfg, self.addresses.all());
        v
    }
    fn uptime(&self) -> f64 {
        r1(self.began.elapsed().as_secs_f64())
    }
    fn status(&self) -> J {
        let bind = self.cfg.text("bind_host");
        json!({"version": VERSION, "name": self.cfg.get("device_name"), "uptime_s": self.uptime(), "fake": self.options.fake,
               "lmstudio": {"reachable": self.engine.reachable(), "url": self.engine.url(), "loaded": self.engine.loaded(), "engine": "llamacpp"},
               "keep_awake": self.awake.public(), "jobs_running": self.jobs.running(), "terminals_open": self.terminals.list().len(), "terminals_busy": self.terminals.busy(), "public_url": self.cfg.text("public_url"),
               "bind_host": if bind.is_empty() { "127.0.0.1" } else { &bind }, "issues": self.issues(),
               "terminal_enabled": self.cfg.on("terminal_enabled"), "commands_editable": self.can_edit(), "startup": laptop::startup(),
               "guarded": self.guarded(), "desktop": os::has_desktop(), "engine": "rust"})
    }
    fn stats(&self) -> J {
        let n = &self.numbers;
        let (count, micros) = (n.count.load(Ordering::Relaxed), n.micros.load(Ordering::Relaxed));
        let mut slow: Vec<J> = n.slowest.lck().iter().map(|(p, (times, ms))| json!({"path": p, "count": times, "longest_ms": r1(*ms)})).collect();
        slow.sort_by(|a, b| b["longest_ms"].as_f64().unwrap_or(0.0).total_cmp(&a["longest_ms"].as_f64().unwrap_or(0.0)));
        slow.truncate(10);
        json!({"requests": count, "average_ms": round(micros as f64 / 1000.0 / count.max(1) as f64, 2), "slowest": slow,
               "ram_mb": os::own_memory().map(|b| r1(b as f64 / 1048576.0)), "live_streams": self.hub.count() + self.live.count(), "uptime_s": self.uptime()})
    }
    fn system(&self) -> J {
        let mut s = self.sampler.latest();
        if s.is_null() {
            s = json!({"t": now(), "gpu": null, "cpu_pct": null, "cpu_power_w": null, "ram_used_mb": null, "ram_total_mb": null, "ram_available_mb": null, "battery": null});
        }
        s["uptime_s"] = json!(os::uptime());
        s["model"] = LIVE.public();
        s
    }
    fn own_log(&self, lines: usize) -> J {
        let mut all: Vec<String> = vec![];
        for (name, title) in [("bridge.log", None), ("bridge.err.log", Some("--- errors ---"))] {
            let text = read_tail(&self.places.data.join(name), 4 << 20).unwrap_or_default();
            if let (Some(t), false) = (title, text.trim().is_empty()) {
                all.push(t.into());
            }
            all.extend(last_lines(&text, 5000));
        }
        // Without the boxes with the pairing PIN: nobody else may read them,
        // and up to 6.0 a new one every ten minutes hid everything else.
        all.retain(|l| {
            let l = l.trim();
            !(l.len() > 2 && (l.starts_with('|') && l.ends_with('|') || l.starts_with("+-") && l.ends_with("-+")))
        });
        let more = all.len() > lines;
        json!({"id": "bridge", "name": "Nex Bridge", "log": self.places.data.join("bridge.log"), "lines": all[all.len().saturating_sub(lines)..], "truncated": more})
    }
    fn service_cards(&self) -> (Vec<J>, Option<String>) {
        let (mut cards, error) = self.services.cards();
        cards.insert(0, json!({"id": "bridge", "name": "Nex Bridge (this app)", "running": true, "state": "ready", "state_elapsed_s": null, "port": self.port,
            "pid": std::process::id(), "uptime_s": self.uptime(), "started_by": "bridge", "controllable": true, "status_only": false, "actions": ["restart"], "details": null,
            "restart_warning": "", "stop_warning": "Stopping the bridge drops the app connection until it is started again.",
            "note": "Restarting the bridge drops the app connection for a few seconds; the app reconnects by itself.", "has_log": true, "log_tail": self.own_log(40)["lines"]}));
        (cards, error)
    }
    /// Everything one needs to find out what is wrong, as one text.
    fn report(&self) -> String {
        let mut out = vec![format!("NexCore {VERSION}, {}", stamp("%Y-%m-%d %H:%M")), format!("Running for {} min, guard: {}, signed-in desktop: {}", (self.uptime() / 60.0) as i64, self.guarded(), os::has_desktop())];
        let mut part = |title: &str, lines: Vec<String>| {
            if !lines.is_empty() {
                out.push(format!("\n== {title} =="));
                out.extend(lines);
            }
        };
        part("Checkup", list(&self.checkup(), "checks").iter().map(|c| format!("[{}] {}. {}", txt(c, "level"), txt(c, "title"), txt(c, "detail"))).collect());
        part("Services", self.service_cards().0.iter().map(|c| format!("{}: {} pid={} port={}", txt(c, "name"), if flag(c, "running") { "running" } else { "off" }, c["pid"], c["port"])).collect());
        let s = self.sampler.latest();
        part("Right now", vec![format!("CPU {} %, free RAM {} MB, GPU {}, battery {}, disk {}", s["cpu_pct"], s["ram_available_mb"], s["gpu"], s["battery"], s["disk"])]);
        part("Requests", vec![self.stats().to_string()]);
        part("Timeline, newest first", self.timeline.recent(60).as_array().into_iter().flatten().map(|e| {
            let t = e["t"].as_f64().and_then(|t| chrono::DateTime::from_timestamp(t as i64, 0)).map(|t| t.with_timezone(&chrono::Local).format("%d.%m. %H:%M").to_string()).unwrap_or_default();
            format!("{t} [{}] {}", txt(e, "level"), txt(e, "text"))
        }).collect());
        for (_, name, path) in self.services.logs() {
            let text = read_tail(&path, 1 << 20).unwrap_or_default();
            let bad: Vec<&str> = text.lines().filter(|l| logs::level(l) == Some("bad")).collect();
            part(&format!("Errors of {name}, the last 25"), bad[bad.len().saturating_sub(25)..].iter().map(|l| cut(l, 400)).collect());
        }
        part("Nex Bridge, the last 200 lines", list(&self.own_log(200), "lines").iter().map(|l| cut(&text_of(l), 400)).collect());
        logs::without_secrets(&out.join("\n"))
    }
    fn service_action(self: &Arc<Self>, id: &str, action: &str, stop_conflicts: bool) -> Reply {
        if id == "bridge" {
            return self.own_action(action).map(|v| Out::Json(200, v));
        }
        match self.control.act(id, action, stop_conflicts) {
            Ok(r) => {
                let name = Some(txt(&r["service"], "name")).filter(|n| !n.is_empty()).unwrap_or(id.into());
                self.timeline.add("phone", &format!("You asked to {action} {name}"), "info");
                ok(r)
            }
            Err(Problem::Missing) => Err(missing(&format!("service: {id}"))),
            Err(p) => {
                let mut e = err(409, "conflict", p.text());
                if let Problem::Conflict { target, others } = p {
                    e.extra = json!({"conflicts": others.iter().map(|o| json!({"id": o.id, "name": o.name})).collect::<Vec<_>>(), "port": target.port});
                }
                Err(e)
            }
        }
    }
    /// Answers first, then leaves.
    fn own_action(self: &Arc<Self>, action: &str) -> Result<J, ApiError> {
        if action == "start" {
            return Ok(json!({"ok": true, "already": true, "service": null}));
        }
        if action == "stop" {
            self.leave(0);
            return Ok(json!({"ok": true, "was_running": true, "service": null, "message": "the bridge is stopping"}));
        }
        let guarded = self.guarded();
        if !guarded {
            // Nobody is watching (started by hand, or the guard was ended):
            // a guard takes over as soon as the port is free.
            let mut args = vec!["start".to_string(), "--after".into(), std::process::id().to_string()];
            args.extend(["--port".to_string(), self.port.to_string()]);
            if let Some(d) = &self.options.data_dir {
                args.extend(["--data-dir".to_string(), d.clone()]);
            }
            if self.options.fake {
                args.push("--fake-llm".into());
            }
            let mut cmd = std::process::Command::new(exe());
            cmd.args(args).stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null());
            quiet(&mut cmd).spawn().map_err(|e| err(502, "internal", format!("could not relaunch the bridge: {e}")))?;
        }
        self.leave(if guarded { guard::RESTART } else { 0 });
        Ok(json!({"ok": true, "restarted": true, "service": null, "message": "the bridge is restarting — the app reconnects in a few seconds"}))
    }
    fn run_command(&self, id: &str, seconds: &J) -> Result<J, ApiError> {
        let (all, _) = shell::load(&self.places.cfg_dir);
        let c = all.iter().find(|c| c["id"] == id).ok_or_else(|| missing(&format!("command: {id}")))?;
        let limit = int_of(seconds).or_else(|| int_of(&c["timeout_s"])).unwrap_or(60).clamp(1, 600);
        let name = txt(c, "name");
        say(&format!("[command] {id} ({name}) running"));
        let mut r = shell::run(&txt(c, "command"), c["cwd"].as_str(), limit, false);
        let good = flag(&r, "ok");
        self.timeline.add("command", &format!("Ran {name}{}", if good { "" } else { " - it failed" }), if good { "good" } else { "bad" });
        say(&format!("[command] {id} -> exit {} ({}s){}", r["exit_code"], r["seconds"], if flag(&r, "timed_out") { " TIMED OUT" } else { "" }));
        r["name"] = json!(name);
        r["id"] = json!(id);
        let mut h = self.history.lck();
        // Only the start of the output is kept.
        h.push_front(json!({"id": id, "name": name, "at": now(), "ok": r["ok"], "exit_code": r["exit_code"], "seconds": r["seconds"], "output_head": cut(r["output"].as_str().unwrap_or(""), 300)}));
        h.truncate(50);
        Ok(r)
    }
    fn need_terminal(&self) -> Result<(), ApiError> {
        if self.cfg.on("terminal_enabled") { Ok(()) } else { Err(err(403, "forbidden", TERMINAL_OFF)) }
    }
    fn terminal_route(&self, req: &mut Req, rest: &[&str]) -> Reply {
        self.need_terminal()?;
        let method = req.method.clone();
        match (method.as_str(), rest) {
            ("GET", []) => ok(json!({"terminals": self.terminals.list(), "most": terminals::MOST, "home": crate::chatfiles::user_folder(),
                "shells": terminals::shells().iter().map(|s| json!({"id": s.id, "name": s.name})).collect::<Vec<_>>()})),
            ("POST", []) => {
                let body = req.json()?;
                let t = self.terminals.open(&body, &crate::chatfiles::user_folder()).map_err(bad)?;
                say(&format!("[terminal] opened {}", t.id));
                Ok(Out::Json(201, json!({"terminal": t.info()})))
            }
            ("GET", ["history"]) => ok(json!({"commands": self.terminals.history()})),
            ("DELETE", ["history"]) => {
                self.terminals.forget();
                ok(json!({"ok": true}))
            }
            ("POST", ["order"]) => {
                let ids: Vec<String> = list(&req.json()?, "ids").iter().map(text_of).collect();
                self.terminals.arrange(&ids);
                ok(json!({"ok": true}))
            }
            (_, [id, more @ ..]) => {
                let t = self.terminals.get(id).ok_or_else(|| missing("terminal"))?;
                match (method.as_str(), more) {
                    ("GET", []) => ok(json!({"terminal": t.info()})),
                    ("PUT", []) => {
                        t.change(&req.json()?);
                        ok(json!({"terminal": t.info()}))
                    }
                    ("DELETE", []) => ok(json!({"ok": self.terminals.close(id)})),
                    ("POST", ["input"]) => {
                        t.type_in(req.json()?["data"].as_str().unwrap_or("")).map_err(|e| err(409, "ended", e))?;
                        ok(json!({"ok": true}))
                    }
                    ("POST", ["resize"]) => {
                        let body = req.json()?;
                        t.resize(int_of(&body["cols"]).unwrap_or(80), int_of(&body["rows"]).unwrap_or(24));
                        ok(json!({"ok": true}))
                    }
                    ("POST", ["clear"]) => {
                        req.json()?;
                        t.clear();
                        ok(json!({"ok": true}))
                    }
                    ("GET", ["stream"]) => {
                        let from = req.number("from", 0, 0, i64::MAX) as u64;
                        Ok(Out::Stream(Box::new(move |send: Send| {
                            let _here = t.watch();
                            let (mut from, mut version) = (from, 0);
                            loop {
                                let parts = t.next(&mut from, &mut version, Duration::from_secs(15));
                                if parts.is_empty() {
                                    send(": ping\n\n")?;
                                }
                                for part in &parts {
                                    send(&match part {
                                        Part::Reset(modes, end) => sse("reset", &json!({"d": modes, "end": end})),
                                        Part::Text(text, end) => sse("data", &json!({"d": text, "end": end})),
                                        Part::State(state) => sse("state", state),
                                    })?;
                                }
                                if t.over(from) {
                                    return send(&sse("over", &t.info()));
                                }
                                // A program that prints line by line comes in one
                                // packet; one typed letter is not held up.
                                if parts.iter().any(|p| matches!(p, Part::Text(d, _) if d.len() > 200)) {
                                    sleep(0.012);
                                }
                            }
                        })))
                    }
                    // Files: out of the terminal's folder and into it.
                    ("GET", ["file"]) => {
                        let path = t.place(req.text("path"));
                        if !path.is_file() {
                            return Err(err(404, "file", format!("There is no file {}", path.display())));
                        }
                        Ok(Out::File(path, "application/octet-stream"))
                    }
                    ("POST", ["file"]) => {
                        let name = req.text("name").replace(['/', '\\', ':', '*', '?', '"', '<', '>', '|'], "_");
                        if name.trim_matches(['.', ' ']).is_empty() {
                            return Err(bad("name is required"));
                        }
                        let folder = t.place("");
                        let (stem, end) = name.rsplit_once('.').filter(|p| !p.0.is_empty()).map_or((name.as_str(), String::new()), |(a, b)| (a, format!(".{b}")));
                        // Never over something that is there.
                        let path = std::iter::once(folder.join(&name)).chain((2..1000).map(|n| folder.join(format!("{stem} ({n}){end}")))).find(|p| !p.exists()).ok_or_else(|| bad("too many files with this name"))?;
                        let (wanted, mut to) = (req.length, std::fs::File::create_new(&path).map_err(|e| file_problem(e.to_string()))?);
                        let done = req.body().and_then(|mut b| std::io::copy(&mut b, &mut to));
                        if !matches!(done, Ok(n) if n == wanted) {
                            drop(to);
                            let _ = std::fs::remove_file(&path);
                            return Err(file_problem("the file did not arrive completely".into()));
                        }
                        Ok(Out::Json(201, json!({"path": path, "name": path.file_name().map(|n| n.to_string_lossy().into_owned())})))
                    }
                    _ => Err(missing("endpoint")),
                }
            }
            _ => Err(missing("endpoint")),
        }
    }
    fn files_route(&self, req: &mut Req, rest: &[&str]) -> Reply {
        let files = &self.all_files;
        let path = req.text("path").to_string();
        match (req.method.as_str(), rest) {
            ("GET", ["places"]) => ok(files.places()),
            ("GET", ["steps"]) => ok(files.steps()),
            ("GET", ["versions"]) => files.versions(&path).map_err(trouble).and_then(ok),
            ("GET", ["versions", id]) => files.version(&path, id).map_err(trouble).and_then(ok),
            ("GET", ["keeps"]) => ok(self.keeps.public()),
            ("POST", ["keeps"]) => self.keeps.create(&req.json()?).map_err(trouble).and_then(|v| Ok(Out::Json(201, v))),
            ("DELETE", ["keeps", id]) if self.keeps.delete(id) => ok(self.keeps.public()),
            ("POST", ["keeps", id, "run"]) => {
                self.keeps.run(id).map_err(trouble)?;
                ok(self.keeps.public())
            }
            ("POST", ["keeps", id, "enable"]) => {
                let on = flag(&req.json()?, "enabled");
                if self.keeps.enable(id, on) { ok(self.keeps.public()) } else { Err(missing("backup")) }
            }
            ("GET", ["list"]) => files.list(&path).map_err(trouble).and_then(ok),
            ("GET", ["info"]) => files.info(&path).map_err(trouble).and_then(ok),
            ("GET", ["content"]) => Self::file(files.file(&path).map_err(trouble)?),
            ("GET", ["text"]) => files.text(&path).map_err(trouble).and_then(ok),
            ("PUT", ["text"]) => files.write_text(&req.json()?).map_err(trouble).and_then(ok),
            ("POST", ["make"]) => files.make(&req.json()?).map_err(trouble).and_then(|v| Ok(Out::Json(201, v))),
            ("POST", ["rename"]) => files.rename(&req.json()?).map_err(trouble).and_then(ok),
            ("POST", ["open"]) => files.open(&txt(&req.json()?, "path")).map_err(trouble).and_then(ok),
            ("POST", ["upload"]) => {
                let (name, length) = (req.text("name").to_string(), req.length);
                let mut body = req.body().map_err(|e| file_problem(e.to_string()))?;
                files.receive(&path, &name, &mut body, length).map_err(trouble).and_then(|v| Ok(Out::Json(201, v)))
            }
            ("POST", ["work"]) => files.start(&req.json()?).map_err(trouble).and_then(|v| Ok(Out::Json(202, v))),
            (method, ["work", id, more @ ..]) => {
                let work = files.work(id).ok_or_else(|| missing("work"))?;
                match (method, more) {
                    ("GET", []) => ok(work.public()),
                    ("POST", ["cancel"]) => {
                        work.cancel();
                        ok(json!({"ok": true}))
                    }
                    _ => Err(missing("endpoint")),
                }
            }
            _ => Err(missing("endpoint")),
        }
    }
    fn projects_route(&self, req: &mut Req, rest: &[&str]) -> Reply {
        let all = &self.projects;
        let method = req.method.clone();
        match (method.as_str(), rest) {
            ("GET", []) => ok(all.list(req.text("fresh") == "1")),
            ("POST" | "DELETE", ["folders"]) => all.folder(&txt(&req.json()?, "path"), method == "POST").map_err(trouble).and_then(ok),
            ("GET", [id]) => all.one(id).map_err(trouble).and_then(ok),
            ("POST", [id]) => all.act(id, &req.json()?).map_err(trouble).and_then(ok),
            ("GET", [id, "diff"]) => all.diff(id, req.text("file"), req.text("commit")).map_err(trouble).and_then(ok),
            ("GET", [id, "builds"]) => all.builds(id).map_err(trouble).and_then(ok),
            ("POST", [id, "builds"]) => all.build_act(id, &req.json()?).map_err(trouble).and_then(ok),
            ("GET", [id, "builds", build]) => all.build(id, build).map_err(trouble).and_then(ok),
            ("GET", [id, "builds", build, "log"]) => all.build_log(id, build).map_err(trouble).and_then(ok),
            _ => Err(missing("endpoint")),
        }
    }
    fn terminal_command(&self, body: &J) -> Result<String, ApiError> {
        self.need_terminal()?;
        let line = txt(body, "command");
        if line.is_empty() {
            return Err(bad("command is required"));
        }
        say(&format!("[terminal] {}", cut(&line, 200)));
        Ok(line)
    }
    fn checkup(&self) -> J {
        let checks = checkup(&Facts {
            cards: &self.control.cards(), sample: &self.sampler.latest(), stack: &self.control.selected(), slowdown: &self.speedtest.state()["slowdown"], home_blocked: self.home.blocked(&self.cfg), tailscale: self.home.tailscale_problem(), issues: &self.issues(),
            uptime: os::uptime(), startup: &laptop::startup(), watching: self.cfg.on("watchdog_enabled"), guarded: self.guarded(),
        });
        json!({"t": now(), "checks": checks})
    }

    // -------------------------------------------------------------- backup

    fn export(&self) -> J {
        let dir = &self.places.cfg_dir;
        json!({"kind": "nexai-backup", "version": 1, "exported": stamp("%Y-%m-%dT%H:%M:%S"), "services": load_list(dir, "services").0,
               "commands": load_list(dir, "commands").0, "schedules": self.scheduler.read(), "automations": self.automations.raw()})
    }
    fn import(&self, body: &J) -> Reply {
        const KEYS: [&str; 4] = ["services", "commands", "schedules", "automations"];
        if KEYS.iter().any(|k| *k != "schedules" && body[*k].is_array()) {
            // They carry command lines, so a backup is a command editor.
            self.need_edit()?;
        }
        // All of it is looked at before any of it is written.
        for key in KEYS {
            let good = body[key].is_null() || body[key].as_array().is_some_and(|a| a.iter().all(|i| flag(i, "id")));
            if !good {
                return Err(bad(format!("{key} in this file is damaged")));
            }
        }
        let mut written = Map::new();
        for key in ["services", "commands"] {
            let Some(items) = body[key].as_array() else { continue };
            let path = self.places.cfg_dir.join(format!("{key}.json"));
            if path.is_file() {
                let _ = std::fs::copy(&path, path.with_extension("json.bak")); // one step back
            }
            write_json_pretty(&path, &json!({key: items})).map_err(|e| err(500, "internal", format!("{key}.json was not written: {e}")))?;
            written.insert(key.into(), json!(items.len()));
        }
        if let Some(items) = body["schedules"].as_array() {
            self.scheduler.replace(items.clone());
            written.insert("schedules".into(), json!(items.len()));
        }
        if let Some(items) = body["automations"].as_array() {
            for old in self.automations.raw() {
                self.automations.delete(&txt(&old, "id"));
            }
            let good: Vec<J> = items.iter().filter_map(|i| self.automation_rule(i).ok()).collect();
            written.insert("automations".into(), json!(good.len()));
            for rule in good {
                self.automations.create(rule);
            }
        }
        let parts: Vec<String> = written.iter().map(|(k, n)| format!("{n} {k}")).collect();
        say(&format!("[backup] imported {}", parts.join(", ")));
        let text = if parts.is_empty() { "nothing in the file matched services, commands or schedules".into() } else { format!("backup imported ({})", parts.join(", ")) };
        ok(json!({"ok": true, "written": written, "message": text}))
    }

    // ------------------------------------------------------------- pairing

    fn pair(&self, req: &mut Req) -> Reply {
        let body = req.json()?;
        let key = format!("{}:pin", req.ip);
        let wait = |key: &str| json!({"retry_after": r1(self.brake.blocked(key))});
        match self.pin.check(&txt(&body, "pin")) {
            PinAnswer::Right => {}
            PinAnswer::Locked(s) => return Err(err(429, "conflict", format!("PIN locked, try again in {} s", s as i64 + 1))),
            wrong => {
                let blocked = self.brake.blocked(&key);
                let mut e = if blocked > 0.0 {
                    err(429, "rate_limited", format!("too many wrong PINs, retry in {} s", blocked as i64 + 1))
                } else {
                    self.brake.fail(&key);
                    err(403, "forbidden", if wrong == PinAnswer::Rotated { "wrong PIN, new PIN was printed" } else { "wrong PIN" })
                };
                e.extra = wait(&key);
                return Err(e);
            }
        }
        self.brake.reset(&key);
        let device = cut(&txt(&body, "device"), 80);
        let shown = if device.is_empty() { "unnamed" } else { &device };
        // Never the token: this goes to the log, which every device can read.
        say(&format!("[pair] a new device was paired: {shown}"));
        self.timeline.add("security", &format!("Paired a new device: {shown}"), "warn");
        let token = self.store.issue(&device, &req.ip);
        ok(json!({"token": token, "name": self.cfg.get("device_name"), "port": self.port, "addresses": self.home.complete(&self.cfg, self.addresses.all())}))
    }
    fn is_own_token(&self, token: &str) -> bool {
        let own = self.cfg.text("token");
        !own.is_empty() && same_secret(token, &own)
    }

    // ---------------------------------------------------------------- chat

    fn space(&self, chat: &J) -> Result<Workspace, String> {
        Workspace::new(&self.files, &text_of(chat))
    }
    fn tools(&self, body: &J) -> Result<Option<ChatTools>, ApiError> {
        let wanted = &body["tools"];
        if !flag(wanted, "files") {
            return Ok(None);
        }
        let space = self.space(&body["chat_id"]).map_err(file_problem)?;
        Ok(Some(ChatTools::new(space, self.python.clone(), self.cfg.on("terminal_enabled"), flag(wanted, "always_run"), self.timeline.clone())))
    }
    fn new_job(&self, body: &J) -> Reply {
        let messages = body["messages"].as_array().filter(|m| !m.is_empty()).ok_or_else(|| bad("messages are required"))?;
        let params = if flag(body, "params") { body["params"].clone() } else { json!({}) };
        if !params.is_object() {
            return Err(bad("params must be an object"));
        }
        let model = [txt(body, "model"), self.cfg.text("chat_model")].into_iter().find(|m| !m.is_empty()).unwrap_or_else(|| self.engine.default_model());
        let (messages, pictures) = chatfiles::put_in_pictures(messages, || self.space(&body["chat_id"])).map_err(file_problem)?;
        let job = self.jobs.submit(json!(model), messages, params, self.tools(body)?, pictures);
        Ok(Out::Json(201, json!({"job_id": job.id})))
    }
    /// How many tokens each text has, for the context view.
    fn count(&self, body: &J) -> Reply {
        let texts: Option<Vec<&str>> = body["texts"].as_array().filter(|t| t.len() <= 2000).and_then(|t| t.iter().map(|x| x.as_str()).collect());
        let texts = texts.ok_or_else(|| bad("texts must be a list"))?;
        let hidden = self.tools(body)?.map(|t| format!("{}{}", text_of(&t.messages(&[])[0]["content"]), t.specs())).unwrap_or_default();
        let mut exact = true;
        let mut counts: Vec<i64> = std::iter::once(hidden.as_str()).chain(texts).map(|text| {
            // After one failure the rest is estimated too.
            let n = if exact { self.engine.count(text) } else { None };
            exact &= n.is_some();
            n.unwrap_or((text.len() as i64 * 2 + 6) / 7)
        }).collect();
        let tools = counts.remove(0);
        ok(json!({"tools": tools, "counts": counts, "exact": exact, "limit": self.engine.context_limit()}))
    }
    fn job_route(&self, req: &mut Req, rest: &str) -> Reply {
        let (id, what) = rest.split_once('/').unwrap_or((rest, ""));
        let post = req.method == "POST";
        if what == "answer" && post {
            let body = req.json()?;
            if !self.jobs.answer(id, &txt(&body, "step"), &txt(&body, "answer")) {
                return Err(err(409, "not_waiting", "This script is no longer waiting for an answer."));
            }
            return ok(json!({"ok": true}));
        }
        let job = self.jobs.get(id).ok_or_else(|| err(404, "not_found", "job not found"))?;
        match what {
            "" if !post => ok(job.public(usize::MAX)),
            "stream" if !post => {
                let from = req.number("from", 0, 0, i64::MAX) as usize;
                Ok(Out::Stream(Box::new(move |send: Send| job.stream(from, send))))
            }
            "cancel" => {
                self.jobs.cancel(&job);
                ok(json!({"ok": true}))
            }
            _ => Err(missing("endpoint")),
        }
    }
    fn file_routes(&self, req: &mut Req, path: &str) -> Reply {
        let method = req.method.clone();
        if let Some(what) = path.strip_prefix("/v1/laptop-files") {
            let (folder, inside) = (req.text("folder").to_string(), req.text("path").to_string());
            return match (method.as_str(), what) {
                ("GET", "") => ok(self.folders.public()),
                ("POST" | "DELETE", "") => {
                    let raw = text_of(&req.json()?["path"]);
                    if !self.cfg.on("terminal_enabled") {
                        return Err(err(403, "forbidden", "Set \"terminal_enabled\" to true in bridge/config.json to choose folders from the phone."));
                    }
                    if method == "POST" { self.folders.add(&raw) } else { self.folders.remove(&raw) }.map_err(file_problem).and_then(ok)
                }
                ("GET", "/list") => self.folders.list(&folder, &inside).map_err(file_problem).and_then(ok),
                ("GET", "/content") => Self::file(self.folders.locate(&folder, &inside).map_err(file_problem)?),
                _ => Err(missing("endpoint")),
            };
        }
        let rest = &path["/v1/chat/files/".len()..];
        let (chat, what) = rest.split_once('/').unwrap_or((rest, ""));
        let space = self.space(&json!(chat)).map_err(file_problem)?;
        let name = req.text("path").to_string();
        match (method.as_str(), what) {
            ("GET", "") => ok(json!({"files": space.public()})),
            ("GET", "content") => Self::file(space.locate(&name).map_err(file_problem)?),
            ("GET", "zip") => Self::file(space.zip_all().map_err(file_problem)?),
            ("POST", "") => {
                let length = req.length;
                let mut body = req.body().map_err(|e| file_problem(e.to_string()))?;
                let saved = space.receive(&name, &mut body, length).map_err(file_problem)?;
                let full = space.locate(&saved).map_err(file_problem)?;
                let size = full.metadata().map(|m| m.len()).unwrap_or(0);
                Ok(Out::Json(201, json!({"path": saved, "size": size, "text": chatfiles::read_text(&full)})))
            }
            ("POST", "copy") => {
                let from = self.space(&req.json()?["from"]).map_err(file_problem)?;
                space.copy_from(&from).map_err(file_problem)?;
                ok(json!({"files": space.public()}))
            }
            ("DELETE", "") => {
                if name.is_empty() { space.remove_all() } else { space.remove(&name).map_err(file_problem)? }
                ok(json!({"ok": true}))
            }
            _ => Err(missing("endpoint")),
        }
    }
    fn file(path: PathBuf) -> Reply {
        let kind = chatfiles::content_type(&path.to_string_lossy());
        Ok(Out::File(path, kind))
    }
    /// One line of text in the logs of all services at once.
    fn search_logs(&self, req: &Req) -> Reply {
        let want = req.text("q").trim().to_lowercase();
        // "errors=1" finds all of them, with or without words.
        let errors = req.text("errors") == "1";
        if want.is_empty() && !errors {
            return Err(bad("q is required"));
        }
        let (only, most) = (req.text("service"), req.number("limit", 100, 1, 1000) as usize);
        let own = self.own_log(5000);
        let mut found: Vec<J> = vec![];
        let mut more = false;
        let mut look = |id: &str, name: &str, lines: &mut dyn DoubleEndedIterator<Item = String>| {
            for line in lines.rev().filter(|l| l.to_lowercase().contains(&want) && (!errors || logs::level(l) == Some("bad"))) {
                if found.len() >= most {
                    more = true;
                    return;
                }
                found.push(json!({"service": id, "name": name, "line": cut(&line, 1000)}));
            }
        };
        if only.is_empty() || only == "bridge" {
            look("bridge", "Nex Bridge", &mut list(&own, "lines").iter().map(text_of));
        }
        for (id, name, path) in self.services.logs().into_iter().filter(|l| only.is_empty() || only == l.0) {
            let text = read_tail(&path, 8 << 20).unwrap_or_default();
            look(&id, &name, &mut text.lines().map(str::to_string).collect::<Vec<_>>().into_iter());
        }
        ok(json!({"results": found, "more": more}))
    }

    // -------------------------------------------------------------- routes

    fn authed(self: &Arc<Self>, req: &mut Req) -> Reply {
        let method = req.method.clone();
        let path = req.path.clone();
        let token = req.token.clone().unwrap_or_default();
        let dir = &self.places.cfg_dir;
        // "/v1/<area>/<one>/<two>"
        let rest: Vec<&str> = path.strip_prefix("/v1/").unwrap_or("").split('/').collect();
        // What a device that may only look gets to see: how the laptop is,
        // never what is on it. What is not in this list stays closed, also
        // routes that come later.
        const TO_LOOK_AT: &[&str] = &["status", "system", "bridge", "services", "stack", "model", "usage", "checkup", "updates", "watchdog",
            "access", "live", "events", "speedtest", "power", "keepawake", "processes", "inside"];
        let only_looks = self.store.only_looks(&token);
        let open = || match rest.as_slice() {
            // Logs and titles can hold anything.
            ["services", _, "log"] | ["inside", "windows"] => false,
            [area, ..] => TO_LOOK_AT.contains(area),
            [] => false,
        };
        if only_looks && !(method == "GET" && open()) {
            return Err(err(403, "look_only", "This device may only look. Another one of your devices can change that, in Settings > Security."));
        }
        match (method.as_str(), rest.as_slice()) {
            ("GET", ["status"]) => {
                let mut status = self.status();
                status["rights"] = json!(if only_looks { "look" } else { "all" });
                ok(status)
            }
            ("GET", ["system"]) => ok(self.system()),
            ("GET", ["system", "history"]) => Ok(Out::Text(self.sampler.history(req.number("seconds", 600, 1, 86400) as f64))),
            ("GET", ["system", "stream"]) => {
                let (first, from) = (self.system(), self.live.subscribe());
                Ok(Out::Stream(Box::new(move |send: Send| follow(sse("system", &first), from, send))))
            }
            ("GET", ["live"]) => ok(LIVE.public()),
            ("POST", ["live", id, "stop"]) => {
                if !id.parse().is_ok_and(|id| LIVE.stop(id)) {
                    return Err(missing("running answer"));
                }
                ok(LIVE.public())
            }
            ("GET", ["engines"]) => ok(self.engines.public()),
            ("GET", ["engines", "run"]) => ok(self.engines.state()),
            ("POST", ["engines", "presets"]) => self.engines.save_preset(&req.json()?).map_err(bad).and_then(ok),
            ("DELETE", ["engines", "presets", id]) => self.engines.delete_preset(id).map_err(bad).and_then(ok),
            ("POST", ["engines", "presets", id, "use"]) => self.engines.use_preset(id).map_err(bad).and_then(ok),
            ("POST", ["engines", id, "apply"]) => {
                let body = req.json()?;
                let title = if body["model"].is_string() { "Another model" } else { "Settings of the model" };
                self.engines.apply(id, &body, title).map_err(bad).and_then(ok)
            }
            ("GET", ["access"]) => ok(self.access()),
            ("POST", ["access"]) => {
                let body = req.json()?;
                for (key, name) in [("home", "home_access"), ("tailscale_keep", "tailscale_keep")] {
                    if let Some(on) = body[key].as_bool() {
                        self.cfg.put(name, json!(on));
                    }
                }
                ok(self.access())
            }
            // Windows asks on the laptop's screen, which can take a while.
            ("POST", ["access", "allow"]) => {
                let port = self.cfg.int("home_port", crate::home::PORT) as u16;
                once("allow", move || {
                    crate::home::ask(port);
                });
                Ok(Out::Json(202, self.access()))
            }
            ("POST", ["access", "tailscale"]) => {
                self.home.open(&self.cfg).map_err(|e| err(502, "tailscale", e))?;
                self.addresses.refresh();
                ok(self.access())
            }
            ("GET", ["bridge", "stats"]) => ok(self.stats()),
            ("GET", ["pin"]) if self.is_own_token(&token) => {
                let (pin, left) = self.pin.now();
                ok(json!({"pin": pin, "seconds_left": left as i64}))
            }

            // chat
            ("POST", ["chat", "jobs"]) => self.new_job(&req.json()?),
            ("GET", ["chat", "jobs"]) => ok(json!({"jobs": self.jobs.recent(50)})),
            ("GET" | "POST", ["chat", "jobs", ..]) => self.job_route(req, &path["/v1/chat/jobs/".len()..]),
            ("POST", ["chat", "count"]) => self.count(&req.json()?),
            (_, ["chat", "files", _, ..]) | (_, ["laptop-files", ..]) => self.file_routes(req, &path),
            ("POST", ["chats", "sync"]) => self.chats.sync(&req.json()?).map(Out::Text).map_err(bad),
            ("GET", ["chats", "search"]) => {
                let q = req.text("q").trim();
                if q.is_empty() {
                    return Err(bad("q is required"));
                }
                ok(json!({"results": self.chats.search(q, req.number("limit", 30, 1, 200) as usize)}))
            }
            ("POST", ["app-settings", "sync"]) => ok(self.settings.sync(&req.json()?)),

            ("GET", ["keepawake"]) => ok(self.awake.public()),
            ("POST", ["keepawake"]) => {
                self.awake.enable(flag(&req.json()?, "enabled"));
                ok(self.awake.public())
            }

            // services
            ("GET", ["services"]) => {
                let (mut cards, error) = self.service_cards();
                // Asked every few seconds: only the lines a page shows.
                for c in &mut cards {
                    let tail = list(c, "log_tail");
                    c["log_tail"] = json!(tail[tail.len().saturating_sub(12)..].iter().map(|l| cut(&text_of(l), 300)).collect::<Vec<_>>());
                }
                ok(json!({"services": cards, "config_error": error}))
            }
            ("POST", ["services", id, action @ ("start" | "stop" | "restart")]) => {
                let force = flag(&req.json()?, "stop_conflicts");
                self.service_action(id, action, force)
            }
            ("GET", ["services", id, "log"]) => {
                let lines = req.number("lines", 200, 1, 5000) as usize;
                if *id == "bridge" {
                    return ok(self.own_log(lines));
                }
                self.services.log_lines(id, lines).map_err(|_| missing(&format!("service: {id}"))).and_then(ok)
            }
            ("GET", ["logs", "search"]) => self.search_logs(req),
            ("GET", ["logs"]) => {
                let own = self.own_log(5000);
                let lines: Vec<String> = list(&own, "lines").iter().map(text_of).collect();
                let info = self.places.data.join("bridge.log").metadata().ok();
                let mut first = json!({"id": "bridge", "name": "Nex Bridge", "path": own["log"], "size": info.as_ref().map(|i| i.len()), "modified": info.as_ref().map(chatfiles::modified)});
                logs::summary(&mut first, lines.iter().map(String::as_str));
                let all: Vec<J> = std::iter::once(first).chain(self.services.logs().into_iter().map(|(id, name, path)| logs::about(&id, &name, &path))).collect();
                ok(json!({"logs": all}))
            }
            ("GET", ["report"]) => ok(json!({"text": self.report()})),
            ("POST", ["model", "page"]) => laptop::model_page(laptop::run_tailscale).map_err(|e| err(502, "model_page", e)).and_then(|url| ok(json!({"url": url}))),
            ("GET", ["model", "speed"]) => {
                let log = self.speed_log().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default();
                ok(self.speed.public(req.number("limit", 30, 1, 500) as usize, &log))
            }
            ("GET", ["stack"]) => ok(self.control.state()),
            ("POST", ["stack", what @ ("start" | "stop")]) => {
                req.json()?;
                self.control.everything(*what == "start").map(|v| Out::Json(202, v)).map_err(|e| err(409, "busy", e))
            }
            ("POST", ["stack", "cancel"]) => {
                req.json()?;
                ok(self.control.cancel())
            }
            ("POST", ["stack", "services"]) => self.control.select(&req.json()?).map_err(bad).and_then(ok),

            // commands
            ("GET", ["commands"]) => {
                let (all, error) = shell::load(dir);
                ok(json!({"commands": all, "config_error": error, "commands_editable": self.can_edit()}))
            }
            ("GET", ["commands", "history"]) => ok(json!({"history": *self.history.lck()})),
            ("POST", ["commands", id, "run"]) => {
                let seconds = req.json()?["timeout_s"].clone();
                self.run_command(id, &seconds).and_then(ok)
            }
            ("POST", ["commands"]) => {
                let body = req.json()?;
                self.need_edit()?;
                shell::create(dir, &body).map(|c| Out::Json(201, json!({"command": c}))).map_err(|e| refused("", e))
            }
            ("PUT", ["commands", id]) => {
                let body = req.json()?;
                self.need_edit()?;
                shell::update(dir, id, &body).map_err(|e| refused(id, e)).and_then(|c| ok(json!({"command": c})))
            }
            ("DELETE", ["commands", id]) => {
                self.need_edit()?;
                shell::delete(dir, id).map_err(|e| refused(id, e)).and_then(|_| ok(json!({"ok": true, "removed": id})))
            }
            ("GET", ["schedules"]) => ok(self.scheduler.public()),
            ("POST", ["schedules"]) => self.scheduler.create(&req.json()?).map(|s| Out::Json(201, json!({"schedule": s}))).map_err(bad),
            ("POST", ["schedules", id, "toggle"]) => {
                let on = flag(&req.json()?, "enabled");
                self.scheduler.toggle(id, on).ok_or_else(|| missing(&format!("schedule: {id}"))).and_then(|s| ok(json!({"schedule": s})))
            }
            ("DELETE", ["schedules", id]) if self.scheduler.delete(id) => ok(json!({"ok": true, "removed": id})),
            ("DELETE", ["schedules", id]) => Err(missing(&format!("schedule: {id}"))),

            // automations
            ("GET", ["automations"]) => ok(self.automations.public()),
            ("POST", ["automations"]) => {
                let rule = self.automation_rule(&req.json()?)?;
                Ok(Out::Json(201, json!({"automation": self.automations.create(rule)})))
            }
            ("POST", ["automations", id, "toggle"]) => {
                let on = flag(&req.json()?, "enabled");
                self.automations.change(id, |r| r["enabled"] = json!(on)).ok_or_else(|| missing(&format!("automation: {id}"))).and_then(|r| ok(json!({"automation": r})))
            }
            ("POST", ["automations", id, "run"]) => {
                req.json()?;
                let rule = self.automations.raw().into_iter().find(|r| r["id"] == *id).ok_or_else(|| missing(&format!("automation: {id}")))?;
                let (good, text) = self.carry_out(&rule);
                ok(json!({"ok": good, "message": text}))
            }
            ("DELETE", ["automations", id]) if self.automations.delete(id) => ok(json!({"ok": true, "removed": id})),
            ("DELETE", ["automations", id]) => Err(missing(&format!("automation: {id}"))),

            // terminal
            ("POST", ["terminal"]) => {
                let body = req.json()?;
                let line = self.terminal_command(&body)?;
                ok(shell::run(&line, None, int_of(&body["timeout_s"]).unwrap_or(30).clamp(1, 300), true))
            }
            ("POST", ["terminal", "run"]) => {
                let body = req.json()?;
                let line = self.terminal_command(&body)?;
                let job = self.terminal_jobs.submit(&line, int_of(&body["timeout_s"]).unwrap_or(30).clamp(1, 3600));
                Ok(Out::Json(201, json!({"job_id": job.id, "state": "running"})))
            }
            (_, ["terminal", "run", id, more @ ..]) => {
                let job = self.terminal_jobs.get(id).ok_or_else(|| missing("terminal job"))?;
                let after = req.number("after", 0, 0, i64::MAX) as usize;
                match (method.as_str(), more) {
                    // With wait=1 the answer comes as soon as there is news.
                    ("GET", []) if req.text("wait") == "1" => ok(job.wait_output(after, Duration::from_secs(20))),
                    ("GET", []) => ok(job.output(after)),
                    ("GET", ["stream"]) => Ok(Out::Stream(Box::new(move |send: Send| {
                        let mut after = after;
                        loop {
                            let o = job.wait_output(after, Duration::from_secs(15));
                            let next = o["total"].as_u64().unwrap_or(0) as usize;
                            let over = o["state"] == "done";
                            send(&if over || next > after { sse(if over { "done" } else { "output" }, &o) } else { ": ping\n\n".into() })?;
                            after = next;
                            if over {
                                return Ok(());
                            }
                        }
                    }))),
                    ("POST", ["cancel"]) => {
                        let cancelled = job.cancel();
                        ok(json!({"ok": true, "cancelled": cancelled, "state": job.output(usize::MAX)["state"]}))
                    }
                    _ => Err(missing("endpoint")),
                }
            }

            (_, ["terminals", more @ ..]) => self.terminal_route(req, more),
            // All three can do what the terminal can, so they need the same switch.
            (_, ["files", more @ ..]) => {
                self.need_terminal()?;
                self.files_route(req, more)
            }
            (_, ["projects", more @ ..]) => {
                self.need_terminal()?;
                self.projects_route(req, more)
            }
            (_, ["inside", more @ ..]) => {
                let fault = |e: String| err(502, "inside", e);
                match (method.as_str(), more) {
                    ("GET", ["ports"]) => ok(self.inside.ports()),
                    ("GET", ["windows"]) => ok(windows::public(self.options.fake && !os::WINDOWS)),
                    ("POST", ["windows"]) => {
                        let body = req.json()?;
                        self.need_terminal()?;
                        windows::act(&txt(&body, "id"), &txt(&body, "action"), self.options.fake && !os::WINDOWS).map_err(bad).and_then(ok)
                    }
                    ("POST", ["apps"]) => {
                        let body = req.json()?;
                        self.need_terminal()?;
                        self.inside.launch(&txt(&body, "id")).map_err(bad).and_then(ok)
                    }
                    ("POST", ["display"]) => self.inside.set_display(&req.json()?).map_err(bad).and_then(ok),
                    ("GET", [what]) => self.inside.get(what, req.number("days", 30, 1, 90), req.text("fresh") == "1").ok_or_else(|| missing("endpoint"))?.map_err(fault).and_then(ok),
                    ("POST", ["speed"]) => self.inside.speed().map_err(fault).and_then(ok),
                    ("POST", ["services"]) => {
                        let body = req.json()?;
                        self.need_terminal()?;
                        let (id, action) = (txt(&body, "id"), txt(&body, "action"));
                        say(&format!("[inside] {action} the Windows service {id}"));
                        let done = self.inside.service(&id, &action).map_err(bad)?;
                        let good = done["ok"] == true;
                        self.timeline.add("windows", &format!("You asked to {action} the Windows service {id}{}", if good { "" } else { ", Windows refused" }), if good { "info" } else { "warn" });
                        ok(done)
                    }
                    ("POST", ["startup"]) => {
                        let body = req.json()?;
                        self.need_terminal()?;
                        let (name, on) = (txt(&body, "name"), flag(&body, "on"));
                        say(&format!("[inside] starts by itself: {name} -> {on}"));
                        let done = self.inside.start_by_itself(&txt(&body, "place"), &name, on).map_err(bad)?;
                        if done["ok"] == true {
                            self.timeline.add("windows", &format!("{name} {} with Windows", if on { "starts" } else { "no longer starts" }), "info");
                        }
                        ok(done)
                    }
                    _ => Err(missing("endpoint")),
                }
            }
            ("GET", ["screen"]) => {
                self.need_terminal()?;
                ok(self.screen.public())
            }
            ("GET", ["screen", "frame"]) => {
                self.need_terminal()?;
                let part: Vec<f64> = req.text("part").split(',').filter_map(|n| n.parse().ok()).filter(|n: &f64| n.is_finite()).collect();
                let wish = Wish {
                    screen: req.number("screen", 0, 0, 99) as usize, width: req.number("width", 1280, 200, 3840) as usize, quality: req.number("quality", 55, 10, 95) as u8,
                    part: part.try_into().unwrap_or([0.0, 0.0, 1.0, 1.0]), seen: req.text("seen").into(), who: cut(req.text("who"), 40),
                };
                let p = self.screen.next(&wish).map_err(|e| err(502, "screen", e))?;
                Ok(Out::Picture(p.about.to_string(), p.jpeg))
            }
            ("POST", ["screen", "wake"]) => {
                self.need_terminal()?;
                if !self.screen.wake() {
                    return Err(err(409, "screen", "Windows did not turn the screen on. If the lid is closed, open it."));
                }
                ok(self.screen.public())
            }
            ("POST", ["screen", "input"]) => {
                self.need_terminal()?;
                self.screen.input(&req.json()?).map_err(|e| err(409, "screen", e)).and_then(ok)
            }

            // the laptop
            ("GET", ["power"]) => ok(json!({"system_uptime_s": os::uptime(), "supported": os::WINDOWS, "actions": ["sleep", "restart", "shutdown"], "sleep_note": laptop::sleep_note(), "pending": laptop::pending(), "longest_delay_s": laptop::LONGEST_S})),
            ("POST", ["power"]) => {
                let body = req.json()?;
                let action = txt(&body, "action").to_lowercase();
                let word = match action.as_str() {
                    "sleep" => "Sleep",
                    "restart" => "Restart",
                    "shutdown" => "Shutdown",
                    _ => return Err(bad("action must be sleep, restart or shutdown")),
                };
                let dry = flag(&body, "dry_run");
                let r = laptop::power(&action, int_of(&body["delay_s"]).unwrap_or(0), dry);
                if flag(&r, "ok") && !dry {
                    self.timeline.add("power", &format!("{word} from your phone"), "warn");
                    self.save();
                }
                ok(r)
            }
            ("POST", ["power", "cancel"]) => ok(laptop::power("cancel", 0, flag(&req.json()?, "dry_run"))),
            ("POST", ["quick"]) => {
                let body = req.json()?;
                laptop::quick(&txt(&body, "action"), flag(&body, "dry_run")).map_err(bad).and_then(ok)
            }
            ("POST", ["open"]) => laptop::open_link(&txt(&req.json()?, "url")).map_err(bad).and_then(ok),
            ("GET", ["clipboard"]) => ok(laptop::clipboard()),
            ("POST", ["clipboard"]) => {
                let body = req.json()?;
                let text = body["text"].as_str().filter(|t| !t.is_empty()).ok_or_else(|| bad("text is required"))?;
                ok(laptop::set_clipboard(text))
            }
            ("GET", ["processes"]) => {
                let mut found = self.processes.top(req.number("limit", 15, 1, 50) as usize);
                // Which service it belongs to, itself or through its parents.
                let mut owners: HashMap<i64, String> = self.control.cards().iter().filter_map(|c| Some((int_of(&c["pid"])?, txt(c, "name")))).collect();
                owners.insert(std::process::id() as i64, "NexCore".into());
                for p in found["processes"].as_array_mut().into_iter().flatten() {
                    let above = p.as_object_mut().and_then(|o| o.shift_remove("above")).unwrap_or(J::Null);
                    let own = int_of(&p["pid"]).and_then(|pid| owners.get(&pid));
                    // Everything NexCore started hangs below it; only a real
                    // service says something there.
                    let owner = own.or_else(|| above.as_array().into_iter().flatten().filter_map(int_of).find_map(|pid| owners.get(&pid)).filter(|n| *n != "NexCore"));
                    p["service"] = json!(owner);
                }
                ok(found)
            }
            ("POST", ["processes", "end"]) => {
                let pid = req.json()?["pid"].clone();
                // Ending a watched service from the list is the owner's doing.
                for card in self.control.cards().iter().filter(|c| !pid.is_null() && c["pid"] == pid) {
                    self.watchdog.hold(&txt(card, "id"));
                }
                let r = self.processes.end(&pid);
                if flag(&r, "ok") {
                    self.timeline.add("phone", &format!("You ended process {pid}"), "warn");
                }
                ok(r)
            }

            // what happened
            ("GET", ["events"]) => {
                let from = self.hub.subscribe();
                let short: Vec<J> = self.service_cards().0.iter().map(|c| json!({"id": c["id"], "name": c["name"], "running": c["running"], "pid": c["pid"]})).collect();
                let first = sse("snapshot", &json!({"services": short, "battery": self.sampler.latest()["battery"]}));
                // The other events tell about terminals, commands and files.
                let for_all = |text: &str| ["event: snapshot", "event: service_state", "event: battery", ":"].iter().any(|k| text.starts_with(k));
                Ok(Out::Stream(Box::new(move |send: Send| follow(first, from, &mut |text| if only_looks && !for_all(text) { Ok(()) } else { send(text) }))))
            }
            // files from here to the phone
            ("GET", ["outbox"]) => ok(self.outbox.public()),
            ("POST", ["outbox"]) => {
                self.need_terminal()?;
                let paths: Vec<String> = list(&req.json()?, "paths").iter().map(text_of).collect();
                let names = self.outbox.add(&paths).map_err(|e| err(400, "file", e))?;
                let what = if names.len() == 1 { names[0].clone() } else { format!("{} files", names.len()) };
                self.timeline.add("files", &format!("Sent to the phone: {what}"), "info");
                self.hub.publish("sent", json!({"count": names.len(), "name": what}));
                ok(self.outbox.public())
            }
            ("DELETE", ["outbox", id]) => {
                if self.outbox.remove(id) { ok(self.outbox.public()) } else { Err(missing("file")) }
            }
            ("GET", ["timeline"]) => ok(json!({"events": self.timeline.recent(req.number("limit", 100, 1, 500) as usize)})),
            ("DELETE", ["timeline"]) => {
                self.timeline.clear();
                ok(json!({"ok": true}))
            }
            ("GET", ["usage"]) => ok(self.usage.public(req.number("days", 14, 1, 400) as u64)),
            ("GET", ["checkup"]) => ok(self.checkup()),
            ("GET", ["backup", "export"]) => ok(self.export()),
            ("POST", ["backup", "import"]) => self.import(&req.json()?),

            // speed test, watchdog, push
            ("GET", ["speedtest"]) => ok(self.speedtest.state()),
            ("POST", ["speedtest", "run"]) => {
                let body = req.json()?;
                let tokens = int_of(&body["max_tokens"]).unwrap_or(MAX_TOKENS).clamp(16, 2048);
                let started = self.speedtest.start(txt(&body, "prompt"), tokens, self.metrics_url());
                ok(json!({"ok": started, "running": true, "message": if started { "speed test started — poll /v1/speedtest" } else { "a speed test is already running" }}))
            }
            ("POST", ["speedtest", "daily"]) => {
                let body = req.json()?;
                let at = txt(&body, "at");
                if !at.is_empty() {
                    parse_hhmm(&at).ok_or_else(|| bad("at must be HH:MM (24 h)"))?;
                    self.cfg.set("speedtest_daily_at", json!(at));
                }
                self.cfg.put("speedtest_daily", json!(flag(&body, "enabled")));
                ok(json!({"ok": true, "daily": self.speedtest.state()["daily"]}))
            }
            ("GET", ["watchdog"]) => ok(self.watchdog.settings()),
            ("POST", ["watchdog"]) => ok(self.watchdog.update(&req.json()?)),
            ("GET", ["ntfy"]) => ok(self.ntfy.state()),
            ("POST", ["ntfy"]) => ok(self.ntfy.enable(flag(&req.json()?, "enabled"))),
            ("POST", ["ntfy", "test"]) => {
                req.json()?;
                ok(self.ntfy.test())
            }

            // updates
            ("GET", ["updates"]) => ok(self.updates().state()),
            ("POST", ["updates", "check"]) => {
                req.json()?;
                Ok(Out::Json(202, self.updates().check()))
            }
            ("POST", ["updates", "run"]) => self.updates().run(&req.json()?).map(|v| Out::Json(202, v)).map_err(|(busy, text)| if busy { err(409, "busy", text) } else { bad(text) }),
            ("POST", ["updates", "cancel"]) => {
                req.json()?;
                ok(self.updates().cancel())
            }

            // devices
            ("GET", ["security", "devices"]) => ok(self.store.devices(&token)),
            ("DELETE", ["security", "devices", id]) => {
                let name = self.store.remove(id).ok_or_else(|| missing("paired device"))?;
                ok(json!({"ok": true, "removed": id, "message": format!("removed {}", if name.is_empty() { "the device" } else { &name })}))
            }
            ("POST", ["security", "devices", id]) => {
                let look = match txt(&req.json()?, "rights").as_str() {
                    "look" => true,
                    "all" => false,
                    _ => return Err(bad("rights must be all or look")),
                };
                let name = self.store.set_rights(id, look, &token).map_err(bad)?.ok_or_else(|| missing("paired device"))?;
                self.timeline.add("security", &format!("{name} may {}", if look { "only look" } else { "do everything" }), "warn");
                ok(self.store.devices(&token))
            }
            ("GET", ["security", "log"]) => ok(self.deeds.recent(req.number("limit", 300, 1, 1000) as usize)),
            ("POST", ["security", "rotate"]) => {
                req.json()?;
                let (fresh, removed) = self.store.rotate(&token);
                // The laptop's own token opens the same doors, so it goes too.
                self.cfg.put("token", json!(crate::util::token(32)));
                ok(json!({"ok": true, "token": fresh, "removed": removed, "message": format!("token rotated — {removed} other device(s) were signed out; they pair again with a new PIN, this phone keeps working")}))
            }
            ("POST", ["security", "invite"]) => {
                let body = req.json()?;
                let look = body["rights"] == "look";
                let name = Some(cut(&txt(&body, "name"), 80)).filter(|n| !n.is_empty()).unwrap_or("New device".into());
                let fresh = self.store.issue(&name, "");
                if look {
                    self.store.set_rights(&sha256(fresh.as_bytes()), true, &token).map_err(|e| bad(e))?;
                }
                self.timeline.add("security", &format!("Added a device: {name}"), "warn");
                Ok(Out::Json(201, json!({"token": fresh, "name": self.cfg.get("device_name")})))
            }
            (_, ["models" | "git" | "conversations" | "agent" | "server", ..]) => Err(err(404, "not_found", format!("no such endpoint: {method} {path} (removed in M19)"))),
            _ => Err(err(404, "not_found", format!("no such endpoint: {method} {path}"))),
        }
    }
}
/// The first event, then all that follow, until the phone is gone.
fn follow(first: String, from: Receiver<Arc<str>>, send: Send) -> std::io::Result<()> {
    send(&first)?;
    loop {
        match from.recv_timeout(Duration::from_secs(20)) {
            Ok(text) => send(&text)?,
            Err(RecvTimeoutError::Timeout) => send(": ping\n\n")?,
            Err(RecvTimeoutError::Disconnected) => return Ok(()),
        }
    }
}

/// The same bridge, for devices on the home network.
struct HomeDoor(Front);
impl App for HomeDoor {
    fn answer(&self, req: &mut Req) -> Reply {
        if !self.0 .0.cfg.on("home_access") {
            return Err(err(403, "home_off", "Connecting at home without Tailscale is switched off."));
        }
        self.0.answer(req)
    }
    fn finished(&self, path: &str, took: Duration) {
        self.0.finished(path, took)
    }
}

/// `Arc<Bridge>` in a coat, because some answers go on after the request.
pub struct Front(pub Arc<Bridge>);
impl App for Front {
    fn answer(&self, req: &mut Req) -> Reply {
        let b = &self.0;
        match (req.method.as_str(), req.path.as_str()) {
            (_, "/ping") => return ok(json!({"app": "nex-bridge", "version": VERSION, "name": b.cfg.get("device_name"), "pairing": true})),
            ("GET", "/" | "/panel") => return Ok(Out::Page(include_str!("panel.html"))),
            ("POST", "/v1/pair") => return b.pair(req),
            _ => {}
        }
        let key = format!("{}:token", req.ip);
        let good = req.token.as_deref().is_some_and(|t| b.is_own_token(t) || b.store.check(t));
        if !good {
            let left = b.brake.blocked(&key);
            let mut e = if left > 0.0 {
                err(429, "rate_limited", format!("too many failed attempts, retry in {} s", left as i64 + 1))
            } else {
                err(401, "unauthorized", "missing or wrong token")
            };
            e.extra = json!({"retry_after": if left > 0.0 { r1(left) } else { b.brake.fail(&key) }});
            return Err(e);
        }
        b.brake.reset(&key);
        b.awake.touch();
        let what = deeds::words(&req.method, &req.path);
        let who = || req.token.as_deref().filter(|t| !b.is_own_token(t)).map_or("This laptop".into(), |t| b.store.name(t));
        let note = what.map(|what| (who(), req.ip.clone(), what));
        let reply = b.authed(req);
        if let Some((who, ip, what)) = note {
            b.deeds.add(&who, &ip, &what, reply.is_ok());
        }
        reply
    }
    fn finished(&self, path: &str, took: Duration) {
        let n = &self.0.numbers;
        // Streams stay open for as long as somebody looks at them.
        if path.ends_with("/stream") || matches!(path, "/v1/events" | "/v1/screen/frame") {
            return;
        }
        n.count.fetch_add(1, Ordering::Relaxed);
        n.micros.fetch_add(took.as_micros() as u64, Ordering::Relaxed);
        let mut slow = n.slowest.lck();
        let area: Vec<&str> = path.split('/').take(4).filter(|p| p.len() < 24).collect();
        if slow.len() < 200 || slow.contains_key(&area.join("/")) {
            let e = slow.entry(area.join("/")).or_default();
            e.0 += 1;
            e.1 = e.1.max(took.as_secs_f64() * 1000.0);
        }
    }
}

pub fn run(options: Options, places: Places) -> i32 {
    let cfg = match Cfg::load(&places.config()) {
        Ok(c) => Arc::new(c),
        Err(e) => {
            eprintln!("{}: {e}", places.config().display());
            return 1;
        }
    };
    // The port first: a second copy must not touch any files.
    let port = options.port.unwrap_or_else(|| cfg.int("port", 8765).clamp(1, 65535) as u16);
    let host = Some(cfg.text("bind_host")).filter(|h| !h.is_empty()).unwrap_or("127.0.0.1".into());
    let listener = match crate::http::bind(&host, port) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("port {port} on {host} can't be used: {e}");
            return 1;
        }
    };
    let fake = options.fake;
    let bridge = match Bridge::new(options, places, cfg) {
        Ok(b) => b,
        Err(e) => {
            eprintln!("the data folder can't be used: {e}");
            return 1;
        }
    };
    bridge.start();
    say(&format!("Nex Bridge {VERSION} on port {port} (fake-llm: {})", if fake { "on" } else { "off" }));
    let model = bridge.cfg.text("llamacpp_url").rsplit(':').next().and_then(|p| p.split('/').next()).and_then(|p| p.parse::<u16>().ok()).unwrap_or(8080);
    let gate = bridge.cfg.int("gate_port", live::PORT).clamp(0, 65535) as u16;
    if gate > 0 {
        // Without the patience of the main port: a second copy may hold it.
        once("gate", move || match std::net::TcpListener::bind(("127.0.0.1", gate)) {
            Ok(l) => live::gate(l, model),
            Err(e) => eprintln!("[gate] port {gate} can't be used: {e}"),
        });
    }
    let b = bridge.clone();
    worker("home", move || b.home.work(&b.cfg, Arc::new(HomeDoor(Front(b.clone())))));
    crate::http::serve(listener, Arc::new(Front(bridge)), None);
    eprintln!("the web server ended by itself");
    1
}
