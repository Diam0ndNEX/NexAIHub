//! Small things about the laptop: power, volume, clipboard, processes,
//! addresses, and staying awake.

use crate::config::Cfg;
use crate::os;
use crate::util::*;
use regex::Regex;
use serde_json::json;
use std::collections::HashMap;
use std::process::Command;
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

// ------------------------------------------------------------------- power

/// What "sleep" does on this laptop, in plain words.
pub fn sleep_note() -> String {
    static NOTE: OnceLock<String> = OnceLock::new();
    NOTE.get_or_init(|| {
        let mut parts = vec!["You can't wake the laptop from the phone.".to_string()];
        if os::WINDOWS {
            let can = output("powercfg", &["/a"], 10.0);
            let available = can.split("not available").next().unwrap_or("");
            if available.lines().any(|l| l.trim().eq_ignore_ascii_case("hibernate")) {
                parts.push("Hibernation is also available here: if the laptop comes back fully off, Windows hibernated it instead of sleeping.".into());
            }
            let idle = output("powercfg", &["/query", "SCHEME_CURRENT", "SUB_SLEEP", "HIBERNATEIDLE"], 10.0);
            let after = Regex::new(r"Current AC Power Index:\s*0x([0-9a-fA-F]+)").unwrap().captures(&idle).and_then(|c| u64::from_str_radix(&c[1], 16).ok());
            if let Some(s) = after.filter(|s| *s > 0) {
                parts.push(format!("Windows hibernates after {} minute(s) of sleep.", (s / 60).max(1)));
            }
        }
        parts.join(" ")
    }).clone()
}
/// What waits for its time: (action, when, number of this order).
static PENDING: Mutex<(Option<(String, f64)>, u64)> = Mutex::new((None, 0));
pub const LONGEST_S: i64 = 24 * 3600;
pub fn pending() -> J {
    match &PENDING.lck().0 {
        Some((action, at)) if *at > now() - 5.0 => json!({"action": action, "at": at}),
        _ => J::Null,
    }
}
fn span(seconds: i64) -> String {
    if seconds < 120 { format!("{seconds} s") } else if seconds < 7200 { format!("{} min", seconds / 60) } else { format!("{} h {} min", seconds / 3600, seconds / 60 % 60) }
}
pub fn power(action: &str, delay: i64, dry: bool) -> J {
    let seconds = delay.clamp(0, LONGEST_S);
    let delay = seconds.to_string();
    let line: Vec<&str> = match action {
        "sleep" => vec!["rundll32.exe", "powrprof.dll,SetSuspendState", "0,1,0"],
        "restart" => vec!["shutdown", "/r", "/t", &delay],
        "shutdown" => vec!["shutdown", "/s", "/t", &delay],
        _ => vec!["shutdown", "/a"],
    };
    let mut result = json!({"ok": false, "action": action});
    let mut say = |ok: bool, text: String| {
        result["ok"] = json!(ok);
        result["message"] = json!(text);
    };
    if !os::WINDOWS {
        say(false, "power actions are Windows-only".into());
        return result;
    }
    if dry {
        say(true, "dry run — nothing was executed".into());
        result["dry_run"] = json!(true);
        result["command"] = json!(line.join(" "));
        return result;
    }
    // Whatever was ordered before does not count any more.
    let (before, order) = {
        let mut p = PENDING.lck();
        p.1 += 1;
        (p.0.take(), p.1)
    };
    let plan = || PENDING.lck().0 = Some((action.to_string(), now() + seconds as f64));
    let windows_waits = before.as_ref().is_some_and(|b| b.0 != "sleep" && b.1 > now());
    if windows_waits && action != "cancel" {
        let _ = capture(Command::new("shutdown").arg("/a"), 20.0);
    }
    if action == "sleep" {
        say(true, if seconds > 0 { format!("going to sleep in {}", span(seconds)) } else { format!("going to sleep — {}", sleep_note()) });
        plan();
        // Comes back when the laptop wakes, so not on this thread. The short
        // wait lets the answer get out first.
        once("sleep", move || {
            sleep(0.5 + seconds as f64);
            let mut p = PENDING.lck();
            if p.1 == order {
                p.0 = None;
                drop(p);
                os::suspend();
            }
        });
        return result;
    }
    if action == "cancel" && before.as_ref().is_some_and(|b| b.0 == "sleep") {
        say(true, "it stays awake".into());
        return result;
    }
    match capture(Command::new(line[0]).args(&line[1..]), 20.0) {
        Ok((Some(0), _)) => {
            if action != "cancel" {
                plan();
            }
            say(true, match action {
                "restart" => format!("restarting in {}", span(seconds)),
                "shutdown" => format!("shutting down in {}", span(seconds)),
                _ => "pending restart/shutdown cancelled".into(),
            })
        }
        Ok((code, text)) => {
            let what = if action == "cancel" { "nothing to cancel" } else { "power action failed" };
            say(false, format!("{what} (exit {}) — {}", code.unwrap_or(-1), cut(text.trim(), 200)));
        }
        Err(e) => say(false, format!("could not run the power command: {e}")),
    }
    result
}

// ----------------------------------------------------- lock, volume, clipboard

const QUICK: [(&str, u8); 10] = [("lock", 0), ("ring", 0), ("display_off", 0), ("display_on", 0), ("mute", 0xAD), ("volume_down", 0xAE), ("volume_up", 0xAF), ("next", 0xB0), ("previous", 0xB1), ("play_pause", 0xB3)];
fn blocked() -> Option<J> {
    if !os::WINDOWS {
        return Some(failed("this works on Windows only"));
    }
    (!os::has_desktop()).then(|| failed("The bridge was started before login, so it can't reach the desktop. Log in, then restart the bridge from Start Everything.bat."))
}
pub fn quick(action: &str, dry: bool) -> Result<J, String> {
    let Some((_, key)) = QUICK.iter().find(|q| q.0 == action) else {
        return Err(format!("action must be one of: {}", QUICK.map(|q| q.0).join(", ")));
    };
    if dry {
        return Ok(json!({"ok": true, "action": action, "message": "dry run"}));
    }
    if let Some(mut no) = blocked() {
        no["action"] = json!(action);
        return Ok(no);
    }
    let (ok, text) = match action {
        "lock" if os::lock_screen() => (true, "Locked"),
        "lock" => (false, "Windows refused to lock"),
        // Loud enough to find it under a pile of paper.
        "ring" => {
            os::press(0xAF, 15);
            once("ring", || for _ in 0..6 {
                os::beep(1800, 250);
                os::beep(2400, 250);
                sleep(0.25);
            });
            (true, "It is ringing")
        }
        "display_off" => {
            os::screen_off();
            (true, "Screen off")
        }
        "display_on" if wake_screen() => (true, "Screen on"),
        "display_on" => (false, "Windows did not turn the screen on. If the lid is closed, open it."),
        _ => {
            os::press(*key, if action.starts_with("volume") { 3 } else { 1 });
            (true, "Done")
        }
    };
    Ok(json!({"ok": ok, "action": action, "message": text}))
}
/// Turns the screen on and waits for it. False when it stays dark.
pub fn wake_screen() -> bool {
    if os::screen_is_on() == Some(true) {
        os::keep_screen_on();
        return true;
    }
    for round in 0..3 {
        os::screen_on(round > 0);
        for _ in 0..12 {
            sleep(0.1);
            // Not every Windows tells: then it was tried, and that is that.
            if os::screen_is_on() != Some(false) {
                sleep(0.3); // until something is drawn
                return true;
            }
        }
    }
    false
}
/// Shows a web page in the laptop's own browser.
pub fn open_link(url: &str) -> Result<J, String> {
    let url = url.trim();
    // Only web pages: other addresses can start programs.
    if !(url.starts_with("https://") || url.starts_with("http://")) || url.len() > 2000 || url.contains(|c: char| c.is_whitespace() || c.is_control() || c == '"') {
        return Err("only addresses with http:// or https://".into());
    }
    if let Some(no) = blocked() {
        return Ok(no);
    }
    let done = quiet(Command::new("rundll32.exe").args(["url.dll,FileProtocolHandler", url])).spawn();
    Ok(json!({"ok": done.is_ok(), "message": if done.is_ok() { "Opened on the laptop" } else { "Windows did not open it" }}))
}
const CLIPBOARD: usize = 200_000;
pub fn clipboard() -> J {
    if let Some(mut no) = blocked() {
        no["text"] = json!("");
        return no;
    }
    let text = os::clipboard();
    json!({"ok": text.is_some(), "message": if text.is_some() { "" } else { "could not read the clipboard" },
           "text": cut(&text.unwrap_or_default().replace("\r\n", "\n"), CLIPBOARD)})
}
pub fn set_clipboard(text: &str) -> J {
    if let Some(no) = blocked() {
        return no;
    }
    if text.chars().count() > CLIPBOARD {
        return failed("that text is too long");
    }
    let ok = os::set_clipboard(text);
    json!({"ok": ok, "message": if ok { "Copied to the laptop" } else { "could not set the clipboard" }})
}

// --------------------------------------------------------------- processes

#[derive(Default)]
pub struct Processes {
    before: Mutex<Option<(Instant, HashMap<u32, f64>)>>,
    answer: Mutex<Option<(Instant, J)>>,
}
impl Processes {
    pub fn top(&self, most: usize) -> J {
        // The lock is held while looking, so two screens look once.
        let mut answer = self.answer.lck();
        if answer.as_ref().is_none_or(|a| a.0.elapsed().as_secs_f64() > 3.0) {
            *answer = Some((Instant::now(), self.look()));
        }
        let mut result = answer.as_ref().unwrap().1.clone();
        if let Some(p) = result["processes"].as_array_mut() {
            p.truncate(most);
        }
        result
    }
    fn look(&self) -> J {
        if !os::WINDOWS {
            return json!({"processes": [], "gpu": [], "supported": false});
        }
        let snapshot = || -> HashMap<u32, f64> { os::usage().into_iter().map(|u| (u.pid, u.cpu_s)).collect() };
        // Compared with the last look; the first one needs a short wait.
        let (since, old) = self.before.lck().take().filter(|b| b.0.elapsed().as_secs() < 60).unwrap_or_else(|| {
            let first = (Instant::now(), snapshot());
            sleep(0.5);
            first
        });
        let all = os::usage();
        let span = since.elapsed().as_secs_f64() * std::thread::available_parallelism().map_or(1, |n| n.get()) as f64;
        *self.before.lck() = Some((Instant::now(), all.iter().map(|u| (u.pid, u.cpu_s)).collect()));
        let names: HashMap<u32, &str> = all.iter().map(|u| (u.pid, u.name.as_str())).collect();
        let mb = |b: u64| r1(b as f64 / 1048576.0);
        let mut gpu: Vec<(u32, u64)> = os::gpu_processes().into_iter().filter(|g| g.1 > 20 << 20).collect();
        gpu.sort_by_key(|g| std::cmp::Reverse(g.1));
        let mut gpu: Vec<J> = gpu.iter().take(8).filter_map(|(pid, bytes)| Some(json!({"pid": pid, "name": names.get(pid)?, "vram_mb": mb(*bytes)}))).collect();
        if gpu.is_empty() {
            gpu = parse_gpu(&output("nvidia-smi", &["--query-compute-apps=pid,process_name,used_memory", "--format=csv,noheader,nounits"], 8.0));
        }
        let parents: HashMap<u32, u32> = all.iter().map(|u| (u.pid, u.parent)).collect();
        // The programs that started it, the nearest first.
        let above = |pid: u32| -> Vec<u32> {
            let mut found = vec![];
            let mut at = pid;
            while let Some(p) = parents.get(&at).filter(|p| **p != 0 && !found.contains(*p) && found.len() < 12) {
                found.push(*p);
                at = *p;
            }
            found
        };
        let mut top: Vec<&os::Usage> = all.iter().collect();
        top.sort_by_key(|u| std::cmp::Reverse(u.ram));
        let rows: Vec<J> = top.iter().take(50).map(|u| {
            let used = old.get(&u.pid).map_or(0.0, |b| (u.cpu_s - b).max(0.0));
            json!({"pid": u.pid, "name": cut(&u.name, 80), "ram_mb": mb(u.ram), "cpu_pct": r1(used / span * 100.0),
                   "what": os::command_line(u.pid).and_then(|l| purpose(&u.name, &l)), "above": above(u.pid)})
        }).collect();
        json!({"processes": rows, "gpu": gpu, "supported": true})
    }
    pub fn end(&self, pid: &J) -> J {
        if !os::WINDOWS {
            return failed("ending processes is Windows-only");
        }
        let Some(pid) = int_of(pid) else { return failed("pid must be a number") };
        if pid <= 0 || pid > i32::MAX as i64 {
            return failed("pid out of range");
        }
        if pid == std::process::id() as i64 {
            return failed("that is the bridge itself. Restart it under Laptop > Services instead.");
        }
        let done = capture(Command::new("taskkill").args(["/PID", &pid.to_string(), "/T", "/F"]), 15.0);
        *self.answer.lck() = None;
        let (ok, text) = match done {
            Ok((Some(0), _)) => (true, format!("ended process {pid}")),
            Ok((_, text)) => (false, format!("could not end process {pid}: {}", cut(text.trim(), 200))),
            Err(e) => (false, format!("taskkill failed: {e}")),
        };
        say(&format!("[processes] end pid {pid} -> {}", if ok { "ok" } else { "failed" }));
        json!({"ok": ok, "pid": pid, "message": text})
    }
}
/// What a program that can be anything (Python, Node, a shell) is there for:
/// the script or module and the words after it. Never options, because they
/// can hold a password.
fn purpose(name: &str, line: &str) -> Option<String> {
    let name = name.to_lowercase();
    if !["python", "node", "cmd", "powershell", "pwsh", "bash", "java", "uv", "hermes"].iter().any(|p| name.starts_with(p)) {
        return None;
    }
    let mut words: Vec<String> = vec![String::new()];
    let mut quoted = false;
    for c in line.chars() {
        match c {
            '"' => quoted = !quoted,
            c if c.is_whitespace() && !quoted => words.push(String::new()),
            c => words.last_mut().unwrap().push(c),
        }
    }
    let base = |w: &str| w.rsplit(['/', '\\']).next().unwrap_or("").trim_end_matches(".py").trim_end_matches(".exe").trim_end_matches("-script").to_string();
    let mut rest = words.into_iter().filter(|w| !w.is_empty()).skip(1).peekable();
    let mut found: Vec<String> = vec![];
    while let Some(w) = rest.next() {
        if found.is_empty() {
            if w == "-m" {
                found.push(rest.next()?);
            } else if w == "-c" {
                return Some("a short script".into());
            } else if w.starts_with('-') || (w.starts_with('/') && w.len() < 4) {
                continue;
            } else {
                found.push(base(&w));
            }
        } else if w.starts_with('-') || w.starts_with('/') || w.contains(['=', ':']) || found.len() == 3 {
            break;
        } else {
            found.push(cut(&w, 40));
        }
    }
    Some(cut(&found.join(" "), 80)).filter(|t| !t.is_empty())
}
fn parse_gpu(text: &str) -> Vec<J> {
    text.lines().filter_map(|l| {
        let p: Vec<&str> = l.split(',').map(str::trim).collect();
        let name = p.get(1)?.rsplit(['\\', '/']).next()?;
        Some(json!({"pid": p[0].parse::<u32>().ok()?, "name": cut(name, 80), "vram_mb": p.get(2)?.parse::<f64>().ok()}))
    }).collect()
}

// --------------------------------------------------------------- addresses

/// Looked up in the background: asking Tailscale takes a while.
#[derive(Default)]
pub struct Addresses(Mutex<Vec<J>>);
impl Addresses {
    pub fn refresh(&self) {
        let mut all: Vec<(&str, String)> = vec![];
        // No packet is sent; this only asks which way out there is.
        for target in ["8.8.8.8:80", "10.255.255.255:1"] {
            let ip = std::net::UdpSocket::bind("0.0.0.0:0").and_then(|s| s.connect(target).and_then(|_| s.local_addr())).map(|a| a.ip());
            if let Ok(ip) = ip {
                if !ip.is_loopback() && !ip.is_unspecified() {
                    all.push(("lan", ip.to_string()));
                }
            }
        }
        let exe = tailscale().unwrap_or_else(|| "tailscale".into());
        if let Some(ip) = output(&exe, &["ip", "-4"], 3.0).lines().map(str::trim).find(|l| l.starts_with(|c: char| c.is_ascii_digit())) {
            all.push(("tailscale", ip.into()));
        }
        let status = parse_json(output(&exe, &["status", "--json"], 5.0).as_bytes()).unwrap_or(J::Null);
        let dns = txt(&status["Self"], "DNSName");
        if !dns.is_empty() {
            all.push(("tailscale_dns", dns.trim_end_matches('.').into()));
        }
        let mut seen = std::collections::HashSet::new();
        *self.0.lck() = all.into_iter().filter(|(_, h)| seen.insert(h.clone())).map(|(k, h)| json!({"kind": k, "host": h})).collect();
    }
    pub fn all(&self) -> J {
        json!(*self.0.lck())
    }
}
pub fn tailscale() -> Option<String> {
    let name = if cfg!(windows) { "tailscale.exe" } else { "tailscale" };
    let folders = std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()).collect::<Vec<_>>();
    let fixed = std::env::var_os("ProgramFiles").map(|p| std::path::PathBuf::from(p).join("Tailscale"));
    folders.into_iter().chain(fixed).map(|f| f.join(name)).find(|p| p.is_file()).map(|p| p.to_string_lossy().into_owned())
}
/// Basalt's own web page, for the phone. Tailscale forwards one port of the
/// laptop's Tailscale address to it, so only the owner's devices get in.
pub fn model_page(run: impl Fn(&[&str]) -> Result<String, String>) -> Result<String, String> {
    const PAGE: u16 = 8444;
    const MODEL: u16 = 8080;
    let ip = run(&["ip", "-4"])?.split_whitespace().next().map(str::to_string).ok_or("Tailscale is not connected on the laptop.")?;
    let now = parse_json(run(&["serve", "status", "--json"])?.as_bytes()).unwrap_or(J::Null);
    let entry = &now["TCP"][PAGE.to_string()];
    if entry.is_null() {
        run(&["serve", "--bg", &format!("--tcp={PAGE}"), &format!("tcp://127.0.0.1:{MODEL}")])?;
    } else if !txt(entry, "TCPForward").ends_with(&format!(":{MODEL}")) {
        return Err(format!("Port {PAGE} on the laptop's Tailscale is already used for something else."));
    }
    Ok(format!("http://{ip}:{PAGE}/"))
}
pub fn run_tailscale(args: &[&str]) -> Result<String, String> {
    let exe = tailscale().ok_or("Tailscale is not installed on the laptop.")?;
    match capture(Command::new(exe).args(args), 20.0) {
        Ok((Some(0), text)) => Ok(text),
        Ok((Some(_), text)) => Err(format!("Tailscale: {}", text.trim().lines().next().unwrap_or("it failed"))),
        _ => Err("Tailscale on the laptop did not answer.".into()),
    }
}

// -------------------------------------------------------------- stay awake

struct Awake {
    seen: Option<Instant>,
    job: bool,
    active: bool,
    over: bool,
}
/// Awake while a job runs, or (when switched on) for two minutes after the
/// last request of a phone.
pub struct KeepAwake {
    cfg: Arc<Cfg>,
    state: Mutex<Awake>,
    wake: Condvar,
}
impl KeepAwake {
    pub fn new(cfg: Arc<Cfg>) -> KeepAwake {
        KeepAwake { cfg, state: Mutex::new(Awake { seen: None, job: false, active: false, over: false }), wake: Condvar::new() }
    }
    pub fn touch(&self) {
        let mut s = self.state.lck();
        s.seen = Some(Instant::now());
        if !s.active {
            self.wake.notify_all();
        }
    }
    pub fn job(&self, running: bool) {
        self.state.lck().job = running;
        self.wake.notify_all();
    }
    pub fn enable(&self, on: bool) {
        self.cfg.put("keep_awake_when_connected", json!(on));
        self.wake.notify_all();
    }
    pub fn stop(&self) {
        self.state.lck().over = true;
        self.wake.notify_all();
    }
    fn wanted(&self, s: &Awake) -> bool {
        s.job || (self.cfg.on("keep_awake_when_connected") && s.seen.is_some_and(|t| t.elapsed().as_secs() < 120))
    }
    /// Windows remembers this per thread, so only this one ever says it.
    pub fn work(&self) {
        let mut s = self.state.lck();
        while !s.over {
            let wanted = self.wanted(&s);
            if wanted != s.active {
                s.active = wanted;
                os::stay_awake(wanted);
            }
            s = self.wake.wait_timeout(s, Duration::from_secs(15)).unwrap_or_else(|e| e.into_inner()).0;
        }
        os::stay_awake(false);
    }
    pub fn public(&self) -> J {
        let s = self.state.lck();
        let active = self.wanted(&s);
        json!({"enabled": self.cfg.on("keep_awake_when_connected"), "active": active,
               "reason": if s.job { "job running" } else if active { "client seen recently" } else { "idle" }})
    }
}

// ----------------------------------------------------------------- startup

/// How this copy was started, and whether the task for "before login" exists.
pub fn startup() -> J {
    static TASK: Mutex<Option<(Instant, bool)>> = Mutex::new(None);
    let task = {
        let mut t = TASK.lck();
        if t.is_none_or(|t| t.0.elapsed().as_secs() > 300) {
            let there = os::WINDOWS && matches!(capture(Command::new("schtasks").args(["/Query", "/TN", "NexBridge", "/NH"]), 10.0), Ok((Some(0), _)));
            *t = Some((Instant::now(), there));
        }
        t.unwrap().1
    };
    let mode = std::env::var("NEX_BRIDGE_STARTUP").unwrap_or_default();
    let text = match mode.trim() {
        "scheduled-task" => "starts before login (Windows scheduled task \"NexBridge\")",
        "startup-folder" => "starts after login from the Startup folder - run ops\\install-startup-task.ps1 to start the bridge before login",
        _ if task => "this copy was started outside the scheduled task; the task is installed and starts the bridge before login",
        _ => "starts after login from the Startup folder - run ops\\install-startup-task.ps1 to start the bridge before login",
    };
    json!({"mode": if mode.trim().is_empty() { "unknown" } else { mode.trim() }, "task_installed": task, "description": text})
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    #[test]
    fn what_a_python_is_there_for() {
        assert_eq!(purpose("python", r#""C:\Program Files\Python312\python.exe" "C:\h\Scripts\hermes.exe" dashboard --port 9119"#).as_deref(), Some("hermes dashboard"));
        assert_eq!(purpose("pythonw", "pythonw.exe -m hermes_cli.main gateway run --replace").as_deref(), Some("hermes_cli.main gateway run"));
        assert_eq!(purpose("cmd", "cmd.exe /c \"hermes gateway start\"").as_deref(), Some("hermes gateway start"));
        assert_eq!(purpose("python", "python x.py --token abc secret").as_deref(), Some("x"));
        assert_eq!(purpose("python", "python x.py key=abc").as_deref(), Some("x"));
        assert_eq!(purpose("explorer", "explorer.exe a"), None);
    }
    #[test]
    fn page() {
        let calls = RefCell::new(vec![]);
        let with = |status: &'static str| {
            calls.borrow_mut().clear();
            model_page(|a| {
                calls.borrow_mut().push(a.join(" "));
                Ok(if a[0] == "ip" { "100.1.2.3\n".into() } else if a[1] == "status" { status.into() } else { String::new() })
            })
        };
        assert_eq!(with("{}").unwrap(), "http://100.1.2.3:8444/");
        assert!(calls.borrow().last().unwrap().contains("--tcp=8444 tcp://127.0.0.1:8080"));
        assert!(with(r#"{"TCP": {"8444": {"TCPForward": "127.0.0.1:8080"}}}"#).is_ok());
        assert_eq!(calls.borrow().len(), 2);
        assert!(with(r#"{"TCP": {"8444": {"HTTPS": true}}}"#).is_err());
    }
    #[test]
    fn gpu_list() {
        let g = parse_gpu("12, C:\\AI\\basalt.exe, 7000\n13, x, [N/A]\nnonsense");
        assert_eq!((g.len(), g[0]["name"].as_str(), g[0]["vram_mb"].as_f64()), (2, Some("basalt.exe"), Some(7000.0)));
        assert!(g[1]["vram_mb"].is_null());
    }
    #[test]
    fn awake() {
        let k = KeepAwake::new(Arc::new(Cfg::test(json!({}))));
        assert_eq!(k.public()["active"], false);
        k.touch();
        assert_eq!(k.public()["reason"], "client seen recently");
        k.enable(false);
        assert_eq!(k.public()["active"], false);
        k.job(true);
        assert_eq!(k.public()["reason"], "job running");
    }
}
