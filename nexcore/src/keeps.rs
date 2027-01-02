//! Folder backups: chosen folders go into a zip by plan, and the last few of
//! them stay. Only zips made here are ever removed again.

use crate::files::{place, Files, Trouble};
use crate::insights::Timeline;
use crate::scheduler::next_run;
use crate::util::*;
use serde_json::json;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

pub struct Keeps {
    path: PathBuf,
    files: Arc<Files>,
    timeline: Arc<Timeline>,
    all: Mutex<Vec<J>>,
    /// The one that runs, and its work.
    running: Mutex<Option<(String, String)>>,
}
impl Keeps {
    pub fn new(path: PathBuf, files: Arc<Files>, timeline: Arc<Timeline>) -> Keeps {
        let all = read_json(&path).map(|d| list(&d, "keeps").to_vec()).unwrap_or_default();
        Keeps { path, files, timeline, all: Mutex::new(all), running: Default::default() }
    }
    fn save(&self, all: &[J]) {
        if let Err(e) = write_json_pretty(&self.path, &json!({"keeps": all})) {
            eprintln!("keeps.json was not saved: {e}");
        }
    }
    pub fn public(&self) -> J {
        let running = self.running.lck().clone();
        json!({"keeps": self.all.lck().iter().map(|k| {
            let mut k = k.clone();
            let made: Vec<J> = list(&k, "made").iter().rev().map(|m| {
                let size = std::fs::metadata(txt(m, "path")).map(|i| i.len()).ok();
                json!({"path": m["path"], "t": m["t"], "size": size, "there": size.is_some()})
            }).collect();
            k["made"] = json!(made);
            let work = running.as_ref().filter(|r| k["id"] == r.0.as_str()).and_then(|r| self.files.work(&r.1));
            k["running"] = json!(running.as_ref().is_some_and(|r| k["id"] == r.0.as_str()));
            k["share"] = work.map(|w| w.public()).and_then(|w| Some(w["done"].as_f64()? / w["total"].as_f64().filter(|t| *t > 0.0)?)).map_or(J::Null, |s| json!(round(s.min(1.0), 3)));
            k
        }).collect::<Vec<J>>()})
    }
    pub fn create(&self, body: &J) -> Result<J, Trouble> {
        let wrong = |text: &str| Trouble("bad_request", text.into());
        let folders: Vec<PathBuf> = list(body, "paths").iter().map(|p| place(&text_of(p))).collect::<Result<_, _>>()?;
        if folders.is_empty() || folders.len() > 50 {
            return Err(wrong("Choose at least one folder."));
        }
        if let Some(gone) = folders.iter().find(|p| !p.exists()) {
            return Err(wrong(&format!("{} is not there.", gone.display())));
        }
        let to = place(&txt(body, "to"))?;
        if !to.is_dir() {
            return Err(wrong("The folder for the backups is not there."));
        }
        // Otherwise each backup would hold all the ones before it.
        if folders.iter().any(|f| to.starts_with(f)) {
            return Err(wrong("The backups can't go into a folder that is being backed up. Choose another one, best on another drive."));
        }
        let mode = txt(body, "mode");
        if !matches!(mode.as_str(), "daily" | "weekly" | "manual") {
            return Err(wrong("mode must be daily, weekly or manual"));
        }
        let at = if mode == "manual" { J::Null } else {
            let (h, m) = crate::speed::parse_hhmm(&txt(body, "at")).ok_or_else(|| wrong("at must look like HH:MM"))?;
            json!(format!("{h:02}:{m:02}"))
        };
        let name: String = txt(body, "name").trim().chars().map(|c| if "<>:\"/\\|?*".contains(c) || (c as u32) < 32 { '_' } else { c }).take(60).collect();
        let name = if name.is_empty() { folders[0].file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or("Backup".into()) } else { name };
        let mut k = json!({"id": hex(&random(6)), "name": name, "paths": folders.iter().map(|p| p.to_string_lossy()).collect::<Vec<_>>(), "to": to.to_string_lossy(), "mode": mode, "at": at,
            "day": int_of(&body["day"]).unwrap_or(0).rem_euclid(7), "copies": int_of(&body["copies"]).unwrap_or(5).clamp(1, 100), "enabled": true, "created": now(),
            "last_run": null, "last_ok": null, "last_message": "", "made": []});
        k["next_run"] = self.next(&k);
        let mut all = self.all.lck();
        all.push(k.clone());
        self.save(&all);
        Ok(k)
    }
    fn next(&self, k: &J) -> J {
        if k["mode"] == "manual" { J::Null } else { json!(next_run(k, now())) }
    }
    fn change(&self, id: &str, f: impl FnOnce(&mut J)) -> bool {
        let mut all = self.all.lck();
        let Some(k) = all.iter_mut().find(|k| k["id"] == id) else { return false };
        f(k);
        self.save(&all);
        true
    }
    pub fn enable(&self, id: &str, on: bool) -> bool {
        let next = self.all.lck().iter().find(|k| k["id"] == id).map(|k| self.next(k)).unwrap_or(J::Null);
        self.change(id, |k| {
            k["enabled"] = json!(on);
            k["next_run"] = next;
        })
    }
    /// The plan goes; the backups it made stay.
    pub fn delete(&self, id: &str) -> bool {
        let mut all = self.all.lck();
        let before = all.len();
        all.retain(|k| k["id"] != id);
        let gone = all.len() < before;
        if gone {
            self.save(&all);
        }
        gone
    }
    pub fn tick(self: &Arc<Self>) {
        let t = now();
        let due = self.all.lck().iter().find(|k| flag(k, "enabled") && k["next_run"].as_f64().is_some_and(|n| t >= n)).map(|k| txt(k, "id"));
        if let Some(id) = due {
            let _ = self.run(&id);
        }
    }
    /// One at a time: two would only slow each other down.
    pub fn run(self: &Arc<Self>, id: &str) -> Result<(), Trouble> {
        let Some(k) = self.all.lck().iter().find(|k| k["id"] == id).cloned() else { return Err(Trouble("not_found", "This backup no longer exists.".into())) };
        let mut running = self.running.lck();
        if running.is_some() {
            return Err(Trouble("busy", "Another backup is running. Try again when it is done.".into()));
        }
        // Before it starts, so that a crash can't repeat it for ever.
        let next = self.next(&k);
        self.change(id, |k| k["next_run"] = next);
        let name = format!("{} {}", txt(&k, "name"), stamp("%Y-%m-%d %H.%M"));
        let started = self.files.start(&json!({"action": "zip", "paths": k["paths"], "to": k["to"], "name": name}));
        let work = match started {
            Ok(w) => txt(&w, "id"),
            Err(e) => {
                drop(running);
                self.ended(id, &k, false, &e.1, None);
                return Err(e);
            }
        };
        *running = Some((id.into(), work.clone()));
        drop(running);
        let me = self.clone();
        let id = id.to_string();
        once("keep", move || {
            let w = loop {
                match me.files.work(&work).map(|w| w.public()) {
                    Some(w) if w["state"] == "working" => sleep(0.5),
                    Some(w) => break w,
                    None => break json!({"state": "failed", "message": "It was lost on the way."}),
                }
            };
            let made = list(&w, "results").first().map(|r| txt(r, "path"));
            me.ended(&id, &k, w["state"] == "done", &txt(&w, "message"), made);
            *me.running.lck() = None;
        });
        Ok(())
    }
    fn ended(&self, id: &str, k: &J, ok: bool, message: &str, made: Option<String>) {
        let mut old: Vec<String> = vec![];
        self.change(id, |k| {
            k["last_run"] = json!(now());
            k["last_ok"] = json!(ok);
            k["last_message"] = json!(message);
            if let (true, Some(path)) = (ok, made) {
                let copies = int_of(&k["copies"]).unwrap_or(5).max(1) as usize;
                let mut all = list(k, "made").to_vec();
                all.retain(|m| Path::new(&txt(m, "path")).is_file());
                all.push(json!({"path": path, "t": now()}));
                let over = all.len().saturating_sub(copies);
                old = all.drain(..over).map(|m| txt(&m, "path")).collect();
                k["made"] = json!(all);
            }
        });
        for path in old {
            if let Err(e) = std::fs::remove_file(&path) {
                say(&format!("[keep] {path} was not removed: {e}"));
            }
        }
        self.timeline.add("backup", &format!("Folder backup {}: {message}", txt(k, "name")), if ok { "good" } else { "bad" });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn a_plan_keeps_the_last_ones() {
        let dir = std::env::temp_dir().join(format!("nex-keep-{}", hex(&random(6))));
        for d in ["src", "to"] {
            std::fs::create_dir_all(dir.join(d)).unwrap();
        }
        std::fs::write(dir.join("src/a.txt"), "a").unwrap();
        let timeline = Arc::new(Timeline::new(dir.join("t.json")));
        let files = Arc::new(Files::new(&[], timeline.clone(), dir.join("undo")));
        let k = Arc::new(Keeps::new(dir.join("keeps.json"), files, timeline));
        let (src, to) = (dir.join("src"), dir.join("to"));
        let body = |to: &Path, mode: &str| json!({"name": "My: stuff", "paths": [src.to_string_lossy()], "to": to.to_string_lossy(), "mode": mode, "at": "3:00", "copies": 2});
        assert!(k.create(&body(&src, "manual")).is_err(), "into itself");
        assert!(k.create(&body(&to, "hourly")).is_err() && k.create(&body(&dir.join("nope"), "daily")).is_err());
        assert!(k.create(&body(&to, "daily")).unwrap()["next_run"].as_f64().unwrap() > now());
        let id = txt(&k.create(&body(&to, "manual")).unwrap(), "id");
        std::fs::write(to.join("mine.zip"), "not ours").unwrap();
        for _ in 0..3 {
            k.run(&id).unwrap();
            for _ in 0..600 {
                if k.running.lck().is_none() { break }
                sleep(0.01);
            }
        }
        let p = k.public();
        let mine = list(&p, "keeps").iter().find(|x| x["id"] == id.as_str()).unwrap();
        assert_eq!((mine["last_ok"].as_bool(), list(mine, "made").len()), (Some(true), 2), "{mine}");
        let mut names: Vec<String> = std::fs::read_dir(&to).unwrap().flatten().map(|f| f.file_name().to_string_lossy().into_owned()).collect();
        names.sort();
        assert_eq!(names.len(), 3, "{names:?}");
        assert!(names.contains(&"mine.zip".to_string()) && names[0].starts_with("My_ stuff 20"));
        // Nothing to back up any more: it says so and keeps the old ones.
        std::fs::remove_dir_all(&src).unwrap();
        assert!(k.run(&id).is_err() && k.public()["keeps"][1]["last_ok"] == false);
        assert_eq!(std::fs::read_dir(&to).unwrap().count(), 3);
        assert!(k.delete(&id) && !k.delete(&id) && k.run(&id).is_err());
        let _ = std::fs::remove_dir_all(dir);
    }
}
