//! The terminals: real consoles that live on the laptop. The phone only looks
//! at them, so a command goes on when the app is closed, and every device sees
//! the same ones.
//!
//! What a console prints is kept as it came. The app draws it; here only the
//! signs in it that tell something about the state are read (folder, title,
//! where a command begins and ends, progress, the bell).

use crate::pty::{Pty, Start};
use crate::util::*;
use base64::Engine as _;
use serde_json::json;
use std::collections::VecDeque;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{sync_channel, SyncSender};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

pub const MOST: usize = 16;
const KEEP: usize = 1_000_000;
const CUT_AT: usize = 1_500_000;

/// PowerShell tells where the prompt and the command are, the way Windows
/// Terminal and VS Code ask for it. The owner's own prompt and profile stay.
/// No double quotes in here: it is one argument on a command line.
const POWERSHELL: &str = "[Console]::OutputEncoding=[Text.Encoding]::UTF8;\
$global:__nx=@{p=$function:prompt;r=$function:PSConsoleHostReadLine;e=[string][char]27;b=[string][char]7};\
function global:prompt{$k=$?;$c=$global:LASTEXITCODE;$n=$global:__nx;$x=if($k){0}elseif($c){$c}else{1};\
$s=$n.e+']133;D;'+$x+$n.b+$n.e+']9;9;'+$pwd.ProviderPath+$n.b+$n.e+']133;A'+$n.b+(& $n.p)+$n.e+']133;B'+$n.b;$global:LASTEXITCODE=$c;$s};\
if($global:__nx.r){function global:PSConsoleHostReadLine{$l=& $global:__nx.r;$n=$global:__nx;\
[Console]::Write($n.e+']633;E;'+[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$l))+$n.b+$n.e+']133;C'+$n.b);$l}}";
const BASH_PROMPT: &str = r#"printf '\033]133;D;%s\007\033]7;file://%s%s\007\033]133;A\007' "$?" "$HOSTNAME" "$PWD""#;

pub struct Shell {
    pub id: &'static str,
    pub name: String,
    line: String,
    env: Vec<(String, String)>,
}
fn on_path(name: &str) -> Option<PathBuf> {
    std::env::split_paths(&std::env::var_os("PATH")?).map(|p| p.join(name)).find(|p| p.is_file())
}
/// Everything on this laptop one can work in, the best first.
pub fn shells() -> &'static [Shell] {
    static FOUND: OnceLock<Vec<Shell>> = OnceLock::new();
    FOUND.get_or_init(|| {
        let mut all = vec![];
        let mut add = |id, name: &str, line: String, env: &[(&str, &str)]| {
            all.push(Shell { id, name: name.into(), line, env: env.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect() });
        };
        let bash = [("PROMPT_COMMAND", BASH_PROMPT), ("PS0", "\x1b]133;C\x07")];
        if cfg!(windows) {
            let programs = PathBuf::from(std::env::var_os("ProgramFiles").unwrap_or("C:\\Program Files".into()));
            let modern = on_path("pwsh.exe").or_else(|| Some(programs.join("PowerShell\\7\\pwsh.exe")).filter(|p| p.is_file()));
            if let Some(p) = &modern {
                add("pwsh", "PowerShell 7", format!("\"{}\" -NoLogo -NoExit -Command \"{POWERSHELL}\"", p.display()), &[]);
            }
            add("powershell", if modern.is_some() { "Windows PowerShell" } else { "PowerShell" }, format!("powershell.exe -NoLogo -NoExit -Command \"{POWERSHELL}\""), &[]);
            add("cmd", "Command Prompt", "cmd.exe".into(), &[("PROMPT", "$E]133;D$E\\$E]9;9;$P$E\\$E]133;A$E\\$P$G$E]133;B$E\\")]);
            let git = on_path("git.exe").and_then(|g| Some(g.parent()?.parent()?.join("bin\\bash.exe"))).into_iter().chain([programs.join("Git\\bin\\bash.exe")]).find(|p| p.is_file());
            if let Some(p) = git {
                add("gitbash", "Git Bash", format!("\"{}\" --login -i", p.display()), &bash);
            }
            // wsl.exe is always there; it only counts with a Linux in it.
            if on_path("wsl.exe").is_some() && !output("wsl.exe", &["-l", "-q"], 5.0).replace('\0', "").trim().is_empty() {
                add("wsl", "Linux (WSL)", "wsl.exe ~".into(), &[bash[0], bash[1], ("WSLENV", "PROMPT_COMMAND:PS0")]);
            }
        } else {
            if let Some(p) = on_path("bash") {
                add("bash", "bash", format!("{} -i", p.display()), &bash);
            }
            add("sh", "sh", "/bin/sh -i".into(), &[]);
        }
        let more: [(&'static str, &str); 3] = [("python", "Python"), ("node", "Node.js"), ("hermes", "Hermes")];
        for (id, name) in more {
            let there = if cfg!(windows) { [".exe", ".cmd", ".bat"].iter().find_map(|e| on_path(&format!("{id}{e}"))) } else { on_path(if id == "python" { "python3" } else { id }) };
            // Windows puts a "python.exe" that only opens the Store.
            if let Some(p) = there.filter(|p| !p.to_string_lossy().contains("WindowsApps")) {
                let script = p.extension().is_some_and(|e| e != "exe") && cfg!(windows);
                add(id, name, if script { format!("cmd.exe /c \"{}\"", p.display()) } else if cfg!(windows) { format!("\"{}\"", p.display()) } else { p.display().to_string() }, &[]);
            }
        }
        all
    })
}

/// The state that the escape codes in the output tell.
#[derive(Default)]
struct Reader {
    title: String,
    cwd: String,
    command: String,
    next: String, // the command line that is about to start
    running: Option<Instant>,
    ran: Option<(String, i32, f64)>, // command, exit code, seconds
    count: u64,
    progress: Option<(u8, u8)>, // state, percent
    bells: u64,
    marks: bool,
    asks: Vec<&'static str>, // answers a program waits for
    held: Vec<u8>,           // an escape code that is not complete yet
}
impl Reader {
    /// True when something changed that the list shows.
    fn feed(&mut self, text: &str) -> bool {
        let mut data = std::mem::take(&mut self.held);
        data.extend_from_slice(text.as_bytes());
        let mut changed = false;
        let mut i = 0;
        while let Some(at) = data[i..].iter().position(|b| *b == 0x1b || *b == 7) {
            i += at;
            if data[i] == 7 {
                self.bells += 1;
                changed = true;
                i += 1;
                continue;
            }
            let rest = &data[i..];
            let length = match rest.get(1) {
                None => None,
                Some(b']') => rest.iter().enumerate().skip(2).find_map(|(n, b)| match b {
                    7 => Some((n, n + 1)),
                    0x1b if rest.get(n + 1).is_some() => Some((n, if rest[n + 1] == b'\\' { n + 2 } else { n })),
                    _ => None,
                }).map(|(end, next)| {
                    let body = String::from_utf8_lossy(&rest[2..end]).into_owned();
                    changed |= self.osc(&body);
                    next.max(2)
                }),
                Some(b'[') => rest.iter().skip(2).position(|b| (0x40..=0x7e).contains(b)).map(|n| {
                    match &rest[2..n + 3] {
                        // "Who are you" and "are you there": it would wait.
                        b"c" | b"0c" => self.asks.push("\x1b[?61;6;7;22;23;24;28;32;42c"),
                        b">c" | b">0c" => self.asks.push("\x1b[>0;10;1c"),
                        b"5n" => self.asks.push("\x1b[0n"),
                        _ => {}
                    }
                    n + 3
                }),
                Some(_) => Some(2),
            };
            match length {
                Some(n) => i += n,
                // Never ends: it was no escape code after all.
                None if rest.len() > 100_000 => i += 1,
                None => {
                    self.held = rest.to_vec();
                    return changed;
                }
            }
        }
        changed
    }
    fn osc(&mut self, body: &str) -> bool {
        let (code, rest) = body.split_once(';').unwrap_or((body, ""));
        match code {
            "0" | "2" => self.title = cut(rest, 200),
            "7" => {
                let path = rest.strip_prefix("file://").map(|r| r.find('/').map_or("", |n| &r[n..])).unwrap_or(rest);
                // Git Bash says /c/Users for C:\Users.
                let b = path.as_bytes();
                self.cwd = if cfg!(windows) && b.len() > 1 && b[1].is_ascii_alphabetic() && b.get(2).is_none_or(|c| *c == b'/') {
                    format!("{}:{}", (b[1] as char).to_ascii_uppercase(), if b.len() > 2 { path[2..].replace('/', "\\") } else { "\\".into() })
                } else {
                    path.into()
                };
            }
            "9" => match rest.split_once(';') {
                Some(("9", folder)) => self.cwd = folder.trim_matches('"').into(),
                Some(("4", p)) => {
                    let mut p = p.split(';').map(|n| n.parse::<u8>().unwrap_or(0));
                    self.progress = Some((p.next().unwrap_or(0), p.next().unwrap_or(0).min(100))).filter(|p| p.0 > 0);
                }
                _ => return false,
            },
            "633" => {
                let Some(line) = rest.strip_prefix("E;") else { return false };
                self.next = base64::engine::general_purpose::STANDARD.decode(line).map(|b| cut(String::from_utf8_lossy(&b).trim(), 500)).unwrap_or_default();
                return false;
            }
            "133" => match rest.as_bytes().first() {
                Some(b'C') => {
                    self.command = std::mem::take(&mut self.next);
                    self.running = Some(Instant::now());
                    self.marks = true;
                }
                Some(b'D') => {
                    self.progress = None;
                    let Some(began) = self.running.take() else { return false };
                    let code = rest.split(';').nth(1).and_then(|c| c.parse().ok()).unwrap_or(0);
                    self.ran = Some((std::mem::take(&mut self.command), code, r1(began.elapsed().as_secs_f64())));
                    self.count += 1;
                }
                _ => return false,
            },
            _ => return false,
        }
        true
    }
}
/// Written into the output with every change of the size: positions in what
/// follows only make sense in a window of that size.
fn size_mark((cols, rows): (u16, u16)) -> String {
    format!("\x1b]7700;{cols};{rows}\x07")
}
/// The size and the settings a program switched on ("\x1b[?1049h") that are still on after
/// `text`: they have to come first when the beginning was thrown away.
fn modes(before: &str, text: &str) -> String {
    static SWITCH: OnceLock<regex::Regex> = OnceLock::new();
    let switch = SWITCH.get_or_init(|| regex::Regex::new("\x1b\\[\\?([0-9;]+)([hl])").unwrap());
    static SIZE: OnceLock<regex::Regex> = OnceLock::new();
    let size = SIZE.get_or_init(|| regex::Regex::new("\x1b\\]7700;[0-9;]+\x07").unwrap());
    let size = size.find_iter(text).last().or(size.find_iter(before).last()).map_or("", |m| m.as_str());
    let mut on: Vec<String> = vec![];
    for c in switch.captures_iter(before).chain(switch.captures_iter(text)) {
        for mode in c[1].split(';') {
            on.retain(|m| m != mode);
            // These two are on by themselves.
            if (&c[2] == "h") != matches!(mode, "7" | "25") {
                on.push(mode.into());
            }
        }
    }
    size.to_string() + &on.iter().map(|m| format!("\x1b[?{m}{}", if matches!(m.as_str(), "7" | "25") { 'l' } else { 'h' })).collect::<String>()
}

struct State {
    name: String,
    color: String,
    text: String,
    first: u64, // how much was thrown away before `text`
    modes: String,
    read: Reader,
    version: u64,
    exit: Option<i32>,
    size: (u16, u16),
    last: f64,
    waiting: Option<String>, // to be typed once the shell is ready
    notify: bool,
}
impl State {
    fn end(&self) -> u64 {
        self.first + self.text.len() as u64
    }
}
pub struct Terminal {
    pub id: String,
    shell: &'static Shell,
    folder: String,
    created: f64,
    pty: Pty,
    to: SyncSender<Vec<u8>>,
    state: Mutex<State>,
    news: Condvar,
    watching: AtomicUsize,
    closed: AtomicBool,
}
pub enum Part {
    /// Start over: (what to set first, from here on).
    Reset(String, u64),
    Text(String, u64),
    State(J),
}
impl Terminal {
    fn public(&self, s: &State) -> J {
        let r = &s.read;
        json!({"id": self.id, "name": s.name, "color": s.color, "shell": self.shell.id, "shell_name": self.shell.name, "title": r.title,
               "cwd": if r.cwd.is_empty() { &self.folder } else { &r.cwd }, "running": s.exit.is_none(), "exit_code": s.exit, "created": self.created,
               "last_output": s.last, "cols": s.size.0, "rows": s.size.1, "end": s.end(), "busy": r.running.is_some(), "marks": r.marks,
               "command": r.running.map(|_| &r.command), "command_s": r.running.map(|t| r1(t.elapsed().as_secs_f64())),
               "last_command": r.ran.as_ref().map(|(line, code, seconds)| json!({"command": line, "exit_code": code, "seconds": seconds})),
               "commands": r.count, "progress": r.progress.map(|(state, percent)| json!({"state": state, "percent": percent})),
               "bells": r.bells, "notify": s.notify, "watching": self.watching.load(Ordering::Relaxed), "pid": self.pty.pid})
    }
    pub fn info(&self) -> J {
        self.public(&self.state.lck())
    }
    pub fn type_in(&self, text: &str) -> Result<(), String> {
        if self.state.lck().exit.is_some() {
            return Err("this terminal has ended".into());
        }
        // A program that does not read must not block us.
        self.to.try_send(text.as_bytes().to_vec()).map_err(|_| "the program does not take any input right now".to_string())
    }
    pub fn resize(&self, cols: i64, rows: i64) {
        let size = (cols.clamp(10, 500) as u16, rows.clamp(3, 300) as u16);
        let mut s = self.state.lck();
        if s.size != size && s.exit.is_none() {
            s.size = size;
            s.text += &size_mark(size);
            s.version += 1;
            self.pty.resize(size.0, size.1);
            self.news.notify_all();
        }
    }
    pub fn change(&self, body: &J) {
        let mut s = self.state.lck();
        if body["name"].is_string() {
            s.name = cut(txt(body, "name").trim(), 60);
        }
        if body["color"].is_string() {
            s.color = cut(&txt(body, "color"), 20);
        }
        if body["notify"].is_boolean() {
            s.notify = flag(body, "notify");
        }
        s.version += 1;
        self.news.notify_all();
    }
    /// Throws away what was printed so far.
    pub fn clear(&self) {
        let mut s = self.state.lck();
        s.modes = modes(&s.modes, &s.text);
        s.first = s.end() + 1;
        s.text.clear();
        s.version += 1;
        self.news.notify_all();
    }
    /// What is new since (`from`, `version`); waits for it up to `limit`.
    pub fn next(&self, from: &mut u64, version: &mut u64, limit: Duration) -> Vec<Part> {
        let state = self.state.lck();
        let quiet = |s: &mut State| s.end() == *from && s.version == *version && !self.closed.load(Ordering::Relaxed);
        let (s, _) = self.news.wait_timeout_while(state, limit, |s| quiet(s)).unwrap_or_else(|e| e.into_inner());
        let mut parts = vec![];
        if *from < s.first || *from > s.end() {
            *from = s.first;
            parts.push(Part::Reset(s.modes.clone(), s.first));
        }
        if s.end() > *from {
            let mut start = (*from - s.first) as usize;
            while !s.text.is_char_boundary(start) {
                start += 1;
            }
            let mut stop = (start + 128 * 1024).min(s.text.len());
            while !s.text.is_char_boundary(stop) {
                stop += 1;
            }
            *from = s.first + stop as u64;
            parts.push(Part::Text(s.text[start..stop].to_string(), *from));
        }
        if s.version != *version {
            *version = s.version;
            parts.push(Part::State(self.public(&s)));
        }
        parts
    }
    /// A path as one would write it in this terminal.
    pub fn place(&self, path: &str) -> PathBuf {
        let cwd = txt(&self.info(), "cwd");
        let path = path.trim().trim_matches(['"', '\'']);
        match path.strip_prefix('~').filter(|r| r.is_empty() || r.starts_with(['/', '\\'])) {
            Some(rest) => crate::chatfiles::user_folder().join(rest.trim_start_matches(['/', '\\'])),
            None => Path::new(&cwd).join(path),
        }
    }
    pub fn over(&self, from: u64) -> bool {
        let s = self.state.lck();
        self.closed.load(Ordering::Relaxed) || (s.exit.is_some() && from >= s.end())
    }
    pub fn watch(self: &Arc<Self>) -> Watching {
        self.watching.fetch_add(1, Ordering::Relaxed);
        Watching(self.clone())
    }
    fn close(&self) {
        self.closed.store(true, Ordering::Relaxed);
        self.pty.close();
        self.news.notify_all();
    }
    fn add(&self, text: &str) -> (bool, Vec<&'static str>, Option<String>) {
        let mut s = self.state.lck();
        s.text += text;
        s.last = now();
        let count = s.read.count;
        if s.read.feed(text) {
            s.version += 1;
        }
        if s.text.len() > CUT_AT {
            let mut at = s.text.len() - KEEP;
            at += s.text.as_bytes()[at..].iter().position(|b| *b == b'\n').map_or(0, |n| n + 1);
            while !s.text.is_char_boundary(at) {
                at += 1;
            }
            s.modes = modes(&s.modes, &s.text[..at]);
            s.text.drain(..at);
            s.first += at as u64;
        }
        let asks = std::mem::take(&mut s.read.asks);
        let ready = text.contains("\x1b]133;B") || text.contains("\x1b]133;A");
        let line = if ready { s.waiting.take() } else { None };
        self.news.notify_all();
        (s.read.count > count, asks, line)
    }
}
pub struct Watching(Arc<Terminal>);
impl Drop for Watching {
    fn drop(&mut self) {
        self.0.watching.fetch_sub(1, Ordering::Relaxed);
    }
}

type Tell = Box<dyn Fn(&str, J) + Send + Sync>;
#[derive(Default)]
pub struct Terminals {
    all: Mutex<Vec<Arc<Terminal>>>,
    /// Gets "terminal_done" and "terminals" (the list changed).
    pub tell: OnceLock<Tell>,
    /// Newest first and only in memory: a command can hold a password.
    ran: Mutex<VecDeque<J>>,
}
impl Terminals {
    fn say(&self, event: &str, data: J) {
        if let Some(tell) = self.tell.get() {
            tell(event, data);
        }
    }
    pub fn list(&self) -> Vec<J> {
        self.all.lck().iter().map(|t| t.info()).collect()
    }
    pub fn get(&self, id: &str) -> Option<Arc<Terminal>> {
        self.all.lck().iter().find(|t| t.id == id).cloned()
    }
    pub fn busy(&self) -> usize {
        self.all.lck().iter().filter(|t| t.state.lck().read.running.is_some()).count()
    }
    pub fn open(self: &Arc<Self>, body: &J, home: &Path) -> Result<Arc<Terminal>, String> {
        let wanted = txt(body, "shell");
        let shell = shells().iter().find(|s| s.id == wanted).or(shells().first()).ok_or("there is no shell on this laptop")?;
        {
            let mut all = self.all.lck();
            while all.len() >= MOST {
                let Some(old) = all.iter().position(|t| t.state.lck().exit.is_some()) else { return Err(format!("{MOST} terminals are open, close one first")) };
                all.remove(old).close();
            }
        }
        let cwd = Some(txt(body, "cwd")).filter(|c| Path::new(c).is_dir()).unwrap_or_else(|| home.to_string_lossy().into_owned());
        let size = (int_of(&body["cols"]).unwrap_or(80).clamp(10, 500) as u16, int_of(&body["rows"]).unwrap_or(24).clamp(3, 300) as u16);
        let start = Start { line: &shell.line, cwd: Some(&cwd), env: &shell.env, cols: size.0, rows: size.1 };
        let (pty, mut from) = Pty::open(&start).map_err(|e| format!("{} did not start: {e}", shell.name))?;
        let mut input = pty.input().map_err(|e| e.to_string())?;
        let (to, typed) = sync_channel::<Vec<u8>>(1000);
        let command = txt(body, "command");
        let t = Arc::new(Terminal {
            id: hex(&random(6)), shell, folder: cwd, created: now(), pty, to, news: Condvar::new(), watching: AtomicUsize::new(0), closed: AtomicBool::new(false),
            state: Mutex::new(State {
                name: cut(txt(body, "name").trim(), 60), color: cut(&txt(body, "color"), 20), text: size_mark(size), first: 0, modes: String::new(), read: Reader::default(),
                version: 1, exit: None, size, last: now(), waiting: Some(command).filter(|c| !c.trim().is_empty()).map(|c| c.trim_end().replace("\r\n", "\r").replace('\n', "\r") + "\r"),
                notify: body["notify"].as_bool().unwrap_or(true),
            }),
        });
        self.all.lck().push(t.clone());
        once("terminal-in", move || {
            for data in typed {
                if input.write_all(&data).is_err() {
                    break;
                }
            }
        });
        let (me, all) = (t.clone(), self.clone());
        once("terminal-out", move || {
            let mut left: Vec<u8> = vec![];
            let mut block = vec![0u8; 32 * 1024];
            // EIO on Linux and a broken pipe on Windows both mean "it ended".
            while let Ok(n) = from.read(&mut block) {
                if n == 0 {
                    break;
                }
                left.extend_from_slice(&block[..n]);
                let whole = match std::str::from_utf8(&left) {
                    Err(e) if e.error_len().is_none() => e.valid_up_to(),
                    _ => left.len(),
                };
                let text = String::from_utf8_lossy(&left[..whole]).into_owned();
                left.drain(..whole);
                let (finished, asks, line) = me.add(&text);
                for ask in asks {
                    let _ = me.type_in(ask);
                }
                if let Some(line) = line {
                    let _ = me.type_in(&line);
                }
                if finished {
                    all.finished(&me);
                }
            }
        });
        let (me, all) = (t.clone(), self.clone());
        once("terminal-wait", move || {
            let began = Instant::now();
            let code = loop {
                if let Some(code) = me.pty.ended() {
                    break code;
                }
                // A shell that shows no marks gets the command after a moment.
                if began.elapsed().as_secs() >= 4 {
                    let line = me.state.lck().waiting.take();
                    if let Some(line) = line {
                        let _ = me.type_in(&line);
                    }
                }
                sleep(0.1);
            };
            sleep(0.3); // the last words
            {
                let mut s = me.state.lck();
                s.exit = Some(code);
                s.read.running = None;
                s.version += 1;
            }
            me.pty.close(); // ends the output on Windows
            me.news.notify_all();
            all.say("terminals", json!({"id": me.id, "what": "ended"}));
        });
        self.say("terminals", json!({"id": t.id, "what": "opened"}));
        Ok(t)
    }
    fn finished(&self, t: &Terminal) {
        let s = t.state.lck();
        let Some((line, code, seconds)) = s.read.ran.clone() else { return };
        if !line.is_empty() {
            let mut ran = self.ran.lck();
            ran.push_front(json!({"command": line, "exit_code": code, "seconds": seconds, "at": now(), "cwd": s.read.cwd, "shell": t.shell.id}));
            ran.truncate(300);
        }
        // Short ones, and those somebody looks at, are no news.
        if !s.notify || seconds < 10.0 {
            return;
        }
        let name = if s.name.is_empty() { t.shell.name.clone() } else { s.name.clone() };
        drop(s);
        self.say("terminal_done", json!({"id": t.id, "name": name, "command": line, "exit_code": code, "seconds": seconds, "watching": t.watching.load(Ordering::Relaxed)}));
    }
    pub fn history(&self) -> Vec<J> {
        self.ran.lck().iter().cloned().collect()
    }
    pub fn forget(&self) {
        self.ran.lck().clear();
    }
    pub fn close(&self, id: &str) -> bool {
        let mut all = self.all.lck();
        let Some(at) = all.iter().position(|t| t.id == id) else { return false };
        let t = all.remove(at);
        drop(all);
        // Closing can take a moment while programs end.
        once("terminal-close", move || t.close());
        self.say("terminals", json!({"id": id, "what": "closed"}));
        true
    }
    /// The order in which the app shows them.
    pub fn arrange(&self, ids: &[String]) {
        self.all.lck().sort_by_key(|t| ids.iter().position(|i| *i == t.id).unwrap_or(usize::MAX));
        self.say("terminals", json!({"what": "arranged"}));
    }
    pub fn close_all(&self) {
        let all = std::mem::take(&mut *self.all.lck());
        for t in all {
            t.close();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reads_the_signs_also_in_pieces() {
        let mut r = Reader::default();
        let all = "\x1b]0;Title\x07\x1b]133;D;0\x07\x1b]9;9;C:\\a b\x07\x1b]133;A\x07PS> \x1b]133;B\x07dir\x1b]633;E;Z2l0IHN0YXR1cw==\x07\x1b]133;C\x07";
        for c in all.chars() {
            r.feed(&c.to_string());
        }
        assert_eq!((r.title.as_str(), r.cwd.as_str(), r.command.as_str(), r.running.is_some(), r.bells), ("Title", "C:\\a b", "git status", true, 0));
        assert!(r.feed("\x1b]9;4;1;42\x1b\\\x07x"));
        assert_eq!((r.progress, r.bells), (Some((1, 42)), 1));
        r.feed("\x1b]133;D;3\x07\x1b[c\x1b[5n");
        let ran = r.ran.clone().unwrap();
        assert_eq!((ran.0.as_str(), ran.1, r.progress, r.asks.len()), ("git status", 3, None, 2));
        r.feed("\x1b]7;file://box/home/me\x1b\\");
        assert_eq!(r.cwd, "/home/me");
    }
    #[test]
    fn switches_survive_the_cut() {
        assert_eq!(modes("", "\x1b[?1049h\x1b[?25l\x1b[?2004h.\x1b[?2004l"), "\x1b[?1049h\x1b[?25l");
        assert_eq!(modes("\x1b[?1049h\x1b[?25l", "\x1b[?1049;25l\x1b[?25h"), "");
        assert_eq!(modes("\x1b]7700;80;24\x07", "a\x1b]7700;50;30\x07b\x1b[?1h"), "\x1b]7700;50;30\x07\x1b[?1h");
    }
    #[cfg(unix)]
    #[test]
    fn a_console_of_its_own() {
        let all = Arc::new(Terminals::default());
        let told = Arc::new(Mutex::new(vec![]));
        let to = told.clone();
        let _ = all.tell.set(Box::new(move |event, data| to.lck().push((event.to_string(), data))));
        let t = all.open(&json!({"shell": "bash", "cols": 71, "rows": 9, "command": "tty; stty size; cd /tmp; read x; echo got-$x"}), Path::new("/")).unwrap();
        let (mut from, mut version, mut seen) = (0, 0, String::new());
        let mut until = |what: &str| {
            let end = Instant::now() + Duration::from_secs(10);
            while !seen.contains(what) {
                assert!(Instant::now() < end, "{what} never came: {seen:?}");
                for p in t.next(&mut from, &mut version, Duration::from_millis(200)) {
                    if let Part::Text(text, _) = p {
                        seen += &text;
                    }
                }
            }
        };
        until("/dev/pts/");
        until("9 71");
        t.type_in("grün\r").unwrap();
        until("got-grün");
        until("\x1b]7;file://"); 
        sleep(0.3);
        assert_eq!(t.info()["cwd"], "/tmp");
        t.resize(100, 20);
        t.type_in("stty size\r").unwrap();
        until("20 100");
        t.type_in("sleep 30\r").unwrap();
        sleep(0.5);
        assert_eq!((t.info()["busy"].as_bool(), all.busy()), (Some(true), 1));
        t.type_in("\x03").unwrap();
        sleep(0.5);
        let info = t.info();
        assert_eq!((info["busy"].as_bool(), info["last_command"]["exit_code"].as_i64()), (Some(false), Some(130)));
        t.type_in("exit 4\r").unwrap();
        let end = Instant::now() + Duration::from_secs(5);
        while t.info()["running"] == true && Instant::now() < end {
            sleep(0.05);
        }
        assert_eq!(t.info()["exit_code"], 4);
        assert!(t.type_in("x").is_err());
        assert!(all.close(&t.id) && all.list().is_empty());
        assert!(told.lck().iter().any(|(e, d)| e == "terminals" && d["what"] == "ended"));
    }
    #[cfg(unix)]
    #[test]
    fn a_flood_is_cut_and_starts_over() {
        let all = Arc::new(Terminals::default());
        let t = all.open(&json!({"shell": "sh"}), Path::new("/")).unwrap();
        t.type_in("seq 1 400000; echo the-end-$((1+1))\r").unwrap();
        let end = Instant::now() + Duration::from_secs(20);
        while !t.state.lck().text.contains("the-end-2") && Instant::now() < end {
            sleep(0.05);
        }
        let (mut from, mut version) = (0, 0);
        let parts = t.next(&mut from, &mut version, Duration::ZERO);
        assert!(matches!(&parts[0], Part::Reset(_, n) if *n > 0));
        assert!(t.state.lck().text.len() <= CUT_AT);
        t.clear();
        assert!(matches!(&t.next(&mut from, &mut version, Duration::ZERO)[0], Part::Reset(..)));
        all.close_all();
    }
}
