//! What the model may do in a chat: make, change and read files.
//!
//! Text files are written directly. Everything else (Word, Excel, PDF ...) is
//! made by a Python script. A script can do anything the owner can, so each
//! one is shown on the phone and only runs after a tap there.

use crate::chatfiles::{clean_path, read_text, Entry, Res, Workspace, PRIVATE};
use crate::insights::Timeline;
use crate::util::*;
use serde_json::json;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

const PACKAGES: &[&str] = &["python-docx", "openpyxl", "python-pptx", "reportlab", "pypdf", "pillow", "matplotlib"];
const SCRIPT_S: f64 = 180.0;
const READ_CHARS: usize = 40_000;
const OUTPUT_CHARS: usize = 8_000;
const OUTPUT_BYTES: u64 = 20 << 20; // what a script may print at most

const GUIDE: &str = "You can give the user real files. When they ask for a file, or for something that is \
naturally a file, make it with the tools instead of only printing it. Every file you make appears in the \
chat as a card they can open and save, so don't repeat its content and don't write links or paths. Finish \
with one or two sentences.
- Text files of any kind: write_file. Change them with edit_file.";
const GUIDE_RUN: &str = "
- Any other type: run_python. Installed: python-docx, openpyxl, python-pptx, reportlab, pypdf, Pillow, \
matplotlib and the standard library. Use one complete script per task, relative file names and no input(). \
If it fails, fix it and run it again.";
const GUIDE_NO_RUN: &str = "
- You can't make other types here, because running scripts is switched off on the laptop. Say so if the \
user asks for one.";

fn tool(name: &str, description: &str, fields: &[(&str, &str)]) -> J {
    let properties: Map = fields.iter().map(|(k, d)| (k.to_string(), json!({"type": "string", "description": d}))).collect();
    json!({"type": "function", "function": {"name": name, "description": description, "parameters": {
        "type": "object", "required": fields.iter().map(|f| f.0).collect::<Vec<_>>(), "properties": properties}}})
}
pub fn specs(scripts: bool) -> J {
    let mut all = vec![
        tool("write_file", "Create or replace one text file (code, HTML, CSV, Markdown, JSON, SVG, ...).",
            &[("path", "File name, e.g. index.html"), ("content", "The complete content of the file")]),
        tool("edit_file", "Change part of an existing text file.",
            &[("path", "File name"), ("find", "Exact text to replace. It must occur exactly once."), ("replace", "The new text")]),
        tool("read_file", "Read a text, Word, Excel, PowerPoint or PDF file of this chat.", &[("path", "File name")]),
    ];
    if scripts {
        all.push(tool("run_python", "Run a Python script in the folder of this chat, to make or change files that are not \
            plain text (.docx, .xlsx, .pptx, .pdf, .png, .zip, ...). The user has to approve it.",
            &[("title", "What the script does, in a few words the user understands"),
              ("code", "The complete script. Save results with relative file names.")]));
    }
    J::Array(all)
}

/// Runs one program with limits on time and output. None = it was stopped.
fn run(program: &Path, args: &[&str], cwd: Option<&Path>, seconds: f64, stop: &dyn Fn() -> bool) -> (Option<i32>, String) {
    let mut cmd = Command::new(program);
    cmd.args(args);
    if let Some(cwd) = cwd {
        cmd.current_dir(cwd);
    }
    // Keys and passwords of the owner are none of a script's business.
    for (key, _) in std::env::vars_os() {
        let name = key.to_string_lossy().to_uppercase();
        if ["TOKEN", "SECRET", "PASSWORD", "API_KEY"].iter().any(|w| name.contains(w)) {
            cmd.env_remove(&key);
        }
    }
    cmd.envs([("PYTHONUTF8", "1"), ("PYTHONIOENCODING", "utf-8"), ("MPLBACKEND", "Agg"), ("PYTHONDONTWRITEBYTECODE", "1")]);
    let done = (|| -> std::io::Result<(Option<i32>, String)> {
        let mut out = Scratch::new()?;
        cmd.stdin(Stdio::null()).stdout(out.stdio()?).stderr(out.stdio()?);
        let mut child = quiet(&mut cmd).spawn()?;
        let mut flood = false;
        let code = wait_child(&mut child, Duration::from_secs_f64(seconds), || {
            flood = out.size() > OUTPUT_BYTES;
            flood || stop()
        });
        let mut note = String::new();
        if code.is_none() {
            note = if stop() { "\n(stopped by the user)".into() } else if flood { "\n(stopped: it printed too much)".into() } else { format!("\n(stopped after {seconds} s)") };
            kill_tree(&mut child);
        }
        Ok((code, out.text(OUTPUT_BYTES) + &note))
    })();
    done.unwrap_or_else(|e| (Some(1), e.to_string()))
}

/// The separate Python for scripts, so nothing is installed system-wide. This
/// is the only thing Python is still needed for on the laptop.
pub struct ScriptPython {
    folder: PathBuf,
    fake: bool,
    lock: Mutex<()>,
}
impl ScriptPython {
    pub fn new(folder: PathBuf, fake: bool) -> ScriptPython {
        ScriptPython { folder, fake, lock: Mutex::new(()) }
    }
    fn exe(&self) -> PathBuf {
        match (self.fake, cfg!(windows)) {
            (true, true) => "python".into(),
            (true, false) => "python3".into(),
            (false, true) => self.folder.join("Scripts").join("python.exe"),
            (false, false) => self.folder.join("bin").join("python"),
        }
    }
    fn marker(&self) -> PathBuf {
        self.folder.join("nex-ready.json")
    }
    fn ready(&self) -> bool {
        self.fake || (read_json(&self.marker()) == Some(json!(PACKAGES)) && self.exe().is_file())
    }
    fn prepare(&self, tell: &dyn Fn(String), stop: &dyn Fn() -> bool) -> Res<()> {
        let _one = self.lock.lck();
        if self.ready() {
            return Ok(());
        }
        tell("Getting ready, only needed once".into());
        let step = |program: &Path, args: &[&str], what: String| match run(program, args, None, 900.0, stop) {
            (Some(0), _) => Ok(()),
            (_, out) => Err(format!("could not {what}: {}", Some(tail_chars(out.trim(), 300)).filter(|o| !o.is_empty()).unwrap_or("stopped".into()))),
        };
        if !self.exe().is_file() {
            let names: &[&str] = if cfg!(windows) { &["python", "py"] } else { &["python3", "python"] };
            let system = names.iter().find(|n| !output(n, &["--version"], 10.0).is_empty())
                .ok_or("Python is not installed on the laptop. Only scripts in the chat need it: get it from python.org")?;
            step(Path::new(system), &["-m", "venv", &self.folder.to_string_lossy()], "create the Python environment".into())?;
        }
        for (i, package) in PACKAGES.iter().enumerate() {
            tell(format!("Getting ready, only needed once: {package} ({} of {})", i + 1, PACKAGES.len()));
            step(&self.exe(), &["-m", "pip", "install", "--disable-pip-version-check", "--no-input", package], format!("install {package}"))?;
        }
        write_json(&self.marker(), &json!(PACKAGES)).map_err(|e| e.to_string())
    }
}

/// How a tool talks to the phone while it works.
pub trait Step {
    /// Changes this step's line.
    fn set(&self, changes: J);
    /// Another line, for a file a script made.
    fn add(&self, fields: J);
    /// Waits for the owner: "allow", "always" or "deny".
    fn ask(&self, code: &str, first_time: bool) -> String;
    fn stopped(&self) -> bool;
}
/// The tools of one reply.
pub struct ChatTools {
    space: Workspace,
    python: Arc<ScriptPython>,
    scripts: bool,
    always: AtomicBool,
    timeline: Arc<Timeline>,
}
impl ChatTools {
    pub fn new(space: Workspace, python: Arc<ScriptPython>, scripts: bool, always: bool, timeline: Arc<Timeline>) -> ChatTools {
        ChatTools { space, python, scripts, always: AtomicBool::new(always), timeline }
    }
    pub fn specs(&self) -> J {
        specs(self.scripts)
    }
    /// The conversation with the guide in its system message.
    pub fn messages(&self, messages: &[J]) -> Vec<J> {
        let mut guide = format!("{GUIDE}{}", if self.scripts { GUIDE_RUN } else { GUIDE_NO_RUN });
        let files = self.space.files();
        if !files.is_empty() {
            let names: Vec<String> = files.iter().take(60).map(|f| format!("{} ({} bytes)", f.path, f.size)).collect();
            guide += &format!("\nFiles in this chat now: {}", names.join(", "));
        }
        let mut result: Vec<J> = messages.iter().filter(|m| m.is_object()).cloned().collect();
        match result.first_mut() {
            Some(m) if m["role"] == "system" && m["content"].is_string() => m["content"] = json!(format!("{guide}\n\n{}", text_of(&m["content"]))),
            _ => result.insert(0, json!({"role": "system", "content": guide})),
        }
        result
    }
    pub fn title(name: &str, args: &J) -> String {
        if name == "run_python" {
            let title = cut(&txt(args, "title"), 160);
            return if title.is_empty() { "Run a script".into() } else { title };
        }
        let path = cut(&txt(args, "path"), 120);
        let what = if !path.is_empty() { &path } else if name.ends_with("_file") { "a file" } else { name };
        let word = match name {
            "write_file" => "Writing",
            "edit_file" => "Changing",
            "read_file" => "Reading",
            _ => "Using",
        };
        format!("{word} {what}")
    }
    /// Does one call. The result is the text for the model.
    pub fn run(&self, name: &str, args: &J, step: &dyn Step) -> String {
        let done = match name {
            _ if !args.is_object() => Err("the call was cut off or is not valid JSON. Send it again, shorter if needed".into()),
            "write_file" => self.write(args, step),
            "edit_file" => self.edit(args, step),
            "read_file" => self.read(args, step),
            "run_python" if self.scripts => self.script(args, step),
            _ => Err(format!("there is no tool {}", cut(name, 60))),
        };
        done.unwrap_or_else(|e| {
            step.set(json!({"state": "failed", "detail": cut(&e, 300)}));
            format!("Failed: {e}")
        })
    }
    fn made(&self, step: &dyn Step, path: &str) -> Res<()> {
        let size = std::fs::metadata(self.space.locate(path)?).map_err(|e| e.to_string())?.len();
        step.set(json!({"kind": "file", "state": "done", "title": path, "path": path, "size": size, "detail": ""}));
        Ok(())
    }
    fn write(&self, args: &J, step: &dyn Step) -> Res<String> {
        let content = args["content"].as_str().ok_or("content is missing")?;
        let path = self.space.write_text(&text_of(&args["path"]), content)?;
        self.made(step, &path)?;
        Ok(format!("Saved {path}. The user sees it now."))
    }
    fn edit(&self, args: &J, step: &dyn Step) -> Res<String> {
        let raw = text_of(&args["path"]);
        let path = self.space.locate(&raw)?;
        let (find, replace) = match (args["find"].as_str(), args["replace"].as_str()) {
            (Some(f), Some(r)) if !f.is_empty() => (f.to_string(), r.to_string()),
            _ => return Err("find and replace are required".into()),
        };
        let data = std::fs::read(path).map_err(|e| if e.kind() == std::io::ErrorKind::NotFound { format!("there is no file {raw}") } else { e.to_string() })?;
        let text = String::from_utf8(data).map_err(|_| "this is not a text file; use run_python")?;
        let windows = text.contains("\r\n") && !find.contains("\r\n");
        let (find, replace) = if windows { (find.replace('\n', "\r\n"), replace.replace('\n', "\r\n")) } else { (find, replace) };
        let count = text.matches(&find).count();
        if count != 1 {
            return Err(format!("the text to replace occurs {count} times, it must occur exactly once"));
        }
        let name = self.space.write_text(&raw, &text.replacen(&find, &replace, 1))?;
        self.made(step, &name)?;
        Ok(format!("Changed {name}. The user sees the new version."))
    }
    fn read(&self, args: &J, step: &dyn Step) -> Res<String> {
        let raw = text_of(&args["path"]);
        let path = self.space.locate(&raw)?;
        if !path.is_file() {
            return Err(format!("there is no file {raw}"));
        }
        let text = if raw.to_lowercase().ends_with(".pdf") && self.python.ready() {
            let code = "import sys, pypdf\nfor p in pypdf.PdfReader(sys.argv[1]).pages:\n    print(p.extract_text())";
            match run(&self.python.exe(), &["-c", code, &path.to_string_lossy()], None, 60.0, &|| step.stopped()) {
                (Some(0), text) => text,
                _ => return Err("the PDF could not be read".into()),
            }
        } else {
            read_text(&path).ok_or("this file has no readable text")?
        };
        step.set(json!({"state": "done", "title": format!("Read {}", clean_path(&raw)?), "detail": ""}));
        let count = text.chars().count();
        if count > READ_CHARS {
            return Ok(format!("{}\n(cut: {} more characters)", cut(&text, READ_CHARS), count - READ_CHARS));
        }
        Ok(if text.is_empty() { "(empty)".into() } else { text })
    }
    fn script(&self, args: &J, step: &dyn Step) -> Res<String> {
        let code = args["code"].as_str().filter(|c| !c.trim().is_empty()).ok_or("code is missing")?;
        if !self.always.load(Ordering::Relaxed) {
            match step.ask(code, !self.python.ready()).as_str() {
                "always" => self.always.store(true, Ordering::Relaxed),
                "allow" => {}
                _ => {
                    step.set(json!({"state": "refused", "detail": ""}));
                    return Ok("The user did not allow this script. Don't try again; ask what they would like instead.".into());
                }
            }
        }
        step.set(json!({"state": "running", "code": code, "detail": ""}));
        self.python.prepare(&|text| step.set(json!({"detail": text})), &|| step.stopped())?;
        step.set(json!({"detail": ""}));
        self.timeline.add("command", &format!("Ran a chat script: {}", Self::title("run_python", args)), "info");
        let private = self.space.root.join(PRIVATE);
        let script = private.join("script.py");
        std::fs::create_dir_all(&private).and_then(|_| std::fs::write(&script, code)).map_err(|e| e.to_string())?;
        let before: HashMap<String, Entry> = self.space.files().into_iter().map(|f| (f.path.clone(), f)).collect();
        let (exit, output) = run(&self.python.exe(), &[&script.to_string_lossy()], Some(&self.space.root), SCRIPT_S, &|| step.stopped());
        let mut made = self.space.files();
        made.retain(|f| before.get(&f.path) != Some(f));
        made.reverse();
        made.truncate(40);
        let mut output = output.trim().to_string();
        if output.chars().count() > OUTPUT_CHARS {
            output = format!("{}\n...\n{}", cut(&output, 2000), tail_chars(&output, OUTPUT_CHARS));
        }
        let good = exit == Some(0);
        step.set(json!({"state": if good { "done" } else { "failed" }, "output": output,
            "detail": if good { String::new() } else { cut(output.lines().last().unwrap_or("it stopped"), 300) }}));
        for f in &made {
            step.add(json!({"kind": "file", "state": "done", "title": f.path, "path": f.path, "size": f.size}));
        }
        let mut lines = vec![exit.map_or("The script was stopped.".into(), |c| format!("Exit code {c}."))];
        if !made.is_empty() {
            lines.push(format!("The user now sees: {}", made.iter().map(|f| f.path.as_str()).collect::<Vec<_>>().join(", ")));
        } else if good {
            lines.push("No file was made or changed.".into());
        }
        if !output.is_empty() {
            lines.push(format!("Output:\n{output}"));
        }
        Ok(lines.join("\n"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    struct Owner(RefCell<Vec<J>>);
    impl Step for Owner {
        fn set(&self, changes: J) {
            self.0.borrow_mut().push(changes);
        }
        fn add(&self, fields: J) {
            self.0.borrow_mut().push(fields);
        }
        fn ask(&self, _: &str, _: bool) -> String {
            "allow".into()
        }
        fn stopped(&self) -> bool {
            false
        }
    }
    fn tools(fake: bool) -> (ChatTools, PathBuf) {
        let dir = std::env::temp_dir().join(format!("nex-tools-{}", hex(&random(6))));
        let space = Workspace::new(&dir, "11111111-2222-3333-4444-555555555555").unwrap();
        let timeline = Arc::new(Timeline::new(dir.join("t.json")));
        (ChatTools::new(space, Arc::new(ScriptPython::new(dir.join("python"), fake)), true, false, timeline), dir)
    }
    #[test]
    fn text_files() {
        let (t, dir) = tools(true);
        let me = Owner(Default::default());
        assert!(t.run("write_file", &json!({"path": "a.bat", "content": "echo a\necho b\n"}), &me).starts_with("Saved"));
        assert!(t.run("edit_file", &json!({"path": "a.bat", "find": "a\necho b", "replace": "c"}), &me).starts_with("Changed"));
        assert_eq!(t.run("read_file", &json!({"path": "a.bat"}), &me), "echo c\r\n");
        assert!(t.run("edit_file", &json!({"path": "a.bat", "find": "x", "replace": "c"}), &me).contains("occurs 0 times"));
        assert!(t.run("write_file", &json!({"path": "../x", "content": ""}), &me).starts_with("Failed"));
        assert!(t.run("write_file", &J::Null, &me).contains("cut off") && t.run("rm", &json!({}), &me).contains("no tool"));
        std::fs::remove_dir_all(dir).unwrap();
    }
    /// Downloads the packages: `cargo test -- --ignored`.
    #[test]
    #[ignore]
    fn every_kind_of_file() {
        let (t, dir) = tools(false);
        let me = Owner(Default::default());
        let code = "import docx, openpyxl, pptx\nfrom reportlab.pdfgen import canvas\nfrom PIL import Image\nimport matplotlib.pyplot as plt\nd = docx.Document(); d.add_paragraph('Grüße'); d.save('a.docx')\nw = openpyxl.Workbook(); w.active['A1'] = 'Miete'; w.save('a.xlsx')\np = pptx.Presentation(); p.slides.add_slide(p.slide_layouts[0]).shapes.title.text = 'Titel'; p.save('a.pptx')\nc = canvas.Canvas('a.pdf'); c.drawString(50, 700, 'Hallo PDF'); c.save()\nImage.new('RGB', (9, 9)).save('a.png')\nplt.plot([1, 2]); plt.savefig('plot.png')\n";
        let result = t.run("run_python", &json!({"title": "All", "code": code}), &me);
        assert!(result.contains("Exit code 0"), "{result}");
        for (file, text) in [("a.docx", "Grüße"), ("a.xlsx", "Miete"), ("a.pptx", "Titel"), ("a.pdf", "Hallo PDF")] {
            assert!(t.run("read_file", &json!({"path": file}), &me).contains(text), "{file}");
        }
        assert!(result.contains("a.png") && result.contains("plot.png"));
        std::fs::remove_dir_all(dir).unwrap();
    }
}
