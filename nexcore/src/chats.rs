//! The app's chats and settings, so every paired device shows the same ones.
//! The devices own the chats; the bridge keeps a copy and compares times.
//! Nothing is overwritten that the sender had not seen: such a chat comes
//! back as a conflict, and the app merges it.

use crate::util::*;
use regex::Regex;
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};

/// Times travel exactly; only the app's own conversion rounds, by less than a
/// millionth of a second. With 0.01 here, two devices that changed a chat
/// within 10 ms counted as the same version and never got each other's change.
const EPS: f64 = 0.00001;
const ANSWER_BYTES: usize = 6 << 20;
const MAX_CHATS: usize = 5000;
static ID: LazyLock<Regex> = LazyLock::new(|| Regex::new("^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$").unwrap());

fn time_of(v: &J) -> Option<f64> {
    v.as_f64().filter(|t| *t > 0.0 && *t < 1e11)
}
#[derive(Clone, Copy)]
struct Known {
    updated: f64,
    deleted: bool,
}
pub struct Chats {
    folder: PathBuf,
    files: PathBuf,
    index: Mutex<HashMap<String, Known>>,
}
impl Chats {
    /// `files` is the folder with the chats' files, deleted with them.
    pub fn new(folder: PathBuf, files: PathBuf) -> Chats {
        let saved = read_json(&folder.join("index.json")).unwrap_or(J::Null);
        let index = saved.as_object().into_iter().flatten()
            .filter_map(|(id, v)| Some((id.clone(), Known { updated: time_of(&v["updated"])?, deleted: flag(v, "deleted") })))
            .filter(|(id, _)| ID.is_match(id)).collect();
        Chats { folder, files, index: Mutex::new(index) }
    }
    fn file(&self, id: &str) -> PathBuf {
        self.folder.join(format!("{id}.json"))
    }
    /// One chat as JSON text. The file goes into the answer as it is; it is
    /// only checked, not taken apart and put together again.
    fn record(&self, id: &str, known: Known) -> Option<String> {
        let head = format!("{{\"id\":\"{id}\",\"updated\":{},\"deleted\":{}", json!(known.updated), known.deleted);
        if known.deleted {
            return Some(head + "}");
        }
        let text = std::fs::read_to_string(self.file(id)).ok()?;
        serde_json::from_str::<serde::de::IgnoredAny>(&text).ok()?;
        (text.trim_start().starts_with('{') && text.trim() != "{}").then(|| format!("{head},\"chat\":{text}}}"))
    }
    /// The answer as JSON text.
    pub fn sync(&self, body: &J) -> Result<String, String> {
        let times = |key: &str| -> Vec<(String, f64)> {
            body[key].as_object().into_iter().flatten()
                .filter_map(|(id, t)| Some((id.to_uppercase(), time_of(t)?))).filter(|(id, _)| ID.is_match(id)).collect()
        };
        let order: Vec<String> = times("have").into_iter().map(|h| h.0).collect();
        let mut have: HashMap<String, f64> = times("have").into_iter().collect();
        let skip: HashSet<String> = list(body, "skip").iter().map(|i| text_of(i).to_uppercase()).collect();
        // Everything is checked before anything is written.
        let mut puts = vec![];
        for item in list(body, "put").iter().filter(|i| i.is_object()) {
            let id = txt(item, "id").to_uppercase();
            let chat = &item["chat"];
            match time_of(&item["updated"]) {
                Some(when) if ID.is_match(&id) && chat.is_object() && truthy(chat) => puts.push((id, when, time_of(&item["base"]).unwrap_or(0.0), chat)),
                _ => return Err("a chat without an id, time or content".into()),
            }
        }
        let (mut newer, mut wanted, mut conflicts) = (vec![], vec![], vec![]);
        let mut answered = HashSet::new();
        let mut more = false;
        let mut index = self.index.lck();
        std::fs::create_dir_all(&self.folder).map_err(|e| e.to_string())?;
        let mut changed = false;
        for (id, when) in times("deleted") {
            match index.get(&id) {
                Some(k) if !k.deleted && k.updated <= when + EPS => {}
                _ => continue,
            }
            index.insert(id.clone(), Known { updated: when, deleted: true });
            let _ = std::fs::remove_file(self.file(&id));
            let _ = std::fs::remove_dir_all(self.files.join(&id));
            changed = true;
        }
        for (id, when, base, chat) in puts {
            match index.get(&id).copied() {
                None if index.len() >= MAX_CHATS => return Err(format!("more than {MAX_CHATS} chats")),
                Some(k) if k.deleted && k.updated >= when => continue,
                Some(k) if !k.deleted && (k.updated - when).abs() > EPS && k.updated > base + EPS => {
                    if let Some(record) = self.record(&id, k) {
                        answered.insert(id);
                        conflicts.push(record);
                        continue;
                    }
                }
                _ => {}
            }
            write_atomic(&self.file(&id), &serde_json::to_vec(chat).map_err(|e| e.to_string())?, true).map_err(|e| e.to_string())?;
            index.insert(id.clone(), Known { updated: when, deleted: false });
            changed = true;
            if let Some(mine) = have.get_mut(&id) {
                *mine = mine.max(when);
            }
        }
        if changed {
            let all: Map = index.iter().map(|(id, k)| (id.clone(), json!({"updated": k.updated, "deleted": k.deleted}))).collect();
            write_atomic(&self.folder.join("index.json"), &serde_json::to_vec(&all).unwrap_or_default(), true).map_err(|e| e.to_string())?;
        }
        let mut newest: Vec<(&String, Known)> = index.iter().map(|(id, k)| (id, *k)).collect();
        newest.sort_by(|a, b| b.1.updated.total_cmp(&a.1.updated));
        let mut size = 0;
        for (id, known) in newest {
            let mine = have.get(id).copied();
            if skip.contains(id) || answered.contains(id) || (mine.is_none() && known.deleted) {
                continue;
            }
            if let Some(m) = mine.filter(|m| *m >= known.updated - EPS) {
                if m > known.updated + EPS || (!known.deleted && !self.file(id).is_file()) {
                    wanted.push(id.clone());
                }
                continue;
            }
            if size > ANSWER_BYTES {
                more = true;
                break;
            }
            match self.record(id, known) {
                Some(record) => {
                    size += record.len();
                    newer.push(record);
                }
                None if mine.is_some() => wanted.push(id.clone()),
                None => {}
            }
        }
        wanted.extend(order.into_iter().filter(|i| !index.contains_key(i) && !skip.contains(i)));
        Ok(format!("{{\"t\":{},\"newer\":[{}],\"wanted\":{},\"conflicts\":[{}],\"more\":{more}}}", json!(now()), newer.join(","), json!(wanted), conflicts.join(",")))
    }
    /// Chats whose text contains `query`: (id, title, a piece around it).
    pub fn search(&self, query: &str, most: usize) -> Vec<J> {
        let want = query.to_lowercase();
        let index = self.index.lck().clone();
        let mut newest: Vec<_> = index.into_iter().filter(|(_, k)| !k.deleted).collect();
        newest.sort_by(|a, b| b.1.updated.total_cmp(&a.1.updated));
        let mut found = vec![];
        for (id, known) in newest {
            let Some(chat) = read_json(&self.file(&id)) else { continue };
            let title = txt(&chat, "title");
            let hit = list(&chat, "messages").iter().map(|m| text_of(&m["content"])).chain([title.clone()]).find_map(|t| around(&t, &want));
            if let Some(piece) = hit {
                found.push(json!({"id": id, "title": title, "updated": known.updated, "text": piece}));
                if found.len() >= most {
                    break;
                }
            }
        }
        found
    }
}
/// About 60 letters to each side of the first hit. `want` is in lower case.
pub fn around(text: &str, want: &str) -> Option<String> {
    let low = text.to_lowercase();
    let at = low[..low.find(want)?].chars().count();
    let from = at.saturating_sub(60);
    let piece: String = text.chars().skip(from).take(want.chars().count() + 120).collect();
    Some(piece.split_whitespace().collect::<Vec<_>>().join(" "))
}

/// App settings with the time each was changed: the later change wins.
pub struct SharedSettings {
    path: PathBuf,
    values: Mutex<Map>,
}
impl SharedSettings {
    pub fn new(path: &Path) -> SharedSettings {
        let values = match read_json(path) {
            Some(J::Object(m)) => m,
            _ => Map::new(),
        };
        SharedSettings { path: path.into(), values: Mutex::new(values) }
    }
    pub fn sync(&self, body: &J) -> J {
        let mut values = self.values.lck();
        let mut changed = false;
        for (key, item) in body["values"].as_object().into_iter().flatten() {
            let Some(when) = time_of(&item["t"]) else { continue };
            let named = (1..=60).contains(&key.len()) && key.bytes().all(|b| b.is_ascii_alphabetic() || b == b'.');
            let Some(value) = item.get("v") else { continue };
            if !named || value.to_string().len() > 50_000 || (!values.contains_key(key) && values.len() >= 100) {
                continue;
            }
            if when > values.get(key).and_then(|k| time_of(&k["t"])).unwrap_or(0.0) + EPS {
                values.insert(key.clone(), json!({"v": value, "t": when}));
                changed = true;
            }
        }
        if changed {
            let _ = write_json(&self.path, &J::Object(values.clone()));
        }
        json!({"values": J::Object(values.clone())})
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pieces() {
        assert_eq!(around("Grüße aus WIEN heute", "wien").unwrap(), "Grüße aus WIEN heute");
        assert!(around("abc", "x").is_none());
    }
    #[test]
    fn two_changes_milliseconds_apart() {
        let dir = std::env::temp_dir().join(format!("nex-chats-{}", hex(&random(6))));
        let chats = Chats::new(dir.join("c"), dir.join("f"));
        let id = "11111111-2222-3333-4444-55555555555B";
        let put = |t: f64, base: f64, title: &str| chats.sync(&json!({"have": {id: t}, "put": [{"id": id, "updated": t, "base": base, "chat": {"title": title}}]})).unwrap();
        let (first, tablet, phone) = (1798700000.1, 1798700031.542975, 1798700031.5464969);
        put(first, 0.0, "both");
        assert!(put(tablet, first, "tablet").contains("\"conflicts\":[]"));
        // The phone changed it 3.5 ms later without knowing the tablet's change.
        assert!(chats.sync(&json!({"have": {id: phone}})).unwrap().contains(&format!("\"wanted\":[\"{id}\"]")));
        let answer: J = serde_json::from_str(&put(phone, first, "phone")).unwrap();
        assert_eq!(answer["conflicts"][0]["chat"]["title"], "tablet");
        // Merged and sent again: the tablet hears of it.
        assert!(put(phone + 0.02, tablet, "merged").contains("\"conflicts\":[]"));
        assert!(chats.sync(&json!({"have": {id: tablet}})).unwrap().contains("merged"));
        // The rounding of the app's clock is no change.
        let same = chats.sync(&json!({"have": {id: phone + 0.02 + 3e-7}})).unwrap();
        assert!(same.contains("\"newer\":[]") && same.contains("\"wanted\":[]"));
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn one_bad_chat_changes_nothing() {
        let dir = std::env::temp_dir().join(format!("nex-chats-{}", hex(&random(6))));
        let chats = Chats::new(dir.join("c"), dir.join("f"));
        let id = "11111111-2222-3333-4444-55555555555A";
        assert!(chats.sync(&json!({"put": [{"id": id, "updated": 1, "chat": {"title": "a"}}, {"id": "x", "updated": 1, "chat": {"a": 1}}]})).is_err());
        assert!(chats.sync(&json!({"have": {}})).unwrap().contains("\"newer\":[]"));
        chats.sync(&json!({"put": [{"id": id, "updated": 5, "chat": {"title": "Miete", "messages": [{"content": "Was kostet das?"}]}}]})).unwrap();
        assert_eq!(chats.search("KOSTET", 5).len(), 1);
        // The file got lost: ask for it again.
        std::fs::remove_file(dir.join("c").join(format!("{id}.json"))).unwrap();
        assert!(chats.sync(&json!({"have": {id: 5}})).unwrap().contains(&format!("\"wanted\":[\"{id}\"]")));
        std::fs::remove_dir_all(dir).unwrap();
    }
}
