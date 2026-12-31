//! The guard: starts the bridge and keeps it running. A second, very small
//! copy of the same program, from before an update, so a broken new version
//! can't break the way back.
//!
//! - starts the bridge, and again after a crash
//! - ends one that runs but has stopped answering, and starts it again
//! - after an update watches the new version, and puts the old program back
//!   when it does not run or does not answer
//!
//! Between the two (keep it compatible: the old guard goes on running with a
//! new bridge): exit code 0 = stopped on purpose, 75 = start me again,
//! anything else is a crash. data/guard.lock is locked while a guard runs.
//! data/update-pending.json {"before": the old program, "after": version} is
//! deleted when the new version is fine. NEX_GUARD=1 and NEX_GUARD_NOTE (JSON:
//! kind, text, detail, commit) are in the environment of the bridge.

use crate::client;
use crate::config::{exe, Places};
use crate::os;
use crate::util::*;
use serde_json::json;
use std::io::{Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

pub const RESTART: i32 = 75;
/// This guard is not needed, another one is there.
pub const ALREADY: i32 = 3;
const NO_ANSWER: &str = "it did not answer";
const LOG_LIMIT: u64 = 4 << 20;

// ------------------------------------------------------- the bridge's side

static STARTED_BY: OnceLock<(bool, J)> = OnceLock::new();
/// Reads what the guard left in the environment and takes it out, so that
/// programs started from here don't think they are guarded too. Called once,
/// before there are other threads.
pub fn read_environment() {
    let guarded = std::env::var("NEX_GUARD").is_ok_and(|v| v == "1");
    let note = std::env::var("NEX_GUARD_NOTE").ok().and_then(|n| serde_json::from_str(&n).ok()).filter(|n| flag(n, "text")).unwrap_or(J::Null);
    let _ = STARTED_BY.set((guarded, note));
    std::env::remove_var("NEX_GUARD");
    std::env::remove_var("NEX_GUARD_NOTE");
}
/// What the guard had to do before this start.
pub fn note() -> J {
    STARTED_BY.get().map(|s| s.1.clone()).unwrap_or(J::Null)
}
/// Will somebody start this bridge again? Asked by the lock too: somebody
/// may have ended the guard since.
pub fn running(data: &Path) -> bool {
    STARTED_BY.get().is_some_and(|s| s.0) && matches!(os::lock_file(&data.join("guard.lock")), Ok(None))
}

// --------------------------------------------------------------- the guard

pub struct Guard {
    program: PathBuf,
    args: Vec<String>,
    port: Option<u16>,
    places: Places,
    note: J,
    err_from: u64,
    times: Times,
}
struct Times {
    waits: [f64; 5], // before the next start after a crash
    calm: f64,       // ran this long: count crashes from zero
    ping_every: f64,
    ping_timeout: f64,
    silent: u32,  // so many pings in a row = it hangs
    trial: f64,   // a new version has to answer by then
    settle: f64,  // and still answer this much later
    poll: f64,
}
const NORMAL: Times = Times { waits: [1.0, 5.0, 15.0, 30.0, 60.0], calm: 600.0, ping_every: 30.0, ping_timeout: 10.0, silent: 6, trial: 90.0, settle: 15.0, poll: 0.25 };
enum End {
    Code(i32),
    Hung,
}
impl Guard {
    /// `args` are those of the bridge.
    pub fn new(places: Places, port: Option<u16>, args: Vec<String>) -> Guard {
        Guard { program: exe(), args, port, places, note: J::Null, err_from: 0, times: NORMAL }
    }
    fn file(&self, name: &str) -> PathBuf {
        self.places.data.join(name)
    }
    fn open_log(&self, name: &str) -> std::io::Result<std::fs::File> {
        let path = self.file(name);
        if path.metadata().is_ok_and(|m| m.len() > LOG_LIMIT) {
            let _ = std::fs::rename(&path, self.file(&format!("{name}.1")));
        }
        std::fs::OpenOptions::new().create(true).append(true).open(path)
    }
    fn log(&self, text: &str) {
        if let Ok(mut f) = self.open_log("guard.log") {
            let _ = writeln!(f, "{} {text}", stamp("%Y-%m-%d %H:%M:%S"));
        }
    }
    /// The last line the bridge wrote before it died.
    fn last_error(&self) -> Option<String> {
        let mut file = std::fs::File::open(self.file("bridge.err.log")).ok()?;
        let size = file.metadata().ok()?.len();
        file.seek(SeekFrom::Start(self.err_from.min(size).max(size.saturating_sub(8192)))).ok()?;
        let mut data = vec![];
        std::io::Read::read_to_end(&mut file, &mut data).ok()?;
        let text = String::from_utf8_lossy(&data).into_owned();
        // The line that says what, not the hint how to see more.
        text.lines().map(str::trim).filter(|l| !l.is_empty() && !l.starts_with("note:")).last().map(|l| cut(l, 200))
    }
    fn spawn(&mut self) -> std::io::Result<Child> {
        let (mut out, mut err) = (self.open_log("bridge.log")?, self.open_log("bridge.err.log")?);
        writeln!(out, "\n--- started {} ---", stamp("%Y-%m-%d %H:%M:%S"))?;
        self.err_from = err.seek(SeekFrom::End(0))?;
        let mut cmd = Command::new(&self.program);
        cmd.args(&self.args).env("NEX_GUARD", "1").env_remove("NEX_GUARD_NOTE").current_dir(&self.places.home).stdin(Stdio::null()).stdout(out).stderr(err);
        if !self.note.is_null() {
            cmd.env("NEX_GUARD_NOTE", self.note.to_string());
        }
        let child = cmd.spawn()?;
        let _ = write_json(&self.file("guard.pid"), &json!({"guard": std::process::id(), "bridge": child.id()}));
        Ok(child)
    }
    fn get(&self, path: &str, seconds: f64) -> bool {
        let config = read_json(&self.places.config()).unwrap_or(J::Null);
        let host = match txt(&config, "bind_host").as_str() {
            "" | "0.0.0.0" | "localhost" => "127.0.0.1".to_string(),
            h => h.to_string(),
        };
        let port = self.port.map(i64::from).or_else(|| int_of(&config["port"])).unwrap_or(8765);
        let auth = format!("Bearer {}", txt(&config, "token"));
        matches!(client::fetch("GET", &format!("http://{host}:{port}{path}"), &[("Authorization", &auth)], None, seconds), Ok((200, _)))
    }
    /// What the app needs first: signing in, status, services.
    fn works(&self) -> bool {
        self.get("/ping", self.times.ping_timeout) && self.get("/v1/status", 30.0) && self.get("/v1/services", 30.0)
    }
    /// Only this one process: Basalt and Hermes are its children and have to
    /// go on running.
    fn end(child: &mut Child) {
        let _ = child.kill();
        let _ = wait_child(child, Duration::from_secs(20), || false);
    }
    fn ended(child: &mut Child) -> Option<i32> {
        child.try_wait().ok().flatten().map(code_of)
    }
    fn watch(&self, child: &mut Child) -> End {
        let t = &self.times;
        let (mut silent, mut answered) = (0, false); // never heard of it: rather don't touch it
        let mut next = Instant::now() + Duration::from_secs_f64(t.ping_every);
        loop {
            if let Some(code) = Self::ended(child) {
                return End::Code(code);
            }
            if Instant::now() >= next {
                if self.get("/ping", t.ping_timeout) {
                    silent = 0;
                    answered = true;
                } else if answered {
                    silent += 1;
                    if silent >= t.silent {
                        if let Some(code) = Self::ended(child) {
                            return End::Code(code);
                        }
                        Self::end(child);
                        return End::Hung;
                    }
                }
                next = Instant::now() + Duration::from_secs_f64(t.ping_every);
            }
            sleep(t.poll);
        }
    }
    /// Watches a new version. None = it is fine, else what is wrong.
    fn trial(&self, child: &mut Child) -> Option<String> {
        let began = Instant::now();
        let mut good: Option<Instant> = None;
        loop {
            match Self::ended(child) {
                Some(0 | RESTART) => return None, // the owner did that, so it answered
                Some(code) => return Some(self.last_error().unwrap_or(format!("it stopped with code {code}"))),
                None => {}
            }
            if self.works() {
                if good.get_or_insert_with(Instant::now).elapsed().as_secs_f64() >= self.times.settle {
                    return None;
                }
            } else {
                good = None;
                if began.elapsed().as_secs_f64() >= self.times.trial {
                    Self::end(child);
                    return Some(NO_ANSWER.into());
                }
            }
            sleep(self.times.poll);
        }
    }
    fn go_back(&mut self, pending: &J, why: &str) {
        let before = PathBuf::from(txt(pending, "before"));
        let failed = self.program.with_file_name(if cfg!(windows) { "nexcore-failed.exe" } else { "nexcore-failed" });
        let result = (|| -> std::io::Result<()> {
            if !before.is_file() {
                return Err(std::io::Error::new(std::io::ErrorKind::NotFound, "the old program is gone"));
            }
            let _ = std::fs::remove_file(&failed);
            rename(&self.program, &failed)?;
            rename(&before, &self.program).inspect_err(|_| {
                let _ = rename(&failed, &self.program);
            })
        })();
        let _ = std::fs::remove_file(self.file("update-pending.json"));
        self.note = match result {
            Ok(()) => {
                self.log(&format!("went back to the version before: {why}"));
                json!({"kind": "rollback", "commit": pending["after"], "detail": why, "text": "The new bridge version did not run properly, so the old one is back."})
            }
            Err(e) => {
                self.log(&format!("could not go back: {e}"));
                json!({"kind": "crash", "text": "The new bridge version does not run properly, and going back failed.", "detail": format!("{why}; {e}")})
            }
        };
    }
    /// Waits, unless somebody asks for the bridge right now.
    fn pause(&self, seconds: f64) {
        let end = Instant::now() + Duration::from_secs_f64(seconds);
        while Instant::now() < end && std::fs::remove_file(self.file("guard.wake")).is_err() {
            sleep(self.times.poll.min(seconds));
        }
    }
    /// `wait` seconds for another guard to go; the exit code.
    pub fn run(&mut self, wait: f64) -> i32 {
        if let Err(e) = std::fs::create_dir_all(&self.places.data) {
            eprintln!("{}: {e}", self.places.data.display());
            return 1;
        }
        let end = Instant::now() + Duration::from_secs_f64(wait);
        let _held = loop {
            match os::lock_file(&self.file("guard.lock")) {
                Ok(Some(file)) => break file,
                _ if Instant::now() < end => sleep(0.2),
                Ok(None) => {
                    let _ = std::fs::write(self.file("guard.wake"), "");
                    return ALREADY;
                }
                Err(e) => {
                    eprintln!("guard.lock: {e}");
                    return 1;
                }
            }
        };
        let _ = std::fs::remove_file(self.file("guard.wake"));
        self.log(&format!("guard {VERSION} started (pid {})", std::process::id()));
        let (mut crashes, mut trial_failed) = (0usize, 0);
        loop {
            let pending = read_json(&self.file("update-pending.json")).filter(|p| flag(p, "after"));
            let began = Instant::now();
            let spawned = self.spawn();
            self.note = J::Null;
            let mut child = match spawned {
                Ok(c) => c,
                Err(e) => {
                    self.log(&format!("the bridge could not be started: {e}"));
                    if let Some(p) = &pending {
                        self.go_back(p, &e.to_string());
                    } else {
                        self.pause(self.times.waits[crashes.min(4)]);
                        crashes += 1;
                    }
                    continue;
                }
            };
            self.log(&format!("bridge started (pid {})", child.id()));
            if let Some(p) = &pending {
                if let Some(why) = self.trial(&mut child) {
                    trial_failed += 1;
                    self.log(&format!("the new version failed: {why}"));
                    // One crash can be bad luck, such as a port still in use.
                    if trial_failed >= 2 || why == NO_ANSWER {
                        self.go_back(p, &why);
                        trial_failed = 0;
                    } else {
                        self.pause(self.times.waits[0]);
                    }
                    continue;
                }
                let _ = std::fs::remove_file(self.file("update-pending.json"));
                self.log("the new version is fine");
            }
            trial_failed = 0;
            let (text, why) = match self.watch(&mut child) {
                End::Code(0) => {
                    self.log("the bridge was stopped, guard ends");
                    let _ = std::fs::remove_file(self.file("guard.pid"));
                    return 0;
                }
                End::Code(RESTART) => {
                    self.log("restart asked for");
                    crashes = 0;
                    continue;
                }
                End::Hung => ("The bridge had stopped answering and was restarted.", String::new()),
                End::Code(code) => ("The bridge crashed and was restarted.", self.last_error().unwrap_or(format!("code {code}"))),
            };
            if began.elapsed().as_secs_f64() >= self.times.calm {
                crashes = 0;
            }
            let wait = self.times.waits[crashes.min(4)];
            crashes += 1;
            self.log(&format!("{text} {why} Next start in {wait} s."));
            self.note = json!({"kind": "crash", "text": text, "detail": why});
            self.pause(wait);
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    const FAST: Times = Times { waits: [0.05; 5], calm: 600.0, ping_every: 0.1, ping_timeout: 0.5, silent: 3, trial: 3.0, settle: 0.2, poll: 0.02 };
    /// A bridge as a script; $N counts its starts.
    fn setup(script: &str) -> (Guard, PathBuf) {
        let dir = std::env::temp_dir().join(format!("nex-guard-{}", hex(&random(6))));
        std::fs::create_dir_all(&dir).unwrap();
        let places = Places { home: dir.clone(), data: dir.clone(), cfg_dir: dir.clone() };
        let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        write(&dir, "nexcore", script);
        std::fs::write(dir.join("serve.py"), r#"import http.server, sys, os, threading, time
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if os.path.exists("quiet"): time.sleep(60)
        self.send_response(200); self.send_header("Content-Length", "2"); self.end_headers(); self.wfile.write(b"{}")
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H)
threading.Thread(target=s.serve_forever, daemon=True).start()
time.sleep(float(sys.argv[2])); os._exit(int(sys.argv[3]))
"#).unwrap();
        let guard = Guard { program: dir.join("nexcore"), args: vec![port.to_string()], port: Some(port), places, note: J::Null, err_from: 0, times: FAST };
        (guard, dir)
    }
    fn write(dir: &Path, name: &str, script: &str) {
        let path = dir.join(name);
        std::fs::write(&path, format!("#!/bin/sh\necho \"$NEX_GUARD_NOTE\" >> notes\necho x >> starts\nN=$(wc -l < starts)\n{script}\n")).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    fn read(dir: &Path, name: &str) -> String {
        std::fs::read_to_string(dir.join(name)).unwrap_or_default()
    }
    #[test]
    fn crash_restart_stop() {
        let (mut g, dir) = setup("case $N in 1) echo 'boom at line 5' >&2; exit 9;; 2) exit 75;; *) exit 0;; esac");
        assert_eq!(g.run(0.0), 0);
        assert_eq!(read(&dir, "starts").lines().count(), 3);
        let notes = read(&dir, "notes");
        assert!(notes.lines().nth(1).unwrap().contains("boom at line 5") && notes.lines().nth(2) == Some(""), "{notes}");
        assert_eq!(read(&dir, "bridge.log").matches("--- started").count(), 3);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn only_one_guard() {
        let (mut g, dir) = setup("exit 0");
        let held = os::lock_file(&dir.join("guard.lock")).unwrap();
        assert_eq!(g.run(0.0), ALREADY);
        assert!(dir.join("guard.wake").exists());
        let d = dir.clone();
        std::thread::spawn(move || { sleep(0.5); drop(held); let _ = d; });
        assert_eq!(g.run(5.0), 0, "waits for the other one to go");
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn a_hanging_bridge_is_restarted() {
        let (mut g, dir) = setup("[ $N = 1 ] || exit 0\nexec python3 serve.py $1 30 1");
        let d = dir.clone();
        std::thread::spawn(move || { sleep(1.5); std::fs::write(d.join("quiet"), "").unwrap(); });
        assert_eq!(g.run(0.0), 0);
        assert!(read(&dir, "notes").contains("stopped answering"));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn a_good_update_stays() {
        let (mut g, dir) = setup("exec python3 serve.py $1 1.5 0");
        write(&dir, "old", "exit 0");
        write_json(&dir.join("update-pending.json"), &json!({"before": dir.join("old"), "after": "9"})).unwrap();
        assert_eq!(g.run(0.0), 0);
        assert!(!dir.join("update-pending.json").exists() && read(&dir, "guard.log").contains("is fine"));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn a_broken_update_goes_back() {
        for script in ["echo 'wrong version' >&2; exit 1", "sleep 30"] {
            let (mut g, dir) = setup(script);
            write(&dir, "old", "exit 0");
            write_json(&dir.join("update-pending.json"), &json!({"before": dir.join("old"), "after": "9"})).unwrap();
            assert_eq!(g.run(0.0), 0);
            assert!(read(&dir, "nexcore").contains("exit 0") && read(&dir, "nexcore-failed").contains(script));
            let note: J = serde_json::from_str(read(&dir, "notes").lines().last().unwrap()).unwrap();
            assert_eq!((note["kind"].as_str(), note["commit"].as_str()), (Some("rollback"), Some("9")));
            std::fs::remove_dir_all(dir).unwrap();
        }
    }
}
