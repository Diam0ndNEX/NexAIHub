//! What the laptop has for the phone: files one chose with a right click
//! ("Send to"). Only where they are is kept, no copies; the phone fetches
//! them when somebody takes them there.

use crate::util::*;
use serde_json::json;
use std::path::PathBuf;
use std::sync::Mutex;

const MOST: usize = 100;

pub struct Outbox {
    path: PathBuf,
    all: Mutex<Vec<J>>,
}
impl Outbox {
    pub fn new(path: PathBuf) -> Outbox {
        let all = read_json(&path).map(|d| list(&d, "items").to_vec()).unwrap_or_default();
        Outbox { path, all: Mutex::new(all) }
    }
    fn save(&self, all: &[J]) {
        if let Err(e) = write_json(&self.path, &json!({"items": all})) {
            eprintln!("outbox.json was not saved: {e}");
        }
    }
    /// Newest first, each with its size now; "there" is false once it is gone.
    pub fn public(&self) -> J {
        json!({"items": self.all.lck().iter().rev().map(|i| {
            let info = std::fs::metadata(txt(i, "path")).ok();
            let mut i = i.clone();
            i["size"] = json!(info.as_ref().map(|m| m.len()));
            i["there"] = json!(info.is_some());
            i
        }).collect::<Vec<J>>()})
    }
    pub fn add(&self, paths: &[String]) -> Result<Vec<String>, String> {
        let mut found = vec![];
        for p in paths.iter().filter(|p| !p.trim().is_empty()) {
            let path = std::path::absolute(p).map_err(|e| e.to_string())?;
            let info = std::fs::metadata(&path).map_err(|_| format!("{p} is not there."))?;
            if info.is_dir() {
                return Err("That is a folder. Right-click it, choose \"Compress to ZIP file\", and send the ZIP.".into());
            }
            found.push(path);
        }
        if found.is_empty() || found.len() > MOST {
            return Err(format!("Choose between 1 and {MOST} files."));
        }
        let mut all = self.all.lck();
        let mut names = vec![];
        for path in found {
            let (text, name) = (path.to_string_lossy().into_owned(), path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default());
            // The same again: only once, as the newest.
            all.retain(|i| i["path"] != text.as_str());
            all.push(json!({"id": hex(&random(6)), "path": text, "name": name, "t": now()}));
            names.push(name);
        }
        let over = all.len().saturating_sub(MOST);
        all.drain(..over);
        self.save(&all);
        Ok(names)
    }
    pub fn remove(&self, id: &str) -> bool {
        let mut all = self.all.lck();
        let before = all.len();
        all.retain(|i| i["id"] != id);
        if all.len() != before {
            self.save(&all);
        }
        all.len() != before
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn in_and_out() {
        let dir = std::env::temp_dir().join(format!("nex-outbox-{}", hex(&random(6))));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("Grüße 1.txt");
        std::fs::write(&file, "hello").unwrap();
        let text = file.to_string_lossy().into_owned();
        let box_ = Outbox::new(dir.join("outbox.json"));
        assert!(box_.add(&[]).is_err() && box_.add(&[dir.to_string_lossy().into_owned()]).is_err() && box_.add(&["/nope/x".into()]).is_err());
        assert_eq!(box_.add(&[text.clone()]).unwrap(), ["Grüße 1.txt"]);
        box_.add(&[text]).unwrap();
        let all = Outbox::new(dir.join("outbox.json")).public();
        assert_eq!((list(&all, "items").len(), all["items"][0]["size"].as_u64(), flag(&all["items"][0], "there")), (1, Some(5), true));
        std::fs::remove_file(&file).unwrap();
        assert!(!flag(&box_.public()["items"][0], "there"));
        let id = txt(&box_.public()["items"][0], "id");
        assert!(box_.remove(&id) && !box_.remove(&id) && list(&box_.public(), "items").is_empty());
        std::fs::remove_dir_all(dir).unwrap();
    }
}
