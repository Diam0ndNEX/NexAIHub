//! Updates of the bridge, Basalt and Hermes, each with a way back.
//!
//! Bridge: the finished program is downloaded from the GitHub release, its
//! checksum compared, tried once, and put in place of the old one, which stays
//! beside it. The guard then watches the new one and brings the old one back
//! when it does not run properly. No git, no Python, nothing to build.
//!
//! Basalt: unpacked NEXT TO the old version and prepared there. Only then the
//! old one is stopped, services.json points at the new folder, and the model
//! has to load and answer a question. If not, everything goes back.
//!
//! Hermes brings its own updater. Its services are stopped first, because
//! Windows can't replace files in use, and started again whatever happens.

use crate::client;
use crate::config::exe;
use crate::control::Control;
use crate::util::*;
use regex::Regex;
use serde_json::json;
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;

const ORDER: [&str; 3] = ["hermes", "basalt", "bridge"];
type Res<T> = Result<T, String>;
const CANCELLED: &str = "\u{1}cancelled";

fn name_of(id: &str) -> &'static str {
    match id {
        "basalt" => "Basalt",
        "hermes" => "Hermes",
        _ => "Nex Bridge",
    }
}
static VERSION_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(\d+)\.(\d+)(?:\.(\d+))?").unwrap());
pub fn version(text: &str) -> Option<(u32, u32, u32)> {
    let c = VERSION_RE.captures(text)?;
    let n = |i: usize| c.get(i).and_then(|m| m.as_str().parse().ok()).unwrap_or(0);
    Some((n(1), n(2), n(3)))
}
fn version_text(text: &str) -> Option<String> {
    VERSION_RE.find(text).map(|m| m.as_str().to_string())
}
/// Its wording is not documented, so anything unclear stays "unknown" and the
/// app shows the text itself.
fn hermes_state(output: &str) -> &'static str {
    static CURRENT: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"up[ -]to[ -]date|already (on|at)|no updates?\b|checkout is newer|newer than").unwrap());
    static NEW: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"update available|updates? (is|are) available|behind|new(er)? (version|release)|can be updated").unwrap());
    let text = output.to_lowercase();
    if CURRENT.is_match(&text) {
        "current"
    } else if NEW.is_match(&text) {
        "available"
    } else {
        "unknown"
    }
}
#[derive(Default)]
struct Inner {
    checking: bool,
    checked_at: Option<f64>,
    components: Vec<J>,
    job: J,
    bad: Option<String>, // a bridge version that did not run
}
pub struct Updates {
    control: Arc<Control>,
    dir: PathBuf,
    path: PathBuf,
    trial: PathBuf,
    guarded: bool,
    restart: Box<dyn Fn() + Send + Sync>,
    inner: Mutex<Inner>,
    cancel: AtomicBool,
    api: String,
    files: String, // where downloads have to come from
    system: &'static str,
    exe: PathBuf,
}
impl Updates {
    pub fn new(control: Arc<Control>, dir: &Path, data: &Path, guarded: bool, restart: Box<dyn Fn() + Send + Sync>) -> Arc<Updates> {
        let system = if cfg!(windows) { "windows-x64" } else { "linux-x64" };
        Self::with(control, dir, data, guarded, restart, "https://api.github.com", "https://github.com", system, exe())
    }
    #[allow(clippy::too_many_arguments)]
    fn with(control: Arc<Control>, dir: &Path, data: &Path, guarded: bool, restart: Box<dyn Fn() + Send + Sync>, api: &str, files: &str, system: &'static str, exe: PathBuf) -> Arc<Updates> {
        let u = Arc::new(Updates { control, dir: dir.into(), path: data.join("updates.json"), trial: data.join("update-pending.json"), guarded, restart,
            inner: Default::default(), cancel: AtomicBool::new(false), api: api.into(), files: files.into(), system, exe });
        u.load();
        u
    }

    // --------------------------------------------------------------- state

    fn load(self: &Arc<Self>) {
        // Copies the last updates left behind, once nobody uses them.
        for item in self.exe.parent().and_then(|d| std::fs::read_dir(d).ok()).into_iter().flatten().flatten() {
            if item.file_name().to_string_lossy().starts_with("nexcore-old-") {
                let _ = std::fs::remove_file(item.path());
            }
        }
        let Some(data) = read_json(&self.path).filter(|d| d.is_object()) else { return };
        let mut s = self.inner.lck();
        s.components = list(&data, "components").iter().filter(|c| flag(c, "id")).cloned().collect();
        s.checked_at = data["checked_at"].as_f64();
        s.bad = data["bad_version"].as_str().map(str::to_string);
        let mut trying = self.trial.exists();
        if trying && !self.guarded {
            // Nobody will look at it, and an old note must not make a later
            // guard go back by mistake.
            let _ = std::fs::remove_file(&self.trial);
            trying = false;
        }
        s.job = data["job"].clone();
        if !flag(&s.job, "running") {
            return;
        }
        // This is the restarted bridge, or the old one died in the middle.
        if !flag(&s.job, "restarting") {
            s.job["running"] = json!(false);
            s.job["finished"] = json!(now());
            s.job["ok"] = json!(false);
            s.job["message"] = json!("The bridge was stopped in the middle of it.");
            return;
        }
        if !trying {
            Self::bridge_done(&mut s);
            return;
        }
        drop(s);
        self.step("bridge-start", Some("working"), Some("checking that the new version works"), J::Null);
        let me = self.clone();
        once("trial", move || {
            // The guard deletes its note when all is well. When not, this
            // process is gone before that.
            for _ in 0..840 {
                if !me.trial.exists() {
                    break;
                }
                sleep(0.5);
            }
            let mut s = me.inner.lck();
            if flag(&s.job, "running") {
                Self::bridge_done(&mut s);
                me.save(&s);
            }
        });
    }
    fn bridge_done(s: &mut Inner) {
        let job = &mut s.job;
        let mut ok = true;
        for step in job["steps"].as_array_mut().into_iter().flatten() {
            if matches!(step["state"].as_str(), Some("working" | "pending")) {
                step["state"] = json!("done");
                step["message"] = json!("");
                step["progress"] = J::Null;
            }
            ok &= step["state"] != "failed";
        }
        job["running"] = json!(false);
        job["restarting"] = json!(false);
        job["finished"] = json!(now());
        job["ok"] = json!(ok);
        if !flag(job, "message") {
            job["message"] = json!(format!("Bridge {VERSION} is running"));
        }
        for c in s.components.iter_mut().filter(|c| c["id"] == "bridge") {
            merge(c, json!({"state": "current", "current": VERSION, "detail": "", "latest": null}));
        }
    }
    /// The guard took the last update back: say so where it was asked for.
    pub fn went_back(&self, text: &str, version: &str) {
        let mut s = self.inner.lck();
        s.bad = Some(version.into());
        if list(&s.job, "ids").iter().any(|i| i == "bridge") {
            for step in s.job["steps"].as_array_mut().into_iter().flatten().filter(|t| t["id"] == "bridge-start") {
                merge(step, json!({"state": "failed", "message": "", "progress": null}));
            }
            let finished = if s.job["finished"].is_null() { json!(now()) } else { s.job["finished"].clone() };
            merge(&mut s.job, json!({"running": false, "restarting": false, "ok": false, "finished": finished, "message": text}));
        }
        for c in s.components.iter_mut().filter(|c| c["id"] == "bridge") {
            merge(c, json!({"state": "available", "detail": text, "current": VERSION}));
        }
        self.save(&s);
    }
    fn save(&self, s: &Inner) {
        let _ = write_json(&self.path, &json!({"components": s.components, "checked_at": s.checked_at, "bad_version": s.bad, "job": s.job}));
    }
    pub fn state(&self) -> J {
        let s = self.inner.lck();
        json!({"checking": s.checking, "checked_at": s.checked_at, "components": s.components, "job": s.job})
    }

    // --------------------------------------------------------------- check

    pub fn check(self: &Arc<Self>) -> J {
        {
            let mut s = self.inner.lck();
            if s.checking || flag(&s.job, "running") {
                drop(s);
                return self.state();
            }
            s.checking = true;
        }
        let me = self.clone();
        once("update-check", move || me.look());
        self.state()
    }
    pub fn daily(self: &Arc<Self>) {
        let last = self.inner.lck().checked_at.unwrap_or(0.0);
        if self.control.cfg.on("updates_check_daily") && now() - last > 86400.0 {
            self.check();
        }
    }
    fn look(&self) {
        let checks: [(&str, fn(&Updates) -> Res<J>); 3] = [("basalt", Self::check_basalt), ("hermes", Self::check_hermes), ("bridge", Self::check_bridge)];
        // Side by side: Hermes alone can take a minute.
        let found: Vec<J> = std::thread::scope(|scope| {
            let all: Vec<_> = checks.iter().map(|(id, f)| (id, scope.spawn(|| f(self)))).collect();
            all.into_iter().map(|(id, t)| t.join().unwrap_or_else(|_| Err("internal error".into())).unwrap_or_else(|e| {
                let old = if *id == "bridge" { json!(VERSION) } else { self.component(id)["current"].clone() };
                row(id, old, None, "unknown", json!({"detail": format!("Could not check: {}", cut(&e, 200))}))
            })).collect()
        });
        let mut s = self.inner.lck();
        let before = std::mem::replace(&mut s.components, found.clone());
        s.checked_at = Some(now());
        s.checking = false;
        self.save(&s);
        drop(s);
        for c in found.iter().filter(|c| c["state"] == "available" && flag(c, "latest")) {
            if before.iter().find(|b| b["id"] == c["id"]).is_none_or(|b| b["latest"] != c["latest"]) {
                self.control.timeline.add("update", &format!("{} {} is available", txt(c, "name"), txt(c, "latest")), "info");
            }
        }
    }
    fn component(&self, id: &str) -> J {
        self.inner.lck().components.iter().find(|c| c["id"] == id).cloned().unwrap_or(J::Null)
    }
    fn release(&self, repo: &str) -> Res<J> {
        self.github(&format!("/repos/{repo}/releases/latest"))
    }
    fn github(&self, path: &str) -> Res<J> {
        let headers = [("Accept", "application/vnd.github+json"), ("User-Agent", "nex-bridge")];
        let (status, data) = client::fetch("GET", &format!("{}{path}", self.api), &headers, None, 20.0).map_err(|e| e.to_string())?;
        if status != 200 {
            return Err(format!("GitHub answered HTTP {status}"));
        }
        parse_json(&data).map_err(|e| e.to_string())
    }
    fn repo(&self, key: &str) -> String {
        self.control.cfg.text(key)
    }
    /// Our own release: (version, file).
    fn own_release(&self) -> Res<(String, J, J)> {
        // A release where only the app changed has no program: the newest one
        // that does counts.
        let releases = self.github(&format!("/repos/{}/releases?per_page=20", self.repo("nexcore_repo")))?;
        let ending = format!("-{}{}", self.system, if self.system.starts_with("windows") { ".exe" } else { "" });
        releases.as_array().into_iter().flatten().filter(|r| !flag(r, "draft") && !flag(r, "prerelease")).find_map(|r| {
            list(r, "assets").iter().find_map(|a| {
                let name = txt(a, "name");
                Some((name.strip_prefix("nexcore-")?.strip_suffix(&ending)?.to_string(), a.clone(), r.clone()))
            })
        }).ok_or_else(|| "there is no finished program for this laptop on GitHub yet".into())
    }
    fn check_bridge(&self) -> Res<J> {
        let (latest, asset, release) = self.own_release()?;
        if version(&latest) <= version(VERSION) {
            return Ok(row("bridge", json!(VERSION), None, "current", json!({})));
        }
        let bad = self.inner.lck().bad.as_deref() == Some(&latest);
        let detail = if bad { "This version did not run properly last time, so the old one came back. Better wait for the next one." } else { "" };
        Ok(row("bridge", json!(VERSION), Some(&latest), "available", json!({"detail": detail, "notes": cut(&txt(&release, "body"), 4000), "url": release["html_url"], "size": asset["size"]})))
    }
    fn check_hermes(&self) -> Res<J> {
        let (code, out) = run_line("hermes --version", 60.0, |_| ());
        if code != Some(0) {
            return Ok(row("hermes", J::Null, None, "missing", json!({"detail": "The hermes command was not found."})));
        }
        let current = version_text(&out).unwrap_or_else(|| out.lines().next().unwrap_or("").to_string());
        let (code, out) = run_line("hermes update --check", 180.0, |_| ());
        let state = if matches!(code, Some(0 | 1)) { hermes_state(&out) } else { "unknown" };
        let latest = VERSION_RE.find_iter(&out).map(|m| m.as_str()).filter(|v| version(v) > version(&current)).last();
        let lines: Vec<&str> = out.lines().collect();
        let detail = if state == "current" { String::new() } else { cut(&lines[lines.len().saturating_sub(3)..].join("\n"), 400) };
        Ok(row("hermes", json!(current), latest.filter(|_| state == "available"), state, json!({"detail": detail, "url": "https://github.com/NousResearch/hermes-agent/releases"})))
    }
    fn check_basalt(&self) -> Res<J> {
        let Some(root) = self.basalt_root() else {
            return Ok(row("basalt", J::Null, None, "missing", json!({"detail": "basalt.exe was not found through the start command in services.json."})));
        };
        let current = basalt_version(&root);
        let release = self.release(&self.repo("basalt_repo"))?;
        let latest = txt(&release, "tag_name").trim_start_matches('v').to_string();
        let newer = version(&latest) > current.as_deref().and_then(version);
        let asset = basalt_asset(&release);
        let mut found = row("basalt", json!(current), newer.then_some(&latest), if newer { "available" } else { "current" },
            json!({"notes": cut(&txt(&release, "body"), 4000), "url": release["html_url"], "size": asset.as_ref().map(|a| a["size"].clone())}));
        if newer {
            // Open bug reports that name this version: the quickest hint that
            // a release is broken.
            let query = format!("repo:{} is:issue is:open in:title \"{latest}\"", self.repo("basalt_repo"));
            let url = format!("{}/search/issues?per_page=8&q={}", self.api, client::escape(&query));
            let data = client::get_json(&url, 20.0).unwrap_or(J::Null);
            found["reports"] = list(&data, "items").iter().map(|i| json!({"title": cut(&txt(i, "title"), 200), "url": i["html_url"]})).collect();
            if asset.is_none() {
                merge(&mut found, json!({"state": "unknown", "detail": format!("Version {latest} has no download for this laptop.")}));
            }
        }
        Ok(found)
    }
    /// The folder that holds bin/basalt.exe, from the start command.
    fn basalt_root(&self) -> Option<PathBuf> {
        static PATHS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#""([^"]+)"|([A-Za-z]:\\\S+|/\S+)"#).unwrap());
        let def = self.control.services.find("basalt").ok()?;
        let cwd = def.start_cwd.unwrap_or_default();
        let text = format!("{cwd}\n{}", def.start_command.unwrap_or_default());
        let places = PATHS.captures_iter(&text).filter_map(|c| c.get(1).or(c.get(2)).map(|m| m.as_str().to_string())).chain([cwd.clone()]).collect::<Vec<_>>();
        places.iter().flat_map(|p| {
            let p = Path::new(p.trim()).components().collect::<PathBuf>();
            [Some(p.clone()), p.parent().map(Path::to_path_buf)]
        }).flatten().map(|folder| match folder.file_name() {
            Some(n) if n.eq_ignore_ascii_case("bin") => folder.parent().map(Path::to_path_buf).unwrap_or_default(),
            _ => folder,
        }).find(|root| !root.as_os_str().is_empty() && root.join("bin").join("basalt.exe").is_file())
    }

    // ----------------------------------------------------------------- run

    /// Err((busy, why))
    pub fn run(self: &Arc<Self>, body: &J) -> Result<J, (bool, String)> {
        let ids: Vec<String> = list(body, "ids").iter().map(text_of).collect();
        if ids.is_empty() || ids.iter().any(|i| !ORDER.contains(&i.as_str())) {
            return Err((false, "nothing to update".into()));
        }
        let wanted: Vec<&'static str> = ORDER.into_iter().filter(|o| ids.iter().any(|i| i == o)).collect();
        {
            let mut s = self.inner.lck();
            if s.checking || flag(&s.job, "running") {
                return Err((true, "already busy with updates".into()));
            }
            self.cancel.store(false, Ordering::Relaxed);
            let steps: Vec<J> = wanted.iter().flat_map(|c| plan(c).iter().map(move |(step, title)| json!({"id": format!("{c}-{step}"), "component": c, "title": title, "state": "pending", "message": "", "progress": null}))).collect();
            s.job = json!({"running": true, "restarting": false, "ids": wanted, "steps": steps, "can_cancel": false, "started": now(), "finished": null, "ok": null, "message": ""});
            self.save(&s);
        }
        let me = self.clone();
        once("update", move || me.work(&wanted));
        Ok(self.state())
    }
    pub fn cancel(&self) -> J {
        self.cancel.store(true, Ordering::Relaxed);
        self.state()
    }
    fn go_on(&self) -> Res<()> {
        if self.cancel.load(Ordering::Relaxed) { Err(CANCELLED.into()) } else { Ok(()) }
    }
    fn step(&self, id: &str, state: Option<&str>, message: Option<&str>, progress: J) {
        let mut s = self.inner.lck();
        for step in s.job["steps"].as_array_mut().into_iter().flatten().filter(|t| t["id"] == id) {
            if let Some(v) = state {
                step["state"] = json!(v);
            }
            if let Some(m) = message {
                step["message"] = json!(cut(m, 300));
            }
            step["progress"] = progress.clone();
        }
    }
    fn begin(&self, id: &str, message: &str) {
        self.step(id, Some("working"), Some(message), J::Null);
    }
    fn done(&self, id: &str, message: &str) {
        self.step(id, Some("done"), Some(message), J::Null);
    }
    fn set(&self, key: &str, value: J) {
        self.inner.lck().job[key] = value;
    }
    fn work(&self, ids: &[&'static str]) {
        let mut all_good = true;
        let mut messages = vec![];
        for id in ids {
            let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| match *id {
                "bridge" => self.update_bridge(),
                "hermes" => self.update_hermes(),
                _ => self.update_basalt(),
            })).unwrap_or_else(|_| Err("internal error, see the bridge's log".into()));
            let good = result.is_ok();
            all_good &= good;
            messages.push(match result {
                Ok(text) => {
                    self.control.timeline.add("update", &text, "good");
                    text
                }
                Err(e) if e == CANCELLED => format!("{}: cancelled", name_of(id)),
                Err(e) => {
                    say(&format!("[update] {id} failed: {e}"));
                    self.control.timeline.add("update", &format!("{} was not updated: {e}", name_of(id)), "bad");
                    format!("{}: {e}", name_of(id))
                }
            });
            let mut s = self.inner.lck();
            let restarting = flag(&s.job, "restarting");
            for step in s.job["steps"].as_array_mut().into_iter().flatten().filter(|t| t["component"] == *id) {
                step["progress"] = J::Null;
                match step["state"].as_str() {
                    Some("working") if !good => step["state"] = json!("failed"),
                    Some("working") if !restarting => step["state"] = json!("done"),
                    Some("pending") if !good => step["state"] = json!("skipped"),
                    _ => {}
                }
            }
            s.job["can_cancel"] = json!(false);
            s.job["message"] = json!(messages.join("\n"));
            if good && *id != "bridge" {
                for c in s.components.iter_mut().filter(|c| c["id"] == *id) {
                    if flag(c, "latest") {
                        c["current"] = c["latest"].clone();
                    }
                    merge(c, json!({"latest": null, "state": "current", "detail": "", "reports": []}));
                }
            }
            self.save(&s);
        }
        let mut s = self.inner.lck();
        if flag(&s.job, "restarting") {
            self.save(&s);
            drop(s);
            (self.restart)();
            return;
        }
        merge(&mut s.job, json!({"running": false, "finished": now(), "ok": all_good}));
        self.save(&s);
    }
    /// Downloads and compares the checksum GitHub publishes for the file.
    fn download(&self, repo: &str, asset: &J, target: &Path, step: &str) -> Res<()> {
        self.step(step, Some("working"), Some(""), json!(0.0));
        let digest = txt(asset, "digest");
        let want = digest.strip_prefix("sha256:").ok_or("GitHub lists no checksum for this file, so it can't be verified")?.to_lowercase();
        let url = txt(asset, "browser_download_url");
        if !url.to_lowercase().starts_with(&format!("{}/{repo}/", self.files).to_lowercase()) {
            return Err("unexpected download address".into());
        }
        let size = asset["size"].as_f64().unwrap_or(0.0);
        let stopped = |e: std::io::Error| format!("the download stopped: {e}");
        let ask = client::Ask { method: "GET", url: &url, headers: &[("Accept", "application/octet-stream")], body: None, timeout: Duration::from_secs(60) };
        let mut from = client::send(&ask, |_| ()).map_err(stopped)?;
        if from.status != 200 {
            return Err(format!("the download stopped: HTTP {}", from.status));
        }
        let mut file = std::fs::File::create(target).map_err(|e| e.to_string())?;
        use sha2::Digest;
        let mut sha = sha2::Sha256::new();
        let (mut done, mut shown) = (0u64, 0u64);
        let mut block = vec![0u8; 256 * 1024];
        loop {
            self.go_on()?;
            let n = from.read(&mut block).map_err(stopped)?;
            if n == 0 {
                break;
            }
            file.write_all(&block[..n]).map_err(|e| e.to_string())?;
            sha.update(&block[..n]);
            done += n as u64;
            if done - shown > 1 << 20 {
                shown = done;
                self.step(step, None, Some(&format!("{:.0} of {:.0} MB", done as f64 / 1e6, size / 1e6)), if size > 0.0 { json!(done as f64 / size) } else { J::Null });
            }
        }
        file.sync_all().map_err(|e| e.to_string())?;
        if hex(sha.finalize().as_slice()) != want {
            return Err("the downloaded file is damaged (its checksum does not match)".into());
        }
        self.done(step, &format!("{:.0} MB, verified", done as f64 / 1e6));
        Ok(())
    }

    // -------------------------------------------------------------- bridge

    fn update_bridge(&self) -> Res<String> {
        let (latest, asset, _) = self.own_release()?;
        if version(&latest) <= version(VERSION) {
            for (step, _) in plan("bridge") {
                self.step(&format!("bridge-{step}"), Some("skipped"), Some("not needed"), J::Null);
            }
            return Ok("Nex Bridge was already up to date".into());
        }
        let ending = if self.system.starts_with("windows") { ".exe" } else { "" };
        let new = self.exe.with_file_name(format!("nexcore-new{ending}"));
        let old = self.exe.with_file_name(format!("nexcore-old{ending}"));
        self.set("can_cancel", json!(true));
        let ready = (|| {
            self.download(&self.repo("nexcore_repo"), &asset, &new, "bridge-download")?;
            self.begin("bridge-install", "trying it");
            make_executable(&new)?;
            // Does it run on this laptop at all?
            match capture(Command::new(&new).arg("version"), 20.0) {
                Ok((Some(0), text)) if text.trim() == latest => self.go_on(),
                Ok((_, text)) => Err(format!("the new version does not start here, so the old one was kept: {}", cut(text.trim(), 200))),
                Err(e) => Err(format!("the new version does not start here, so the old one was kept: {e}")),
            }
        })();
        self.set("can_cancel", json!(false));
        if let Err(e) = ready {
            let _ = std::fs::remove_file(&new);
            return Err(e);
        }
        // A program that runs can be renamed on Windows, but not replaced.
        if old.exists() && std::fs::remove_file(&old).is_err() {
            let aside = self.exe.with_file_name(format!("nexcore-old-{}{ending}", now() as i64));
            rename(&old, &aside).map_err(|e| format!("the version before could not be put aside: {e}"))?;
        }
        rename(&self.exe, &old).map_err(|e| format!("the old version could not be put aside: {e}"))?;
        if let Err(e) = rename(&new, &self.exe) {
            let _ = rename(&old, &self.exe);
            return Err(format!("the new version could not be put in place: {e}"));
        }
        self.done("bridge-install", &latest);
        self.begin("bridge-start", "");
        if let Err(e) = write_atomic(&self.trial, json!({"before": old, "after": latest}).to_string().as_bytes(), true) {
            say(&format!("[update] no way back noted: {e}"));
        }
        self.set("restarting", json!(true));
        Ok(format!("Nex Bridge is updated to {latest}"))
    }

    // -------------------------------------------------------------- Hermes

    fn update_hermes(&self) -> Res<String> {
        self.begin("hermes-stop", "");
        let cards = self.control.cards();
        let running: Vec<String> = self.control.defs().iter().filter(|d| d.id.starts_with("hermes") && d.controllable() && self.control.services.part_of(&d.id).is_none())
            .filter(|d| cards.iter().any(|c| c["id"] == d.id && flag(c, "running"))).map(|d| d.id.clone()).collect();
        let result = (|| {
            for id in &running {
                if !self.control.act(id, "stop", false).is_ok_and(|r| flag(&r, "ok")) {
                    return Err(format!("{id} did not stop"));
                }
            }
            // Older versions don't know this option; they answer otherwise.
            let (code, out) = run_line("hermes update --list-venv-holders", 60.0, |_| ());
            if code == Some(3) {
                let who: Vec<&str> = out.lines().take(4).collect();
                return Err(format!("Hermes is still open on the laptop. Close its windows and try again. ({})", cut(&who.join(", "), 200)));
            }
            self.done("hermes-stop", &if running.is_empty() { "none was running".into() } else { format!("{} stopped", running.len()) });
            self.begin("hermes-install", "");
            let (code, out) = run_line("hermes update --yes", 1800.0, |line| self.step("hermes-install", None, Some(line), J::Null));
            if code != Some(0) {
                return Err(format!("hermes update failed: {}", cut(&last_lines(&out, 3).join(" / "), 300)));
            }
            self.done("hermes-install", "");
            Ok(())
        })();
        if result.is_err() {
            self.fail_working("hermes");
        }
        // Whatever happened, what ran before runs again.
        self.begin("hermes-start", "");
        let dead: Vec<&str> = running.iter().filter(|i| !self.start(i, "hermes-start")).map(|i| i.as_str()).collect();
        if !dead.is_empty() {
            let text = format!("{} did not start again", dead.join(", "));
            return Err(result.err().map(|e| format!("{e}; {text}")).unwrap_or(text));
        }
        self.done("hermes-start", if running.is_empty() { "nothing to start" } else { "running again" });
        result?;
        let v = version_text(&run_line("hermes --version", 60.0, |_| ()).1).unwrap_or_default();
        for c in self.inner.lck().components.iter_mut().filter(|c| c["id"] == "hermes" && !v.is_empty()) {
            merge(c, json!({"current": v, "latest": null}));
        }
        Ok(format!("Hermes {v} is running").replace("  ", " "))
    }
    fn fail_working(&self, component: &str) {
        for step in self.inner.lck().job["steps"].as_array_mut().into_iter().flatten().filter(|t| t["component"] == component && t["state"] == "working") {
            step["state"] = json!("failed");
        }
    }
    /// Starts one service and waits until it is really ready.
    fn start(&self, id: &str, step: &str) -> bool {
        let _ = self.control.act(id, "start", false);
        self.control.until_ready(id, 300.0, |card| {
            let text = card["state_elapsed_s"].as_f64().map_or("starting".into(), |s| format!("{s:.0} s"));
            self.step(step, None, Some(&text), card["details"]["percent"].as_f64().map_or(J::Null, |p| json!(p / 100.0)));
        }) == Some(true)
    }

    // -------------------------------------------------------------- Basalt

    fn update_basalt(&self) -> Res<String> {
        let old_root = self.basalt_root().ok_or("basalt.exe was not found")?;
        let release = self.release(&self.repo("basalt_repo"))?;
        let latest = txt(&release, "tag_name").trim_start_matches('v').to_string();
        let old_version = basalt_version(&old_root).unwrap_or("the old version".into());
        if version(&latest) <= version(&old_version) {
            for (step, _) in plan("basalt") {
                self.step(&format!("basalt-{step}"), Some("skipped"), Some(""), J::Null);
            }
            return Ok(format!("Basalt {old_version} is already the newest"));
        }
        let asset = basalt_asset(&release).ok_or(format!("version {latest} has no download for this laptop"))?;
        let home = old_root.parent().ok_or("basalt.exe is in an unexpected place")?.to_path_buf();
        let stem = txt(&asset, "name");
        let new_root = home.join(crate::chatfiles::clean_path(stem.strip_suffix(".zip").unwrap_or(&stem))?);
        if crate::os::disk(&home).is_some_and(|d| d.0 < 3 << 30) {
            return Err("there are less than 3 GB free on the disk".into());
        }
        self.set("can_cancel", json!(true));
        let work = home.join(".nex-update");
        let _ = std::fs::remove_dir_all(&work);
        let ready = (|| {
            std::fs::create_dir_all(&work).map_err(|e| e.to_string())?;
            let archive = work.join("basalt.zip");
            self.download(&self.repo("basalt_repo"), &asset, &archive, "basalt-download")?;
            self.go_on()?;
            self.unpack(&archive, &work, &new_root, &old_root)?;
            self.go_on()?;
            self.prepare(&old_root, &new_root)?;
            self.go_on()
        })();
        let _ = std::fs::remove_dir_all(&work);
        self.set("can_cancel", json!(false));
        ready?;
        let mut message = self.switch(&old_root, &new_root, &old_version, &latest)?;
        // Only now: the new version answers.
        repoint_scripts(&old_root, &new_root);
        let removed = remove_old_versions(&old_root, &new_root);
        if !removed.is_empty() {
            message += &format!(". Removed {}", removed.join(", "));
        }
        Ok(message)
    }
    fn unpack(&self, archive: &Path, work: &Path, new_root: &Path, old_root: &Path) -> Res<()> {
        self.begin("basalt-unpack", "");
        let mut fresh = work.join("files");
        let bad = |e: String| format!("could not unpack it: {e}");
        let file = std::fs::File::open(archive).map_err(|e| bad(e.to_string()))?;
        // Refuses names that lead out of the folder.
        zip::ZipArchive::new(file).and_then(|mut z| z.extract(&fresh)).map_err(|e| bad(e.to_string()))?;
        let has_exe = |f: &Path| f.join("bin").join("basalt.exe").is_file();
        let inside: Vec<PathBuf> = std::fs::read_dir(&fresh).map_err(|e| bad(e.to_string()))?.flatten().map(|e| e.path()).collect();
        if let ([one], false) = (inside.as_slice(), has_exe(&fresh)) {
            fresh = one.clone();
        }
        if !has_exe(&fresh) {
            return Err("basalt.exe is missing in the download".into());
        }
        if crate::chatfiles::real(new_root) == crate::chatfiles::real(old_root) {
            return Err("the new version would replace the one in use".into());
        }
        if new_root.is_dir() {
            // From an earlier attempt that did not work out.
            let aside = format!("{}.old-{}", new_root.display(), now() as i64);
            rename(new_root, Path::new(&aside)).map_err(|e| e.to_string())?;
        }
        rename(&fresh, new_root).map_err(|e| e.to_string())?;
        self.done("basalt-unpack", &file_name(new_root));
        Ok(())
    }
    /// The cuBLAS files the owner put beside basalt.exe, and its Python.
    fn prepare(&self, old_root: &Path, new_root: &Path) -> Res<()> {
        self.begin("basalt-prepare", "copying cuBLAS");
        for item in std::fs::read_dir(old_root.join("bin")).into_iter().flatten().flatten() {
            let name = item.file_name().to_string_lossy().to_lowercase();
            let to = new_root.join("bin").join(item.file_name());
            if name.starts_with("cublas") && name.ends_with(".dll") && !to.exists() {
                std::fs::copy(item.path(), to).map_err(|e| e.to_string())?;
            }
        }
        if new_root.join("uv.lock").is_file() {
            self.step("basalt-prepare", None, Some("Python packages"), J::Null);
            let mut last = String::new();
            let good = [("uv", vec!["sync"]), ("python", vec!["-m", "uv", "sync"])].iter().any(|(program, args)| {
                let mut cmd = Command::new(program);
                cmd.args(args).current_dir(new_root);
                let (code, out) = run_lines(&mut cmd, 1200.0, |line| self.step("basalt-prepare", None, Some(line), J::Null));
                last = out;
                code == Some(0)
            });
            if !good {
                return Err(format!("uv sync failed: {}", cut(&last_lines(&last, 2).join(" / "), 300)));
            }
        }
        self.done("basalt-prepare", "");
        Ok(())
    }
    /// Puts the new folder into Basalt's entry. Returns the old file.
    fn point_to(&self, old_root: &Path, new_root: &Path) -> Res<Option<Vec<u8>>> {
        let path = self.dir.join("services.json");
        let previous = std::fs::read(&path).ok();
        let source = match &previous {
            Some(p) => p.clone(),
            None => std::fs::read(self.dir.join("services.example.json")).map_err(|e| e.to_string())?,
        };
        let mut data = parse_json(&source).map_err(|e| format!("services.json: {e}"))?;
        let pattern = no_case(&old_root.to_string_lossy());
        let new = new_root.to_string_lossy().into_owned();
        fn swap(v: &mut J, pattern: &Regex, new: &str) {
            match v {
                J::String(s) => *s = pattern.replace_all(s, regex::NoExpand(new)).into_owned(),
                J::Array(a) => a.iter_mut().for_each(|x| swap(x, pattern, new)),
                J::Object(o) => o.values_mut().for_each(|x| swap(x, pattern, new)),
                _ => {}
            }
        }
        for s in data["services"].as_array_mut().into_iter().flatten().filter(|s| s["id"] == "basalt") {
            swap(s, &pattern, &new);
        }
        write_json_pretty(&path, &data).map_err(|e| e.to_string())?;
        Ok(previous)
    }
    fn switch(&self, old_root: &Path, new_root: &Path, old_version: &str, latest: &str) -> Res<String> {
        self.begin("basalt-switch", "");
        if flag(&self.control.card("basalt"), "running") && !self.control.act("basalt", "stop", false).is_ok_and(|r| flag(&r, "ok")) {
            return Err("the running version did not stop, nothing was changed".into());
        }
        let previous = match self.point_to(old_root, new_root) {
            Ok(p) => p,
            Err(e) => {
                self.start("basalt", "basalt-switch");
                return Err(e);
            }
        };
        self.done("basalt-switch", "");
        self.begin("basalt-start", "");
        let problem = if self.start("basalt", "basalt-start") {
            self.done("basalt-start", "");
            self.begin("basalt-test", "");
            self.ask_model().err()
        } else {
            let card = self.control.card("basalt");
            let tail: Vec<String> = list(&card, "log_tail").iter().map(text_of).filter(|l| !l.trim().is_empty()).collect();
            let tail = tail[tail.len().saturating_sub(2)..].join(" / ");
            Some(format!("it did not load the model{}", if tail.is_empty() { String::new() } else { format!(": {}", cut(&tail, 220)) }))
        };
        let Some(reason) = problem else {
            self.done("basalt-test", "it answers");
            return Ok(format!("Basalt {latest} is running"));
        };
        self.fail_working("basalt");
        if let Some(steps) = self.inner.lck().job["steps"].as_array_mut() {
            steps.push(json!({"id": "basalt-back", "component": "basalt", "title": format!("Go back to {old_version}"), "state": "working", "message": "", "progress": null}));
        }
        let _ = self.control.act("basalt", "stop", false);
        let path = self.dir.join("services.json");
        let restored = match &previous {
            Some(data) => write_atomic(&path, data, true),
            None => std::fs::remove_file(&path),
        };
        let back = restored.is_ok() && self.start("basalt", "basalt-back");
        self.step("basalt-back", Some(if back { "done" } else { "failed" }), Some(""), J::Null);
        Err(if back { format!("{latest} does not work here: {reason}. You are back on {old_version}.") }
            else { format!("{latest} did not work ({reason}), and {old_version} did not start again. Its log says why.") })
    }
    fn ask_model(&self) -> Res<()> {
        let port = self.control.services.find("basalt").ok().and_then(|d| d.port).unwrap_or(8080);
        let body = json!({"model": "default", "max_tokens": 16, "messages": [{"role": "user", "content": "Say OK."}]}).to_string();
        let (status, data) = client::fetch("POST", &format!("http://127.0.0.1:{port}/v1/chat/completions"), &[("Content-Type", "application/json")], Some(body.as_bytes()), 120.0)
            .map_err(|e| format!("the test question failed: {e}"))?;
        let good = status == 200 && parse_json(&data).is_ok_and(|v| !list(&v, "choices").is_empty());
        if good { Ok(()) } else { Err(format!("the test question got no answer (HTTP {status})")) }
    }
}
fn merge(into: &mut J, from: J) {
    if let J::Object(from) = from {
        for (k, v) in from {
            into[k] = v;
        }
    }
}
fn row(id: &str, current: J, latest: Option<&str>, state: &str, more: J) -> J {
    let mut r = json!({"id": id, "name": name_of(id), "current": current, "latest": latest, "state": state, "detail": "", "notes": "", "url": null, "size": null, "reports": []});
    merge(&mut r, more);
    r
}
fn plan(component: &str) -> &'static [(&'static str, &'static str)] {
    match component {
        "basalt" => &[("download", "Download"), ("unpack", "Unpack"), ("prepare", "Prepare"), ("switch", "Stop the old version"), ("start", "Load the model"), ("test", "Ask a test question")],
        "hermes" => &[("stop", "Stop the Hermes services"), ("install", "Install"), ("start", "Start them again")],
        _ => &[("download", "Download"), ("install", "Install"), ("start", "Restart")],
    }
}
fn file_name(p: &Path) -> String {
    p.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
}
fn no_case(text: &str) -> Regex {
    Regex::new(&format!("(?i){}", regex::escape(text))).unwrap()
}
fn basalt_asset(release: &J) -> Option<J> {
    list(release, "assets").iter().find(|a| {
        let name = txt(a, "name").to_lowercase();
        name.contains("windows-x64") && name.ends_with(".zip")
    }).cloned()
}
/// From the folder's name, or the newest page of the changelog it ships.
fn basalt_version(root: &Path) -> Option<String> {
    version_text(&file_name(root)).or_else(|| {
        std::fs::read_dir(root.join("docs").join("changelog")).ok()?.flatten().filter_map(|e| version_text(&e.file_name().to_string_lossy())).max_by_key(|v| version(v))
    })
}
fn make_executable(_path: &Path) -> Res<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(_path, std::fs::Permissions::from_mode(0o755)).map_err(|e| e.to_string())?;
    }
    Ok(())
}
/// The owner's own .bat files beside the versions follow along. Bytes, not
/// text: those files can be in any encoding.
fn repoint_scripts(old_root: &Path, new_root: &Path) {
    let (old, new) = (old_root.to_string_lossy().into_owned(), new_root.to_string_lossy().into_owned());
    let Ok(pattern) = regex::bytes::Regex::new(&format!("(?i-u){}", regex::escape(&old))).or_else(|_| regex::bytes::Regex::new(&format!("(?i){}", regex::escape(&old)))) else { return };
    for item in old_root.parent().and_then(|h| std::fs::read_dir(h).ok()).into_iter().flatten().flatten() {
        if !item.file_name().to_string_lossy().to_lowercase().ends_with(".bat") {
            continue;
        }
        let Ok(before) = std::fs::read(item.path()) else { continue };
        let after = pattern.replace_all(&before, regex::bytes::NoExpand(new.as_bytes()));
        if after != before.as_slice() {
            if let Err(e) = std::fs::write(item.path(), &after) {
                say(&format!("[update] {} was not changed: {e}", file_name(&item.path())));
            }
        }
    }
}
/// Keeps the new version and the one before it, removes the rest.
fn remove_old_versions(old_root: &Path, new_root: &Path) -> Vec<String> {
    static DOWNLOAD: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)^basalt-v\d+(\.\d+)+-windows-x64(\.old-\d+)?$").unwrap());
    fn has_model(folder: &Path) -> bool {
        std::fs::read_dir(folder).into_iter().flatten().flatten().any(|e| {
            let Ok(kind) = e.file_type() else { return true };
            if kind.is_dir() { has_model(&e.path()) } else { e.file_name().to_string_lossy().to_lowercase().ends_with(".basalt") }
        })
    }
    let keep = [crate::chatfiles::real(old_root), crate::chatfiles::real(new_root)];
    let mut removed = vec![];
    for item in new_root.parent().and_then(|h| std::fs::read_dir(h).ok()).into_iter().flatten().flatten() {
        let (name, path) = (file_name(&item.path()), item.path());
        let folder = item.file_type().is_ok_and(|t| t.is_dir()); // no links
        // A model someone put in there is not ours to delete.
        if !folder || !DOWNLOAD.is_match(&name) || keep.contains(&crate::chatfiles::real(&path)) || has_model(&path) {
            continue;
        }
        match std::fs::remove_dir_all(&path) {
            Ok(()) => removed.push(name),
            Err(e) => say(&format!("[update] {name} was not removed: {e}")),
        }
    }
    removed.sort();
    removed
}
fn run_line(line: &str, seconds: f64, on_line: impl FnMut(&str)) -> (Option<i32>, String) {
    run_lines(&mut shell(line), seconds, on_line)
}
/// Runs a program and hands out each line as it comes.
fn run_lines(cmd: &mut Command, seconds: f64, mut on_line: impl FnMut(&str)) -> (Option<i32>, String) {
    static COLOURS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\x1b\[[0-9;?]*[ -/]*[@-~]").unwrap());
    let result = (|| -> std::io::Result<(Option<i32>, String)> {
        let (from, to) = std::io::pipe()?;
        cmd.stdin(Stdio::null()).stdout(to.try_clone()?).stderr(to).envs([("PYTHONUTF8", "1"), ("PYTHONUNBUFFERED", "1"), ("NO_COLOR", "1")]);
        let mut child = quiet(cmd).spawn()?;
        cmd.stdout(Stdio::null()).stderr(Stdio::null()); // our ends of the pipe
        let (send, lines) = std::sync::mpsc::channel::<String>();
        once("lines", move || {
            let mut reader = BufReader::new(from);
            let mut line = vec![];
            while matches!(reader.read_until(b'\n', &mut line), Ok(n) if n > 0) {
                let text = COLOURS.replace_all(&String::from_utf8_lossy(&line), "").trim().to_string();
                line.clear();
                if !text.is_empty() && send.send(text).is_err() {
                    return;
                }
            }
        });
        let mut all = vec![];
        let mut take = |all: &mut Vec<String>, wait: u64| {
            while let Ok(line) = lines.recv_timeout(Duration::from_millis(wait)) {
                on_line(&line);
                all.push(line);
            }
        };
        let end = std::time::Instant::now() + Duration::from_secs_f64(seconds);
        let code = loop {
            take(&mut all, 40);
            if let Some(status) = child.try_wait()? {
                break Some(code_of(status));
            }
            if std::time::Instant::now() > end {
                kill_tree(&mut child);
                break None;
            }
        };
        take(&mut all, 150);
        if code.is_none() {
            all.push("it took too long".into());
        }
        Ok((code, all.join("\n")))
    })();
    result.unwrap_or_else(|e| (Some(127), e.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Cfg;
    use crate::insights::Timeline;
    use crate::services::Services;
    use crate::watchdog::Watchdog;
    #[test]
    fn versions() {
        assert!(version("v0.10.0") > version("basalt-v0.9.1-windows-x64"));
        assert_eq!(version("4.8"), Some((4, 8, 0)));
        assert!(version("x").is_none() && Some((0, 0, 0)) > version("x"));
        assert_eq!(hermes_state("You are up to date (1.2)"), "current");
        assert_eq!(hermes_state("Update available: 1.3, 5 commits behind"), "available");
        assert_eq!(hermes_state("hm"), "unknown");
    }
    #[test]
    fn lines_as_they_come() {
        let mut seen = vec![];
        let (code, all) = run_line("echo one; echo two; exit 4", 5.0, |l| seen.push(l.to_string()));
        if cfg!(unix) {
            assert_eq!((code, all.as_str(), seen.len()), (Some(4), "one\ntwo", 2));
            assert_eq!(run_line("sleep 9", 0.3, |_| ()).0, None);
        }
    }

    /// A GitHub that answers from a list of (path, body).
    #[cfg(unix)]
    fn github(answers: Vec<(String, Vec<u8>)>) -> String {
        let server = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", server.local_addr().unwrap());
        let b = base.clone();
        std::thread::spawn(move || for s in server.incoming().flatten() {
            let mut line = String::new();
            let mut r = BufReader::new(s.try_clone().unwrap());
            let _ = r.read_line(&mut line);
            let mut rest = String::new();
            while r.read_line(&mut rest).is_ok_and(|n| n > 2) {
                rest.clear();
            }
            let path = line.split(' ').nth(1).unwrap_or("");
            let body = answers.iter().find(|a| path.starts_with(&a.0)).map(|a| String::from_utf8(a.1.clone()).map(|t| t.replace("BASE", &b).into_bytes()).unwrap_or(a.1.clone()));
            let mut s = s;
            let (code, body) = body.map_or((404, vec![]), |b| (200, b));
            let _ = s.write_all(format!("HTTP/1.1 {code} X\r\nContent-Length: {}\r\n\r\n", body.len()).as_bytes());
            let _ = s.write_all(&body);
        });
        base
    }
    #[cfg(unix)]
    struct Setup {
        dir: PathBuf,
        updates: Arc<Updates>,
        restarted: Arc<AtomicBool>,
    }
    #[cfg(unix)]
    fn setup(dir: PathBuf, services: J, base: &str) -> Setup {
        std::fs::create_dir_all(&dir).unwrap();
        write_json(&dir.join("services.json"), &services).unwrap();
        let cfg = Arc::new(Cfg::test(json!({"basalt_repo": "o/basalt", "nexcore_repo": "o/nexcore"})));
        let places = crate::config::Places { home: dir.clone(), data: dir.clone(), cfg_dir: dir.clone() };
        let control = Control::new(cfg.clone(), Services::new(&places), Watchdog::new(cfg), Arc::new(Timeline::new(dir.join("t.json"))));
        let restarted = Arc::new(AtomicBool::new(false));
        let r = restarted.clone();
        let updates = Updates::with(control, &dir, &dir, false, Box::new(move || r.store(true, Ordering::Relaxed)), base, base, "linux-x64", dir.join("nexcore"));
        Setup { dir, updates, restarted }
    }
    #[cfg(unix)]
    fn finish(u: &Arc<Updates>, id: &str) -> J {
        assert!(u.run(&json!({"ids": [id]})).is_ok());
        for _ in 0..600 {
            let job = u.state()["job"].clone();
            if !flag(&job, "running") || flag(&job, "restarting") {
                return job;
            }
            sleep(0.1);
        }
        panic!("the update never ended: {}", u.state());
    }
    #[cfg(unix)]
    fn folder() -> PathBuf {
        std::env::temp_dir().join(format!("nex-upd-{}", hex(&random(6))))
    }
    #[cfg(unix)]
    #[test]
    fn without_github_our_own_version_is_still_known() {
        let dir = folder();
        std::fs::create_dir_all(&dir).unwrap();
        let s = setup(dir, json!({"services": []}), &github(vec![]));
        s.updates.look();
        let row = s.updates.component("bridge");
        assert_eq!((row["current"].as_str(), row["state"].as_str()), (Some(VERSION), Some("unknown")));
    }
    #[cfg(unix)]
    #[test]
    fn the_bridge_is_replaced_and_the_old_one_kept() {
        let program = b"#!/bin/sh\necho 99.0.1\n".to_vec();
        let asset = |digest: String| json!([{"tag_name": "build-10", "assets": [{"name": "NexAIHub.ipa"}]}, {"tag_name": "build-9", "body": "New", "assets": [{"name": "nexcore-99.0.1-linux-x64", "size": 5, "digest": format!("sha256:{digest}"), "browser_download_url": "BASE/o/nexcore/dl"}]}]).to_string().into_bytes();
        for (digest, good) in [(sha256(&program), true), (sha256(b"other"), false)] {
            let base = github(vec![("/repos/o/nexcore".into(), asset(digest)), ("/o/nexcore/dl".into(), program.clone())]);
            let dir = folder();
            std::fs::create_dir_all(&dir).unwrap();
            std::fs::write(dir.join("nexcore"), "old").unwrap();
            let s = setup(dir, json!({"services": []}), &base);
            let row = s.updates.check_bridge().unwrap();
            assert_eq!((row["state"].as_str(), row["latest"].as_str()), (Some("available"), Some("99.0.1")));
            let job = finish(&s.updates, "bridge");
            let is = std::fs::read(s.dir.join("nexcore")).unwrap();
            if good {
                sleep(0.2);
                assert!(s.restarted.load(Ordering::Relaxed), "{job}");
                assert_eq!(is, program);
                assert_eq!(std::fs::read(s.dir.join("nexcore-old")).unwrap(), b"old");
                assert_eq!(read_json(&s.dir.join("update-pending.json")).unwrap()["after"], "99.0.1");
            } else {
                assert!(txt(&job, "message").contains("damaged"), "{job}");
                assert!(is == b"old" && !s.dir.join("nexcore-new").exists() && !s.restarted.load(Ordering::Relaxed));
            }
            std::fs::remove_dir_all(s.dir).unwrap();
        }
    }
    /// Basalt as a small Python server: "good" answers, "bad" does not load.
    #[cfg(unix)]
    fn basalt(kind: &str) -> String {
        format!(r#"import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
if "{kind}" == "bad":
    print("cannot load the model"); sys.exit(1)
class H(BaseHTTPRequestHandler):
    def go(self, body):
        body = json.dumps(body).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_GET(self): self.go({{"loaded": True}})
    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"])); self.go({{"choices": [1]}})
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
"#)
    }
    #[cfg(unix)]
    #[test]
    fn basalt_with_a_way_back() {
        for kind in ["good", "bad"] {
            let mut zip = zip::ZipWriter::new(std::io::Cursor::new(vec![]));
            zip.start_file("basalt-v0.11.0-windows-x64/bin/basalt.exe", zip::write::SimpleFileOptions::default()).unwrap();
            zip.write_all(basalt(kind).as_bytes()).unwrap();
            let zip = zip.finish().unwrap().into_inner();
            let release = json!({"tag_name": "v0.11.0", "assets": [{"name": "basalt-v0.11.0-windows-x64.zip", "size": zip.len(), "digest": format!("sha256:{}", sha256(&zip)), "browser_download_url": "BASE/o/basalt/dl"}]});
            let base = github(vec![("/repos/o/basalt".into(), release.to_string().into_bytes()), ("/o/basalt/dl".into(), zip), ("/search".into(), br#"{"items": [{"title": "0.11.0 broken", "html_url": "u"}]}"#.to_vec())]);
            let home = folder();
            let old = home.join("basalt-v0.9.0-windows-x64");
            for v in ["0.9.0", "0.8.0", "0.7.0"] {
                std::fs::create_dir_all(home.join(format!("basalt-v{v}-windows-x64/bin"))).unwrap();
            }
            std::fs::write(home.join("basalt-v0.7.0-windows-x64/mine.basalt"), "a model").unwrap();
            std::fs::write(old.join("bin/basalt.exe"), basalt("good")).unwrap();
            std::fs::write(old.join("bin/cublas64_13.dll"), "x").unwrap();
            std::fs::write(home.join("Start.bat"), format!("cd {}\\bin", old.display().to_string().to_uppercase())).unwrap();
            let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
            let s = setup(home.join("cfg"), json!({"_mine": 1, "services": [{"id": "basalt", "port": port, "health_url": format!("http://127.0.0.1:{port}/health"), "log": home.join("b.log"),
                "start": {"command": format!("exec python3 \"{}/bin/basalt.exe\" {port}", old.display())}}]}), &base);
            let before = std::fs::read(s.dir.join("services.json")).unwrap();
            let row = s.updates.check_basalt().unwrap();
            assert_eq!((row["current"].as_str(), row["latest"].as_str(), list(&row, "reports").len()), (Some("0.9.0"), Some("0.11.0"), 1));
            assert!(flag(&s.updates.control.act("basalt", "start", false).ok().unwrap(), "ok"));
            let job = finish(&s.updates, "basalt");
            let bat = std::fs::read_to_string(home.join("Start.bat")).unwrap();
            assert!(flag(&s.updates.control.card("basalt"), "running"), "{job}");
            if kind == "good" {
                assert_eq!(job["ok"], true, "{job}");
                assert!(std::fs::read_to_string(s.dir.join("services.json")).unwrap().contains("v0.11.0"));
                assert!(bat.contains("v0.11.0") && home.join("basalt-v0.11.0-windows-x64/bin/cublas64_13.dll").exists());
                assert!(old.exists() && !home.join("basalt-v0.8.0-windows-x64").exists() && home.join("basalt-v0.7.0-windows-x64").exists());
            } else {
                assert!(txt(&job, "message").contains("cannot load the model") && txt(&job, "message").contains("back on 0.9.0"), "{job}");
                assert_eq!(std::fs::read(s.dir.join("services.json")).unwrap(), before);
                assert!(!bat.contains("0.11") && home.join("basalt-v0.8.0-windows-x64").exists());
            }
            let _ = s.updates.control.act("basalt", "stop", false);
            std::fs::remove_dir_all(home).unwrap();
        }
    }
    #[cfg(unix)]
    #[test]
    fn after_the_restart() {
        let dir = folder();
        std::fs::create_dir_all(&dir).unwrap();
        let job = json!({"running": true, "restarting": true, "ids": ["bridge"], "message": "Nex Bridge is updated to 9", "steps": [{"id": "bridge-start", "state": "working"}]});
        write_json(&dir.join("updates.json"), &json!({"components": [{"id": "bridge", "state": "available", "latest": "9"}], "job": job})).unwrap();
        let s = setup(dir, json!({"services": []}), "http://127.0.0.1:1");
        let state = s.updates.state();
        assert_eq!((state["job"]["ok"].as_bool(), state["job"]["running"].as_bool(), state["components"][0]["state"].as_str()), (Some(true), Some(false), Some("current")));
        s.updates.went_back("It is back.", "9");
        let state = s.updates.state();
        assert_eq!((state["job"]["ok"].as_bool(), state["job"]["steps"][0]["state"].as_str(), state["job"]["message"].as_str()), (Some(false), Some("failed"), Some("It is back.")));
        std::fs::remove_dir_all(s.dir).unwrap();
    }
}
