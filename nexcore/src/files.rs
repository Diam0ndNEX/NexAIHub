//! Every drive and folder of the laptop, for the owner's devices. Nothing is
//! ever replaced: a second "a.txt" becomes "a (2).txt". Links are shown but
//! never followed when copying, deleting or searching, because Windows has
//! some that lead in a circle.

use crate::chatfiles::{may_hold_passwords, modified, read_all_1252, real, user_folder};
use crate::insights::Timeline;
use crate::os;
use crate::undo::Undo;
use crate::util::*;
use serde_json::json;
use std::collections::HashMap;
use std::fs;
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

/// (code for the app, words for the owner)
#[derive(Debug)]
pub struct Trouble(pub &'static str, pub String);
pub type Res<T> = Result<T, Trouble>;
fn no<T>(text: impl Into<String>) -> Res<T> {
    Err(Trouble("file", text.into()))
}
impl From<std::io::Error> for Trouble {
    fn from(e: std::io::Error) -> Trouble {
        use std::io::ErrorKind::*;
        let text = match e.kind() {
            PermissionDenied => "Windows does not let NexCore in here. It belongs to the system or another account, or a program has it open.".into(),
            NotFound => "That is no longer there.".into(),
            StorageFull => "The drive is full.".into(),
            _ if e.raw_os_error() == Some(32) => "Another program has this open right now.".into(),
            _ => format!("It did not work: {e}"),
        };
        Trouble("file", text)
    }
}

const MOST_ENTRIES: usize = 5000;
const MOST_TEXT: u64 = 2 << 20;
const MOST_FOUND: usize = 500;

// ------------------------------------------------------------------- paths

/// A whole path as the app sends it, tidied up.
pub fn place(raw: &str) -> Res<PathBuf> {
    let text = raw.trim().trim_matches('"');
    let path = match text.strip_prefix('~') {
        Some(rest) => user_folder().join(rest.trim_start_matches(['/', '\\'])),
        // "C:" alone would mean "wherever that drive is at the moment".
        None if cfg!(windows) && text.len() == 2 && text.ends_with(':') => PathBuf::from(format!("{text}\\")),
        None => PathBuf::from(text),
    };
    if text.is_empty() || !path.is_absolute() {
        return no("Give the whole path, like C:\\AI\\Projects.");
    }
    if text.starts_with(r"\\.\") || text.starts_with(r"\\?\") || text.contains('\0') {
        return no("That is not a file or folder.");
    }
    for part in path.components() {
        match part {
            Component::ParentDir => return no("Without \"..\" please."),
            // "a.txt:x" is a hidden second content of a.txt.
            Component::Normal(n) if cfg!(windows) && n.to_string_lossy().contains(':') => return no("A name can't contain \":\"."),
            _ => {}
        }
    }
    Ok(std::path::absolute(&path)?.components().collect())
}
fn shown(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}
fn name_of(path: &Path) -> String {
    path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| shown(path))
}
/// A name for something new.
fn good_name(raw: &str) -> Res<String> {
    let name = raw.trim();
    let device = name.split('.').next().unwrap_or("").to_lowercase();
    let reserved = matches!(device.as_str(), "con" | "prn" | "aux" | "nul") || (device.len() == 4 && (device.starts_with("com") || device.starts_with("lpt")) && device.ends_with(|c: char| c.is_ascii_digit()));
    if name.is_empty() || name.len() > 240 || matches!(name, "." | "..") || name.ends_with('.') || reserved || name.contains(|c: char| "<>:\"/\\|?*".contains(c) || (c as u32) < 32) {
        return no(format!("\"{}\" can't be used as a name.", cut(name, 60)));
    }
    Ok(name.to_string())
}
fn there(path: &Path) -> bool {
    path.symlink_metadata().is_ok()
}
/// "a.txt", or "a (2).txt" when that is taken.
pub fn free(folder: &Path, name: &str) -> Res<PathBuf> {
    let (stem, end) = name.rsplit_once('.').filter(|p| !p.0.is_empty()).map_or((name, String::new()), |(a, b)| (a, format!(".{b}")));
    std::iter::once(folder.join(name)).chain((2..10_000).map(|n| folder.join(format!("{stem} ({n}){end}")))).find(|p| !there(p)).ok_or(Trouble("file", "Too many files with this name.".into()))
}
/// What the laptop can't do without, or what would take everything along.
fn precious(path: &Path) -> bool {
    let path = real(path);
    if path.parent().is_none() {
        return true;
    }
    let mut keep = vec![user_folder()];
    for name in ["SystemRoot", "ProgramFiles", "ProgramFiles(x86)", "ProgramData", "APPDATA", "LOCALAPPDATA", "PUBLIC"] {
        keep.extend(std::env::var_os(name).map(PathBuf::from));
    }
    let windows = std::env::var_os("SystemRoot").map(|p| real(Path::new(&p)));
    keep.iter().any(|k| real(k).starts_with(&path)) || windows.is_some_and(|w| path.starts_with(w))
}

// ----------------------------------------------------------------- looking

#[cfg(windows)]
fn attributes(info: &fs::Metadata) -> u32 {
    std::os::windows::fs::MetadataExt::file_attributes(info)
}
fn entry(path: &Path, info: &fs::Metadata, own: &[PathBuf]) -> J {
    let name = name_of(path);
    #[cfg(windows)]
    let (hidden, system, folder_bit) = (attributes(info) & 2 != 0, attributes(info) & 4 != 0, attributes(info) & 16 != 0);
    #[cfg(not(windows))]
    let (hidden, system, folder_bit) = (name.starts_with('.'), false, info.is_dir());
    let link = info.file_type().is_symlink();
    let folder = folder_bit || (link && fs::metadata(path).is_ok_and(|m| m.is_dir()));
    json!({"name": name, "path": shown(path), "folder": folder, "size": if folder { J::Null } else { json!(info.len()) }, "modified": modified(info),
           "hidden": hidden || system, "link": link, "secret": secret(path, own)})
}
/// May hold passwords or keys: the app asks for Face ID first.
fn secret(path: &Path, own: &[PathBuf]) -> bool {
    may_hold_passwords(path) || own.iter().any(|o| path.starts_with(o))
}

type Task = Box<dyn FnOnce(&Work) -> Res<String> + Send>;

pub struct Files {
    own: Vec<PathBuf>,
    timeline: Arc<Timeline>,
    works: Mutex<HashMap<String, Arc<Work>>>,
    undo: Arc<Undo>,
}
impl Files {
    pub fn new(own: &[&Path], timeline: Arc<Timeline>, undo: PathBuf) -> Files {
        Files { undo: Arc::new(Undo::new(undo)), timeline, own: own.iter().map(|p| p.to_path_buf()).collect(), works: Default::default() }
    }
    /// What was done from a phone can be read later.
    fn note(&self, text: String) {
        say(&format!("[files] {text}"));
        self.timeline.add("files", &text, "info");
    }
    pub fn places(&self) -> J {
        let home = user_folder();
        let mut places: Vec<(&str, PathBuf)> = vec![("Home", home.clone())];
        for name in ["Desktop", "Documents", "Downloads", "Pictures", "Videos", "Music"] {
            // OneDrive moves some of them.
            places.extend([home.join(name), home.join("OneDrive").join(name)].into_iter().find(|p| p.is_dir()).map(|p| (name, p)));
        }
        if cfg!(windows) {
            places.insert(1, ("AI", r"C:\AI".into()));
        }
        let places: Vec<J> = places.iter().filter(|p| p.1.is_dir()).map(|(n, p)| json!({"name": n, "path": shown(p)})).collect();
        json!({"drives": os::drives(), "places": places})
    }
    pub fn list(&self, raw: &str) -> Res<J> {
        let path = place(raw)?;
        let mut entries: Vec<(bool, String, J)> = vec![];
        for item in fs::read_dir(&path)?.flatten() {
            let Ok(info) = item.metadata() else { continue };
            let e = entry(&item.path(), &info, &self.own);
            entries.push((e["folder"] != true, txt(&e, "name").to_lowercase(), e));
        }
        entries.sort_by(|a, b| (a.0, &a.1).cmp(&(b.0, &b.1)));
        let count = entries.len();
        Ok(json!({"path": shown(&path), "parent": path.parent().map(shown), "count": count, "more": count > MOST_ENTRIES,
                  "entries": entries.into_iter().take(MOST_ENTRIES).map(|e| e.2).collect::<Vec<J>>()}))
    }
    pub fn info(&self, raw: &str) -> Res<J> {
        let path = place(raw)?;
        let info = path.symlink_metadata()?;
        let mut e = entry(&path, &info, &self.own);
        let seconds = |t: std::io::Result<std::time::SystemTime>| t.ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_secs_f64());
        e["created"] = json!(seconds(info.created()));
        e["opened"] = json!(seconds(info.accessed()));
        e["read_only"] = json!(info.permissions().readonly());
        e["target"] = json!(fs::read_link(&path).ok().map(|p| shown(&p)));
        e["precious"] = json!(precious(&path));
        Ok(e)
    }
    pub fn file(&self, raw: &str) -> Res<PathBuf> {
        let path = place(raw)?;
        if path.is_dir() {
            return no("That is a folder. Zip it to take it along.");
        }
        if !path.is_file() {
            return no("That file is no longer there.");
        }
        Ok(path)
    }

    // ------------------------------------------------------------- texts

    pub fn text(&self, raw: &str) -> Res<J> {
        let path = self.file(raw)?;
        let info = fs::metadata(&path)?;
        if info.len() > MOST_TEXT {
            return Err(Trouble("too_large", "This file is too long to edit on the phone (over 2 MB).".into()));
        }
        let data = fs::read(&path)?;
        let Some((text, encoding)) = Letters::read(&data) else {
            return Err(Trouble("binary", "This is not a text file.".into()));
        };
        let crlf = text.matches("\r\n").count();
        let windows = crlf * 2 > text.matches('\n').count();
        Ok(json!({"path": shown(&path), "text": text.replace("\r\n", "\n"), "encoding": encoding.name(), "crlf": windows,
                  "modified": modified(&info), "size": info.len(), "read_only": info.permissions().readonly()}))
    }
    /// `seen` is the time of the version the phone has, so that a change made
    /// on the laptop meanwhile is not lost.
    pub fn write_text(&self, body: &J) -> Res<J> {
        let path = self.file(&txt(body, "path"))?;
        let text = body["text"].as_str().ok_or(Trouble("bad_request", "text is required".into()))?;
        let before = fs::metadata(&path)?;
        let seen = body["modified"].as_f64();
        if !flag(body, "anyway") && seen.is_none_or(|s| (s - modified(&before)).abs() > 0.001) {
            return Err(Trouble("changed", "This file was changed on the laptop meanwhile.".into()));
        }
        if before.permissions().readonly() {
            return no("This file is read-only.");
        }
        let letters = Letters::named(&txt(body, "encoding"));
        let text = text.replace("\r\n", "\n");
        let text = if flag(body, "crlf") { text.replace('\n', "\r\n") } else { text };
        let data = letters.write(&text).ok_or(Trouble("encoding", "This file uses the old Windows letters, and the text has some it can't hold. Save it as UTF-8?".into()))?;
        // Written beside it and then exchanged, so half a file can't happen.
        let target = fs::canonicalize(&path)?;
        let beside = target.with_file_name(format!(".{}.{}.tmp", name_of(&target), hex(&random(4))));
        let old = fs::read(&target)?;
        let done = (|| {
            let mut f = fs::File::create_new(&beside)?;
            f.write_all(&data)?;
            f.sync_all()?;
            drop(f);
            os::exchange(&beside, &target)
        })();
        if let Err(e) = done {
            let _ = fs::remove_file(&beside);
            return Err(e.into());
        }
        // Passwords are not copied to a second place.
        if old != data && !secret(&path, &self.own) {
            self.undo.keep(&path, &old);
        }
        self.note(format!("Edited {}", shown(&path)));
        self.text(&shown(&path))
    }

    pub fn steps(&self) -> J {
        self.undo.public()
    }
    pub fn versions(&self, raw: &str) -> Res<J> {
        Ok(self.undo.versions(&place(raw)?))
    }
    pub fn version(&self, raw: &str, id: &str) -> Res<J> {
        let data = self.undo.version(&place(raw)?, id).ok_or(Trouble("not_found", "This version is no longer there.".into()))?;
        let (text, _) = Letters::read(&data).ok_or(Trouble("binary", "This is not a text.".into()))?;
        Ok(json!({"text": text.replace("\r\n", "\n")}))
    }

    // -------------------------------------------------------- small changes

    pub fn make(&self, body: &J) -> Res<J> {
        let folder = place(&txt(body, "folder"))?;
        let name = good_name(&txt(body, "name"))?;
        let path = folder.join(&name);
        if there(&path) {
            return Err(Trouble("exists", format!("There is already something called \"{name}\".")));
        }
        if flag(body, "file") {
            fs::File::create_new(&path)?;
        } else {
            fs::create_dir(&path)?;
        }
        self.info(&shown(&path))
    }
    pub fn rename(&self, body: &J) -> Res<J> {
        let from = place(&txt(body, "path"))?;
        let name = good_name(&txt(body, "name"))?;
        if precious(&from) {
            return no("Windows or your account needs this folder under its name.");
        }
        let to = from.with_file_name(&name);
        // "a.txt" to "A.txt" is the same file on Windows.
        if there(&to) && real(&to) != real(&from) {
            return Err(Trouble("exists", format!("There is already something called \"{name}\".")));
        }
        fs::rename(&from, &to)?;
        self.undo.moved("rename", &[(from.clone(), to.clone())]);
        self.note(format!("Renamed {} to {name}", shown(&from)));
        self.info(&shown(&to))
    }
    pub fn receive(&self, folder: &str, name: &str, from: &mut dyn Read, length: u64) -> Res<J> {
        let folder = place(folder)?;
        if !folder.is_dir() {
            return no("That folder is no longer there.");
        }
        if room(&folder).is_some_and(|free| free < length) {
            return no("There is not enough space on that drive.");
        }
        let name = good_name(&name.replace(|c: char| "<>:\"/\\|?*".contains(c) || (c as u32) < 32, "_"))?;
        // Under another name until it is complete.
        let part = folder.join(format!(".nexcore-{}.part", hex(&random(6))));
        let done = (|| {
            let mut to = fs::File::create_new(&part)?;
            let n = std::io::copy(from, &mut to)?;
            if n != length {
                return Err(std::io::Error::other("it did not arrive completely"));
            }
            Ok(())
        })();
        let moved = done.map_err(Trouble::from).and_then(|_| {
            let path = free(&folder, &name)?;
            fs::rename(&part, &path)?;
            Ok(path)
        });
        if moved.is_err() {
            let _ = fs::remove_file(&part);
        }
        let path = moved?;
        self.note(format!("Received {}", shown(&path)));
        self.info(&shown(&path))
    }
    pub fn open(&self, raw: &str) -> Res<J> {
        let path = place(raw)?;
        if !there(&path) {
            return no("That is no longer there.");
        }
        if !os::has_desktop() {
            return no("The bridge was started before login, so it can't open windows. Log in, then restart it from Start Everything.bat.");
        }
        os::open_with_default(&path).map_err(|e| Trouble("file", e))?;
        Ok(json!({"ok": true, "message": "Opened on the laptop"}))
    }

    // ---------------------------------------------------------- long work

    pub fn start(&self, body: &J) -> Res<J> {
        let action = txt(body, "action");
        if action == "undo" {
            let id = txt(body, "step");
            let pairs = self.undo.step(&id).ok_or(Trouble("not_found", "This can no longer be taken back.".into()))?;
            let undo = self.undo.clone();
            return self.launch(action, Box::new(move |w| {
                let text = take_back(w, &pairs)?;
                undo.forget(&id);
                Ok(text)
            }));
        }
        let paths: Vec<PathBuf> = list(body, "paths").iter().map(|p| place(&text_of(p))).collect::<Res<_>>()?;
        if paths.is_empty() || paths.len() > 5000 {
            return Err(Trouble("bad_request", "paths are required".into()));
        }
        if let Some(gone) = paths.iter().find(|p| !there(p)) {
            return no(format!("{} is no longer there.", name_of(gone)));
        }
        let to = || -> Res<PathBuf> {
            let to = place(&txt(body, "to"))?;
            if to.is_dir() { Ok(to) } else { no("The folder to put it in is no longer there.") }
        };
        let forever = flag(body, "forever");
        let what: Task = match action.as_str() {
            "copy" | "move" => {
                let (to, moving) = (to()?, action == "move");
                let goal = real(&to);
                for p in &paths {
                    if p.is_dir() && goal.starts_with(real(p)) {
                        return no(format!("\"{}\" can't go into itself.", name_of(p)));
                    }
                    if moving && precious(p) {
                        return no(format!("Windows or your account needs \"{}\" where it is.", name_of(p)));
                    }
                }
                let undo = self.undo.clone();
                Box::new(move |w| carry(w, &paths, &to, moving, &undo))
            }
            "delete" => {
                if let Some(p) = paths.iter().find(|p| precious(p)) {
                    return no(format!("\"{}\" is needed by Windows or your account, so it stays.", name_of(p)));
                }
                Box::new(move |w| delete(w, &paths, forever))
            }
            "zip" => {
                let to = to()?;
                let name = Some(txt(body, "name")).filter(|n| !n.is_empty()).unwrap_or_else(|| if paths.len() == 1 { name_of(&paths[0]) } else { "Archive".into() });
                let name = good_name(&format!("{}.zip", name.trim_end_matches(".zip")))?;
                Box::new(move |w| pack(w, &paths, &to, &name))
            }
            "unzip" => {
                let to = to()?;
                Box::new(move |w| unpack(w, &paths[0], &to))
            }
            "search" => {
                let (text, inside) = (txt(body, "text").trim().to_lowercase(), flag(body, "inside"));
                if text.is_empty() {
                    return Err(Trouble("bad_request", "text is required".into()));
                }
                let own = self.own.clone();
                Box::new(move |w| search(w, &paths[0], &text, inside, &own))
            }
            "sizes" => Box::new(move |w| sizes(w, &paths[0])),
            _ => return Err(Trouble("bad_request", "action must be copy, move, delete, zip, unzip, search or sizes".into())),
        };
        self.launch(action, what)
    }
    fn launch(&self, action: String, what: Task) -> Res<J> {
        let work = Arc::new(Work { id: uuid(), action, stop: AtomicBool::new(false), state: Mutex::new(Progress { state: "working", ..Default::default() }) });
        {
            let mut all = self.works.lck();
            all.retain(|_, w| w.state.lck().ended.is_none_or(|t| now() - t < 600.0));
            if all.values().filter(|w| w.state.lck().ended.is_none()).count() >= 8 {
                return no("Too much is going on already. Wait until something is done.");
            }
            all.insert(work.id.clone(), work.clone());
        }
        let (w, timeline) = (work.clone(), self.timeline.clone());
        once("files", move || {
            // A bug in here must not leave it "working" for ever.
            let done = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| what(&w))).unwrap_or_else(|_| no("An error in NexCore stopped it. The log of the bridge says more."));
            let stopped = w.stop.load(Ordering::Relaxed);
            let mut p = w.state.lck();
            (p.state, p.message) = match done {
                _ if stopped => ("stopped", "Stopped. What was done until then stays.".into()),
                Ok(text) => ("done", text),
                Err(e) => ("failed", e.1),
            };
            p.ended = Some(now());
            p.name.clear();
            if !matches!(w.action.as_str(), "search" | "sizes") {
                say(&format!("[files] {}: {}", w.action, p.message));
                timeline.add("files", &p.message, if p.state == "failed" { "bad" } else { "info" });
            }
        });
        Ok(work.public())
    }
    pub fn work(&self, id: &str) -> Option<Arc<Work>> {
        self.works.lck().get(id).cloned()
    }
}

// ------------------------------------------------------------ the long work

#[derive(Default)]
struct Progress {
    state: &'static str,
    done: u64,
    total: u64,
    files: u64,
    name: String,
    message: String,
    results: Vec<J>,
    largest: Vec<(u64, PathBuf)>,
    more: bool,
    ended: Option<f64>,
}
pub struct Work {
    id: String,
    action: String,
    stop: AtomicBool,
    state: Mutex<Progress>,
}
impl Work {
    pub fn public(&self) -> J {
        let p = self.state.lck();
        json!({"id": self.id, "action": self.action, "state": p.state, "done": p.done, "total": p.total, "files": p.files, "name": p.name, "message": p.message,
               "results": p.results, "largest": p.largest.iter().map(|(size, path)| json!({"path": shown(path), "name": name_of(path), "size": size})).collect::<Vec<J>>(), "more": p.more})
    }
    pub fn cancel(&self) {
        self.stop.store(true, Ordering::Relaxed);
    }
    fn go_on(&self) -> Res<()> {
        if self.stop.load(Ordering::Relaxed) { Err(Trouble("stopped", "stopped".into())) } else { Ok(()) }
    }
    fn at(&self, path: &Path) {
        self.state.lck().name = name_of(path);
    }
}
fn room(folder: &Path) -> Option<u64> {
    os::disk(folder).map(|d| d.0)
}
fn is_folder(path: &Path) -> bool {
    path.symlink_metadata().is_ok_and(|m| m.is_dir())
}
/// Everything below `root`, itself included, folders before what is in them.
/// Links are handed over but not entered; what can't be read is left out.
fn walk(w: &Work, root: &Path, f: &mut dyn FnMut(&Path, &fs::Metadata) -> Res<()>) -> Res<()> {
    let mut open = vec![root.to_path_buf()];
    while let Some(path) = open.pop() {
        w.go_on()?;
        let Ok(info) = path.symlink_metadata() else { continue };
        f(&path, &info)?;
        if info.is_dir() {
            let Ok(items) = fs::read_dir(&path) else { continue };
            open.extend(items.flatten().map(|i| i.path()));
        }
    }
    Ok(())
}
fn weigh(w: &Work, paths: &[PathBuf]) -> Res<u64> {
    let mut total = 0;
    for p in paths {
        walk(w, p, &mut |_, info| {
            if info.is_file() {
                total += info.len();
            }
            Ok(())
        })?;
    }
    w.state.lck().total = total;
    Ok(total)
}
/// Copies what it reads and counts it; the bytes of one file.
fn pour(w: &Work, from: &mut dyn Read, to: &mut dyn Write) -> Res<u64> {
    let mut block = vec![0u8; 1 << 20];
    let mut all = 0;
    loop {
        w.go_on()?;
        let n = from.read(&mut block)?;
        if n == 0 {
            return Ok(all);
        }
        to.write_all(&block[..n])?;
        all += n as u64;
        w.state.lck().done += n as u64;
    }
}
fn copy_file(w: &Work, from: &Path, to: &Path, info: &fs::Metadata) -> Res<()> {
    w.at(from);
    let mut source = fs::File::open(from)?;
    let mut target = fs::File::create_new(to)?;
    let done = pour(w, &mut source, &mut target).and_then(|_| {
        // With its own date, as in the Explorer.
        let times = fs::FileTimes::new().set_modified(info.modified()?);
        target.set_times(times)?;
        Ok(())
    });
    drop(target);
    if done.is_err() {
        let _ = fs::remove_file(to);
        return done;
    }
    let _ = fs::set_permissions(to, info.permissions());
    w.state.lck().files += 1;
    Ok(())
}
/// Copies `from` as `to` (which does not exist). Returns what was left out.
fn copy_tree(w: &Work, from: &Path, to: &Path) -> Res<Vec<String>> {
    let mut left = vec![];
    let mut open = vec![(from.to_path_buf(), to.to_path_buf())];
    while let Some((a, b)) = open.pop() {
        w.go_on()?;
        let step = (|| -> Res<()> {
            let info = a.symlink_metadata()?;
            if info.is_dir() {
                fs::create_dir(&b)?;
                for item in fs::read_dir(&a)? {
                    let item = item?;
                    open.push((item.path(), b.join(item.file_name())));
                }
                Ok(())
            } else if info.is_file() {
                copy_file(w, &a, &b, &info)
            } else {
                no("a link")
            }
        })();
        match step {
            Err(e) if e.0 == "stopped" => return Err(e),
            Err(e) => left.push(format!("{}: {}", name_of(&a), e.1)),
            Ok(()) => {}
        }
    }
    Ok(left)
}
fn large(bytes: u64) -> String {
    let b = bytes as f64;
    match bytes {
        0..=999 => format!("{bytes} bytes"),
        1_000..=999_999 => format!("{:.0} KB", b / 1e3),
        1_000_000..=999_999_999 => format!("{:.0} MB", b / 1e6),
        _ => format!("{:.1} GB", b / 1e9),
    }
}
fn many(n: usize, what: &str) -> String {
    if n == 1 { format!("1 {what}") } else { format!("{n} {what}s") }
}
fn left_out(left: &[String]) -> String {
    match left {
        [] => String::new(),
        [one] => format!(" Left out: {one}"),
        [one, ..] => format!(" {} were left out, the first: {one}", left.len()),
    }
}
/// The other way round. What can't go back stays, and is named.
fn take_back(w: &Work, pairs: &[(PathBuf, PathBuf)]) -> Res<String> {
    let mut left = vec![];
    let mut done = 0;
    for (was, is) in pairs.iter().rev() {
        w.go_on()?;
        w.at(was);
        if !there(is) {
            left.push(format!("{} is no longer there", name_of(is)));
        } else if there(was) && real(was) != real(is) {
            left.push(format!("there is another {} now", name_of(was)));
        } else if let Err(e) = fs::create_dir_all(was.parent().unwrap_or(was)) {
            left.push(Trouble::from(e).1);
        } else if fs::rename(is, was).is_ok() {
            done += 1;
        } else {
            // From another drive.
            let missing = copy_tree(w, is, was)?;
            if missing.is_empty() {
                if is_folder(is) { fs::remove_dir_all(is) } else { fs::remove_file(is) }?;
                done += 1;
            } else {
                left.extend(missing);
            }
        }
    }
    if done == 0 {
        return no(format!("Nothing could be taken back.{}", left_out(&left)));
    }
    Ok(format!("Took back {}.{}", many(done, "item"), left_out(&left)))
}
fn carry(w: &Work, paths: &[PathBuf], to: &Path, moving: bool, undo: &Undo) -> Res<String> {
    let mut moved: Vec<(PathBuf, PathBuf)> = vec![];
    let done = carry_all(w, paths, to, moving, &mut moved);
    // Also when it broke off half way: that is when one needs it most.
    undo.moved("move", &moved);
    done
}
fn carry_all(w: &Work, paths: &[PathBuf], to: &Path, moving: bool, moved: &mut Vec<(PathBuf, PathBuf)>) -> Res<String> {
    let mut rest = vec![];
    for p in paths {
        // Already there: nothing to do for "move".
        if moving && p.parent().is_some_and(|up| real(up) == real(to)) {
            continue;
        }
        if moving {
            let goal = free(to, &name_of(p))?;
            if fs::rename(p, &goal).is_ok() {
                moved.push((p.clone(), goal));
                w.state.lck().files += 1;
                continue;
            }
        }
        rest.push(p.clone()); // another drive, or a copy
    }
    let size = weigh(w, &rest)?;
    if room(to).is_some_and(|free| free < size) {
        return no("There is not enough space on that drive.");
    }
    let mut left = vec![];
    for p in &rest {
        let goal = free(to, &name_of(p))?;
        let missing = copy_tree(w, p, &goal)?;
        // The original only goes when all of it has arrived.
        if moving && missing.is_empty() {
            if is_folder(p) { fs::remove_dir_all(p) } else { fs::remove_file(p) }.map_err(|e| Trouble("file", format!("Everything was copied, but the original could not be removed: {}", Trouble::from(e).1)))?;
            moved.push((p.clone(), goal));
        } else if moving {
            left.push(format!("\"{}\" also stays where it was", name_of(p)));
        }
        left.extend(missing);
    }
    Ok(format!("{} {}.{}", if moving { "Moved" } else { "Copied" }, many(paths.len(), "item"), left_out(&left)))
}
fn delete(w: &Work, paths: &[PathBuf], forever: bool) -> Res<String> {
    if !forever {
        for p in paths {
            let size = weigh(w, std::slice::from_ref(p))?;
            if !os::bin_takes(p, size) {
                return Err(Trouble("no_bin", format!("The Recycle Bin can't take \"{}\" (too large, or not on a drive of the laptop itself). It can only be deleted for good.", name_of(p))));
            }
        }
    }
    w.state.lck().total = paths.len() as u64;
    w.state.lck().done = 0;
    for p in paths {
        w.go_on()?;
        w.at(p);
        if !forever {
            os::recycle(p).map_err(|e| Trouble("file", format!("\"{}\" was not deleted: {e}", name_of(p))))?;
        } else if is_folder(p) {
            fs::remove_dir_all(p)?;
        } else if fs::metadata(p).is_ok_and(|m| m.is_dir()) && cfg!(windows) {
            fs::remove_dir(p)?; // a link to a folder: only the link
        } else {
            fs::remove_file(p)?;
        }
        let mut s = w.state.lck();
        s.done += 1;
        s.files += 1;
    }
    Ok(if forever { format!("Deleted {} for good.", many(paths.len(), "item")) } else { format!("{} in the Recycle Bin.", many(paths.len(), "item")) })
}
fn pack(w: &Work, paths: &[PathBuf], to: &Path, name: &str) -> Res<String> {
    weigh(w, paths)?;
    let goal = free(to, name)?;
    let bad = |e: zip::result::ZipError| Trouble("file", format!("The zip file could not be written: {e}"));
    let mut left: Vec<String> = vec![];
    let done = (|| -> Res<()> {
        let mut zip = zip::ZipWriter::new(std::io::BufWriter::new(fs::File::create_new(&goal)?));
        for root in paths {
            let base = root.parent().unwrap_or(root).to_path_buf();
            walk(w, root, &mut |path, info| {
                // The new file may lie inside what is being packed.
                if path == goal {
                    return Ok(());
                }
                let inside = path.strip_prefix(&base).unwrap_or(path).components().map(|c| c.as_os_str().to_string_lossy().into_owned()).collect::<Vec<_>>().join("/");
                let options = zip::write::SimpleFileOptions::default().large_file(info.len() > u32::MAX as u64 / 2);
                if info.is_dir() {
                    return zip.add_directory(inside, options).map_err(bad);
                }
                if !info.is_file() {
                    left.push(format!("{}: a link", name_of(path)));
                    return Ok(());
                }
                w.at(path);
                // Opened first: a locked file must not leave an empty one.
                match fs::File::open(path) {
                    Ok(mut from) => {
                        zip.start_file(inside, options).map_err(bad)?;
                        pour(w, &mut from, &mut zip)?;
                        w.state.lck().files += 1;
                    }
                    Err(e) => left.push(format!("{}: {}", name_of(path), Trouble::from(e).1)),
                }
                Ok(())
            })?;
        }
        zip.finish().map_err(bad)?.flush()?;
        Ok(())
    })();
    if let Err(e) = done {
        let _ = fs::remove_file(&goal);
        return Err(e);
    }
    w.state.lck().results = vec![json!({"path": shown(&goal), "name": name_of(&goal)})];
    Ok(format!("{} is ready.{}", name_of(&goal), left_out(&left)))
}
fn unpack(w: &Work, path: &Path, to: &Path) -> Res<String> {
    let bad = |e: zip::result::ZipError| Trouble("file", match e {
        zip::result::ZipError::UnsupportedArchive(t) if t.to_lowercase().contains("password") => "This zip has a password. NexCore can't open those.".into(),
        e => format!("This zip can't be unpacked: {e}"),
    });
    let mut zip = zip::ZipArchive::new(std::io::BufReader::new(fs::File::open(path)?)).map_err(bad)?;
    let mut total = 0u64;
    for i in 0..zip.len() {
        total = total.saturating_add(zip.by_index_raw(i).map_err(bad)?.size());
    }
    if room(to).is_some_and(|free| free < total) {
        return no("There is not enough space for what is in it.");
    }
    w.state.lck().total = total;
    let name = name_of(path);
    let folder = free(to, name.strip_suffix(".zip").or(name.strip_suffix(".ZIP")).filter(|n| !n.is_empty()).unwrap_or(&format!("{name} (unpacked)")))?;
    fs::create_dir(&folder)?;
    for i in 0..zip.len() {
        w.go_on()?;
        let mut file = zip.by_index(i).map_err(bad)?;
        // A name like "../x" would land outside.
        let Some(inside) = file.enclosed_name() else { return no("This zip wants to write outside its folder, so it stays closed.") };
        for part in inside.components() {
            if let Component::Normal(n) = part {
                good_name(&n.to_string_lossy())?;
            }
        }
        let goal = folder.join(&inside);
        if file.is_dir() {
            fs::create_dir_all(&goal)?;
            continue;
        }
        if file.is_symlink() {
            continue;
        }
        fs::create_dir_all(goal.parent().unwrap_or(&folder))?;
        w.at(&goal);
        let mut out = fs::File::create_new(&goal)?;
        // The size in the list can be a lie: never more than it says.
        let said = file.size();
        if pour(w, &mut (&mut file).take(said + 1), &mut out)? > said {
            return no("This zip is damaged or a trap: a file in it is larger than it says.");
        }
        w.state.lck().files += 1;
    }
    w.state.lck().results = vec![json!({"path": shown(&folder), "name": name_of(&folder)})];
    Ok(format!("Unpacked into {}.", name_of(&folder)))
}
fn search(w: &Work, root: &Path, text: &str, inside: bool, own: &[PathBuf]) -> Res<String> {
    let full = || Trouble("full", String::new());
    let done = walk(w, root, &mut |path, info| {
        if path == root {
            return Ok(());
        }
        let hit = if inside {
            // Without opening what may hold passwords.
            (info.is_file() && info.len() <= MOST_TEXT && !secret(path, own)).then(|| fs::read(path).ok()).flatten().and_then(|d| Letters::read(&d))
                .and_then(|(t, _)| t.lines().enumerate().find(|(_, l)| l.to_lowercase().contains(text)).map(|(n, l)| json!({"line": n + 1, "text": cut(l.trim(), 200)})))
        } else {
            name_of(path).to_lowercase().contains(text).then_some(J::Null)
        };
        let mut p = w.state.lck();
        p.files += 1;
        if info.is_dir() {
            p.name = shown(path);
        }
        if let Some(hit) = hit {
            drop(p);
            let mut e = entry(path, info, own);
            e["hit"] = hit;
            let mut p = w.state.lck();
            p.results.push(e);
            if p.results.len() >= MOST_FOUND {
                p.more = true;
                return Err(full());
            }
        }
        Ok(())
    });
    match done {
        Err(e) if e.0 != "full" => Err(e),
        _ => {
            let p = w.state.lck();
            Ok(match p.results.len() {
                0 => "Nothing found.".into(),
                _ if p.more => format!("Here are the first {MOST_FOUND}."),
                n => format!("{n} found."),
            })
        }
    }
}
/// The size of everything directly in a folder, and the largest files below.
fn sizes(w: &Work, root: &Path) -> Res<String> {
    let mut items: Vec<PathBuf> = fs::read_dir(root)?.flatten().map(|i| i.path()).collect();
    items.sort();
    w.state.lck().total = items.len() as u64;
    let mut sum = 0;
    for item in items {
        w.at(&item);
        let (mut size, mut files) = (0u64, 0u64);
        walk(w, &item, &mut |path, info| {
            if info.is_file() {
                size += info.len();
                files += 1;
                let mut p = w.state.lck();
                p.files += 1;
                if p.largest.len() < 50 || p.largest.last().is_some_and(|l| l.0 < info.len()) {
                    let at = p.largest.partition_point(|l| l.0 >= info.len());
                    p.largest.insert(at, (info.len(), path.to_path_buf()));
                    p.largest.truncate(50);
                }
            }
            Ok(())
        })?;
        sum += size;
        let mut p = w.state.lck();
        p.done += 1;
        let at = p.results.partition_point(|r| r["size"].as_u64() >= Some(size));
        p.results.insert(at, json!({"name": name_of(&item), "path": shown(&item), "size": size, "files": files, "folder": is_folder(&item)}));
    }
    Ok(format!("{} in {}.", large(sum), many(w.state.lck().files as usize, "file")))
}

// ----------------------------------------------------------------- letters

#[derive(Clone, Copy, PartialEq, Debug)]
enum Letters {
    Utf8,
    Utf8Mark,
    Utf16,
    Windows,
}
impl Letters {
    fn name(self) -> &'static str {
        match self {
            Letters::Utf8 => "utf-8",
            Letters::Utf8Mark => "utf-8-bom",
            Letters::Utf16 => "utf-16",
            Letters::Windows => "windows-1252",
        }
    }
    fn named(name: &str) -> Letters {
        [Letters::Utf8Mark, Letters::Utf16, Letters::Windows].into_iter().find(|l| l.name() == name).unwrap_or(Letters::Utf8)
    }
    /// None: not a text.
    fn read(data: &[u8]) -> Option<(String, Letters)> {
        if let Some(rest) = data.strip_prefix(b"\xff\xfe") {
            let units: Vec<u16> = rest.chunks_exact(2).map(|c| u16::from_le_bytes([c[0], c[1]])).collect();
            return String::from_utf16(&units).ok().filter(|_| rest.len() % 2 == 0).map(|t| (t, Letters::Utf16));
        }
        let (rest, kind) = data.strip_prefix(b"\xef\xbb\xbf").map_or((data, Letters::Utf8), |r| (r, Letters::Utf8Mark));
        if rest.contains(&0) {
            return None;
        }
        match std::str::from_utf8(rest) {
            Ok(t) => Some((t.to_string(), kind)),
            Err(_) => read_all_1252(data).map(|t| (t, Letters::Windows)),
        }
    }
    fn write(self, text: &str) -> Option<Vec<u8>> {
        Some(match self {
            Letters::Utf8 => text.as_bytes().to_vec(),
            Letters::Utf8Mark => [b"\xef\xbb\xbf", text.as_bytes()].concat(),
            Letters::Utf16 => [0xFEFF].into_iter().chain(text.encode_utf16()).flat_map(|u| u.to_le_bytes()).collect(),
            Letters::Windows => {
                let all: HashMap<char, u8> = (0..=255u8).filter_map(|b| Some((read_all_1252(&[b])?.chars().next()?, b))).collect();
                text.chars().map(|c| all.get(&c).copied()).collect::<Option<Vec<u8>>>()?
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    struct Ground(PathBuf, Files);
    impl Drop for Ground {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    fn ground() -> Ground {
        let dir = std::env::temp_dir().join(format!("nex-files-{}", hex(&random(6))));
        fs::create_dir_all(dir.join("a/b")).unwrap();
        fs::create_dir_all(dir.join("to")).unwrap();
        fs::write(dir.join("a/one.txt"), "eins\nzwei Äpfel\n").unwrap();
        fs::write(dir.join("a/b/two.bin"), vec![0u8; 5000]).unwrap();
        Ground(dir.canonicalize().map(|p| place(p.to_str().unwrap().trim_start_matches(r"\\?\")).unwrap()).unwrap(), Files::new(&[], Arc::new(Timeline::new(dir.join("timeline.json"))), dir.join("undo")))
    }
    impl Ground {
        fn p(&self, rest: &str) -> String {
            shown(&rest.split('/').fold(self.0.clone(), |p, n| p.join(n)))
        }
        fn run(&self, body: J) -> J {
            let id = txt(&self.1.start(&body).unwrap(), "id");
            for _ in 0..2000 {
                let w = self.1.work(&id).unwrap().public();
                if w["state"] != "working" {
                    return w;
                }
                sleep(0.005);
            }
            panic!("it never ends");
        }
    }
    #[test]
    fn paths_and_names() {
        for bad in ["", "a/b", "../x", r"\\.\PhysicalDrive0"] {
            assert!(place(bad).is_err(), "{bad}");
        }
        assert!(place("~").unwrap().is_absolute());
        assert!(place(&format!("{}/../x", std::env::temp_dir().display())).is_err());
        for bad in ["", "..", "a/b", "a\\b", "con", "NUL.txt", "com1.log", "a.", "x?"] {
            assert!(good_name(bad).is_err(), "{bad}");
        }
        assert!(good_name("console.txt").is_ok() && good_name(".env").is_ok() && good_name("comet").is_ok());
        #[cfg(windows)]
        {
            assert_eq!(shown(&place("C:").unwrap()), "C:\\");
            assert!(place(r"C:\a.txt:x").is_err());
            assert!(precious(Path::new(r"C:\")) && precious(Path::new(r"C:\Windows\System32")) && precious(Path::new(r"C:\Users")) && !precious(Path::new(r"C:\AI")));
        }
        assert!(precious(&user_folder()) && !precious(&user_folder().join("Documents")));
    }
    #[test]
    fn copying_and_moving() {
        let g = ground();
        let r = g.run(json!({"action": "copy", "paths": [g.p("a")], "to": g.p("to")}));
        assert_eq!((r["state"].as_str(), r["files"].as_u64(), r["done"].as_u64()), (Some("done"), Some(2), Some(5017)), "{r}");
        // A second copy replaces nothing.
        g.run(json!({"action": "copy", "paths": [g.p("a")], "to": g.p("to")}));
        assert!(Path::new(&g.p("to/a (2)/b/two.bin")).is_file());
        assert!(g.1.start(&json!({"action": "copy", "paths": [g.p("a")], "to": g.p("a/b")})).is_err());
        let r = g.run(json!({"action": "move", "paths": [g.p("a/one.txt")], "to": g.p("to/a")}));
        assert_eq!(r["state"], "done");
        assert!(!Path::new(&g.p("a/one.txt")).exists() && Path::new(&g.p("to/a/one (2).txt")).is_file());
        // To where it is already: nothing happens, not even a new name.
        g.run(json!({"action": "move", "paths": [g.p("a/b")], "to": g.p("a")}));
        assert!(Path::new(&g.p("a/b")).is_dir() && !Path::new(&g.p("a/b (2)")).exists());
    }
    #[test]
    fn zip_there_and_back() {
        let g = ground();
        let r = g.run(json!({"action": "zip", "paths": [g.p("a")], "to": g.p("a")}));
        assert_eq!(r["state"], "done", "{r}");
        assert!(Path::new(&g.p("a/a.zip")).is_file());
        let r = g.run(json!({"action": "unzip", "paths": [g.p("a/a.zip")], "to": g.p("to")}));
        assert_eq!(r["state"], "done", "{r}");
        assert_eq!(fs::read_to_string(g.p("to/a/a/one.txt")).unwrap(), "eins\nzwei Äpfel\n");
        assert_eq!(fs::metadata(g.p("to/a/a/b/two.bin")).unwrap().len(), 5000);
        // One that wants to get out.
        let mut z = zip::ZipWriter::new(fs::File::create(g.p("bad.zip")).unwrap());
        z.start_file("../out.txt", zip::write::SimpleFileOptions::default()).unwrap();
        z.finish().unwrap();
        g.run(json!({"action": "unzip", "paths": [g.p("bad.zip")], "to": g.p("to")}));
        assert!(!Path::new(&g.p("to/out.txt")).exists());
    }
    #[test]
    fn finding() {
        let g = ground();
        let r = g.run(json!({"action": "search", "paths": [g.p("")], "text": "TWO"}));
        assert_eq!((list(&r, "results").len(), txt(&r["results"][0], "name")), (1, "two.bin".into()), "{r}");
        let r = g.run(json!({"action": "search", "paths": [g.p("")], "text": "äpfel", "inside": true}));
        assert_eq!(r["results"][0]["hit"], json!({"line": 2, "text": "zwei Äpfel"}), "{r}");
        let r = g.run(json!({"action": "sizes", "paths": [g.p("a")]}));
        assert_eq!(txt(&r, "message"), "5 KB in 2 files.");
        assert_eq!((txt(&r["results"][0], "name"), r["results"][0]["size"].as_u64(), txt(&r["largest"][0], "name")), ("b".into(), Some(5000), "two.bin".into()), "{r}");
    }
    #[test]
    fn editing() {
        let g = ground();
        fs::write(g.p("old.txt"), b"gr\xfcn\r\nx\r\n").unwrap();
        let mut t = g.1.text(&g.p("old.txt")).unwrap();
        assert_eq!((t["text"].as_str(), t["encoding"].as_str(), t["crlf"].as_bool()), (Some("grün\nx\n"), Some("windows-1252"), Some(true)));
        t["text"] = json!("grün €\ny\n");
        let t2 = g.1.write_text(&t).unwrap();
        assert_eq!(fs::read(g.p("old.txt")).unwrap(), b"gr\xfcn \x80\r\ny\r\n");
        // The phone still has the old version.
        fs::write(g.p("old.txt"), "changed on the laptop").unwrap();
        t["modified"] = json!(t2["modified"].as_f64().unwrap() - 5.0);
        assert_eq!(g.1.write_text(&t).unwrap_err().0, "changed");
        t["anyway"] = json!(true);
        t["text"] = json!("日本");
        assert_eq!(g.1.write_text(&t).unwrap_err().0, "encoding");
        t["encoding"] = json!("utf-8");
        g.1.write_text(&t).unwrap();
        assert_eq!(fs::read_to_string(g.p("old.txt")).unwrap(), "日本");
        assert_eq!(fs::read_dir(&g.0).unwrap().flatten().filter(|f| name_of(&f.path()).ends_with(".tmp")).count(), 0);
        assert_eq!(g.1.text(&g.p("a/b/two.bin")).unwrap_err().0, "binary");
        for l in [Letters::Utf8, Letters::Utf8Mark, Letters::Utf16, Letters::Windows] {
            assert_eq!(Letters::read(&l.write("Ä b\n").unwrap()).unwrap(), ("Ä b\n".into(), l));
            assert_eq!(Letters::named(l.name()), l);
        }
    }
    #[test]
    fn small_changes() {
        let g = ground();
        assert_eq!(g.1.make(&json!({"folder": g.p("to"), "name": "new"})).unwrap()["folder"], true);
        assert_eq!(g.1.make(&json!({"folder": g.p("to"), "name": "new"})).unwrap_err().0, "exists");
        g.1.make(&json!({"folder": g.p("to"), "name": "n.txt", "file": true})).unwrap();
        assert_eq!(g.1.rename(&json!({"path": g.p("to/n.txt"), "name": "new"})).unwrap_err().0, "exists");
        assert_eq!(txt(&g.1.rename(&json!({"path": g.p("to/n.txt"), "name": "N.txt"})).unwrap(), "name"), "N.txt");
        assert!(g.1.receive(&g.p("to"), "half", &mut &b"abc"[..], 9).is_err());
        assert_eq!(txt(&g.1.receive(&g.p("a"), "one.txt", &mut &b"abc"[..], 3).unwrap(), "name"), "one (2).txt");
        assert_eq!(list(&g.1.list(&g.p("to")).unwrap(), "entries").iter().map(|e| txt(e, "name")).collect::<Vec<_>>(), ["new", "N.txt"]);
        let r = g.run(json!({"action": "delete", "paths": [g.p("to/N.txt"), g.p("a")], "forever": true}));
        assert_eq!(r["state"], "done");
        assert!(!Path::new(&g.p("a")).exists());
        assert!(g.1.start(&json!({"action": "delete", "paths": [shown(&user_folder())]})).is_err());
    }
    #[test]
    fn taking_back() {
        let g = ground();
        g.run(json!({"action": "move", "paths": [g.p("a/one.txt"), g.p("a/b")], "to": g.p("to")}));
        g.1.rename(&json!({"path": g.p("to/one.txt"), "name": "uno.txt"})).unwrap();
        let back = |n: usize| {
            let id = txt(&list(&g.1.steps(), "steps")[n], "id");
            g.run(json!({"action": "undo", "step": id}))
        };
        // The older step first: one of its two files has another name by now.
        let r = back(1);
        assert!(r["state"] == "done" && txt(&r, "message").contains("one.txt"), "{r}");
        assert!(Path::new(&g.p("a/b/two.bin")).is_file());
        assert_eq!(back(0)["state"], "done");
        assert!(Path::new(&g.p("to/one.txt")).is_file() && list(&g.1.steps(), "steps").is_empty());
        assert!(g.1.start(&json!({"action": "undo", "step": "x"})).is_err());
        // Something else took the place meanwhile: nothing is replaced.
        g.run(json!({"action": "move", "paths": [g.p("to/one.txt")], "to": g.p("a")}));
        fs::write(g.p("to/one.txt"), "new").unwrap();
        assert_eq!(back(0)["state"], "failed");
        assert_eq!(fs::read_to_string(g.p("to/one.txt")).unwrap(), "new");
        // Texts.
        for words in ["A", "B", "B"] {
            let mut t = g.1.text(&g.p("to/one.txt")).unwrap();
            t["text"] = json!(words);
            g.1.write_text(&t).unwrap();
        }
        let v = list(&g.1.versions(&g.p("to/one.txt")).unwrap(), "versions").to_vec();
        assert_eq!(v.iter().map(|v| txt(&g.1.version(&g.p("to/one.txt"), &txt(v, "id")).unwrap(), "text")).collect::<Vec<_>>(), ["A", "new"]);
        assert!(g.1.version(&g.p("to/one.txt"), "../steps.json").is_err());
    }
    #[test]
    fn the_bin() {
        let g = ground();
        let r = g.run(json!({"action": "delete", "paths": [g.p("a")]}));
        assert_eq!(r["state"], "done", "{r}");
        assert!(!Path::new(&g.p("a")).exists());
    }
    #[cfg(unix)]
    #[test]
    fn links_are_not_followed() {
        let g = ground();
        std::os::unix::fs::symlink(g.p("to"), g.p("a/circle")).unwrap();
        fs::write(g.p("to/keep"), "x").unwrap();
        let r = g.run(json!({"action": "copy", "paths": [g.p("a")], "to": g.p("to")}));
        assert!(txt(&r, "message").contains("circle"), "{r}");
        g.run(json!({"action": "delete", "paths": [g.p("a")], "forever": true}));
        assert!(Path::new(&g.p("to/keep")).is_file());
    }
}
