//! Which device did what. Names of routes, never what was sent along: no
//! texts, no commands, no file contents.

use crate::util::*;
use serde_json::json;
use std::path::PathBuf;
use std::sync::Mutex;

const MOST: usize = 1000;
/// The same again within this time is the same line.
const TOGETHER_S: f64 = 600.0;

pub struct Deeds {
    path: PathBuf,
    /// The lines, and whether the file lacks some.
    all: Mutex<(Vec<J>, bool)>,
}
impl Deeds {
    pub fn new(path: PathBuf) -> Deeds {
        let all = read_json(&path).and_then(|v| v.as_array().cloned()).unwrap_or_default();
        Deeds { path, all: Mutex::new((all, false)) }
    }
    pub fn add(&self, device: &str, ip: &str, text: &str, ok: bool) {
        let mut all = self.all.lck();
        all.1 = true;
        // The newest ones only: several devices can be at it at once.
        if let Some(e) = all.0.iter_mut().rev().take(8).find(|e| e["device"] == device && e["text"] == text && e["ok"] == ok && now() - e["t"].as_f64().unwrap_or(0.0) < TOGETHER_S) {
            e["t"] = json!(now());
            e["count"] = json!(int_of(&e["count"]).unwrap_or(1) + 1);
            return;
        }
        all.0.push(json!({"t": now(), "first": now(), "device": device, "ip": ip, "text": text, "ok": ok, "count": 1}));
        let over = all.0.len().saturating_sub(MOST);
        all.0.drain(..over);
    }
    /// Newest first.
    pub fn recent(&self, count: usize) -> J {
        let mut all = self.all.lck().0.clone();
        all.sort_by(|a, b| b["t"].as_f64().unwrap_or(0.0).total_cmp(&a["t"].as_f64().unwrap_or(0.0)));
        all.truncate(count);
        json!({"deeds": all})
    }
    /// Now and then, and at the end: not for each of many.
    pub fn save(&self) {
        let mut all = self.all.lck();
        if all.1 {
            match write_json(&self.path, &json!(all.0)) {
                Ok(()) => all.1 = false,
                Err(e) => eprintln!("deeds.json was not saved: {e}"),
            }
        }
    }
}

/// In plain words; None for what only looks at the laptop's state or happens
/// by itself.
pub fn words(method: &str, path: &str) -> Option<String> {
    let parts: Vec<&str> = path.strip_prefix("/v1/")?.split('/').collect();
    let text = match (method, parts.as_slice()) {
        ("GET", ["screen", "frame"]) => "Looked at the screen",
        ("GET", ["files", "content"] | ["laptop-files", "content"]) => "Took a file",
        ("GET", ["files", "text"]) => "Opened a text file",
        ("GET", ["clipboard"]) => "Read the clipboard",
        ("GET", ["backup", "export"]) => "Took a backup of the settings",
        ("GET", ["report"]) => "Took a report",
        ("GET", _) => return None,
        (_, ["chat", "jobs"]) => "Asked the model",
        (_, ["chat" | "chats" | "app-settings", ..]) => return None,
        (_, ["screen", "wake"]) => "Turned the screen on",
        (_, ["screen", "input"]) => "Used mouse and keyboard",
        (_, ["terminals"]) => "Opened a terminal",
        (_, ["terminals", _, "input"] | ["terminal" , ..]) => "Used a terminal",
        (_, ["terminals", ..]) => return None,
        (_, ["files", "upload" | "file"]) => "Sent a file",
        (_, ["files", "text"]) => "Changed a text file",
        (_, ["files", "open"]) => "Opened a file on the laptop",
        (_, ["files", "keeps", ..]) => "Changed or ran a folder backup",
        (_, ["files", ..] | ["laptop-files", ..]) => "Worked with files",
        (_, ["projects", ..]) => "Worked on a project",
        (_, ["inside", "windows"]) => "Switched or closed a window",
        (_, ["inside", "apps"]) => "Started a program",
        (_, ["inside", "display"]) => "Changed brightness or power mode",
        (_, ["inside", "speed"]) => "Measured the internet",
        (_, ["inside", ..]) => "Changed Windows' services or startup",
        (_, ["outbox", ..]) => "Took or sent a file between laptop and phone",
        (_, ["services", id, action]) => return Some(format!("{} {id}", match *action { "start" => "Started", "stop" => "Stopped", _ => "Restarted" })),
        (_, ["stack", "start"]) => "Started everything",
        (_, ["stack", "stop"]) => "Stopped everything",
        (_, ["stack", ..]) => "Changed how everything starts",
        (_, ["commands", _, "run"]) => "Ran a saved command",
        (_, ["commands" | "schedules" | "automations", ..]) => "Changed commands, schedules or automations",
        (_, ["engines", "presets", _, "use"]) => "Switched the preset of the model",
        (_, ["engines", ..]) => "Changed settings of the model",
        (_, ["live", ..]) => "Stopped an answer",
        (_, ["access", "tailscale"]) => "Turned on Tailscale",
        (_, ["access", ..]) => "Changed how devices connect",
        (_, ["power", "cancel"]) => "Called off a shutdown",
        (_, ["power"]) => "Sleep, restart or shutdown",
        (_, ["quick"]) => "Locked the laptop or used a quick action",
        (_, ["clipboard"]) => "Filled the clipboard",
        (_, ["open"]) => "Opened something on the laptop",
        (_, ["processes", ..]) => "Ended a process",
        (_, ["updates", "run"]) => "Started updates",
        (_, ["updates", ..] | ["keepawake"] | ["model", ..] | ["speedtest", ..]) => return None,
        (_, ["security", "invite"]) => "Added a device",
        (_, ["security", ..]) => "Changed devices or their rights",
        (_, ["backup", "import"]) => "Restored a backup of the settings",
        (_, ["timeline"]) => "Cleared the timeline",
        (_, ["watchdog" | "ntfy", ..]) => "Changed watchdog or alerts",
        _ => "Something else",
    };
    Some(text.into())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn lines_grow_together_and_last() {
        let path = std::env::temp_dir().join(format!("nex-deeds-{}.json", hex(&random(6))));
        let d = Deeds::new(path.clone());
        for (who, ok) in [("A", true), ("B", true), ("A", true), ("A", false)] {
            d.add(who, "1.2.3.4", "Took a file", ok);
        }
        d.save();
        let all = Deeds::new(path.clone()).recent(10);
        let mut counts: Vec<(String, i64, bool)> = list(&all, "deeds").iter().map(|e| (txt(e, "device"), int_of(&e["count"]).unwrap(), flag(e, "ok"))).collect();
        counts.sort();
        assert_eq!(counts, [("A".into(), 1, false), ("A".into(), 2, true), ("B".into(), 1, true)]);
        std::fs::remove_file(path).unwrap();
        assert_eq!(words("GET", "/v1/status"), None);
        assert_eq!(words("POST", "/v1/services/llm/stop").unwrap(), "Stopped llm");
        assert_eq!(words("POST", "/v1/terminals/7/resize"), None);
        assert!(words("GET", "/v1/files/content").is_some() && words("GET", "/ping").is_none());
    }
}
