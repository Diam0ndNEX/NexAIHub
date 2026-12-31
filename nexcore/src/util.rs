//! Small things every module needs: time, JSON reading, safe file writes and
//! running programs with a time limit.

use serde_json::{json, Value};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

pub type J = Value;
pub type Map = serde_json::Map<String, Value>;
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// A lock that a panic elsewhere can't make unusable: one failed request must
/// never take the whole bridge with it.
pub trait Lck<T> {
    fn lck(&self) -> MutexGuard<'_, T>;
}
impl<T> Lck<T> for Mutex<T> {
    fn lck(&self) -> MutexGuard<'_, T> {
        self.lock().unwrap_or_else(|e| e.into_inner())
    }
}

pub fn now() -> f64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}
pub fn round(x: f64, digits: i32) -> f64 {
    let f = 10f64.powi(digits);
    (x * f).round() / f
}
pub fn r1(x: f64) -> f64 {
    round(x, 1)
}
pub fn stamp(format: &str) -> String {
    chrono::Local::now().format(format).to_string()
}
pub fn day_of(when: f64) -> String {
    use chrono::TimeZone;
    chrono::Local.timestamp_opt(when as i64, 0).earliest().map(|d| d.format("%Y-%m-%d").to_string()).unwrap_or_default()
}
/// To bridge.log, one line at a time, also when nobody reads it any more.
pub fn say(line: &str) {
    let mut out = io::stdout().lock();
    let _ = writeln!(out, "{line}");
    let _ = out.flush();
}
pub fn cut(text: &str, chars: usize) -> String {
    match text.char_indices().nth(chars) {
        Some((i, _)) => text[..i].to_string(),
        None => text.to_string(),
    }
}
pub fn tail_chars(text: &str, chars: usize) -> String {
    let n = text.chars().count();
    text.chars().skip(n.saturating_sub(chars)).collect()
}

// ------------------------------------------------------------------- JSON

pub fn truthy(v: &J) -> bool {
    match v {
        J::Null => false,
        J::Bool(b) => *b,
        J::Number(n) => n.as_f64() != Some(0.0),
        J::String(s) => !s.is_empty(),
        J::Array(a) => !a.is_empty(),
        J::Object(o) => !o.is_empty(),
    }
}
/// The value as text; nothing and "false" things are empty.
pub fn text_of(v: &J) -> String {
    match v {
        J::String(s) => s.clone(),
        J::Number(n) => n.to_string(),
        J::Bool(true) => "true".into(),
        _ => String::new(),
    }
}
pub fn txt(v: &J, key: &str) -> String {
    text_of(&v[key]).trim().to_string()
}
/// A whole number, also from "8080" or 8080.0.
pub fn int_of(v: &J) -> Option<i64> {
    match v {
        J::Number(n) => n.as_i64().or_else(|| n.as_f64().filter(|f| f.is_finite()).map(|f| f as i64)),
        J::String(s) => s.trim().parse().ok(),
        _ => None,
    }
}
pub fn flag(v: &J, key: &str) -> bool {
    truthy(&v[key])
}
pub fn list<'a>(v: &'a J, key: &str) -> &'a [J] {
    v[key].as_array().map(|a| a.as_slice()).unwrap_or(&[])
}

// ------------------------------------------------------------------ random

pub fn random(n: usize) -> Vec<u8> {
    let mut bytes = vec![0u8; n];
    getrandom::fill(&mut bytes).expect("the system has no random numbers");
    bytes
}
pub fn token(n: usize) -> String {
    use base64::Engine;
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(random(n))
}
pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
pub fn uuid() -> String {
    let mut b = random(16);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h = hex(&b);
    format!("{}-{}-{}-{}-{}", &h[..8], &h[8..12], &h[12..16], &h[16..20], &h[20..])
}
pub fn sha256(bytes: &[u8]) -> String {
    use sha2::Digest;
    hex(sha2::Sha256::digest(bytes).as_slice())
}
/// Compares without telling through its timing where the difference is.
pub fn same_secret(a: &str, b: &str) -> bool {
    a.len() == b.len() && a.bytes().zip(b.bytes()).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

// ------------------------------------------------------------------- files

pub fn read_json(path: &Path) -> Option<J> {
    let data = fs::read(path).ok()?;
    parse_json(&data).ok()
}
/// Windows tools like to put a byte-order mark in front.
pub fn parse_json(data: &[u8]) -> Result<J, serde_json::Error> {
    serde_json::from_slice(data.strip_prefix(b"\xef\xbb\xbf").unwrap_or(data))
}
/// Replace a file in one step: a crash leaves the old or the new one, never
/// half of it. `durable` also survives a power cut.
pub fn write_atomic(path: &Path, data: &[u8], durable: bool) -> io::Result<()> {
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    let tmp = path.with_file_name(format!("{name}.{}.tmp", hex(&random(4))));
    let done = (|| {
        let mut file = File::create(&tmp)?;
        file.write_all(data)?;
        if durable {
            file.sync_all()?;
        }
        drop(file);
        rename(&tmp, path)
    })();
    if done.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    done
}
/// A virus scanner or a reader can hold a file for a moment on Windows.
pub fn rename(from: &Path, to: &Path) -> io::Result<()> {
    let mut wait = 10;
    loop {
        match fs::rename(from, to) {
            Err(e) if cfg!(windows) && wait < 1000 && e.kind() == io::ErrorKind::PermissionDenied => {
                std::thread::sleep(Duration::from_millis(wait));
                wait *= 2;
            }
            other => return other,
        }
    }
}
pub fn write_json(path: &Path, value: &J) -> io::Result<()> {
    write_atomic(path, &serde_json::to_vec(value)?, false)
}
/// For files a person may edit: indented.
pub fn write_json_pretty(path: &Path, value: &J) -> io::Result<()> {
    write_atomic(path, &serde_json::to_vec_pretty(value)?, true)
}
/// The end of a file: at most `bytes`, decoded.
pub fn read_tail(path: &Path, bytes: u64) -> io::Result<String> {
    let mut file = File::open(path)?;
    let size = file.metadata()?.len();
    if size > bytes {
        file.seek(SeekFrom::Start(size - bytes))?;
    }
    let mut data = Vec::with_capacity(size.min(bytes) as usize);
    file.take(bytes).read_to_end(&mut data)?;
    Ok(String::from_utf8_lossy(&data).into_owned())
}
pub fn last_lines(text: &str, n: usize) -> Vec<String> {
    let lines: Vec<&str> = text.lines().collect();
    lines[lines.len().saturating_sub(n)..].iter().map(|s| s.to_string()).collect()
}

// ---------------------------------------------------------------- programs

#[cfg(windows)]
pub const NO_WINDOW: u32 = 0x0800_0000;

/// Hidden on Windows; its own session elsewhere, so the whole tree can end.
pub fn quiet(cmd: &mut Command) -> &mut Command {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(NO_WINDOW);
    }
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        unsafe {
            cmd.pre_exec(|| {
                libc::setsid();
                Ok(())
            });
        }
    }
    cmd
}
/// One command line through the shell of the system.
pub fn shell(line: &str) -> Command {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        let mut cmd = Command::new(std::env::var("ComSpec").unwrap_or_else(|_| "cmd.exe".into()));
        cmd.raw_arg(format!("/c \"{line}\""));
        cmd
    }
    #[cfg(not(windows))]
    {
        let mut cmd = Command::new("/bin/sh");
        cmd.arg("-c").arg(line);
        cmd
    }
}
pub const PS_UTF8: &str = "[Console]::OutputEncoding=[Text.Encoding]::UTF8; ";
/// The terminal: PowerShell on Windows, the shell elsewhere.
pub fn terminal(line: &str) -> Command {
    if cfg!(windows) {
        let mut cmd = Command::new("powershell");
        cmd.args(["-NoProfile", "-NonInteractive", "-Command"]).arg(format!("{PS_UTF8}{line}"));
        cmd
    } else {
        shell(line)
    }
}
pub fn code_of(status: ExitStatus) -> i32 {
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        if let Some(signal) = status.signal() {
            return -signal;
        }
    }
    status.code().unwrap_or(-1)
}
/// Waits for the end, asking often at first and less often later.
pub fn wait_child(child: &mut Child, limit: Duration, mut stop: impl FnMut() -> bool) -> Option<i32> {
    let end = Instant::now() + limit;
    let mut pause = Duration::from_millis(1);
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return Some(code_of(status)),
            Err(_) => return Some(-1),
            Ok(None) => {}
        }
        if Instant::now() >= end || stop() {
            return None;
        }
        std::thread::sleep(pause.min(end.saturating_duration_since(Instant::now())));
        pause = (pause * 2).min(Duration::from_millis(25));
    }
}
/// With a shell in between, the real worker is a grandchild: end them all.
pub fn kill_tree(child: &mut Child) {
    let pid = child.id();
    #[cfg(windows)]
    {
        let mut cmd = Command::new("taskkill");
        cmd.args(["/F", "/T", "/PID", &pid.to_string()]).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        let _ = quiet(&mut cmd).status();
    }
    #[cfg(unix)]
    unsafe {
        libc::killpg(pid as i32, libc::SIGKILL);
    }
    let _ = child.kill();
    let _ = wait_child(child, Duration::from_secs(5), || false);
}
/// A nameless file for output. Not a pipe: a program that the command leaves
/// running would keep a pipe open and block the reader for as long.
pub struct Scratch {
    path: PathBuf,
    pub file: File,
}
impl Scratch {
    pub fn new() -> io::Result<Scratch> {
        let path = std::env::temp_dir().join(format!("nex-{}.tmp", hex(&random(8))));
        let mut options = OpenOptions::new();
        options.read(true).write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let file = options.open(&path)?;
        Ok(Scratch { path, file })
    }
    pub fn stdio(&self) -> io::Result<Stdio> {
        Ok(Stdio::from(self.file.try_clone()?))
    }
    pub fn size(&self) -> u64 {
        self.file.metadata().map(|m| m.len()).unwrap_or(0)
    }
    pub fn text(&mut self, limit: u64) -> String {
        let mut data = Vec::new();
        let _ = self.file.seek(SeekFrom::Start(0));
        let _ = (&mut self.file).take(limit).read_to_end(&mut data);
        decode(&data)
    }
}
/// What a program printed. Most write UTF-8, but cmd and the older Windows
/// tools use the letters of the console, where "ü" is another byte.
pub fn decode(data: &[u8]) -> String {
    match std::str::from_utf8(data) {
        Ok(text) => text.to_string(),
        Err(_) => crate::os::console_text(data).unwrap_or_else(|| String::from_utf8_lossy(data).into_owned()),
    }
}
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.path);
    }
}
/// Runs a program to its end: (exit code, output). None = took too long.
pub fn capture(cmd: &mut Command, limit: f64) -> io::Result<(Option<i32>, String)> {
    let mut out = Scratch::new()?;
    cmd.stdin(Stdio::null()).stdout(out.stdio()?).stderr(out.stdio()?);
    let mut child = quiet(cmd).spawn()?;
    let code = wait_child(&mut child, Duration::from_secs_f64(limit), || false);
    if code.is_none() {
        kill_tree(&mut child);
    }
    Ok((code, out.text(64 << 20)))
}
/// Output of a program that went well, or nothing.
pub fn output(program: &str, args: &[&str], limit: f64) -> String {
    match capture(Command::new(program).args(args), limit) {
        Ok((Some(0), text)) => text,
        _ => String::new(),
    }
}

// ----------------------------------------------------------------- workers

/// A background thread that survives its own bugs: a panic is written to the
/// log and the work goes on a little later.
pub fn worker(name: &'static str, mut work: impl FnMut() + Send + 'static) {
    let _ = std::thread::Builder::new().name(format!("nex-{name}")).stack_size(1 << 20).spawn(move || loop {
        let run = std::panic::catch_unwind(std::panic::AssertUnwindSafe(&mut work));
        if run.is_ok() {
            return;
        }
        eprintln!("[worker] {name} failed and starts again");
        std::thread::sleep(Duration::from_secs(5));
    });
}
/// One job in the background.
pub fn once(name: &'static str, work: impl FnOnce() + Send + 'static) {
    let _ = std::thread::Builder::new().name(format!("nex-{name}")).stack_size(1 << 20).spawn(work);
}
pub fn sleep(seconds: f64) {
    std::thread::sleep(Duration::from_secs_f64(seconds));
}
pub fn failed(message: impl Into<String>) -> J {
    json!({"ok": false, "message": message.into()})
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn numbers_survive_the_disk() {
        // Times are compared after a restart: the last digit counts.
        for i in 0..20_000 {
            let t = 1_798_686_600.0 + i as f64 * 0.012_345_678_9;
            let text = json!({"t": t}).to_string();
            assert_eq!(parse_json(text.as_bytes()).unwrap()["t"].as_f64(), Some(t));
        }
    }
}
