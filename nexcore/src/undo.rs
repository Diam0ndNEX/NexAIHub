//! What the phone did to files and can take back: moves and renames, and the
//! versions of a text before each change.

use crate::util::*;
use serde_json::json;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

const MOST_STEPS: usize = 50;
const MOST_VERSIONS: usize = 20;
const MOST_BYTES: u64 = 200 << 20;

pub struct Undo {
    dir: PathBuf,
    steps: Mutex<Vec<J>>,
}
impl Undo {
    pub fn new(dir: PathBuf) -> Undo {
        let steps = read_json(&dir.join("steps.json")).and_then(|v| v.as_array().cloned()).unwrap_or_default();
        Undo { dir, steps: Mutex::new(steps) }
    }
    fn save(&self, steps: &[J]) {
        let done = std::fs::create_dir_all(&self.dir).and_then(|_| write_json(&self.dir.join("steps.json"), &json!(steps)));
        if let Err(e) = done {
            eprintln!("undo/steps.json was not saved: {e}");
        }
    }
    /// (where it was, where it is now)
    pub fn moved(&self, kind: &str, pairs: &[(PathBuf, PathBuf)]) {
        if pairs.is_empty() {
            return;
        }
        let show = |p: &Path| p.to_string_lossy().into_owned();
        let mut steps = self.steps.lck();
        steps.push(json!({"id": hex(&random(6)), "t": now(), "kind": kind, "pairs": pairs.iter().map(|(a, b)| json!([show(a), show(b)])).collect::<Vec<J>>()}));
        let over = steps.len().saturating_sub(MOST_STEPS);
        steps.drain(..over);
        self.save(&steps);
    }
    /// Newest first.
    pub fn public(&self) -> J {
        let name = |p: &J| text_of(p).rsplit(['\\', '/']).next().unwrap_or("").to_string();
        json!({"steps": self.steps.lck().iter().rev().map(|s| {
            let pairs = list(s, "pairs");
            let first = pairs.first().cloned().unwrap_or(J::Null);
            let what = if pairs.len() == 1 { name(&first[0]) } else { format!("{} items", pairs.len()) };
            json!({"id": s["id"], "t": s["t"], "kind": s["kind"], "what": what, "from": first[0], "to": first[1]})
        }).collect::<Vec<J>>()})
    }
    pub fn step(&self, id: &str) -> Option<Vec<(PathBuf, PathBuf)>> {
        let steps = self.steps.lck();
        let s = steps.iter().find(|s| s["id"] == id)?;
        Some(list(s, "pairs").iter().map(|p| (PathBuf::from(text_of(&p[0])), PathBuf::from(text_of(&p[1])))).collect())
    }
    pub fn forget(&self, id: &str) {
        let mut steps = self.steps.lck();
        steps.retain(|s| s["id"] != id);
        self.save(&steps);
    }

    // ---------------------------------------------------------- versions

    fn folder(&self, path: &Path) -> PathBuf {
        // Windows does not tell "A.txt" from "a.txt".
        let name = path.to_string_lossy();
        let name = if cfg!(windows) { name.to_lowercase() } else { name.into_owned() };
        self.dir.join("versions").join(&sha256(name.as_bytes())[..24])
    }
    /// Keeps what was in the file until now. The same content twice is kept
    /// once.
    pub fn keep(&self, path: &Path, data: &[u8]) {
        let folder = self.folder(path);
        let ids = self.ids(path);
        if ids.first().is_some_and(|id| std::fs::read(folder.join(id)).is_ok_and(|d| d == data)) {
            return;
        }
        // Always after the newest one, also within the same moment.
        let newest = ids.first().and_then(|id| id.parse::<u64>().ok()).unwrap_or(0);
        let id = ((now() * 1000.0) as u64).max(newest + 1);
        let done = std::fs::create_dir_all(&folder).and_then(|_| std::fs::write(folder.join(id.to_string()), data));
        if let Err(e) = done {
            eprintln!("an older version was not kept: {e}");
        }
        for old in self.ids(path).iter().skip(MOST_VERSIONS) {
            let _ = std::fs::remove_file(folder.join(old));
        }
        self.shrink();
    }
    fn ids(&self, path: &Path) -> Vec<String> {
        let mut ids: Vec<String> = std::fs::read_dir(self.folder(path)).into_iter().flatten().flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned()).filter(|n| n.len() > 10 && n.bytes().all(|b| b.is_ascii_digit())).collect();
        ids.sort_by(|a, b| b.cmp(a));
        ids
    }
    pub fn versions(&self, path: &Path) -> J {
        let folder = self.folder(path);
        json!({"versions": self.ids(path).iter().map(|id| json!({"id": id, "t": id.parse::<f64>().unwrap_or(0.0) / 1000.0,
            "size": std::fs::metadata(folder.join(id)).map(|m| m.len()).unwrap_or(0)})).collect::<Vec<J>>()})
    }
    pub fn version(&self, path: &Path, id: &str) -> Option<Vec<u8>> {
        self.ids(path).iter().any(|i| i == id).then(|| std::fs::read(self.folder(path).join(id)).ok()).flatten()
    }
    /// All of them together stay small: the oldest go first.
    fn shrink(&self) {
        let mut all: Vec<(String, u64, PathBuf)> = std::fs::read_dir(self.dir.join("versions")).into_iter().flatten().flatten()
            .flat_map(|d| std::fs::read_dir(d.path()).into_iter().flatten().flatten())
            .filter_map(|f| Some((f.file_name().to_string_lossy().into_owned(), f.metadata().ok()?.len(), f.path()))).collect();
        let mut sum: u64 = all.iter().map(|a| a.1).sum();
        if sum <= MOST_BYTES {
            return;
        }
        all.sort();
        for (_, size, path) in all {
            if sum <= MOST_BYTES {
                break;
            }
            if std::fs::remove_file(path).is_ok() {
                sum -= size;
            }
        }
    }
}
