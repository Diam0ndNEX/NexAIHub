//! The Git projects on the laptop, and their builds on GitHub. Everything goes
//! through `git` and `gh` with the sign-ins the laptop already has. Nothing
//! here can lose work: never a forced push, only pulls that fit, and changes
//! are set aside (git stash) instead of thrown away.

use crate::chatfiles::user_folder;
use crate::config::Cfg;
use crate::files::{place, Trouble};
use crate::insights::Timeline;
use crate::util::*;
use regex::Regex;
use serde_json::json;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};

type Res<T> = Result<T, Trouble>;
fn no<T>(text: impl Into<String>) -> Res<T> {
    Err(Trouble("git", text.into()))
}
const MOST_TEXT: usize = 200_000;

fn run(program: &str, folder: &Path, args: &[&str], limit: f64) -> Res<String> {
    let (mut out, mut wrong) = (Scratch::new()?, Scratch::new()?);
    let mut cmd = Command::new(program);
    cmd.args(args).current_dir(folder).stdin(Stdio::null()).stdout(out.stdio()?).stderr(wrong.stdio()?);
    // Nobody sits there to answer a question, and looking must not lock a
    // project in which Hermes is at work.
    for (k, v) in [("GIT_TERMINAL_PROMPT", "0"), ("GCM_INTERACTIVE", "never"), ("GIT_OPTIONAL_LOCKS", "0"), ("GIT_LITERAL_PATHSPECS", "1"), ("GIT_EDITOR", "true"), ("GIT_PAGER", "cat"), ("LC_ALL", "C.UTF-8"),
        ("GH_PROMPT_DISABLED", "1"), ("GH_NO_UPDATE_NOTIFIER", "1"), ("NO_COLOR", "1"), ("GH_PAGER", "cat")] {
        cmd.env(k, v);
    }
    let mut child = match quiet(&mut cmd).spawn() {
        Ok(c) => c,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Err(Trouble("missing", format!("\"{program}\" is not installed on the laptop, or not found."))),
        Err(e) => return Err(e.into()),
    };
    match wait_child(&mut child, Duration::from_secs_f64(limit), || false) {
        Some(0) => Ok(out.text(16 << 20)),
        None => {
            kill_tree(&mut child);
            no(format!("{program} took too long and was stopped."))
        }
        Some(_) => {
            let text = format!("{}\n{}", wrong.text(64 << 10), out.text(64 << 10));
            let lines: Vec<&str> = text.lines().map(str::trim).filter(|l| !l.is_empty() && !l.starts_with("hint:")).collect();
            no(cut(&lines.join("\n"), 1500))
        }
    }
}
fn git(folder: &Path, args: &[&str]) -> Res<String> {
    run("git", folder, args, 30.0)
}

#[derive(Default, Debug, PartialEq)]
struct State {
    branch: String,
    upstream: String,
    ahead: i64,
    behind: i64,
    files: Vec<Change>,
}
#[derive(Debug, PartialEq)]
struct Change {
    path: String,
    from: Option<String>,
    what: &'static str,
    staged: bool,
}
/// `git status --porcelain=v2 --branch -z`
fn parse(text: &str) -> State {
    let mut s = State::default();
    let mut parts = text.split('\0');
    while let Some(line) = parts.next() {
        if let Some(rest) = line.strip_prefix("# ") {
            let (key, value) = rest.split_once(' ').unwrap_or((rest, ""));
            match key {
                "branch.head" => s.branch = value.into(),
                "branch.upstream" => s.upstream = value.into(),
                "branch.ab" => {
                    let n: Vec<i64> = value.split(' ').filter_map(|n| n.trim_start_matches(['+', '-']).parse().ok()).collect();
                    (s.ahead, s.behind) = (n.first().copied().unwrap_or(0), n.get(1).copied().unwrap_or(0));
                }
                _ => {}
            }
            continue;
        }
        let Some((kind, rest)) = line.split_once(' ') else { continue };
        // Words in front of the path, which may hold spaces itself.
        let before = match kind {
            "1" => 7,
            "2" => 8,
            "u" => 9,
            "?" => 0,
            _ => continue,
        };
        let words: Vec<&str> = rest.splitn(before + 1, ' ').collect();
        let Some(path) = words.get(before) else { continue };
        let xy: Vec<char> = if before == 0 { vec!['.', '?'] } else { words[0].chars().collect() };
        let (x, y) = (xy.first().copied().unwrap_or('.'), xy.get(1).copied().unwrap_or('.'));
        let what = match (kind, x, y) {
            ("u", ..) => "conflict",
            ("?", ..) => "new",
            (_, 'D', _) | (_, _, 'D') => "deleted",
            ("2", ..) => "renamed",
            (_, 'A', _) => "new",
            _ => "changed",
        };
        s.files.push(Change { path: path.to_string(), from: (kind == "2").then(|| parts.next().unwrap_or("").into()), what, staged: x != '.' && y == '.' && kind != "u" });
    }
    s
}
fn state(folder: &Path) -> Res<State> {
    Ok(parse(&git(folder, &["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"])?))
}
fn commits(folder: &Path, most: usize) -> Vec<J> {
    let text = git(folder, &["log", &format!("-{most}"), "--format=%H%x1f%an%x1f%ct%x1f%s%x1f%D"]).unwrap_or_default();
    text.lines().filter_map(|l| {
        let p: Vec<&str> = l.split('\x1f').collect();
        Some(json!({"id": p.first()?, "author": p.get(1)?, "t": p.get(2)?.parse::<f64>().ok()?, "message": p.get(3)?, "refs": p.get(4).unwrap_or(&"")}))
    }).collect()
}
/// "owner/name" of a GitHub address. Never the address itself, because it can
/// hold a password.
fn on_github(url: &str) -> Option<String> {
    static R: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"github\.com[:/]+([A-Za-z0-9][\w.-]*)/([\w.-]+?)(?:\.git)?/?$").unwrap());
    let c = R.captures(url.trim())?;
    Some(format!("{}/{}", &c[1], &c[2]))
}
fn github(folder: &Path) -> Option<String> {
    on_github(&git(folder, &["remote", "get-url", "origin"]).ok()?)
}

pub struct Projects {
    cfg: Arc<Cfg>,
    timeline: Arc<Timeline>,
    found: Mutex<Option<(Instant, Vec<PathBuf>)>>,
}
impl Projects {
    pub fn new(cfg: Arc<Cfg>, timeline: Arc<Timeline>) -> Projects {
        Projects { cfg, timeline, found: Default::default() }
    }
    fn chosen(&self) -> Vec<String> {
        self.cfg.get("project_folders").as_array().map(|a| a.iter().map(text_of).filter(|p| !p.is_empty()).collect()).unwrap_or_default()
    }
    fn roots(&self) -> Vec<PathBuf> {
        let home = user_folder();
        let mut all: Vec<PathBuf> = self.chosen().iter().map(PathBuf::from).collect();
        if cfg!(windows) {
            all.push(r"C:\AI\Projects".into());
        }
        all.extend(["Projects", "Documents/Projects", "Documents/GitHub", "source/repos", "GitHub"].iter().map(|p| p.split('/').fold(home.clone(), |h, n| h.join(n))));
        all.retain(|p| p.is_dir());
        all
    }
    fn all(&self, fresh: bool) -> Vec<PathBuf> {
        let mut found = self.found.lck();
        if fresh || found.as_ref().is_none_or(|f| f.0.elapsed() > Duration::from_secs(120)) {
            let mut all: Vec<PathBuf> = vec![];
            for root in self.roots() {
                look(&root, 3, &mut all);
            }
            all.sort();
            all.dedup();
            *found = Some((Instant::now(), all));
        }
        found.as_ref().map(|f| f.1.clone()).unwrap_or_default()
    }
    pub fn list(&self, fresh: bool) -> J {
        let all = self.all(fresh);
        // Side by side: twenty projects one after the other take seconds.
        let rows: Vec<J> = all.chunks(8).flat_map(|some| {
            std::thread::scope(|s| some.iter().map(|p| s.spawn(move || brief(p))).collect::<Vec<_>>().into_iter().filter_map(|t| t.join().ok()).collect::<Vec<J>>())
        }).collect();
        let here = Path::new(".");
        json!({"projects": rows, "folders": self.chosen(), "git": run("git", here, &["--version"], 10.0).is_ok(), "gh": run("gh", here, &["auth", "token"], 10.0).is_ok()})
    }
    pub fn folder(&self, raw: &str, add: bool) -> Res<J> {
        let mut all = self.chosen();
        all.retain(|p| p != raw);
        if add {
            let path = place(raw)?;
            if !path.is_dir() {
                return no("There is no such folder.");
            }
            let path = path.to_string_lossy().into_owned();
            all.retain(|p| *p != path);
            all.push(path);
        }
        self.cfg.put("project_folders", json!(all));
        Ok(self.list(true))
    }
    fn find(&self, id: &str) -> Res<PathBuf> {
        let look = |fresh| self.all(fresh).into_iter().find(|p| id_of(p) == id);
        look(false).or_else(|| look(true)).ok_or(Trouble("not_found", "This project is no longer there.".into()))
    }
    pub fn one(&self, id: &str) -> Res<J> {
        let path = self.find(id)?;
        let s = state(&path)?;
        let mut p = brief(&path);
        p["files"] = s.files.iter().take(1000).map(|f| json!({"path": f.path, "from": f.from, "what": f.what, "staged": f.staged})).collect();
        p["commits"] = json!(commits(&path, 40));
        let branches = git(&path, &["for-each-ref", "--sort=-committerdate", "--count=100", "--format=%(refname)%1f%(committerdate:unix)", "refs/heads", "refs/remotes"]).unwrap_or_default();
        let mut names: Vec<String> = vec![];
        for l in branches.lines() {
            let name = l.split('\x1f').next().unwrap_or("");
            let Some(short) = name.strip_prefix("refs/heads/").or_else(|| name.strip_prefix("refs/remotes/").and_then(|n| n.split_once('/')).map(|n| n.1)) else { continue };
            if short != "HEAD" && !names.iter().any(|n| n == short) {
                names.push(short.into());
            }
        }
        p["branches"] = json!(names);
        let aside = git(&path, &["stash", "list", "--format=%ct%x1f%gs"]).unwrap_or_default();
        p["aside"] = aside.lines().enumerate().filter_map(|(i, l)| l.split_once('\x1f').map(|(t, m)| json!({"id": i, "t": t.parse::<f64>().unwrap_or(0.0), "message": m}))).collect();
        Ok(p)
    }
    /// What changed: in one file now, or in one commit.
    pub fn diff(&self, id: &str, file: &str, commit: &str) -> Res<J> {
        let path = self.find(id)?;
        let text = if !commit.is_empty() {
            if !(commit.len() >= 7 && commit.len() <= 40 && commit.chars().all(|c| c.is_ascii_hexdigit())) {
                return no("That is not a commit.");
            }
            git(&path, &["show", "--no-color", "--no-ext-diff", "--no-textconv", "--stat", "--patch", "--format=%an, %ad%n%n%B", "--date=short", commit, "--"])?
        } else {
            let s = state(&path)?;
            let change = s.files.iter().find(|f| f.path == file).ok_or(Trouble("git", "This file has no changes any more.".into()))?;
            let tracked = git(&path, &["ls-files", "--error-unmatch", "--", file]).is_ok();
            if change.what == "new" && !tracked {
                let full = file.split('/').fold(path.clone(), |p, n| p.join(n));
                let text = crate::chatfiles::read_text(&full).unwrap_or_else(|| "(not a text)".into());
                text.lines().map(|l| format!("+{l}\n")).collect()
            } else {
                let mut args = vec!["diff", "--no-color", "--no-ext-diff", "--no-textconv"];
                if git(&path, &["rev-parse", "--verify", "-q", "HEAD"]).is_ok() {
                    args.push("HEAD");
                } else {
                    args.push("--cached");
                }
                args.extend(["--", file]);
                args.extend(change.from.as_deref());
                git(&path, &args)?
            }
        };
        let long = text.chars().count() > MOST_TEXT;
        Ok(json!({"text": cut(&text, MOST_TEXT), "more": long}))
    }
    pub fn act(&self, id: &str, body: &J) -> Res<J> {
        let path = self.find(id)?;
        let action = txt(body, "action");
        let files: Vec<String> = list(body, "files").iter().map(text_of).collect();
        // A renamed file is two: the old name has to go along.
        let with_old = || -> Res<Vec<String>> {
            let s = state(&path)?;
            let mut all = files.clone();
            for f in &s.files {
                if let Some(from) = f.from.as_ref().filter(|from| files.contains(&f.path) && !files.contains(from)) {
                    all.push(from.clone());
                }
            }
            if let Some(gone) = files.iter().find(|n| !s.files.iter().any(|f| &f.path == *n)) {
                return no(format!("{gone} has no changes any more. Look again."));
            }
            Ok(all)
        };
        let message = match action.as_str() {
            "fetch" => {
                run("git", &path, &["fetch", "--all", "--prune"], 120.0)?;
                "Checked.".into()
            }
            "pull" => {
                let text = run("git", &path, &["pull", "--ff-only"], 300.0)?;
                if text.contains("Already up to date") { "There was nothing new.".into() } else { "The new commits are here.".to_string() }
            }
            "push" => {
                let s = state(&path)?;
                if s.branch == "(detached)" {
                    return no("No branch is open, so there is nothing to push to.");
                }
                let args: &[&str] = if s.upstream.is_empty() { &["push", "-u", "origin", "HEAD"] } else { &["push"] };
                run("git", &path, args, 300.0)?;
                "Pushed.".into()
            }
            "commit" => {
                let words = txt(body, "message");
                let words = words.trim();
                if words.is_empty() {
                    return Err(Trouble("bad_request", "Say in a few words what you changed.".into()));
                }
                if state(&path)?.files.iter().any(|f| f.what == "conflict") {
                    return no("There are conflicts. Solve them on the laptop first.");
                }
                if files.is_empty() {
                    git(&path, &["add", "-A"])?;
                    run("git", &path, &["commit", "-m", words], 180.0)?;
                } else {
                    let all = with_old()?;
                    let names: Vec<&str> = all.iter().map(String::as_str).collect();
                    // What is staged as a whole (also a deletion) is known to git already.
                    let s = state(&path)?;
                    let fresh: Vec<&str> = s.files.iter().filter(|f| !f.staged && files.contains(&f.path)).map(|f| f.path.as_str()).collect();
                    if !fresh.is_empty() {
                        git(&path, &[&["add", "-A", "--"], fresh.as_slice()].concat())?;
                    }
                    run("git", &path, &[&["commit", "-m", words, "--"], names.as_slice()].concat(), 180.0)?;
                }
                "Committed.".into()
            }
            "aside" => {
                let mut args = vec!["stash", "push", "--include-untracked", "-m", "Set aside from the phone"];
                let all = if files.is_empty() { vec![] } else { with_old()? };
                if !all.is_empty() {
                    args.push("--");
                    args.extend(all.iter().map(String::as_str));
                }
                run("git", &path, &args, 60.0)?;
                "Set aside. You can bring it back.".into()
            }
            "bring_back" => {
                let n = int_of(&body["aside"]).filter(|n| (0..1000).contains(n)).unwrap_or(0);
                run("git", &path, &["stash", "pop", &format!("stash@{{{n}}}")], 60.0)?;
                "It is back.".into()
            }
            "switch" => {
                let name = txt(body, "branch");
                if name.is_empty() || name.starts_with('-') || git(&path, &["check-ref-format", "--branch", &name]).is_err() {
                    return no("That is not a usable name for a branch.");
                }
                let args: &[&str] = if flag(body, "new") { &["switch", "-c", &name] } else { &["switch", &name] };
                run("git", &path, args, 60.0)?;
                format!("On {name} now.")
            }
            _ => return Err(Trouble("bad_request", "action must be fetch, pull, push, commit, aside, bring_back or switch".into())),
        };
        say(&format!("[projects] {action} in {}", path.display()));
        if action != "fetch" {
            let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            self.timeline.add("project", &format!("{name}: {message}"), "info");
        }
        let mut p = self.one(id)?;
        p["message"] = json!(message);
        Ok(p)
    }

    // ----------------------------------------------------------- on GitHub

    fn gh(&self, id: &str, args: &[&str], limit: f64) -> Res<String> {
        let path = self.find(id)?;
        let repo = github(&path).ok_or(Trouble("git", "This project is not on GitHub.".into()))?;
        run("gh", &path, &[args, &["-R", &repo]].concat(), limit)
    }
    fn gh_json(&self, id: &str, args: &[&str]) -> Res<J> {
        parse_json(self.gh(id, args, 45.0)?.trim().as_bytes()).map_err(|_| Trouble("git", "GitHub's answer could not be read.".into()))
    }
    pub fn builds(&self, id: &str) -> Res<J> {
        let runs = self.gh_json(id, &["run", "list", "-L", "30", "--json", "databaseId,displayTitle,workflowName,headBranch,event,status,conclusion,createdAt,updatedAt,url"])?;
        let flows = self.gh_json(id, &["workflow", "list", "--json", "id,name,state"]).unwrap_or(json!([]));
        Ok(json!({"builds": runs.as_array().into_iter().flatten().map(|r| json!({
            "id": r["databaseId"], "title": r["displayTitle"], "workflow": r["workflowName"], "branch": r["headBranch"], "event": r["event"], "state": word(r),
            "started": seconds(&r["createdAt"]), "updated": seconds(&r["updatedAt"]), "url": r["url"]})).collect::<Vec<J>>(),
            "workflows": flows.as_array().into_iter().flatten().filter(|f| f["state"] == "active").map(|f| json!({"id": f["id"], "name": f["name"]})).collect::<Vec<J>>()}))
    }
    pub fn build(&self, id: &str, build: &str) -> Res<J> {
        let v = self.gh_json(id, &["run", "view", number(build)?, "--json", "jobs,status,conclusion"])?;
        Ok(json!({"state": word(&v), "jobs": list(&v, "jobs").iter().map(|j| json!({"id": j["databaseId"], "name": j["name"], "state": word(j), "started": seconds(&j["startedAt"]), "ended": seconds(&j["completedAt"]),
            "steps": list(j, "steps").iter().map(|s| json!({"name": s["name"], "state": word(s)})).collect::<Vec<J>>()})).collect::<Vec<J>>()}))
    }
    /// The end of what the failed steps printed.
    pub fn build_log(&self, id: &str, build: &str) -> Res<J> {
        let text = self.gh(id, &["run", "view", number(build)?, "--log-failed"], 90.0)?;
        // "job <tab> step <tab> time text" is more than fits on a phone.
        static TIME: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"^\u{feff}?\d{4}-\d\d-\d\dT[\d:.]+Z ?").unwrap());
        static COLOUR: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\x1b\[[0-9;]*[A-Za-z]").unwrap());
        let lines: Vec<String> = text.lines().map(|l| {
            let said = l.splitn(3, '\t').nth(2).unwrap_or(l);
            COLOUR.replace_all(&TIME.replace(said, ""), "").into_owned()
        }).collect();
        let text = lines[lines.len().saturating_sub(1500)..].join("\n");
        Ok(json!({"text": if text.trim().is_empty() { "No step failed.".into() } else { tail_chars(&text, MOST_TEXT) }, "more": lines.len() > 1500}))
    }
    pub fn build_act(&self, id: &str, body: &J) -> Res<J> {
        let action = txt(body, "action");
        let build = text_of(&body["build"]);
        let message = match action.as_str() {
            "cancel" => {
                self.gh(id, &["run", "cancel", number(&build)?], 45.0)?;
                "It is being cancelled."
            }
            "again" => {
                self.gh(id, &["run", "rerun", number(&build)?], 45.0)?;
                "It starts again."
            }
            "failed_again" => {
                self.gh(id, &["run", "rerun", number(&build)?, "--failed"], 45.0)?;
                "The failed parts start again."
            }
            "start" => {
                let branch = txt(body, "branch");
                if branch.is_empty() || branch.starts_with('-') {
                    return Err(Trouble("bad_request", "branch is required".into()));
                }
                self.gh(id, &["workflow", "run", number(&text_of(&body["workflow"]))?, "--ref", &branch], 45.0)?;
                "Started. It shows up in a few seconds."
            }
            _ => return Err(Trouble("bad_request", "action must be start, cancel, again or failed_again".into())),
        };
        say(&format!("[projects] build: {action}"));
        self.timeline.add("project", &format!("Build: {message}"), "info");
        Ok(json!({"ok": true, "message": message}))
    }
}
fn number(text: &str) -> Res<&str> {
    if !text.is_empty() && text.len() < 20 && text.bytes().all(|b| b.is_ascii_digit()) { Ok(text) } else { Err(Trouble("bad_request", "a number is required".into())) }
}
/// One word for GitHub's two: what it does, or how it ended.
fn word(v: &J) -> String {
    match (txt(v, "status").as_str(), txt(v, "conclusion").as_str()) {
        ("completed", "success") => "done",
        ("completed", "cancelled") => "cancelled",
        ("completed", "skipped" | "neutral") => "skipped",
        ("completed", _) => "failed",
        ("in_progress", _) => "working",
        _ => "waiting",
    }.into()
}
fn seconds(v: &J) -> J {
    let time = v.as_str().and_then(|t| chrono::DateTime::parse_from_rfc3339(t).ok()).map(|t| t.timestamp());
    json!(time.filter(|t| *t > 0))
}
fn id_of(path: &Path) -> String {
    sha256(path.to_string_lossy().as_bytes())[..12].to_string()
}
fn look(folder: &Path, deep: usize, all: &mut Vec<PathBuf>) {
    if folder.join(".git").exists() {
        all.push(folder.to_path_buf());
        return;
    }
    if deep == 0 || all.len() >= 200 {
        return;
    }
    let Ok(items) = std::fs::read_dir(folder) else { return };
    for item in items.flatten().filter(|i| i.file_type().is_ok_and(|t| t.is_dir())) {
        let name = item.file_name().to_string_lossy().to_lowercase();
        if !name.starts_with('.') && !matches!(name.as_str(), "node_modules" | "target" | "venv" | "__pycache__") {
            look(&item.path(), deep - 1, all);
        }
    }
}
fn brief(path: &Path) -> J {
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let mut p = json!({"id": id_of(path), "name": name, "path": path.to_string_lossy()});
    match state(path) {
        Ok(s) => {
            p["branch"] = json!(s.branch);
            p["upstream"] = json!(!s.upstream.is_empty());
            p["ahead"] = json!(s.ahead);
            p["behind"] = json!(s.behind);
            p["changes"] = json!(s.files.len());
            p["conflicts"] = json!(s.files.iter().filter(|f| f.what == "conflict").count());
            p["last"] = commits(path, 1).pop().unwrap_or(J::Null);
            p["github"] = json!(github(path));
        }
        Err(e) => p["problem"] = json!(e.1),
    }
    p
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reading_git() {
        let s = parse("# branch.oid abc\0# branch.head main\0# branch.upstream origin/main\0# branch.ab +2 -1\0\
            1 .M N... 100644 100644 100644 aa bb my file.txt\x001 A. N... 000000 100644 100644 00 bb new.txt\0\
            2 R. N... 100644 100644 100644 aa aa R100 b.txt\0a.txt\0u UU N... 1 2 3 4 a b c fight.txt\0? un tracked\0");
        assert_eq!((s.branch.as_str(), s.ahead, s.behind), ("main", 2, 1));
        let c = |path: &str, from: Option<&str>, what, staged| Change { path: path.into(), from: from.map(Into::into), what, staged };
        assert_eq!(s.files, [c("my file.txt", None, "changed", false), c("new.txt", None, "new", true), c("b.txt", Some("a.txt"), "renamed", true),
            c("fight.txt", None, "conflict", false), c("un tracked", None, "new", false)]);
    }
    #[test]
    fn addresses() {
        for (url, want) in [("https://github.com/Diam0ndNEX/NexCore.git", Some("Diam0ndNEX/NexCore")), ("git@github.com:a/b.c.git\n", Some("a/b.c")),
            ("https://x:secret@github.com/a/b/", Some("a/b")), ("https://gitlab.com/a/b", None), ("C:\\bare.git", None)] {
            assert_eq!(on_github(url).as_deref(), want, "{url}");
        }
        assert_eq!(word(&json!({"status": "completed", "conclusion": "timed_out"})), "failed");
        assert_eq!(word(&json!({"status": "queued", "conclusion": ""})), "waiting");
        assert_eq!(seconds(&json!("2026-12-31T00:00:00Z")), 1798675200);
        assert!(seconds(&json!("0001-01-01T00:00:00Z")).is_null() && number("1; x").is_err());
    }
    #[test]
    fn a_whole_project() {
        let dir = std::env::temp_dir().join(format!("nex-git-{}", hex(&random(6))));
        let (work, bare) = (dir.join("in").join("work"), dir.join("bare"));
        std::fs::create_dir_all(&work).unwrap();
        std::fs::create_dir_all(&bare).unwrap();
        git(&bare, &["init", "--bare", "-b", "main"]).unwrap();
        git(&work, &["init", "-b", "main"]).unwrap();
        for (k, v) in [("user.name", "T"), ("user.email", "t@example.com"), ("commit.gpgsign", "false"), ("core.autocrlf", "false")] {
            git(&work, &["config", k, v]).unwrap();
        }
        git(&work, &["remote", "add", "origin", bare.to_str().unwrap()]).unwrap();
        let p = Projects::new(Arc::new(Cfg::test(json!({"project_folders": [dir.join("in").to_string_lossy()]}))), Arc::new(Timeline::new(dir.join("timeline.json"))));
        let id = id_of(&work);
        let put = |name: &str, text: &str| std::fs::write(work.join(name), text).unwrap();
        put("a b.txt", "one\n");
        put("c.txt", "c\n");
        assert_eq!(p.one(&id).unwrap()["changes"], 2);
        assert_eq!(p.diff(&id, "a b.txt", "").unwrap()["text"], "+one\n");
        // Only the chosen file, although it is the very first commit.
        let r = p.act(&id, &json!({"action": "commit", "message": "First \"one\"", "files": ["a b.txt"]})).unwrap();
        assert_eq!((r["changes"].as_i64(), txt(&r["commits"][0], "message")), (Some(1), "First \"one\"".into()), "{r}");
        assert!(p.act(&id, &json!({"action": "commit", "message": " "})).is_err());
        p.act(&id, &json!({"action": "commit", "message": "all"})).unwrap();
        let r = p.act(&id, &json!({"action": "push"})).unwrap();
        assert_eq!((r["upstream"].as_bool(), r["ahead"].as_i64()), (Some(true), Some(0)));
        put("a b.txt", "two\n");
        put("new.txt", "n\n");
        assert!(txt(&p.diff(&id, "a b.txt", "").unwrap(), "text").contains("-one\n+two"));
        let r = p.act(&id, &json!({"action": "aside", "files": ["a b.txt", "new.txt"]})).unwrap();
        assert_eq!((r["changes"].as_i64(), list(&r, "aside").len()), (Some(0), 1), "{r}");
        let r = p.act(&id, &json!({"action": "bring_back", "aside": 0})).unwrap();
        assert_eq!((r["changes"].as_i64(), list(&r, "aside").len()), (Some(2), 0));
        assert!(p.act(&id, &json!({"action": "commit", "message": "x", "files": ["gone"]})).is_err());
        // A renamed file, chosen by its new name only.
        p.act(&id, &json!({"action": "commit", "message": "two"})).unwrap();
        git(&work, &["mv", "c.txt", "d.txt"]).unwrap();
        let r = p.act(&id, &json!({"action": "commit", "message": "moved", "files": ["d.txt"]})).unwrap();
        assert_eq!(r["changes"], 0, "{r}");
        let commit = txt(&r["commits"][0], "id");
        assert!(txt(&p.diff(&id, "", &commit).unwrap(), "text").contains("moved"));
        assert!(p.diff(&id, "", "--output=x").is_err());
        let r = p.act(&id, &json!({"action": "switch", "branch": "try", "new": true})).unwrap();
        assert_eq!((txt(&r, "branch"), list(&r, "branches").len()), ("try".into(), 2));
        assert!(p.act(&id, &json!({"action": "switch", "branch": "--orphan"})).is_err());
        assert!(p.act(&id, &json!({"action": "pull"})).is_err(), "it has nothing to pull from");
        assert_eq!(list(&p.list(true), "projects").iter().filter(|x| x["id"] == json!(id)).count(), 1);
        assert!(p.builds(&id).is_err() && p.one("nope").is_err());
        let _ = std::fs::remove_dir_all(dir);
    }
}
