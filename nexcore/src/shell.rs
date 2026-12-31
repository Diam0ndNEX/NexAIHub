//! Saved commands and the terminal.

use crate::services::load_list;
use crate::util::*;
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::io::Read;
use std::path::Path;
use std::process::Stdio;
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

const MAX_OUTPUT: usize = 200_000;
const EXAMPLE: &str = include_str!("../../bridge/commands.example.json");

/// What the app sees of one command.
fn public(raw: &J) -> J {
    let seconds = int_of(&raw["timeout_s"]).filter(|n| *n != 0).unwrap_or(60).clamp(1, 600);
    let id = txt(raw, "id");
    let name = txt(raw, "name");
    json!({"id": id, "name": if name.is_empty() { &id } else { &name }, "command": txt(raw, "command"),
           "cwd": Some(txt(raw, "cwd")).filter(|c| !c.is_empty()), "confirm": flag(raw, "confirm"), "timeout_s": seconds})
}
pub fn load(dir: &Path) -> (Vec<J>, Option<String>) {
    let (items, error) = load_list(dir, "commands");
    let mut seen = HashSet::new();
    let good = items.iter().filter(|i| i.is_object()).map(public)
        .filter(|c| !txt(c, "id").is_empty() && !txt(c, "command").is_empty() && seen.insert(txt(c, "id"))).collect();
    (good, error)
}
pub fn slug(text: &str) -> String {
    let mut out = String::new();
    for c in text.trim().to_lowercase().chars() {
        if c.is_ascii_alphanumeric() {
            out.push(c);
        } else if !out.is_empty() && !out.ends_with('-') {
            out.push('-');
        }
    }
    cut(out.trim_end_matches('-'), 64)
}
pub enum Refused {
    Bad(String),
    Missing,
}
static EDIT: Mutex<()> = Mutex::new(());
/// Reads commands.json (or the example), lets `change` work on the list and
/// writes it back. Keys this program does not know stay as they are.
fn edit<T>(dir: &Path, change: impl FnOnce(&mut Vec<J>) -> Result<T, Refused>) -> Result<T, Refused> {
    let _one = EDIT.lck();
    let path = dir.join("commands.json");
    let mut data = match read_json(&path) {
        Some(d) if d["commands"].is_array() => d,
        // Never write over a file that has a typo in it.
        _ if path.is_file() => return Err(Refused::Bad("commands.json on the laptop has a mistake in it. Fix it there first.".into())),
        _ => read_json(&dir.join("commands.example.json")).filter(|d| d.is_object())
            .unwrap_or_else(|| json!({"_readme": ["Managed from the app."], "commands": []})),
    };
    if !data["commands"].is_array() {
        data["commands"] = json!([]);
    }
    let result = change(data["commands"].as_array_mut().unwrap())?;
    write_json_pretty(&path, &data).map_err(|e| Refused::Bad(format!("could not save it: {e}")))?;
    Ok(result)
}
fn need(body: &J, key: &str) -> Result<String, Refused> {
    let value = txt(body, key);
    if value.is_empty() { Err(Refused::Bad(format!("{key} is required"))) } else { Ok(value) }
}
pub fn create(dir: &Path, body: &J) -> Result<J, Refused> {
    let (name, command) = (need(body, "name")?, need(body, "command")?);
    let wanted = [slug(&txt(body, "id")), slug(&name), "command".into()].into_iter().find(|s| !s.is_empty()).unwrap();
    edit(dir, |all| {
        let taken: HashSet<String> = all.iter().map(|c| txt(c, "id")).collect();
        let id = std::iter::once(wanted.clone()).chain((2..).map(|n| format!("{wanted}-{n}"))).find(|i| !taken.contains(i)).unwrap();
        let seconds = int_of(&body["timeout_s"]).filter(|n| *n != 0).unwrap_or(60).clamp(1, 600);
        let mut entry = json!({"id": id, "name": name, "command": command, "timeout_s": seconds, "confirm": flag(body, "confirm")});
        if !txt(body, "cwd").is_empty() {
            entry["cwd"] = json!(txt(body, "cwd"));
        }
        all.push(entry.clone());
        Ok(public(&entry))
    })
}
pub fn update(dir: &Path, id: &str, body: &J) -> Result<J, Refused> {
    let seconds = match &body["timeout_s"] {
        J::Null => None,
        v => Some(int_of(v).ok_or_else(|| Refused::Bad("timeout_s must be a whole number".into()))?.clamp(1, 600)),
    };
    edit(dir, |all| {
        let entry = all.iter_mut().find(|c| c["id"] == id).ok_or(Refused::Missing)?;
        for key in ["name", "command"] {
            if body.get(key).is_some() {
                let value = txt(body, key);
                if value.is_empty() {
                    return Err(Refused::Bad(format!("{key} must not be empty")));
                }
                entry[key] = json!(value);
            }
        }
        if body.get("cwd").is_some() {
            match txt(body, "cwd") {
                cwd if cwd.is_empty() => {
                    entry.as_object_mut().unwrap().shift_remove("cwd");
                }
                cwd => entry["cwd"] = json!(cwd),
            }
        }
        if let Some(s) = seconds {
            entry["timeout_s"] = json!(s);
        }
        if body.get("confirm").is_some() {
            entry["confirm"] = json!(flag(body, "confirm"));
        }
        Ok(public(entry))
    })
}
pub fn delete(dir: &Path, id: &str) -> Result<(), Refused> {
    edit(dir, |all| {
        let before = all.len();
        all.retain(|c| c["id"] != id);
        if all.len() == before { Err(Refused::Missing) } else { Ok(()) }
    })
}
pub fn example() -> &'static str {
    EXAMPLE
}

/// One command to its end. Output goes to files, so a program it leaves
/// running can't hold us.
pub fn run(line: &str, cwd: Option<&str>, seconds: i64, powershell: bool) -> J {
    let began = Instant::now();
    let took = |began: Instant| r1(began.elapsed().as_secs_f64());
    let mut cmd = if powershell { terminal(line) } else { shell(line) };
    if let Some(cwd) = cwd.filter(|c| !c.is_empty()) {
        cmd.current_dir(cwd);
    }
    let done = (|| -> std::io::Result<(Option<i32>, String)> {
        let (mut out, mut err) = (Scratch::new()?, Scratch::new()?);
        cmd.stdin(Stdio::null()).stdout(out.stdio()?).stderr(err.stdio()?);
        let mut child = quiet(&mut cmd).spawn()?;
        let code = wait_child(&mut child, Duration::from_secs(seconds.clamp(1, 600) as u64), || false);
        if code.is_none() {
            kill_tree(&mut child);
        }
        let mut text = out.text(4 * MAX_OUTPUT as u64);
        let errors = err.text(4 * MAX_OUTPUT as u64);
        if !errors.is_empty() {
            if !text.is_empty() {
                text.push('\n');
            }
            text += &errors;
        }
        Ok((code, text))
    })();
    match done {
        Ok((code, text)) => {
            let shown = cut(&text, MAX_OUTPUT);
            let truncated = shown.len() < text.len();
            json!({"ok": code == Some(0), "exit_code": code, "output": if truncated { shown + "\n... output truncated ..." } else { shown },
                   "truncated": truncated, "timed_out": code.is_none(), "seconds": took(began)})
        }
        Err(e) => json!({"ok": false, "exit_code": null, "output": format!("could not run the command: {e}"),
                         "truncated": false, "timed_out": false, "seconds": took(began)}),
    }
}

// ---------------------------------------------------- the terminal, streaming

const MAX_BUFFER: usize = 2_000_000;
const MAX_JOBS: usize = 20;

#[derive(Default)]
struct Term {
    text: String,
    held: usize,  // characters in `text`
    total: usize, // characters so far
    done: bool,
    finished: Option<Instant>,
    seconds: f64,
    code: Option<i32>,
    timed_out: bool,
    cancelled: bool,
}
pub struct TermJob {
    pub id: String,
    pub command: String,
    began: Instant,
    state: Mutex<Term>,
    news: Condvar,
}
impl TermJob {
    fn add(&self, text: &str) {
        let mut s = self.state.lck();
        let n = text.chars().count();
        s.text += text;
        s.held += n;
        s.total += n;
        if s.held > MAX_BUFFER {
            s.text = tail_chars(&s.text, MAX_BUFFER / 2);
            s.held = MAX_BUFFER / 2;
        }
        self.news.notify_all();
    }
    fn work(self: Arc<Self>, seconds: i64) {
        let result = (|| -> std::io::Result<()> {
            let (mut from, to) = std::io::pipe()?;
            let mut cmd = terminal(&self.command);
            cmd.stdin(Stdio::null()).stdout(to.try_clone()?).stderr(to);
            let mut child = quiet(&mut cmd).spawn()?;
            drop(cmd); // our ends of the pipe, or it never ends
            let me = self.clone();
            let reader = std::thread::spawn(move || {
                let mut left: Vec<u8> = vec![];
                let mut block = [0u8; 16 * 1024];
                while let Ok(n) = from.read(&mut block) {
                    if n == 0 {
                        break;
                    }
                    left.extend_from_slice(&block[..n]);
                    // Half a letter waits for its other half.
                    let whole = match std::str::from_utf8(&left) {
                        Err(e) if e.error_len().is_none() => e.valid_up_to(),
                        _ => left.len(),
                    };
                    me.add(&String::from_utf8_lossy(&left[..whole]).replace("\r\n", "\n"));
                    left.drain(..whole);
                }
                if !left.is_empty() {
                    me.add(&String::from_utf8_lossy(&left));
                }
            });
            let code = wait_child(&mut child, Duration::from_secs(seconds as u64), || self.state.lck().cancelled);
            if code.is_none() {
                let mut s = self.state.lck();
                s.timed_out = !s.cancelled;
                drop(s);
                kill_tree(&mut child);
            }
            self.state.lck().code = code;
            // A program left in the background may keep the pipe open.
            let end = Instant::now() + Duration::from_secs(2);
            while !reader.is_finished() && Instant::now() < end {
                std::thread::sleep(Duration::from_millis(5));
            }
            Ok(())
        })();
        if let Err(e) = result {
            self.add(&format!("[could not start: {e}]\n"));
            self.state.lck().code = Some(-1);
        }
        let mut s = self.state.lck();
        s.done = true;
        s.finished = Some(Instant::now());
        s.seconds = r1(self.began.elapsed().as_secs_f64());
        self.news.notify_all();
    }
    fn show(&self, s: &Term, after: usize) -> J {
        let base = s.total - s.held;
        let out: String = if after >= s.total { String::new() } else { s.text.chars().skip(after.max(base) - base).collect() };
        json!({"job_id": self.id, "command": self.command, "state": if s.done { "done" } else { "running" },
               "output": out, "total": s.total, "exit_code": s.code, "timed_out": s.timed_out, "cancelled": s.cancelled,
               "seconds": if s.done { s.seconds } else { r1(self.began.elapsed().as_secs_f64()) }})
    }
    pub fn output(&self, after: usize) -> J {
        self.show(&self.state.lck(), after)
    }
    /// The same, but waits until there is something new (or `limit`).
    pub fn wait_output(&self, after: usize, limit: Duration) -> J {
        let state = self.state.lck();
        let (state, _) = self.news.wait_timeout_while(state, limit, |s| !s.done && s.total <= after).unwrap_or_else(|e| e.into_inner());
        self.show(&state, after)
    }
    pub fn cancel(&self) -> bool {
        let mut s = self.state.lck();
        if s.done {
            return false;
        }
        s.cancelled = true;
        true
    }
}
#[derive(Default)]
pub struct Terminals(Mutex<HashMap<String, Arc<TermJob>>>);
impl Terminals {
    pub fn submit(&self, command: &str, seconds: i64) -> Arc<TermJob> {
        let job = Arc::new(TermJob { id: hex(&random(8)), command: command.into(), began: Instant::now(), state: Default::default(), news: Condvar::new() });
        let mut all = self.0.lck();
        all.retain(|_, j| j.state.lck().finished.is_none_or(|t| t.elapsed().as_secs() < 3600));
        while all.len() >= MAX_JOBS {
            // Finished ones first, then the oldest.
            let Some(id) = all.values().min_by_key(|j| (!j.state.lck().done, j.began)).map(|j| j.id.clone()) else { break };
            all.remove(&id);
        }
        all.insert(job.id.clone(), job.clone());
        drop(all);
        let work = job.clone();
        once("terminal", move || work.work(seconds));
        job
    }
    pub fn get(&self, id: &str) -> Option<Arc<TermJob>> {
        self.0.lck().get(id).cloned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn slugs() {
        assert_eq!(slug("Restart Basalt!"), "restart-basalt");
        assert_eq!(slug("  -- Ü x "), "x");
        assert_eq!(slug("!!!"), "");
        assert_eq!(slug(&"a b".repeat(60)).len(), 64);
    }
    #[test]
    fn a_typo_in_the_file_is_not_overwritten() {
        let dir = std::env::temp_dir().join(format!("nex-cmd-{}", hex(&random(6))));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("commands.json"), "{\"commands\": [oops").unwrap();
        assert!(create(&dir, &json!({"name": "A", "command": "b"})).is_err());
        assert!(std::fs::read_to_string(dir.join("commands.json")).unwrap().contains("oops"));
        std::fs::write(dir.join("commands.json"), r#"{"_mine": 1, "commands": [{"id": "a", "name": "A", "command": "x", "extra": 2}]}"#).unwrap();
        assert!(update(&dir, "a", &json!({"name": "B"})).is_ok());
        let kept = read_json(&dir.join("commands.json")).unwrap();
        assert_eq!((kept["_mine"].as_i64(), kept["commands"][0]["extra"].as_i64()), (Some(1), Some(2)));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[cfg(unix)]
    #[test]
    fn a_background_child_does_not_block() {
        let began = Instant::now();
        let r = run("sleep 20 & echo left", None, 10, false);
        assert_eq!(r["output"], "left\n");
        assert!(began.elapsed().as_secs() < 3);
        let r = run("sleep 20", None, 1, false);
        assert_eq!((r["timed_out"].as_bool(), r["ok"].as_bool()), (Some(true), Some(false)));
    }
    #[cfg(unix)]
    #[test]
    fn terminal_streams() {
        let all = Terminals::default();
        let job = all.submit("printf 'gr\\303'; sleep 0.3; printf '\\274n'; exit 3", 10);
        let mut text = String::new();
        loop {
            let o = job.wait_output(text.chars().count(), Duration::from_secs(5));
            text += o["output"].as_str().unwrap();
            if o["state"] == "done" {
                assert_eq!(o["exit_code"], 3);
                break;
            }
        }
        assert_eq!(text, "grün");
        let slow = all.submit("sleep 30", 60);
        assert!(slow.cancel());
        std::thread::sleep(Duration::from_millis(300));
        let o = slow.output(0);
        assert_eq!((o["state"].as_str(), o["cancelled"].as_bool(), o["timed_out"].as_bool()), (Some("done"), Some(true), Some(false)));
    }
}
