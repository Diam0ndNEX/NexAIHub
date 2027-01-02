//! What you can type: `nexcore up`, `nexcore pin`, `nexcore doctor` ...
//! These replace the PowerShell scripts; the .bat files call them.

use crate::bridge::{self, Options};
use crate::client;
use crate::config::{exe, Cfg, Places};
use crate::guard::{self, Guard};
use crate::laptop;
use crate::os;
use crate::security::latest_pin;
use crate::util::*;
use serde_json::json;
use std::collections::HashSet;
use std::io::Write;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

const HELP: &str = "NexCore, the laptop side

  nexcore up          start the bridge, the model and the Hermes services
  nexcore down        stop them; the bridge keeps running for your phone
  nexcore status      what is running right now
  nexcore pin         address and PIN to connect a phone
  nexcore doctor      check the setup and repair the address for the phone
  nexcore send FILE   send files to your phone (also: right-click > Send to)
  nexcore terminal    is the terminal on? (--on, --off)
  nexcore start       only the bridge, hidden, with its guard
  nexcore stop        stop the bridge
  nexcore restart     restart the bridge
  nexcore token       print the laptop's own token (--new makes a fresh one)
  nexcore version

Options: --port N, --data-dir FOLDER
For the machine: nexcore run (the bridge itself), nexcore guard";

#[derive(Default)]
struct Args {
    command: String,
    port: Option<u16>,
    data_dir: Option<String>,
    fake: bool,
    new: bool,
    on: Option<bool>,
    after: Option<u32>,
    wait: f64,
    files: Vec<String>,
}
fn parse(raw: impl Iterator<Item = String>) -> Result<Args, String> {
    let mut a = Args::default();
    let mut raw = raw.peekable();
    if raw.peek().is_some_and(|f| !f.starts_with("--")) {
        a.command = raw.next().unwrap();
    }
    while let Some(item) = raw.next() {
        if a.command == "send" && !item.starts_with("--") {
            a.files.push(item);
            continue;
        }
        let (name, mut inline) = match item.split_once('=') {
            Some((n, v)) => (n.to_string(), Some(v.to_string())),
            None => (item, None),
        };
        let mut value = || inline.take().or_else(|| raw.next()).ok_or(format!("{name} needs a value"));
        match name.as_str() {
            "--port" => a.port = Some(value()?.parse().ok().filter(|p| *p > 0).ok_or("--port needs a number up to 65535")?),
            "--data-dir" => a.data_dir = Some(value()?),
            "--after" => a.after = Some(value()?.parse().map_err(|_| "--after needs a number")?),
            "--wait" => a.wait = value()?.parse().map_err(|_| "--wait needs a number")?,
            "--fake-llm" => a.fake = true,
            "--new" => a.new = true,
            "--on" => a.on = Some(true),
            "--off" => a.on = Some(false),
            "--help" | "-h" => a.command = "help".into(),
            "--version" => a.command = "version".into(),
            _ => return Err(format!("unknown option {name}")),
        }
    }
    Ok(a)
}

struct Local {
    places: Places,
    port: u16,
    args: Args,
}
impl Local {
    fn config(&self) -> J {
        read_json(&self.places.config()).unwrap_or(J::Null)
    }
    fn call(&self, method: &str, path: &str, seconds: f64) -> Option<(u16, J)> {
        self.call_with(method, path, &json!({}), seconds)
    }
    fn call_with(&self, method: &str, path: &str, what: &J, seconds: f64) -> Option<(u16, J)> {
        let auth = format!("Bearer {}", txt(&self.config(), "token"));
        let text = what.to_string();
        let body = (method == "POST").then_some(text.as_bytes());
        let (status, data) = client::fetch(method, &format!("http://127.0.0.1:{}{path}", self.port), &[("Authorization", &auth), ("Content-Type", "application/json")], body, seconds).ok()?;
        Some((status, parse_json(&data).unwrap_or(J::Null)))
    }
    fn get(&self, path: &str) -> Option<J> {
        self.call("GET", path, 30.0).filter(|a| a.0 == 200).map(|a| a.1)
    }
    /// The version that answers on the port, when it is a Nex Bridge.
    fn ping(&self) -> Option<String> {
        self.call("GET", "/ping", 3.0).filter(|a| a.1["app"] == "nex-bridge").map(|a| txt(&a.1, "version"))
    }
    fn wait_for_ping(&self, seconds: f64) -> bool {
        let end = Instant::now() + Duration::from_secs_f64(seconds);
        while Instant::now() < end {
            if self.ping().is_some() {
                return true;
            }
            sleep(0.1);
        }
        false
    }
    fn bridge_args(&self) -> Vec<String> {
        let mut all = vec![];
        if let Some(p) = self.args.port {
            all.extend(["--port".to_string(), p.to_string()]);
        }
        if let Some(d) = &self.args.data_dir {
            let whole = std::path::absolute(d).map(|p| p.to_string_lossy().into_owned()).unwrap_or(d.clone());
            all.extend(["--data-dir".to_string(), whole]);
        }
        if self.args.fake {
            all.push("--fake-llm".into());
        }
        all
    }
    /// The guard, hidden and on its own. It starts the bridge.
    fn start(&self) -> Result<(), String> {
        if let Some(pid) = self.args.after {
            // Called by a bridge that is about to end.
            for _ in 0..150 {
                if !os::alive(pid) {
                    break;
                }
                sleep(0.1);
            }
        }
        if self.ping().is_some() {
            return Ok(());
        }
        std::fs::create_dir_all(&self.places.data).map_err(|e| e.to_string())?;
        if self.args.data_dir.is_none() {
            write_examples(&self.places.home);
        }
        os::keep_output_private();
        let log = std::fs::File::create(self.places.data.join("guard.err.log")).map_err(|e| e.to_string())?;
        let mut cmd = Command::new(exe());
        cmd.arg("guard").args(self.bridge_args()).current_dir(&self.places.home).stdin(Stdio::null()).stdout(Stdio::null()).stderr(log);
        let mut child = quiet(&mut cmd).spawn().map_err(|e| e.to_string())?;
        let end = Instant::now() + Duration::from_secs(20);
        while Instant::now() < end {
            if self.ping().is_some() {
                return Ok(());
            }
            // "Another guard is there": that one starts it now.
            if matches!(child.try_wait(), Ok(Some(s)) if s.code() != Some(guard::ALREADY)) {
                break;
            }
            sleep(0.05);
        }
        Err(format!("the bridge did not start, see {}", self.places.data.join("bridge.err.log").display()))
    }
    fn stop(&self) -> bool {
        let was = self.ping();
        // Nicely first: it writes its numbers to the disk, and its guard sees
        // that it was on purpose.
        if was.is_some() && self.call("POST", "/v1/services/bridge/stop", 5.0).is_some_and(|a| a.0 == 200) {
            for _ in 0..50 {
                if self.ping().is_none() {
                    sleep(0.5);
                    break;
                }
                sleep(0.1);
            }
        }
        let pids = read_json(&self.places.data.join("guard.pid")).unwrap_or(J::Null);
        let table = os::processes();
        // A number can belong to another program by now: look at its name.
        let ours: HashSet<u32> = table.by_name.iter().filter(|(n, _)| n.starts_with("nexcore")).flat_map(|(_, p)| p.iter().copied()).collect();
        for key in ["guard", "bridge"] {
            if let Some(pid) = pids[key].as_u64().map(|p| p as u32).filter(|p| ours.contains(p) && *p != std::process::id()) {
                os::end_one(pid);
            }
        }
        let _ = std::fs::remove_file(self.places.data.join("guard.pid"));
        if self.ping().is_some() {
            end_python_bridge();
            sleep(0.5);
        }
        was.is_some()
    }
}
/// Up to 4.8 the bridge was a Python program.
fn end_python_bridge() {
    if cfg!(windows) {
        const LINE: &str = "foreach ($n in 'nex_guard\\.py', 'nex_bridge\\.py') { Get-CimInstance Win32_Process -Filter \"Name = 'python.exe' OR Name = 'pythonw.exe'\" | Where-Object { $_.CommandLine -match $n } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } }";
        let _ = capture(Command::new("powershell").args(["-NoProfile", "-Command", LINE]), 30.0);
    }
}

fn mark(mark: &str, colour: u8, text: &str) {
    println!("  \x1b[{colour}m{mark}\x1b[0m {text}");
}
const GREEN: u8 = 32;
const YELLOW: u8 = 33;
const RED: u8 = 31;
const GREY: u8 = 90;

/// Start or stop everything, with progress. The same code as the app's button.
fn everything(l: &Local, start: bool) -> i32 {
    println!("\n  \x1b[33mNexCore\x1b[0m {VERSION}\n");
    match l.ping() {
        Some(v) if v != VERSION => {
            mark("-", YELLOW, &format!("Bridge {v} is running, switching to {VERSION}"));
            l.stop();
        }
        _ => {}
    }
    if let Err(e) = l.start() {
        mark("x", RED, &e);
        return 1;
    }
    let mut stack = l.get("/v1/stack");
    if stack.is_none() {
        // A bridge with another config refuses this token.
        l.stop();
        let _ = l.start();
        stack = l.get("/v1/stack");
    }
    let Some(mut stack) = stack else {
        mark("x", RED, "The bridge is up but did not accept the request.");
        return 1;
    };
    mark("+", GREEN, "Bridge is running");
    if start && os::WINDOWS {
        if os::processes().by_name.contains_key("tailscaled.exe") {
            mark("+", GREEN, "Tailscale is running");
        } else {
            mark("!", YELLOW, "Tailscale's service is off - open Tailscale, or your phone only works at home");
        }
        at_home(l, false);
        send_to_menu(l);
    }
    if !flag(&stack, "running") {
        match l.call("POST", if start { "/v1/stack/start" } else { "/v1/stack/stop" }, 20.0) {
            Some((202, s)) => stack = s,
            other => {
                mark("x", RED, &other.map(|a| txt(&a.1, "message")).unwrap_or("The bridge did not answer.".into()));
                return 1;
            }
        }
    }
    let mut shown = HashSet::new();
    let end = Instant::now() + Duration::from_secs(900);
    loop {
        for s in list(&stack, "steps") {
            let (id, text) = (txt(s, "id"), format!("{}: {}\x1b[K", txt(s, "name"), txt(s, "message")));
            let line = match s["state"].as_str() {
                Some("done") => ("+", GREEN),
                Some("failed") => ("x", RED),
                Some("skipped") => ("-", GREY),
                Some("working") => {
                    print!("\r  . {} {}\x1b[K\r", txt(s, "name"), txt(s, "message"));
                    let _ = std::io::stdout().flush();
                    continue;
                }
                _ => continue,
            };
            if shown.insert(id) {
                mark(line.0, line.1, &text);
            }
        }
        if !flag(&stack, "running") {
            break;
        }
        if Instant::now() > end {
            mark("x", RED, "Gave up waiting.");
            return 1;
        }
        sleep(0.4);
        stack = l.get("/v1/stack").unwrap_or(stack);
    }
    println!();
    if stack["ok"] == false {
        println!("  \x1b[31mNot everything worked. The log of each service is in the app.\x1b[0m");
        return 1;
    }
    println!("  {}", if start { "\x1b[32mEverything is up.\x1b[0m" } else { "Everything is stopped. Your phone can start it again." });
    0
}
/// Explorer's "Send to" calls this, hidden; so what went wrong needs a window.
fn send(l: &Local) -> i32 {
    let files: Vec<String> = l.args.files.iter().filter_map(|f| std::path::absolute(f).ok()).map(|p| p.to_string_lossy().into_owned()).collect();
    let problem = match l.call_with("POST", "/v1/outbox", &json!({"paths": files}), 20.0) {
        Some((200, _)) => {
            println!("Sent. It is in NexCore on your phone, under Now.");
            return 0;
        }
        Some((_, answer)) => txt(&answer, "message"),
        None => "NexCore is not running on this laptop. Double-click Start Everything.bat first.".into(),
    };
    println!("{problem}");
    os::message("NexCore", &problem);
    1
}
/// "My phone (NexCore)" in Explorer's "Send to" menu. Only its own entry, and
/// only when it is missing or belongs to another folder.
fn send_to_menu(l: &Local) {
    let Some(folder) = std::env::var_os("APPDATA").filter(|_| os::WINDOWS).map(|a| Path::new(&a).join(r"Microsoft\Windows\SendTo")).filter(|f| f.is_dir()) else { return };
    let (link, mark) = (folder.join("My phone (NexCore).lnk"), l.places.data.join("send-to"));
    let program = exe().to_string_lossy().into_owned();
    // Deleted by the owner: then it stays away.
    if l.args.data_dir.is_some() || std::fs::read_to_string(&mark).is_ok_and(|m| m == program) {
        return;
    }
    let quoted = |p: &str| format!("'{}'", p.replace('\'', "''"));
    let script = format!("$s = (New-Object -ComObject WScript.Shell).CreateShortcut({}); $s.TargetPath = {}; $s.Arguments = 'send'; $s.WindowStyle = 7; $s.Save()",
                         quoted(&link.to_string_lossy()), quoted(&program));
    if quiet(Command::new("powershell").args(["-NoProfile", "-Command", &script]).stdin(Stdio::null())).status().is_ok_and(|s| s.success()) && link.exists() {
        let _ = std::fs::write(&mark, &program);
    }
}
/// Once, and again with `nexcore doctor`: Windows asks whether phones on the
/// own Wi-Fi may connect.
fn at_home(l: &Local, again: bool) {
    let config = l.config();
    if config["home_access"] == false || std::env::var_os("NEX_NO_ASKING").is_some() {
        return;
    }
    let port = int_of(&config["home_port"]).and_then(|p| u16::try_from(p).ok()).unwrap_or(crate::home::PORT as u16);
    let asked = l.places.data.join("home-asked");
    if crate::home::allowed(port) {
        mark("+", GREEN, "Your phone can connect at home without Tailscale");
    } else if again || !asked.exists() {
        println!("  Windows now asks whether your phone may connect at home, without");
        println!("  Tailscale. That is only for devices on your own network. Click Yes.");
        let _ = std::fs::write(&asked, "");
        if crate::home::ask(port) {
            mark("+", GREEN, "Your phone can connect at home without Tailscale");
        } else {
            mark("-", GREY, "Not allowed. Your phone needs Tailscale at home too. To be asked again: nexcore doctor");
        }
    }
}
fn status(l: &Local) -> i32 {
    let Some(v) = l.ping() else {
        mark("x", RED, "The bridge is not running. Start it with: nexcore start");
        return 1;
    };
    mark("+", GREEN, &format!("Bridge {v} on port {}", l.port));
    let Some(s) = l.get("/v1/services") else {
        mark("x", RED, "It did not accept this laptop's token (another config?).");
        return 1;
    };
    for c in list(&s, "services").iter().skip(1) {
        let state = txt(c, "state");
        let time = c["uptime_s"].as_f64().map(|s| format!(" for {} h {} min", s as u64 / 3600, s as u64 % 3600 / 60)).unwrap_or_default();
        let (m, colour) = match state.as_str() {
            "ready" => ("+", GREEN),
            "stopped" => ("-", GREY),
            "crashed" => ("x", RED),
            _ => (".", YELLOW),
        };
        mark(m, colour, &format!("{}: {state}{time}", txt(c, "name")));
    }
    let y = l.get("/v1/system").unwrap_or(J::Null);
    let n = |v: &J, unit: &str| v.as_f64().map(|n| format!("{n:.0}{unit}")).unwrap_or("?".into());
    if y["ram_available_mb"].is_number() {
        println!("\n  CPU {}, RAM free {}, GPU {} at {}", n(&y["cpu_pct"], "%"), n(&y["ram_available_mb"], " MB"), n(&y["gpu"]["util_pct"], "%"), n(&y["gpu"]["temp_c"], " °C"));
    }
    0
}
const SERVE: u16 = 8443;
fn serve_address() -> Option<String> {
    let text = laptop::run_tailscale(&["serve", "status"]).ok()?;
    regex::Regex::new(&format!(r"https://[^\s:/]+:{SERVE}")).ok()?.find(&text).map(|m| m.as_str().to_string())
}
fn pin(l: &Local) -> i32 {
    if l.ping().is_none() {
        println!("The bridge is NOT running. Start it with: nexcore start");
    }
    let address = Some(txt(&l.config(), "public_url")).filter(|a| !a.is_empty()).or_else(serve_address);
    let found = l.get("/v1/pin").map(|p| (txt(&p, "pin"), p["seconds_left"].as_i64().unwrap_or(0) / 60 + 1))
        .or_else(|| latest_pin(&read_tail(&l.places.data.join("bridge.log"), 1 << 20).ok()?).map(|p| (p, 10)));
    let Some((pin, minutes)) = found else {
        println!("There is no PIN yet.");
        return 1;
    };
    println!("\nAddress : {}\nPIN     : {pin}   (valid for about {minutes} minutes)\n", address.as_deref().unwrap_or("(none yet - run: nexcore doctor)"));
    for a in l.get("/v1/access").iter().flat_map(|a| list(a, "addresses")).filter(|a| a["kind"] == "lan" && a["port"].is_number()) {
        println!("At home, without Tailscale: https://{}:{}\n", txt(a, "host"), a["port"]);
    }
    if let Some((host, port)) = address.as_deref().and_then(|a| a.strip_prefix("https://")).and_then(|a| a.split_once(':')) {
        println!("On the phone: Manual connect -> host {host}, port {port}, HTTPS on, PIN {pin}");
    }
    0
}
fn doctor(l: &Local) -> i32 {
    println!("=== NexCore doctor ===\n\nProgram: {}\nFolder : {}\n", exe().display(), l.places.home.display());
    let config = l.config();
    println!("--- config.json ---");
    match config.as_object() {
        None => println!("(missing or damaged - the bridge makes a new one when it starts)"),
        Some(all) => {
            for (k, v) in all {
                let secret = matches!(k.as_str(), "token" | "ntfy_topic");
                println!("{k:<26} {}", if secret { "***".into() } else { v.to_string() });
            }
        }
    }
    println!("\n--- ports ---");
    let ports = os::listeners();
    for (name, port) in [("bridge", l.port), ("tailscale serve", SERVE), ("model", 8080), ("Hermes dashboard", 9119)] {
        println!("{name:<18} :{port:<6} {}", if ports.contains_key(&port) { "LISTENING" } else { "closed" });
    }
    println!("\n--- tailscale ---");
    let mut address = serve_address();
    match (&address, laptop::tailscale()) {
        (_, None) => println!("Tailscale is not installed or not found."),
        (Some(a), _) => println!("Serve entry on :{SERVE} exists: {a}"),
        (None, Some(_)) => {
            // Only for the owner's own devices; never "funnel".
            println!("Creating the serve entry (tailnet only):");
            match laptop::run_tailscale(&["serve", "--bg", &format!("--https={SERVE}"), &format!("http://127.0.0.1:{}", l.port)]) {
                Ok(_) => address = serve_address(),
                Err(e) => println!("  {e}"),
            }
        }
    }
    if let (Some(a), true, true) = (&address, config.is_object(), txt(&config, "public_url").is_empty()) {
        if let Ok(cfg) = Cfg::load(&l.places.config()) {
            cfg.put("public_url", json!(a));
            println!("public_url was empty -> set to {a}. Restart the bridge to use it: nexcore restart");
        }
    }
    println!("\n--- at home, without Tailscale ---");
    at_home(l, true);
    println!("\n--- bridge ---");
    match l.get("/v1/status") {
        Some(s) => {
            println!("Bridge {} answers. Guarded: {}. Model reachable: {}", txt(&s, "version"), s["guarded"], s["lmstudio"]["reachable"]);
            for issue in list(&s, "issues") {
                println!("  - {}", text_of(issue));
            }
        }
        None if l.ping().is_some() => println!("It runs, but does not accept the token in this config.json."),
        None => println!("It is OFF. Start it with: nexcore start"),
    }
    0
}

pub fn main() -> i32 {
    exe(); // where this program is, before an update renames it
    guard::read_environment();
    let args = match parse(std::env::args().skip(1)) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("{e}\n\n{HELP}");
            return 2;
        }
    };
    let places = Places::new(args.data_dir.as_deref());
    let port = args.port.unwrap_or_else(|| int_of(&read_json(&places.config()).unwrap_or(J::Null)["port"]).and_then(|p| u16::try_from(p).ok()).filter(|p| *p > 0).unwrap_or(8765));
    let command = args.command.clone();
    let l = Local { places, port, args };
    match command.as_str() {
        "run" => bridge::run(Options { port: l.args.port, data_dir: l.args.data_dir, fake: l.args.fake }, l.places),
        "guard" => {
            let mut all = vec!["run".to_string()];
            all.extend(l.bridge_args());
            Guard::new(l.places, l.args.port, all).run(l.args.wait)
        }
        "start" => match l.start() {
            Ok(()) => {
                println!("Nex Bridge {} is running on port {}.", l.ping().unwrap_or_default(), l.port);
                0
            }
            Err(e) => {
                eprintln!("{e}");
                1
            }
        },
        "stop" => {
            println!("{}", if l.stop() { "Nex Bridge is stopped." } else { "Nex Bridge was not running." });
            0
        }
        "restart" => {
            l.stop();
            let good = l.start().is_ok() && l.wait_for_ping(5.0);
            println!("{}", if good { "Nex Bridge is running again." } else { "Nex Bridge did not start." });
            i32::from(!good)
        }
        "up" => everything(&l, true),
        "down" => everything(&l, false),
        "status" => status(&l),
        "pin" => pin(&l),
        "send" => send(&l),
        "doctor" => doctor(&l),
        "token" => match Cfg::load(&l.places.config()) {
            Ok(cfg) => {
                if l.args.new {
                    cfg.put("token", json!(token(32)));
                }
                println!("{}", cfg.text("token"));
                0
            }
            Err(e) => {
                eprintln!("{e}");
                1
            }
        },
        "terminal" => match Cfg::load(&l.places.config()) {
            Ok(cfg) => {
                if let Some(on) = l.args.on.filter(|on| *on != cfg.on("terminal_enabled")) {
                    cfg.put("terminal_enabled", json!(on));
                    if l.ping().is_some() {
                        println!("Restarting the bridge ...");
                        l.call("POST", "/v1/services/bridge/restart", 10.0);
                    }
                }
                println!("The terminal is {}. A paired phone can{} run any command on this laptop.", if cfg.on("terminal_enabled") { "on" } else { "off" }, if cfg.on("terminal_enabled") { "" } else { "not" });
                0
            }
            Err(e) => {
                eprintln!("{e}");
                1
            }
        },
        "version" => {
            println!("{VERSION}");
            0
        }
        "" | "help" => {
            println!("{HELP}");
            0
        }
        other => {
            eprintln!("unknown command {other}\n\n{HELP}");
            2
        }
    }
}
/// For the first start in an empty folder: the examples to edit.
fn write_examples(home: &Path) {
    for (name, text) in [("services.example.json", crate::services::example()), ("commands.example.json", crate::shell::example())] {
        let path = home.join(name);
        if !path.exists() {
            let _ = std::fs::write(path, text);
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn p(line: &str) -> Result<Args, String> {
        parse(line.split_whitespace().map(str::to_string))
    }
    #[test]
    fn arguments() {
        let a = p("run --port=99 --data-dir x --fake-llm").ok().unwrap();
        assert_eq!((a.command.as_str(), a.port, a.data_dir.as_deref(), a.fake), ("run", Some(99), Some("x"), true));
        assert!(p("run --port").is_err() && p("run --port 0").is_err() && p("--what").is_err());
        assert_eq!(p("--version").ok().unwrap().command, "version");
    }
}
