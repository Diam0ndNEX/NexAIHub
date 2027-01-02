//! Files of the chat, folders opened for downloading, and pictures.
//!
//! - Workspace: one folder per chat. The model writes there, the phone uploads
//!   to it. Nothing else on the laptop can be reached through it.
//! - LaptopFolders: read only, and files that usually hold passwords or keys
//!   are never handed out.

use crate::config::Cfg;
use crate::util::*;
use regex::Regex;
use serde_json::json;
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf, MAIN_SEPARATOR};
use std::sync::{Arc, LazyLock, Mutex};

pub const PRIVATE: &str = ".nex"; // scripts and drafts; never listed
const MAX_FILE: u64 = 500 << 20;
const MAX_FOLDER: u64 = 2 << 30;
const TEXT_LIMIT: usize = 400_000;

pub type Res<T> = Result<T, String>;

static CHAT_ID: LazyLock<Regex> = LazyLock::new(|| Regex::new("^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$").unwrap());
static RESERVED: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)^(con|prn|aux|nul|com\d|lpt\d)(\..*)?$").unwrap());

const SECRET_NAMES: &[&str] = &[
    ".env", ".env.*", "*.env", "*.pem", "*.key", "*.pfx", "*.p12", "*.kdbx", "*.ppk", "*.jks", "*.keystore",
    "*.mobileprovision", "id_rsa*", "id_dsa*", "id_ecdsa*", "id_ed25519*", "*.ovpn", ".netrc", "_netrc",
    ".git-credentials", ".npmrc", ".pypirc", "auth.json", "credentials*", "secrets*", "*token*.json",
    "*token*.txt", "*password*", "*passwort*", "wallet.dat", "login data", "cookies", "key4.db", "logins.json",
];
const SECRET_FOLDERS: &[&str] = &[
    ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".gcloud", ".hermes", "appdata", "$recycle.bin",
    "system volume information",
];

/// A relative path with forward slashes, or what is wrong with it.
pub fn clean_path(raw: &str) -> Res<String> {
    let text = raw.trim().replace('\\', "/");
    let mut text = text.as_str();
    while let Some(rest) = text.strip_prefix("./") {
        text = rest;
    }
    let parts: Vec<&str> = text.split('/').collect();
    if text.is_empty() || text.chars().count() > 240 || text.starts_with('/') || parts.len() > 8 {
        return Err("use a short relative path like notes/plan.md".into());
    }
    for part in &parts {
        if matches!(*part, "" | "." | "..") || part.trim() != *part || part.ends_with('.') || RESERVED.is_match(part)
            || part.chars().any(|c| "<>:\"|?*".contains(c) || (c as u32) < 32)
        {
            return Err(format!("\"{}\" is not a usable file name", cut(part, 60)));
        }
    }
    if parts[0].eq_ignore_ascii_case(PRIVATE) {
        return Err("that folder is reserved".into());
    }
    Ok(text.to_string())
}
fn ending(name: &str) -> String {
    Path::new(name).extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default()
}
/// A text as Windows expects it: cmd stumbles over Unix line ends, and Windows
/// PowerShell reads umlauts wrong without the mark at the start.
fn file_bytes(name: &str, text: &str) -> Vec<u8> {
    let kind = ending(name);
    let power = matches!(kind.as_str(), "ps1" | "psm1" | "psd1");
    if power || matches!(kind.as_str(), "bat" | "cmd" | "reg" | "vbs") {
        let fixed = text.trim_start_matches('\u{feff}').replace("\r\n", "\n").replace('\n', "\r\n");
        return if power { format!("\u{feff}{fixed}") } else { fixed }.into_bytes();
    }
    text.as_bytes().to_vec()
}
pub fn content_type(name: &str) -> &'static str {
    match ending(name).as_str() {
        "html" | "htm" => "text/html; charset=utf-8",
        "txt" | "log" | "bat" | "c" | "h" | "ini" | "cfg" | "toml" | "rs" | "swift" => "text/plain; charset=utf-8",
        "md" => "text/markdown; charset=utf-8",
        "py" => "text/x-python; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "csv" => "text/csv; charset=utf-8",
        "xml" => "text/xml; charset=utf-8",
        "js" | "mjs" => "text/javascript; charset=utf-8",
        "json" => "application/json; charset=utf-8",
        "svg" => "image/svg+xml",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "heic" => "image/heic",
        "ico" => "image/vnd.microsoft.icon",
        "pdf" => "application/pdf",
        "zip" => "application/zip",
        "mp3" => "audio/mpeg",
        "wav" => "audio/x-wav",
        "m4a" => "audio/mp4",
        "mp4" => "video/mp4",
        "mov" => "video/quicktime",
        "docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "pptx" => "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        _ => "application/octet-stream",
    }
}
/// The path with every link followed, also when the last parts don't exist
/// yet. In lower case on Windows, to compare with.
pub fn real(path: &Path) -> PathBuf {
    let whole = std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf());
    let mut rest = vec![];
    let mut at = whole.as_path();
    let found = loop {
        if let Ok(p) = at.canonicalize() {
            break p;
        }
        match (at.parent(), at.file_name()) {
            (Some(up), Some(name)) => {
                rest.push(name.to_owned());
                at = up;
            }
            _ => break at.to_path_buf(),
        }
    };
    let mut found = found;
    found.extend(rest.iter().rev());
    if cfg!(windows) {
        let text = found.to_string_lossy().to_lowercase();
        return match text.strip_prefix(r"\\?\unc\") {
            Some(share) => format!(r"\\{share}").into(),
            None => text.strip_prefix(r"\\?\").unwrap_or(&text).into(),
        };
    }
    found
}
pub fn modified(info: &fs::Metadata) -> f64 {
    info.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map_or(0.0, |d| d.as_secs_f64())
}

#[derive(Clone, PartialEq)]
pub struct Entry {
    pub path: String,
    pub size: u64,
    pub modified: f64,
}
/// The folder of one chat.
#[derive(Clone)]
pub struct Workspace {
    pub root: PathBuf,
}
impl Workspace {
    pub fn new(base: &Path, chat: &str) -> Res<Workspace> {
        if !CHAT_ID.is_match(chat) {
            return Err("unknown chat".into());
        }
        Ok(Workspace { root: base.join(chat.to_uppercase()) })
    }
    pub fn make(&self) -> Res<()> {
        fs::create_dir_all(&self.root).map_err(|e| e.to_string())
    }
    /// Guaranteed to be inside the folder, also through links.
    pub fn locate(&self, raw: &str) -> Res<PathBuf> {
        let mut path = self.root.clone();
        path.extend(clean_path(raw)?.split('/'));
        if !real(&path).starts_with(real(&self.root)) {
            return Err("that file is outside this chat".into());
        }
        Ok(path)
    }
    pub fn files(&self) -> Vec<Entry> {
        let mut found = vec![];
        let mut todo = vec![(self.root.clone(), String::new())];
        while let Some((folder, before)) = todo.pop() {
            for item in fs::read_dir(folder).into_iter().flatten().flatten() {
                let name = item.file_name().to_string_lossy().into_owned();
                // Does not follow links: those are left out.
                let Ok(info) = item.metadata() else { continue };
                let path = format!("{before}{name}");
                if info.is_dir() {
                    if name != "__pycache__" && !(before.is_empty() && name.eq_ignore_ascii_case(PRIVATE)) {
                        todo.push((item.path(), path + "/"));
                    }
                } else if info.is_file() && !name.ends_with(".part") {
                    found.push(Entry { path, size: info.len(), modified: modified(&info) });
                }
            }
        }
        found.sort_by(|a, b| b.modified.total_cmp(&a.modified));
        found
    }
    pub fn public(&self) -> J {
        self.files().iter().take(500).map(|f| json!({"path": f.path, "size": f.size, "modified": f.modified})).collect()
    }
    fn room(&self, extra: u64) -> Res<()> {
        if extra > MAX_FILE {
            return Err("a file can have 500 MB at most".into());
        }
        if self.files().iter().map(|f| f.size).sum::<u64>() + extra > MAX_FOLDER {
            return Err("the files of this chat are over 2 GB".into());
        }
        Ok(())
    }
    pub fn write_text(&self, raw: &str, text: &str) -> Res<String> {
        let name = clean_path(raw)?;
        let data = file_bytes(&name, text);
        self.make()?;
        let path = self.locate(raw)?;
        self.room(data.len() as u64)?;
        if path.is_dir() {
            return Err("there is a folder with that name".into());
        }
        fs::create_dir_all(path.parent().unwrap()).and_then(|_| write_atomic(&path, &data, false)).map_err(|e| e.to_string())?;
        Ok(name)
    }
    /// An upload. An existing name gets a number: nothing is lost.
    pub fn receive(&self, raw: &str, from: &mut dyn Read, length: u64) -> Res<String> {
        static NAMING: Mutex<()> = Mutex::new(());
        let first = clean_path(raw)?;
        self.make()?;
        self.room(length)?;
        let dot = first.rfind('.').filter(|i| *i > first.rfind('/').map_or(0, |s| s + 1)).unwrap_or(first.len());
        let (mut name, mut path) = (first.clone(), self.locate(&first)?);
        let say = |e: std::io::Error| e.to_string();
        fs::create_dir_all(path.parent().unwrap()).map_err(say)?;
        let part = path.with_file_name(format!("upload-{}.part", hex(&random(6))));
        let done = (|| {
            let mut file = fs::File::create(&part).map_err(say)?;
            let got = std::io::copy(&mut from.take(length), &mut file).map_err(|_| "the upload stopped halfway".to_string())?;
            if got < length {
                return Err("the upload stopped halfway".to_string());
            }
            drop(file);
            // Two uploads with one name must not take the same number.
            let _one = NAMING.lck();
            let mut number = 2;
            while path.exists() {
                name = format!("{} {number}{}", &first[..dot], &first[dot..]);
                path = self.locate(&name)?;
                number += 1;
            }
            rename(&part, &path).map_err(say)
        })();
        if done.is_err() {
            let _ = fs::remove_file(&part);
        }
        done.map(|_| name)
    }
    pub fn remove(&self, raw: &str) -> Res<()> {
        match fs::remove_file(self.locate(raw)?) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(format!("could not delete it: {e}")),
            _ => Ok(()),
        }
    }
    /// For a duplicated chat.
    pub fn copy_from(&self, other: &Workspace) -> Res<()> {
        if self.root.exists() || !other.root.is_dir() {
            return Ok(());
        }
        for file in other.files() {
            let to = self.root.join(&file.path);
            fs::create_dir_all(to.parent().unwrap()).and_then(|_| fs::copy(other.root.join(&file.path), &to)).map_err(|e| e.to_string())?;
        }
        Ok(())
    }
    pub fn remove_all(&self) {
        let _ = fs::remove_dir_all(&self.root);
    }
    /// Everything in one archive.
    pub fn zip_all(&self) -> Res<PathBuf> {
        let folder = self.root.join(PRIVATE);
        let say = |e: std::io::Error| e.to_string();
        fs::create_dir_all(&folder).map_err(say)?;
        let target = folder.join("all-files.zip");
        let part = folder.join("all-files.zip.part");
        let mut zip = zip::ZipWriter::new(fs::File::create(&part).map_err(say)?);
        let options = zip::write::SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated).large_file(true);
        for file in self.files() {
            zip.start_file(file.path.as_str(), options).map_err(|e| e.to_string())?;
            let mut from = fs::File::open(self.locate(&file.path)?).map_err(say)?;
            std::io::copy(&mut from, &mut zip).map_err(say)?;
        }
        zip.finish().map_err(|e| e.to_string())?.flush().map_err(say)?;
        rename(&part, &target).map_err(say)?;
        Ok(target)
    }
}

// ------------------------------------------------------------ reading text

fn unpack(zip: &mut zip::ZipArchive<fs::File>, name: &str) -> Option<String> {
    const MOST: u64 = 60_000_000; // a small file can unpack to gigabytes
    let entry = zip.by_name(name).ok()?;
    let mut data = Vec::new();
    entry.take(MOST + 1).read_to_end(&mut data).ok()?;
    (data.len() as u64 <= MOST).then(|| String::from_utf8_lossy(&data).trim_start_matches('\u{feff}').to_string())
}
fn blocks(xml: &str, block: &str, text: &str) -> Option<String> {
    let doc = roxmltree::Document::parse(xml).ok()?;
    let lines: Vec<String> = doc.descendants().filter(|n| n.has_tag_name_local(block)).map(|b| texts(b, text)).collect();
    Some(lines.join("\n"))
}
fn texts(node: roxmltree::Node, tag: &str) -> String {
    node.descendants().filter(|n| n.has_tag_name_local(tag)).filter_map(|n| n.text()).collect()
}
trait Local {
    fn has_tag_name_local(&self, name: &str) -> bool;
}
impl Local for roxmltree::Node<'_, '_> {
    fn has_tag_name_local(&self, name: &str) -> bool {
        self.is_element() && self.tag_name().name() == name
    }
}
/// The numbered parts in order: slide2 before slide10.
fn numbered(zip: &zip::ZipArchive<fs::File>, start: &str) -> Vec<String> {
    let mut found: Vec<(u32, String)> = zip.file_names().flatten()
        .filter_map(|n| Some((n.strip_prefix(start)?.strip_suffix(".xml")?.parse().ok()?, n.to_string()))).collect();
    found.sort();
    found.into_iter().map(|f| f.1).collect()
}
fn sheets(zip: &mut zip::ZipArchive<fs::File>) -> Option<String> {
    let shared: Vec<String> = match unpack(zip, "xl/sharedStrings.xml") {
        Some(xml) => roxmltree::Document::parse(&xml).ok()?.descendants().filter(|n| n.has_tag_name_local("si")).map(|n| texts(n, "t")).collect(),
        None => vec![],
    };
    let mut out = vec![];
    for name in numbered(zip, "xl/worksheets/sheet") {
        out.push(format!("[{}]", &name["xl/worksheets/".len()..name.len() - 4]));
        let xml = unpack(zip, &name)?;
        let doc = roxmltree::Document::parse(&xml).ok()?;
        for row in doc.descendants().filter(|n| n.has_tag_name_local("row")) {
            let cells: Vec<String> = row.descendants().filter(|n| n.has_tag_name_local("c")).map(|c| {
                let mut text = match c.children().find(|n| n.has_tag_name_local("v")) {
                    Some(v) => v.text().unwrap_or("").to_string(),
                    None => texts(c, "t"),
                };
                if c.attribute("t") == Some("s") {
                    if let Some(s) = text.parse::<usize>().ok().and_then(|i| shared.get(i)) {
                        text = s.clone();
                    }
                }
                format!("{}={text}", c.attribute("r").unwrap_or(""))
            }).collect();
            out.push(cells.join(" | "));
        }
    }
    Some(out.join("\n"))
}
/// The old Windows letters; None for bytes that have no meaning there.
pub fn read_all_1252(data: &[u8]) -> Option<String> {
    windows_1252(data)
}
fn windows_1252(data: &[u8]) -> Option<String> {
    const HIGH: &str = "€\u{0}‚ƒ„…†‡ˆ‰Š‹Œ\u{0}Ž\u{0}\u{0}‘’“”•–—˜™š›œ\u{0}žŸ";
    let high: Vec<char> = HIGH.chars().collect();
    data.iter().map(|b| match b {
        0x80..=0x9f => Some(high[(*b - 0x80) as usize]).filter(|c| *c != '\0'),
        _ => Some(*b as char),
    }).collect()
}
/// What a file says, for text and Office files. None: not readable.
pub fn read_text(path: &Path) -> Option<String> {
    let kind = ending(&path.to_string_lossy());
    if matches!(kind.as_str(), "docx" | "xlsx" | "xlsm" | "pptx") {
        let mut zip = zip::ZipArchive::new(fs::File::open(path).ok()?).ok()?;
        let text = match kind.as_str() {
            "docx" => blocks(&unpack(&mut zip, "word/document.xml")?, "p", "t")?,
            "pptx" => {
                let mut slides = vec![];
                for (i, name) in numbered(&zip, "ppt/slides/slide").iter().enumerate() {
                    slides.push(format!("[Slide {}]\n{}", i + 1, blocks(&unpack(&mut zip, name)?, "p", "t")?));
                }
                slides.join("\n\n")
            }
            _ => sheets(&mut zip)?,
        };
        return Some(cut(&text, TEXT_LIMIT));
    }
    let mut data = Vec::new();
    fs::File::open(path).ok()?.take(TEXT_LIMIT as u64 * 4).read_to_end(&mut data).ok()?;
    if data.iter().take(8000).any(|b| *b == 0) {
        return None;
    }
    let data = data.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&data);
    match std::str::from_utf8(data) {
        Ok(text) => Some(cut(text, TEXT_LIMIT)),
        // Cut in the middle of the last letter: fine.
        Err(e) if e.valid_up_to() + 4 > data.len() && e.error_len().is_none() => Some(cut(std::str::from_utf8(&data[..e.valid_up_to()]).ok()?, TEXT_LIMIT)),
        Err(_) => windows_1252(data).map(|t| cut(&t, TEXT_LIMIT)),
    }
}

// ------------------------------------------------------- folders to download

/// "*" stands for anything; both sides are in lower case.
fn matches(pattern: &str, name: &str) -> bool {
    let parts: Vec<&str> = pattern.split('*').collect();
    if parts.len() == 1 {
        return pattern == name;
    }
    let (first, last) = (parts[0], parts[parts.len() - 1]);
    if !name.starts_with(first) || name.len() < first.len() + last.len() || !name.ends_with(last) {
        return false;
    }
    let mut rest = &name[first.len()..name.len() - last.len()];
    for part in &parts[1..parts.len() - 1] {
        match rest.find(part) {
            Some(at) => rest = &rest[at + part.len()..],
            None => return false,
        }
    }
    true
}
/// The same for the owner's own look around: AppData as a whole is no secret,
/// what matters in there is known by its name.
pub fn may_hold_passwords(path: &Path) -> bool {
    path.components().any(|c| matches!(c.as_os_str().to_string_lossy().to_lowercase().as_str(), ".ssh" | ".gnupg" | ".aws" | ".azure" | ".kube" | ".docker" | ".gcloud"))
        || path.file_name().is_some_and(|n| SECRET_NAMES.iter().any(|pattern| matches(pattern, &n.to_string_lossy().to_lowercase())))
}
/// By its name or place: may hold passwords or keys.
pub fn looks_secret(path: &Path) -> bool {
    let parts: Vec<String> = path.components().map(|c| c.as_os_str().to_string_lossy().to_lowercase()).collect();
    parts.iter().any(|p| SECRET_FOLDERS.contains(&p.as_str()))
        || parts.last().is_some_and(|name| SECRET_NAMES.iter().any(|pattern| matches(pattern, name)))
}
pub fn user_folder() -> PathBuf {
    std::env::var_os(if cfg!(windows) { "USERPROFILE" } else { "HOME" }).map(PathBuf::from).unwrap_or_default()
}
pub struct LaptopFolders {
    cfg: Arc<Cfg>,
    own: Vec<PathBuf>,
    lock: Mutex<()>,
}
impl LaptopFolders {
    pub fn new(cfg: Arc<Cfg>, own: &[&Path]) -> LaptopFolders {
        LaptopFolders { cfg, own: own.iter().map(|p| real(p)).collect(), lock: Mutex::new(()) }
    }
    fn paths(&self) -> Vec<String> {
        self.cfg.get("download_folders").as_array().map(|a| a.iter().map(text_of).filter(|p| !p.trim().is_empty()).collect()).unwrap_or_default()
    }
    pub fn public(&self) -> J {
        let paths = self.paths();
        let added: Vec<PathBuf> = paths.iter().map(|p| real(Path::new(p))).collect();
        let folders: Vec<J> = paths.iter().enumerate().map(|(i, p)| {
            let name = Path::new(p).file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| p.clone());
            json!({"id": i, "name": name, "path": p, "exists": Path::new(p).is_dir()})
        }).collect();
        let mut guesses: Vec<PathBuf> = ["Documents/Projects", "Documents", "Downloads", "Desktop", "Pictures"].iter()
            .map(|n| user_folder().join(n.replace('/', &MAIN_SEPARATOR.to_string()))).collect();
        if cfg!(windows) {
            guesses.insert(0, r"C:\AI\Projects".into());
        }
        let suggestions: Vec<String> = guesses.iter().filter(|p| p.is_dir() && !added.contains(&real(p))).map(|p| p.to_string_lossy().into_owned()).collect();
        json!({"folders": folders, "suggestions": suggestions})
    }
    pub fn add(&self, raw: &str) -> Res<J> {
        let text = raw.trim().trim_matches('"');
        let path = match text.strip_prefix('~') {
            Some(rest) => user_folder().join(rest.trim_start_matches(['/', '\\'])),
            None => PathBuf::from(text),
        };
        if !path.is_absolute() || !path.is_dir() {
            return Err(format!("there is no folder {}", cut(&path.to_string_lossy(), 200)));
        }
        // Without "..", a slash at the end and the like.
        let path: PathBuf = std::path::absolute(&path).map_err(|e| e.to_string())?.components().collect();
        let found = real(&path);
        if found.parent().is_none() || found == real(&user_folder()) {
            return Err("choose a folder inside it, not the whole drive or your user folder".into());
        }
        if self.secret(&found) {
            return Err("that folder holds passwords or keys".into());
        }
        let _one = self.lock.lck();
        let mut paths = self.paths();
        if !paths.iter().any(|p| real(Path::new(p)) == found) {
            paths.push(path.to_string_lossy().into_owned());
            self.cfg.put("download_folders", json!(paths));
        }
        Ok(self.public())
    }
    pub fn remove(&self, raw: &str) -> Res<J> {
        let _one = self.lock.lck();
        let mut paths = self.paths();
        paths.retain(|p| p != raw);
        self.cfg.put("download_folders", json!(paths));
        Ok(self.public())
    }
    fn secret(&self, real: &Path) -> bool {
        if self.own.iter().any(|own| real.starts_with(own)) {
            return true;
        }
        looks_secret(real)
    }
    pub fn locate(&self, folder: &str, raw: &str) -> Res<PathBuf> {
        let paths = self.paths();
        let root = folder.parse::<usize>().ok().and_then(|i| paths.get(i)).ok_or("that folder is no longer shared")?;
        let relative = raw.replace('\\', "/");
        let relative = relative.trim_matches('/');
        if relative.split('/').any(|p| matches!(p, ".." | ".") || p.contains(':')) {
            return Err("not allowed".into());
        }
        let mut path = PathBuf::from(root);
        path.extend(relative.split('/').filter(|p| !p.is_empty()));
        let found = real(&path);
        if !found.starts_with(real(Path::new(root))) {
            return Err("that is outside the shared folder".into());
        }
        if self.secret(&found) {
            return Err("this file may hold passwords or keys, so it stays on the laptop".into());
        }
        Ok(path)
    }
    pub fn list(&self, folder: &str, raw: &str) -> Res<J> {
        let path = self.locate(folder, raw)?;
        let base = real(Path::new(&self.paths()[folder.parse::<usize>().map_err(|e| e.to_string())?]));
        let mut entries = vec![];
        for item in fs::read_dir(path).map_err(|e| format!("could not open it: {e}"))?.flatten() {
            let found = real(&item.path());
            // A link may lead somewhere else.
            if self.secret(&found) || !found.starts_with(&base) {
                continue;
            }
            let Ok(info) = fs::metadata(item.path()) else { continue };
            let name = item.file_name().to_string_lossy().into_owned();
            entries.push((!info.is_dir(), name.to_lowercase(), json!({"name": name, "folder": info.is_dir(),
                "size": if info.is_dir() { J::Null } else { json!(info.len()) }, "modified": modified(&info)})));
        }
        entries.sort_by(|a, b| (a.0, &a.1).cmp(&(b.0, &b.1)));
        let more = entries.len() > 2000;
        Ok(json!({"entries": entries.into_iter().take(2000).map(|e| e.2).collect::<Vec<J>>(), "more": more}))
    }
}

// ---------------------------------------------------------------- pictures

const MAX_PICTURES: usize = 8; // servers refuse more in one request

fn data_uri(space: &Workspace, name: &str) -> Option<String> {
    use base64::Engine;
    let kind = match ending(name).as_str() {
        "jpg" | "jpeg" => "image/jpeg",
        "png" => "image/png",
        "webp" => "image/webp",
        _ => return None,
    };
    let path = space.locate(name).ok()?;
    if fs::metadata(&path).ok()?.len() > 20 << 20 {
        return None;
    }
    Some(format!("data:{kind};base64,{}", base64::engine::general_purpose::STANDARD.encode(fs::read(path).ok()?)))
}
/// The phone only names a picture ("chat-file:a.jpg"); the picture itself goes
/// in here. The newest win; one that is gone or too many is named in words.
pub fn put_in_pictures(messages: &[J], space: impl Fn() -> Res<Workspace>) -> Res<(Vec<J>, usize)> {
    let mut used = 0;
    let mut result = vec![];
    for message in messages.iter().rev() {
        let Some(parts) = message["content"].as_array() else {
            result.push(message.clone());
            continue;
        };
        let mut new = vec![];
        for part in parts {
            let Some(name) = part["image_url"]["url"].as_str().and_then(|u| u.strip_prefix("chat-file:")) else {
                new.push(part.clone());
                continue;
            };
            let data = if used < MAX_PICTURES { data_uri(&space()?, name) } else { None };
            new.push(match data {
                Some(url) => {
                    used += 1;
                    json!({"type": "image_url", "image_url": {"url": url}})
                }
                None => json!({"type": "text", "text": format!("(The picture {name} is not shown any more.)")}),
            });
        }
        let mut message = message.clone();
        // Plain text again: a server without vision takes only that.
        message["content"] = if new.iter().all(|p| p["type"] == "text") {
            json!(new.iter().map(|p| text_of(&p["text"])).collect::<Vec<_>>().join("\n\n"))
        } else {
            json!(new)
        };
        result.push(message);
    }
    result.reverse();
    Ok((result, used))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn space() -> Workspace {
        Workspace::new(&std::env::temp_dir().join(format!("nex-ws-{}", hex(&random(6)))), "11111111-2222-3333-4444-5555555555f1").unwrap()
    }
    #[test]
    fn names() {
        assert_eq!(clean_path("./a\\b.txt").unwrap(), "a/b.txt");
        for bad in ["", "/etc", "../x", "a/../b", "CON", "nul.txt", "a.", " /x", "x:y", "a\0b", ".nex/x", "a//b", "1/2/3/4/5/6/7/8/9"] {
            assert!(clean_path(bad).is_err(), "{bad}");
        }
        assert!(Workspace::new(Path::new("/tmp"), "../..").is_err());
    }
    #[test]
    fn windows_files() {
        assert_eq!(file_bytes("a.bat", "a\nb\r\n"), b"a\r\nb\r\n");
        assert_eq!(file_bytes("a.PS1", "ü\n"), "\u{feff}ü\r\n".as_bytes());
        assert_eq!(file_bytes("a.txt", "a\n"), b"a\n");
    }
    #[cfg(unix)]
    #[test]
    fn links_lead_nowhere() {
        let ws = space();
        ws.make().unwrap();
        std::os::unix::fs::symlink("/etc", ws.root.join("out")).unwrap();
        assert!(ws.locate("out/passwd").is_err());
        ws.write_text("sub/a.txt", "x").unwrap();
        assert_eq!(ws.files().iter().map(|f| f.path.as_str()).collect::<Vec<_>>(), ["sub/a.txt"]);
        ws.remove_all();
    }
    #[test]
    fn half_an_upload_leaves_nothing() {
        let ws = space();
        assert!(ws.receive("a.txt", &mut &b"abc"[..], 10).is_err());
        assert!(ws.files().is_empty());
        assert_eq!(ws.receive("v1.2/a.txt", &mut &b"abc"[..], 3).unwrap(), "v1.2/a.txt");
        assert_eq!(ws.receive("v1.2/a.txt", &mut &b"abc"[..], 3).unwrap(), "v1.2/a 2.txt");
        assert_eq!(ws.receive("v1.2/noend", &mut &b"abc"[..], 3).unwrap(), "v1.2/noend");
        assert_eq!(ws.receive("v1.2/noend", &mut &b"abc"[..], 3).unwrap(), "v1.2/noend 2");
        ws.remove_all();
    }
    #[test]
    fn texts_of_files() {
        let ws = space();
        ws.make().unwrap();
        fs::write(ws.root.join("old.txt"), b"gr\xfcn \x80").unwrap();
        assert_eq!(read_text(&ws.root.join("old.txt")).unwrap(), "grün €");
        fs::write(ws.root.join("cut.txt"), b"gr\xc3").unwrap();
        assert_eq!(read_text(&ws.root.join("cut.txt")).unwrap(), "gr");
        fs::write(ws.root.join("bin"), b"a\0b").unwrap();
        assert!(read_text(&ws.root.join("bin")).is_none());
        let make = |name: &str, files: &[(&str, &str)]| {
            let mut z = zip::ZipWriter::new(fs::File::create(ws.root.join(name)).unwrap());
            for (n, t) in files {
                z.start_file(*n, zip::write::SimpleFileOptions::default()).unwrap();
                z.write_all(t.as_bytes()).unwrap();
            }
            z.finish().unwrap();
            read_text(&ws.root.join(name)).unwrap()
        };
        assert_eq!(make("a.docx", &[("word/document.xml", "<w:d xmlns:w='x'><w:p><w:r><w:t>Hal</w:t><w:t>lo</w:t></w:r></w:p><w:p/></w:d>")]), "Hallo\n");
        assert_eq!(make("a.xlsx", &[("xl/sharedStrings.xml", "<s><si><t>Miete</t></si></s>"),
            ("xl/worksheets/sheet1.xml", "<w><row><c r='A1' t='s'><v>0</v></c><c r='B1'><v>700</v></c></row></w>")]), "[sheet1]\nA1=Miete | B1=700");
        assert_eq!(make("a.pptx", &[("ppt/slides/slide10.xml", "<s><p><t>zehn</t></p></s>"), ("ppt/slides/slide2.xml", "<s><p><t>zwei</t></p></s>")]), "[Slide 1]\nzwei\n\n[Slide 2]\nzehn");
        ws.remove_all();
    }
    #[test]
    fn secrets() {
        for (pattern, name, want) in [("*token*.json", "my-token-1.json", true), ("*token*.json", "token.txt", false), (".env.*", ".env.local", true),
            ("id_rsa*", "id_rsa.pub", true), ("*.key", ".key", true), ("*password*", "passwords.txt", true), ("auth.json", "xauth.json", false)] {
            assert_eq!(matches(pattern, name), want, "{pattern} {name}");
        }
    }
}
