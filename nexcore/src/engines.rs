//! The settings of Basalt and llama.cpp, read from and written to the
//! command that starts them, and presets: a few settings under one name.
//!
//! What a version can do is asked from the program itself (`--help`), so
//! nothing is offered that this version does not know. Every change is tried
//! at once: when the model does not come up or does not answer, the old
//! command comes back and runs again.

use crate::client;
use crate::control::Control;
use crate::events::Hub;
use crate::insights::Timeline;
use crate::util::*;
use regex::Regex;
use serde_json::json;
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, LazyLock, Mutex};

/// key, name, in plain words, group, unit. What is not in here is shown too,
/// under "Everything else", with the program's own words.
type Known = (&'static str, &'static str, &'static str, &'static str, &'static str);
const BASALT: &[Known] = &[
    ("max-context", "Context", "How much it can remember of a chat", "Memory", "tokens"),
    ("kv", "Context format", "Smaller formats need less memory and are a little less exact", "Memory", ""),
    ("vram-reserve-mib", "Keep free on the graphics card", "For Windows and your screen", "Memory", "MB"),
    ("resident-budget-gib", "Model in RAM, at most", "The busiest parts stay, the rest is read again", "Memory", "GB"),
    ("kv-resident", "Part of the context in RAM", "Very long chats fit, but get slower", "Memory", ""),
    ("mmap-experts", "Read from the drive", "Saves RAM, costs speed", "Memory", ""),
    ("vision", "See pictures", "Loads the picture part too", "Memory", ""),
    ("vram-elastic", "Lend memory to games", "The model shrinks while you play", "Memory", ""),
    ("drafter", "Guess ahead", "A second, small model guesses the next words", "Speed", ""),
    ("expert-profile-save", "Learn the busy parts", "Gets faster the more you use it", "Speed", ""),
    ("relaxed-drafting", "Guess ahead more freely", "Faster, but answers change a little", "Speed", ""),
    ("parallel", "Answers at once", "For Hermes and chat together", "Chats", ""),
    ("prompt-cache", "Chats kept ready", "They go on without reading everything again", "Chats", ""),
    ("conversation-cache-mib", "Park old chats in RAM", "", "Chats", "MB"),
    ("checkpoint-pool-mib", "Memory for going back in a chat", "", "Chats", "MB"),
    ("lazy", "Load only when asked", "", "Start and sleep", ""),
    ("idle-unload", "Unload after", "Frees all memory; the next answer waits", "Start and sleep", ""),
    ("min-free-vram-mib", "Load only with this much free", "", "Start and sleep", "MB"),
    ("temperature", "How free", "0 is always the same, 1 is lively", "Answers", ""),
    ("top-p", "Choose from the likeliest", "", "Answers", ""),
    ("top-k", "Choose from this many words", "", "Answers", ""),
    ("min-p", "Leave out the unlikely", "", "Answers", ""),
    ("repetition-penalty", "Don't repeat", "", "Answers", ""),
    ("seed", "Same answer each time", "Any number", "Answers", ""),
];
const LLAMA: &[Known] = &[
    ("ctx-size", "Context", "How much it can remember of a chat", "Memory", "tokens"),
    ("fit", "Fit by itself", "Sets what you left open so it fits", "Memory", ""),
    ("fit-target", "Keep free on the graphics card", "", "Memory", "MB"),
    ("gpu-layers", "Layers on the graphics card", "More is faster", "Memory", ""),
    ("n-gpu-layers", "Layers on the graphics card", "More is faster", "Memory", ""),
    ("n-cpu-moe", "Expert parts on the processor", "For big models like Qwen4 35B", "Memory", ""),
    ("cpu-moe", "All expert parts on the processor", "", "Memory", ""),
    ("moe-cache-mib", "Busy experts on the graphics card", "", "Memory", "MB"),
    ("cache-type-k", "Context format, keys", "Smaller formats need less memory", "Memory", ""),
    ("cache-type-v", "Context format, values", "", "Memory", ""),
    ("mmproj", "Picture part", "The file that lets it see pictures", "Memory", ""),
    ("load-mode", "How the file is loaded", "", "Memory", ""),
    ("no-mmap", "Load all of it into RAM", "", "Memory", ""),
    ("flash-attn", "Flash attention", "Less memory, usually faster", "Speed", ""),
    ("threads", "Processor cores", "", "Speed", ""),
    ("batch-size", "Read in pieces of", "", "Speed", "tokens"),
    ("ubatch-size", "Small pieces of", "", "Speed", "tokens"),
    ("spec-type", "Guess ahead", "", "Speed", ""),
    ("model-draft", "Model that guesses ahead", "", "Speed", ""),
    ("parallel", "Answers at once", "For Hermes and chat together", "Chats", ""),
    ("cache-ram", "Chats kept ready", "", "Chats", "MB"),
    ("models-max", "Models at once", "Switches by itself when an app asks", "Chats", ""),
    ("sleep-idle-seconds", "Sleep after", "Frees all memory; the next answer waits", "Start and sleep", "s"),
    ("reasoning-budget", "Think at most", "-1 is no limit", "Answers", "tokens"),
    ("temp", "How free", "0 is always the same, 1 is lively", "Answers", ""),
    ("top-p", "Choose from the likeliest", "", "Answers", ""),
    ("top-k", "Choose from this many words", "", "Answers", ""),
    ("min-p", "Leave out the unlikely", "", "Answers", ""),
    ("repeat-penalty", "Don't repeat", "", "Answers", ""),
    ("seed", "Same answer each time", "Any number", "Answers", ""),
];
/// Would cut off the app or the other programs, or are not settings.
const HIDDEN: &[&str] = &["host", "port", "model", "config", "help", "version", "api-key", "api-key-file", "hf-token", "ssl-key-file", "ssl-cert-file", "usage", "license",
    "completion-bash", "list-devices", "cache-list", "log-file", "path", "api-prefix"];
/// Other spellings of the same setting.
const SAME: &[(&str, &str)] = &[("c", "ctx-size"), ("ngl", "gpu-layers"), ("n-gpu-layers", "gpu-layers"), ("ncmoe", "n-cpu-moe"), ("cmoe", "cpu-moe"), ("ctk", "cache-type-k"), ("ctv", "cache-type-v"),
    ("fa", "flash-attn"), ("t", "threads"), ("b", "batch-size"), ("ub", "ubatch-size"), ("np", "parallel"), ("m", "model"), ("s", "seed"), ("md", "model-draft"), ("mm", "mmproj")];

fn engine_of(id: &str) -> Option<(&'static str, &'static str, &'static [Known])> {
    match id {
        "basalt" => Some(("Basalt", "basalt", BASALT)),
        "llamaserver" => Some(("llama.cpp", "llama-server", LLAMA)),
        _ => None,
    }
}

// ------------------------------------------------------------ command line

#[derive(Debug, Clone, PartialEq)]
struct Token {
    from: usize,
    to: usize,
    text: String,
}
/// Cuts a line into words; quotes hold words together. Also over several
/// lines when they end with PowerShell's ` or cmd's ^.
fn tokens(line: &str) -> Vec<Token> {
    let b: Vec<(usize, char)> = line.char_indices().collect();
    let mut out = vec![];
    let mut i = 0;
    while i < b.len() {
        let (at, c) = b[i];
        let joined = matches!(c, '`' | '^') && matches!(b.get(i + 1), Some((_, '\r' | '\n')));
        if joined {
            i += 1;
            while matches!(b.get(i), Some((_, '\r' | '\n'))) {
                i += 1;
            }
            continue;
        }
        if c == '\n' {
            out.push(Token { from: at, to: at + 1, text: "\n".into() });
            i += 1;
            continue;
        }
        if c.is_whitespace() {
            i += 1;
            continue;
        }
        let (mut text, mut quote) = (String::new(), None);
        while let Some((_, c)) = b.get(i) {
            match (quote, *c) {
                (Some(q), c) if c == q => quote = None,
                (None, '"') => quote = Some('"'),
                (None, '\'') if text.is_empty() => quote = Some('\''),
                (None, c) if c.is_whitespace() => break,
                (_, c) => text.push(c),
            }
            i += 1;
        }
        out.push(Token { from: at, to: b.get(i).map_or(line.len(), |(p, _)| *p), text });
    }
    out
}
struct Line {
    text: String,
    all: Vec<Token>,
    /// The program and the first word after its arguments.
    exe: usize,
    end: usize,
}
impl Line {
    fn read(text: &str, program: &str) -> Option<Line> {
        let all = tokens(text);
        let exe = all.iter().position(|t| {
            let name = t.text.rsplit(['\\', '/']).next().unwrap_or("").to_lowercase();
            name.trim_end_matches(".exe") == program
        })?;
        let end = all.iter().enumerate().skip(exe + 1).find(|(_, t)| matches!(t.text.as_str(), "\n" | "&&" | "||" | "&" | "|" | ";") || t.text.starts_with(['>', '<', '#']) || t.text.starts_with("2>")).map_or(all.len(), |(i, _)| i);
        Some(Line { text: text.into(), all, exe, end })
    }
    fn program(&self) -> String {
        self.all[self.exe].text.clone()
    }
    /// A flag's name: "--max-context" and "-c" without their dashes.
    fn flag(text: &str) -> Option<(String, Option<String>)> {
        let name = text.strip_prefix("--").or_else(|| text.strip_prefix('-').filter(|n| n.starts_with(|c: char| c.is_ascii_alphabetic())))?;
        let (name, value) = name.split_once('=').map_or((name, None), |(n, v)| (n, Some(v.to_string())));
        let name = SAME.iter().find(|(a, _)| *a == name).map_or(name, |(_, b)| *b);
        (!name.is_empty()).then(|| (name.to_string(), value))
    }
    /// (flag, the tokens it covers, its value)
    fn flags(&self) -> Vec<(String, usize, usize, Option<String>)> {
        let mut out = vec![];
        let mut i = self.exe + 1;
        while i < self.end {
            let Some((name, value)) = Self::flag(&self.all[i].text) else {
                i += 1;
                continue;
            };
            let next = self.all.get(i + 1).filter(|t| i + 1 < self.end && Self::flag(&t.text).is_none());
            match (value, next) {
                (Some(v), _) => out.push((name, i, i + 1, Some(v))),
                (None, Some(t)) => {
                    out.push((name, i, i + 2, Some(t.text.clone())));
                    i += 1;
                }
                (None, None) => out.push((name, i, i + 1, None)),
            }
            i += 1;
        }
        out
    }
    fn get(&self, key: &str) -> Option<Option<String>> {
        self.flags().into_iter().rev().find(|f| f.0 == key).map(|f| f.3)
    }
    /// The model file: --model, or what follows `serve`.
    fn model(&self) -> Option<(usize, String)> {
        for (name, from, to, value) in self.flags() {
            if name == "model" && to == from + 2 {
                return value.map(|v| (from + 1, v));
            }
        }
        let serve = (self.exe + 1..self.end).find(|i| self.all[*i].text == "serve")?;
        let t = self.all.get(serve + 1).filter(|t| serve + 1 < self.end && Self::flag(&t.text).is_none())?;
        Some((serve + 1, t.text.clone()))
    }
    fn put(&self, from: usize, to: usize, new: &str) -> String {
        let (a, b) = (self.all[from].from, self.all[to - 1].to);
        format!("{}{new}{}", &self.text[..a], &self.text[b..])
    }
    /// None = back to normal. "true" = a switch without a value.
    fn with(&self, key: &str, value: Option<&str>) -> String {
        let new = |written: &str| match value {
            Some("true") | None => written.to_string(),
            Some(v) => format!("{written} {}", quoted(v)),
        };
        match (self.flags().into_iter().rev().find(|f| f.0 == key), value) {
            (Some((_, from, to, _)), None) => {
                // With the space before it.
                let a = if from > 0 { self.all[from - 1].to } else { self.all[from].from };
                format!("{}{}", &self.text[..a], &self.text[self.all[to - 1].to..])
            }
            (Some((_, from, to, _)), Some(_)) => {
                let written = self.all[from].text.split('=').next().unwrap_or("").to_string();
                self.put(from, to, &new(&written))
            }
            (None, None) => self.text.clone(),
            (None, Some(_)) => {
                let at = self.all[self.end - 1].to;
                format!("{} {}{}", &self.text[..at], new(&format!("--{key}")), &self.text[at..])
            }
        }
    }
}
fn quoted(value: &str) -> String {
    if value.contains(char::is_whitespace) { format!("\"{value}\"") } else { value.into() }
}
/// Nothing that could start another program or leave the quotes.
fn safe(value: &str) -> bool {
    value.len() <= 400 && !value.is_empty() && value.chars().all(|c| c.is_alphanumeric() || " .,:/\\+-_()[]=~".contains(c)) && !value.ends_with('\\')
}

// ------------------------------------------------------------- what it can

#[derive(Clone, Debug, Default, PartialEq)]
struct Can {
    takes: bool,
    options: Vec<String>,
    about: String,
}
/// Reads `--help` of both programs: names, whether a value follows, the
/// allowed values and the explanation.
fn read_help(text: &str) -> BTreeMap<String, Can> {
    static NAME: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^(-{1,2}[A-Za-z0-9][\w-]*)(,?\s*)").unwrap());
    static SETS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"[\[{(<]([\w.-]+(?:\s*[|,]\s*[\w.-]+)+)[\]})>]").unwrap());
    static VALUES: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)(?:possible values|one of|allowed values)\s*:?\s*([\w.-]+(?:\s*(?:,|\|)\s*[\w.-]+)+)").unwrap());
    let mut out: BTreeMap<String, Can> = BTreeMap::new();
    let mut last: Vec<String> = vec![];
    for line in text.lines() {
        let inner = line.trim_start();
        if !inner.starts_with('-') || inner.starts_with("---") || line.len() - inner.len() > 12 {
            // Goes on with the explanation of the one before.
            if inner.is_empty() || line == inner {
                last.clear();
            }
            for name in &last {
                let c = out.get_mut(name).unwrap();
                if c.about.len() < 400 {
                    c.about = format!("{} {inner}", c.about).trim().to_string();
                }
            }
            continue;
        }
        let (mut rest, mut names, mut gap) = (inner, vec![], String::new());
        while let Some(m) = NAME.captures(rest) {
            let name = m[1].trim_start_matches('-').to_string();
            if m[1].starts_with("--") {
                names.push(name);
            }
            gap = m[2].to_string();
            rest = &rest[m[0].len()..];
            if !gap.starts_with(',') {
                break;
            }
        }
        if names.is_empty() {
            last.clear();
            continue;
        }
        // One space or "=" and then the value; more space and it is a switch.
        let rest = rest.strip_prefix('=').map_or((rest, gap == " "), |r| (r, true));
        let (value, about) = if rest.1 { rest.0.split_once("  ").unwrap_or((rest.0, "")) } else { ("", rest.0) };
        let can = Can { takes: !value.trim().is_empty(), options: split_set(&SETS, value), about: about.trim().into() };
        last = names.iter().filter(|n| !n.starts_with("no-") || names.len() == 1).cloned().collect();
        for n in &last {
            out.insert(n.clone(), can.clone());
        }
    }
    for c in out.values_mut() {
        if c.takes && c.options.is_empty() {
            c.options = VALUES.captures(&c.about).map(|m| parts(&m[1])).unwrap_or_else(|| split_set(&SETS, &c.about));
        }
    }
    out
}
fn split_set(sets: &Regex, text: &str) -> Vec<String> {
    sets.captures(text).map(|m| parts(&m[1])).unwrap_or_default()
}
fn parts(text: &str) -> Vec<String> {
    let all: Vec<String> = text.split([',', '|']).map(|p| p.trim().to_string()).filter(|p| !p.is_empty()).collect();
    if all.len() > 1 && all.len() <= 24 { all } else { vec![] }
}

// --------------------------------------------------------------- the whole

/// Where the command is written.
enum Place {
    Services,
    /// A script that the start command runs.
    Script(PathBuf),
}
struct Found {
    place: Place,
    line: Line,
}
pub struct Engines {
    dir: PathBuf,
    presets: PathBuf,
    control: Arc<Control>,
    timeline: Arc<Timeline>,
    hub: Arc<Hub>,
    help: Mutex<HashMap<String, (u64, BTreeMap<String, Can>)>>,
    run: Mutex<J>,
    busy: Mutex<()>,
}
impl Engines {
    pub fn new(dir: &Path, data: &Path, control: Arc<Control>, timeline: Arc<Timeline>, hub: Arc<Hub>) -> Engines {
        Engines { dir: dir.into(), presets: data.join("presets.json"), control, timeline, hub, help: Default::default(), run: Mutex::new(J::Null), busy: Default::default() }
    }
    fn find(&self, id: &str) -> Result<Found, String> {
        static SCRIPT: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"(?i)"([^"]+\.(?:ps1|bat|cmd))"|(\S+\.(?:ps1|bat|cmd))"#).unwrap());
        let (name, program, _) = engine_of(id).ok_or("no such engine")?;
        let def = self.control.services.find(id).map_err(|_| format!("{name} is not set up on the laptop."))?;
        let command = def.start_command.ok_or(format!("{name} has no start command on the laptop."))?;
        if let Some(line) = Line::read(&command, program) {
            return Ok(Found { place: Place::Services, line });
        }
        if let Some(m) = SCRIPT.captures(&command) {
            let path = PathBuf::from(m.get(1).or(m.get(2)).unwrap().as_str());
            let path = if path.is_absolute() { path } else { PathBuf::from(def.start_cwd.unwrap_or_default()).join(path) };
            let text = std::fs::read_to_string(&path).map_err(|e| format!("{} could not be read: {e}", path.display()))?;
            let line = Line::read(&text, program).ok_or(format!("{} does not start {name} in a way the app can read.", path.display()))?;
            if (line.exe..line.end).any(|i| line.all[i].text.starts_with(['$', '@'])) {
                return Err(format!("{} uses variables, so the app leaves it alone. Change it in Files.", path.display()));
            }
            return Ok(Found { place: Place::Script(path), line });
        }
        Err(format!("The start command of {name} is not one the app can read."))
    }
    /// What this version knows; empty when it does not say.
    fn can(&self, id: &str, program: &str) -> BTreeMap<String, Can> {
        let path = self.program_path(id, program);
        let stamp = std::fs::metadata(&path).ok().map_or(0, |m| m.len() ^ m.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map_or(0, |d| d.as_secs()));
        let key = path.to_string_lossy().into_owned();
        if let Some((s, c)) = self.help.lck().get(&key) {
            if *s == stamp {
                return c.clone();
            }
        }
        let args: &[&str] = if id == "basalt" { &["serve", "--help"] } else { &["--help"] };
        let text = capture(Command::new(&path).args(args), 20.0).map(|r| r.1).unwrap_or_default();
        let can = read_help(&text);
        self.help.lck().insert(key, (stamp, can.clone()));
        can
    }
    fn program_path(&self, id: &str, program: &str) -> PathBuf {
        let p = PathBuf::from(program);
        if p.is_absolute() {
            return p;
        }
        // "cd /d folder && basalt.exe": beside the folder it is started in.
        let cwd = self.control.services.find(id).ok().and_then(|d| d.start_cwd).filter(|c| !c.is_empty()).map(PathBuf::from);
        cwd.map(|c| c.join(&p)).filter(|p| p.is_file()).unwrap_or(p)
    }
    fn one(&self, id: &str) -> J {
        let Some((name, _, known)) = engine_of(id) else { return J::Null };
        let card = self.control.card(id);
        let mut out = json!({"id": id, "name": name, "running": flag(&card, "running"), "state": card["state"], "why": null, "settings": [], "model": null, "changed": 0});
        let found = match self.find(id) {
            Ok(f) => f,
            Err(e) => {
                out["why"] = json!(e);
                return out;
            }
        };
        let can = self.can(id, &found.line.program());
        if let Some((_, model)) = found.line.model() {
            let path = self.model_path(id, &model);
            out["model"] = json!({"path": model, "name": model_name(&model), "gb": std::fs::metadata(path).ok().map(|m| r1(m.len() as f64 / 1e9))});
        }
        let mut settings = vec![];
        let mut set = 0;
        let mut add = |key: &str, k: Option<&Known>| {
            let now = found.line.get(key);
            let c = can.get(key);
            if now.is_none() && c.is_none() {
                return;
            }
            set += now.is_some() as i32;
            let value = now.as_ref().map(|v| v.clone().unwrap_or("true".into()));
            let takes = c.map_or(!matches!(now, Some(None)), |c| c.takes);
            let mut options = c.map(|c| c.options.clone()).unwrap_or_default();
            if let (false, Some(v)) = (options.is_empty(), &value) {
                if !options.contains(v) {
                    options.push(v.clone()); // what runs now is allowed
                }
            }
            let number = value.as_deref().is_some_and(|v| v.parse::<f64>().is_ok()) || k.is_some_and(|k| !k.4.is_empty());
            let on_off = options.iter().any(|o| o == "on") && options.iter().any(|o| o == "off") && options.len() == 2;
            settings.push(json!({"key": key, "name": k.map_or(plain(key), |k| k.1.to_string()), "about": k.map(|k| k.2).filter(|a| !a.is_empty()).map(str::to_string).unwrap_or_else(|| cut(&c.map(|c| c.about.clone()).unwrap_or_default(), 220)),
                "help": c.map(|c| cut(&c.about, 400)).unwrap_or_default(), "group": k.map_or("Everything else", |k| k.3), "unit": k.map_or("", |k| k.4),
                "kind": if !takes { "switch" } else if on_off { "onoff" } else if !options.is_empty() { "choice" } else if number { "number" } else { "text" },
                "options": options, "value": value}));
        };
        for k in known {
            add(k.0, Some(k));
        }
        let more: Vec<String> = can.keys().cloned().chain(found.line.flags().into_iter().map(|f| f.0)).collect::<std::collections::BTreeSet<_>>().into_iter()
            .filter(|k| !HIDDEN.contains(&k.as_str()) && !known.iter().any(|n| n.0 == k)).collect();
        for key in more {
            add(&key, None);
        }
        out["settings"] = json!(settings);
        out["changed"] = json!(set);
        out["command"] = json!(found.line.text);
        out
    }
    fn model_path(&self, id: &str, model: &str) -> PathBuf {
        self.program_path(id, model)
    }
    /// Model files beside the one in use.
    fn models(&self, engines: &[J]) -> Vec<J> {
        let mut out: Vec<J> = vec![];
        for e in engines {
            let id = txt(e, "id");
            let now = txt(&e["model"], "path");
            let Some(folder) = self.model_path(&id, &now).parent().map(Path::to_path_buf).filter(|_| !now.is_empty()) else { continue };
            let ending = if id == "basalt" { "basalt" } else { "gguf" };
            let mut found: Vec<PathBuf> = std::fs::read_dir(&folder).into_iter().flatten().flatten().map(|f| f.path()).collect();
            found.sort();
            for f in found.into_iter().filter(|f| f.extension().is_some_and(|x| x.eq_ignore_ascii_case(ending))).take(100) {
                let name = f.file_name().unwrap_or_default().to_string_lossy().into_owned();
                let lower = name.to_lowercase();
                if lower.contains("mmproj") || (lower.contains("-of-") && !lower.contains("-00001-of-")) {
                    continue;
                }
                let meta = std::fs::metadata(&f).ok();
                out.push(json!({"engine": id, "path": f.to_string_lossy(), "name": model_name(&name), "gb": meta.as_ref().map(|m| r1(m.len() as f64 / 1e9)), "used": f == self.model_path(&id, &now)}));
            }
        }
        out
    }
    pub fn public(&self) -> J {
        let engines: Vec<J> = ["basalt", "llamaserver"].into_iter().filter(|id| self.control.services.find(id).is_ok()).map(|id| self.one(id)).collect();
        let models = self.models(&engines);
        json!({"engines": engines, "models": models, "presets": self.presets(), "run": self.state()})
    }
    pub fn state(&self) -> J {
        self.run.lck().clone()
    }

    // ------------------------------------------------------------- changes

    fn write(&self, id: &str, place: &Place, text: &str) -> Result<Vec<u8>, String> {
        let path = match place {
            Place::Script(p) => p.clone(),
            Place::Services => self.dir.join("services.json"),
        };
        let before = std::fs::read(&path).unwrap_or_default();
        match place {
            Place::Script(_) => write_atomic(&path, text.as_bytes(), true).map_err(|e| e.to_string())?,
            Place::Services => {
                let source = if before.is_empty() { crate::services::example().as_bytes().to_vec() } else { before.clone() };
                let mut all = parse_json(&source).map_err(|e| format!("services.json: {e}"))?;
                let entry = all["services"].as_array_mut().into_iter().flatten().find(|s| s["id"] == id).ok_or("it is no longer in services.json")?;
                entry["start"]["command"] = json!(text);
                write_json_pretty(&path, &all).map_err(|e| e.to_string())?;
            }
        }
        Ok(before)
    }
    fn back(&self, place: &Place, before: &[u8]) -> bool {
        let path = match place {
            Place::Script(p) => p.clone(),
            Place::Services => self.dir.join("services.json"),
        };
        if before.is_empty() { std::fs::remove_file(path).is_ok() } else { write_atomic(&path, before, true).is_ok() }
    }
    /// {"values": {key: text or null}, "model": path?}. Returns at once; how
    /// it goes is in `state`.
    pub fn apply(self: &Arc<Self>, id: &str, body: &J, title: &str) -> Result<J, String> {
        let found = self.find(id)?;
        let mut text = found.line.text.clone();
        let program = engine_of(id).unwrap().1;
        let can = self.can(id, &found.line.program());
        let again = |t: &str| Line::read(t, program).ok_or("the command got lost".to_string());
        if let Some(model) = body["model"].as_str().filter(|m| !m.is_empty()) {
            if !safe(model) || !self.model_path(id, model).is_file() {
                return Err("This model file is not there.".into());
            }
            let line = again(&text)?;
            let (at, _) = line.model().ok_or("The start command names no model.")?;
            text = line.put(at, at + 1, &quoted(model));
        }
        for (key, value) in body["values"].as_object().into_iter().flatten() {
            let line = again(&text)?;
            let known = line.get(key).is_some() || can.contains_key(key) || (can.is_empty() && engine_of(id).unwrap().2.iter().any(|k| k.0 == key));
            if HIDDEN.contains(&key.as_str()) || !known {
                return Err(format!("This version does not know --{key}."));
            }
            let value = (!value.is_null()).then(|| text_of(value));
            if value.as_deref().is_some_and(|v| !safe(v)) {
                return Err(format!("This value is not possible for --{key}."));
            }
            text = line.with(key, value.as_deref());
        }
        let Ok(one) = self.busy.try_lock() else { return Err("The model is just being changed.".into()) };
        drop(one);
        *self.run.lck() = json!({"running": true, "ok": null, "engine": id, "title": title, "step": "write", "message": "", "since": now()});
        let me = self.clone();
        let (id, title) = (id.to_string(), title.to_string());
        once("engine", move || {
            let _one = me.busy.lck();
            let result = me.change(&id, &found, &text);
            let (ok, message) = match &result {
                Ok(m) => (true, m.clone()),
                Err(m) => (false, m.clone()),
            };
            me.timeline.add("service", &format!("{title}: {message}"), if ok { "info" } else { "bad" });
            let mut run = me.run.lck();
            run["running"] = json!(false);
            run["ok"] = json!(ok);
            run["message"] = json!(message);
            let now = run.clone();
            drop(run);
            me.hub.publish("engine", now);
        });
        Ok(self.state())
    }
    fn step(&self, step: &str, message: &str) {
        let mut run = self.run.lck();
        run["step"] = json!(step);
        run["message"] = json!(message);
        let now = run.clone();
        drop(run);
        self.hub.publish("engine", now);
    }
    fn change(&self, id: &str, found: &Found, text: &str) -> Result<String, String> {
        if text == found.line.text {
            return Ok("nothing had to be changed".into());
        }
        let name = engine_of(id).unwrap().0;
        let was = flag(&self.control.card(id), "running");
        let before = self.write(id, &found.place, text)?;
        if !was {
            return Ok(format!("saved, for the next start of {name}"));
        }
        self.step("stop", "");
        if !self.control.act(id, "stop", false).is_ok_and(|r| flag(&r, "ok")) {
            self.back(&found.place, &before);
            return Err("the model did not stop, so nothing was changed".into());
        }
        let Err(why) = self.start_and_ask(id) else { return Ok("it runs and answers".into()) };
        self.step("back", &why);
        let _ = self.control.act(id, "stop", false);
        let good = self.back(&found.place, &before) && self.start_and_ask(id).is_ok();
        Err(if good { format!("{why}. Your old settings are running again.") } else { format!("{why}, and the old settings did not start either. Its log says why.") })
    }
    fn start_and_ask(&self, id: &str) -> Result<(), String> {
        self.step("start", "");
        let _ = self.control.act(id, "start", true).map_err(|p| p.text())?;
        let began = now();
        let ready = self.control.until_ready(id, 900.0, |card| {
            let s = (now() - began) as i64;
            self.step("start", &if s > 2 { format!("{} for {s} s", if card["state"] == "loading" { "loading the model" } else { "starting" }) } else { String::new() });
        });
        if ready != Some(true) {
            let card = self.control.card(id);
            let tail: Vec<String> = list(&card, "log_tail").iter().map(text_of).filter(|l| !l.trim().is_empty()).collect();
            return Err(tail.last().map_or("it did not start".into(), |l| format!("it did not start: {}", cut(l.trim(), 220))));
        }
        self.step("test", "");
        let port = self.control.services.find(id).ok().and_then(|d| d.port).unwrap_or(8080);
        let body = json!({"model": "default", "max_tokens": 16, "messages": [{"role": "user", "content": "Say OK."}]}).to_string();
        match client::fetch("POST", &format!("http://127.0.0.1:{port}/v1/chat/completions"), &[("Content-Type", "application/json")], Some(body.as_bytes()), 180.0) {
            Ok((200, data)) if parse_json(&data).is_ok_and(|v| !list(&v, "choices").is_empty()) => Ok(()),
            Ok((status, _)) => Err(format!("it starts but does not answer (HTTP {status})")),
            Err(e) => Err(format!("it starts but does not answer: {e}")),
        }
    }

    // ------------------------------------------------------------- presets

    fn stored(&self) -> J {
        let v = read_json(&self.presets).unwrap_or(J::Null);
        if v["list"].is_array() {
            return v;
        }
        let of = |id: &str, name: &str, icon: &str, about: &str, basalt: J, llama: J| json!({"id": id, "name": name, "icon": icon, "about": about, "values": {"basalt": basalt, "llamaserver": llama}});
        json!({"active": "everyday", "base": {}, "list": [
            of("everyday", "Everyday", "sun", "Your own settings", json!({}), json!({})),
            of("fast", "Fast", "zap", "Short context, one answer at a time", json!({"max-context": "32768", "parallel": "1"}), json!({"ctx-size": "32768", "parallel": "1"})),
            of("long", "Very long", "book", "The longest context", json!({"max-context": "262144"}), json!({"ctx-size": "262144"})),
            of("save", "Save power", "leaf", "Little memory, for the battery", json!({"max-context": "16384", "parallel": "1"}), json!({"ctx-size": "16384", "parallel": "1"}))]})
    }
    pub fn presets(&self) -> J {
        let s = self.stored();
        json!({"active": s["active"], "list": s["list"]})
    }
    /// Saves one; without an id it is a new one.
    pub fn save_preset(&self, body: &J) -> Result<J, String> {
        let mut s = self.stored();
        let name = cut(txt(body, "name").trim(), 40);
        if name.is_empty() {
            return Err("Give it a name.".into());
        }
        for (_, values) in body["values"].as_object().into_iter().flatten() {
            if values.as_object().into_iter().flatten().any(|(k, v)| HIDDEN.contains(&k.as_str()) || !safe(k) || !(v.is_null() || safe(&text_of(v)))) {
                return Err("One of the values is not possible.".into());
            }
        }
        let id = Some(txt(body, "id")).filter(|i| !i.is_empty()).unwrap_or_else(|| token(6));
        let new = json!({"id": id, "name": name, "icon": cut(&txt(body, "icon"), 30), "about": cut(&txt(body, "about"), 120), "values": body["values"]});
        let all = s["list"].as_array_mut().unwrap();
        let room = all.len() < 20;
        match all.iter_mut().find(|p| p["id"] == id.as_str()) {
            Some(p) => *p = new,
            None if room => all.push(new),
            None => return Err("20 presets are the most.".into()),
        }
        write_json(&self.presets, &s).map_err(|e| e.to_string())?;
        Ok(self.presets())
    }
    pub fn delete_preset(&self, id: &str) -> Result<J, String> {
        let mut s = self.stored();
        if id == "everyday" {
            return Err("Everyday holds your own settings and stays.".into());
        }
        s["list"].as_array_mut().unwrap().retain(|p| p["id"] != id);
        if s["active"] == id {
            s["active"] = J::Null;
        }
        write_json(&self.presets, &s).map_err(|e| e.to_string())?;
        Ok(self.presets())
    }
    /// Sets what the preset names; everything another preset had changed
    /// goes back to what it was in "Everyday".
    pub fn use_preset(self: &Arc<Self>, id: &str) -> Result<J, String> {
        let mut s = self.stored();
        let all = list(&s, "list").to_vec();
        let preset = all.iter().find(|p| p["id"] == id).ok_or("This preset is gone.")?.clone();
        let engine = ["basalt", "llamaserver"].into_iter().find(|e| flag(&self.control.card(e), "running"))
            .or_else(|| ["basalt", "llamaserver"].into_iter().find(|e| self.find(e).is_ok())).ok_or("No engine is set up on the laptop.")?;
        let found = self.find(engine)?;
        let mut keys: Vec<String> = all.iter().filter_map(|p| p["values"][engine].as_object()).flat_map(|o| o.keys().cloned()).collect();
        keys.sort();
        keys.dedup();
        if !s["base"].is_object() {
            s["base"] = json!({});
        }
        let everyday = s["active"] == "everyday" || s["active"].is_null();
        let mut values = json!({});
        for key in &keys {
            let current = found.line.get(key).map(|v| v.unwrap_or("true".into()));
            if everyday || !s["base"][engine].as_object().is_some_and(|b| b.contains_key(key)) {
                s["base"][engine][key.as_str()] = json!(current);
            }
            let wanted = preset["values"][engine].as_object().and_then(|o| o.get(key)).cloned().unwrap_or_else(|| s["base"][engine][key.as_str()].clone());
            if wanted != json!(current) {
                values[key.as_str()] = wanted;
            }
        }
        let can = self.can(engine, &found.line.program());
        if let Some(v) = values.as_object_mut() {
            // A setting this version lacks must not stop the others.
            v.retain(|k, _| can.is_empty() || can.contains_key(k) || found.line.get(k).is_some());
        }
        let run = self.apply(engine, &json!({"values": values}), &format!("Preset {}", txt(&preset, "name")))?;
        // Remembered only when it really runs.
        let (me, id) = (self.clone(), id.to_string());
        once("preset", move || {
            while flag(&me.state(), "running") {
                sleep(0.3);
            }
            if me.state()["ok"] == true {
                s["active"] = json!(id);
                let _ = write_json(&me.presets, &s);
                me.hub.publish("engine", me.state());
            }
        });
        Ok(run)
    }
}
fn plain(key: &str) -> String {
    let text = key.replace('-', " ");
    let mut c = text.chars();
    c.next().map(|f| f.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_default()
}
/// "C:\Ai Model\Qwen4-35B-A3B-abliterated-NVFP4.basalt" -> "Qwen4 35B"
fn model_name(path: &str) -> String {
    static PART: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)^(.*?)[-_ ]+(\d+(?:\.\d+)?[bm])(?:[-_ .]|$)").unwrap());
    let file = path.rsplit(['\\', '/']).next().unwrap_or(path);
    let stem = file.rsplit_once('.').map_or(file, |(s, _)| s);
    let short = PART.captures(stem).map(|m| format!("{} {}", &m[1], m[2].to_uppercase())).unwrap_or(stem.to_string());
    short.replace(['_', '-'], " ")
}

#[cfg(test)]
mod tests {
    use super::*;
    const REAL: &str = r#"cd /d "C:\Ai Model\basalt-v0.9.0\bin" && basalt.exe serve "C:\Ai Model\Qwen4-35B-A3B-abliterated-NVFP4.basalt" --max-context 262144 --ple-io direct --port 8080 --kv nvfp4 --kv-resident 20480"#;
    #[test]
    fn reads_and_changes_the_real_command() {
        let l = Line::read(REAL, "basalt").unwrap();
        assert_eq!((l.get("max-context"), l.get("kv"), l.get("vision")), (Some(Some("262144".into())), Some(Some("nvfp4".into())), None));
        assert_eq!(model_name(&l.model().unwrap().1), "Qwen4 35B");
        assert_eq!(l.with("max-context", Some("32768")), REAL.replace("262144", "32768"));
        assert_eq!(l.with("kv-resident", None), REAL.replace(" --kv-resident 20480", ""));
        assert_eq!(l.with("lazy", Some("true")), format!("{REAL} --lazy"));
        assert_eq!(l.with("nothing", None), REAL);
        let both = Line::read(&l.with("parallel", Some("2")), "basalt").unwrap();
        assert_eq!(both.get("parallel"), Some(Some("2".into())));
        assert_eq!(l.put(l.model().unwrap().0, l.model().unwrap().0 + 1, "\"D:\\x y.basalt\""), REAL.replace(r"C:\Ai Model\Qwen4-35B-A3B-abliterated-NVFP4.basalt", r"D:\x y.basalt"));
    }
    #[test]
    fn stays_inside_its_own_command() {
        let l = Line::read("basalt serve m.basalt --lazy > out.log 2>&1", "basalt").unwrap();
        assert_eq!(l.with("parallel", Some("2")), "basalt serve m.basalt --lazy --parallel 2 > out.log 2>&1");
        let script = "# starts it\n& \"C:\\llama\\llama-server.exe\" `\n  -m \"D:\\M\\gemma-3-4b.gguf\" `\n  -c 8192 -ngl 99 `\n  --flash-attn on\nWrite-Host \"over\"\n";
        let l = Line::read(script, "llama-server").unwrap();
        assert_eq!((l.get("ctx-size"), l.get("gpu-layers"), l.model().unwrap().1.as_str()), (Some(Some("8192".into())), Some(Some("99".into())), "D:\\M\\gemma-3-4b.gguf"));
        assert_eq!(l.with("ctx-size", Some("4096")), script.replace("-c 8192", "-c 4096"));
        assert_eq!(l.with("parallel", Some("1")), script.replace("--flash-attn on", "--flash-attn on --parallel 1"));
        assert_eq!(l.with("seed", Some("-1")).matches("--seed -1").count(), 1);
        assert_eq!(Line::read("x --seed -1 --lazy", "x").unwrap().get("seed"), Some(Some("-1".into())), "a negative number is a value");
    }
    #[test]
    fn nothing_gets_out_of_the_quotes() {
        for bad in ["a\"b", "1 & calc", "%PATH%", "a|b", "$(x)", "a\nb", "", "`x`", "a;b", "C:\\x\\", "a^b", "<a", "!x!"] {
            assert!(!safe(bad), "{bad:?}");
        }
        assert!(["262144", "q4_0", "0.95", r"C:\Ai Model\a (1).gguf", "-1", "k8v4"].iter().all(|v| safe(v)));
    }
    #[test]
    fn understands_three_kinds_of_help() {
        let argparse = read_help("usage: basalt serve\n\noptions:\n  -h, --help            show this\n  --max-context N       longest context\n                        in tokens (default: 8192)\n  --kv {fp16,int8,nvfp4}  format\n  --lazy                load on demand\n");
        assert_eq!(argparse["max-context"], Can { takes: true, options: vec![], about: "longest context in tokens (default: 8192)".into() });
        assert_eq!(argparse["kv"].options, ["fp16", "int8", "nvfp4"]);
        assert!(!argparse["lazy"].takes);
        let llama = read_help("-c,    --ctx-size N                     size of the prompt context\n                                        (env: LLAMA_ARG_CTX_SIZE)\n-ngl,  --gpu-layers, --n-gpu-layers N   max. number of layers\n-fa,   --flash-attn [on|off|auto]       set Flash Attention use\n--mlock                                 force system to keep model in RAM\n--jinja, --no-jinja                     whether to use jinja\n");
        assert!(llama["ctx-size"].takes && llama["gpu-layers"].takes && llama["n-gpu-layers"].takes && !llama["mlock"].takes && !llama["jinja"].takes, "{llama:?}");
        assert_eq!(llama["flash-attn"].options, ["on", "off", "auto"]);
        assert!(llama["ctx-size"].about.starts_with("size of the prompt context"));
        let clap = read_help("Options:\n      --parallel <N>\n          Answers at once [default: 1]\n      --vision <MODE>\n          Pictures [possible values: off, on, cpu]\n      --lazy\n          Load on demand\n");
        assert!(clap["parallel"].takes && !clap["lazy"].takes, "{clap:?}");
        assert_eq!(clap["vision"].options, ["off", "on", "cpu"]);
    }
    #[test]
    fn names() {
        assert_eq!([model_name("gemma-3-4b-it-Q4.gguf"), model_name("/x/ERNIE_5.5_Flash.basalt"), plain("ple-io")], ["gemma 3 4B", "ERNIE 5.5 Flash", "Ple io"]);
    }
}
