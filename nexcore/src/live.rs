//! What the model is doing right now: for whom, since when, how fast.
//!
//! Basalt only reports a request once it is over. So programs can use the
//! gate instead of the model's own port: it passes every byte on unchanged
//! and counts the pieces of the answer that go by. NexCore's own chat is
//! counted where it is read. Nothing of what is said is kept.

use crate::os;
use crate::util::*;
use serde_json::json;
use std::collections::VecDeque;
use std::io::{Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub const PORT: i64 = 8090;
const POINTS: usize = 60;

struct Ask {
    id: u64,
    who: String,
    began: f64,
    /// The pieces that arrived lately, for the speed.
    lately: VecDeque<Instant>,
    tokens: u64,
    first: Option<Instant>,
    line: Option<[TcpStream; 2]>,
}
#[derive(Default)]
struct State {
    asks: Vec<Ask>,
    /// Tokens per second of the last two minutes, every two seconds.
    line: VecDeque<f64>,
    since: u64,
    last: Option<J>,
    /// What the engine itself takes, looked up now and then.
    memory: J,
}
#[derive(Default)]
pub struct Live {
    state: Mutex<State>,
    next: AtomicU64,
    pub gate: AtomicBool,
}
/// One for the whole program: the chat and the gate both report here.
pub static LIVE: std::sync::LazyLock<Live> = std::sync::LazyLock::new(Live::default);

/// Ends the request when it goes out of scope, however that happens.
pub struct Going(u64);
impl Going {
    pub fn token(&self) {
        let mut s = LIVE.state.lck();
        s.since += 1;
        if let Some(a) = s.asks.iter_mut().find(|a| a.id == self.0) {
            let t = Instant::now();
            a.tokens += 1;
            a.first.get_or_insert(t);
            a.lately.push_back(t);
            while a.lately.front().is_some_and(|f| t - *f > Duration::from_secs(4)) {
                a.lately.pop_front();
            }
        }
    }
}
impl Drop for Going {
    fn drop(&mut self) {
        let mut s = LIVE.state.lck();
        if let Some(i) = s.asks.iter().position(|a| a.id == self.0) {
            let a = s.asks.remove(i);
            if a.tokens > 0 {
                let took = a.first.map_or(0.0, |f| f.elapsed().as_secs_f64());
                s.last = Some(json!({"who": a.who, "t": now(), "tokens": a.tokens, "tps": (took > 0.3).then(|| r1(a.tokens as f64 / took))}));
            }
        }
    }
}
impl Live {
    pub fn begin(&self, who: &str, line: Option<[TcpStream; 2]>) -> Going {
        let id = self.next.fetch_add(1, Ordering::Relaxed) + 1;
        self.state.lck().asks.push(Ask { id, who: who.into(), began: now(), lately: Default::default(), tokens: 0, first: None, line });
        Going(id)
    }
    /// Every two seconds, with the other numbers of the laptop.
    pub fn tick(&self, seconds: f64) {
        let mut s = self.state.lck();
        let speed = r1(s.since as f64 / seconds);
        s.since = 0;
        s.line.push_back(speed);
        while s.line.len() > POINTS {
            s.line.pop_front();
        }
    }
    pub fn public(&self) -> J {
        let s = self.state.lck();
        let asks: Vec<J> = s.asks.iter().map(|a| {
            let fresh = a.lately.back().is_some_and(|t| t.elapsed() < Duration::from_secs(4));
            let span = a.lately.front().zip(a.lately.back()).map_or(0.0, |(f, b)| (*b - *f).as_secs_f64());
            let tps = (fresh && span > 0.3).then(|| r1((a.lately.len() - 1) as f64 / span));
            json!({"id": a.id, "who": a.who, "since": a.began, "tokens": a.tokens, "tps": tps, "state": if a.first.is_some() { "writing" } else { "reading" }, "can_stop": a.line.is_some()})
        }).collect();
        json!({"asks": asks, "line": s.line, "last": s.last, "memory": s.memory, "gate": self.gate.load(Ordering::Relaxed)})
    }
    /// Adds up the programs that hold a model.
    pub fn weigh(&self) {
        let own = |name: &str| ["basalt", "llama-server", "basalt.exe", "llama-server.exe"].contains(&name.to_lowercase().as_str());
        let all: Vec<(u32, u64)> = os::usage().into_iter().filter(|u| own(&u.name)).map(|u| (u.pid, u.ram)).collect();
        let mb = |b: u64| r1(b as f64 / 1048576.0);
        let video: Vec<u64> = if all.is_empty() { vec![] } else { os::gpu_processes().into_iter().filter(|(p, _)| all.iter().any(|(a, _)| a == p)).map(|(_, b)| b).collect() };
        let memory = if all.is_empty() { J::Null } else { json!({"ram_mb": mb(all.iter().map(|a| a.1).sum()), "vram_mb": (!video.is_empty()).then(|| mb(video.iter().sum()))}) };
        self.state.lck().memory = memory;
    }
    /// Cuts the line; the model then stops writing.
    pub fn stop(&self, id: u64) -> bool {
        let s = self.state.lck();
        let Some(line) = s.asks.iter().find(|a| a.id == id).and_then(|a| a.line.as_ref()) else { return false };
        for end in line {
            let _ = end.shutdown(Shutdown::Both);
        }
        true
    }
}

// -------------------------------------------------------------------- gate

/// Listens on this laptop only. `target` is the model's own port.
pub fn gate(listener: TcpListener, target: u16) {
    LIVE.gate.store(true, Ordering::Relaxed);
    for client in listener.incoming() {
        let Ok(client) = client else {
            sleep(0.05);
            continue;
        };
        let _ = std::thread::Builder::new().name("nex-gate".into()).stack_size(512 << 10).spawn(move || {
            let _ = pass(client, target);
        });
    }
}
fn pass(client: TcpStream, target: u16) -> std::io::Result<()> {
    let from = client.peer_addr()?.port();
    let server = match TcpStream::connect_timeout(&([127, 0, 0, 1], target).into(), Duration::from_secs(5)) {
        Ok(s) => s,
        Err(_) => {
            let body = r#"{"error":{"message":"The model is not running.","type":"unavailable"}}"#;
            let mut client = client;
            return write!(client, "HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
        }
    };
    let _ = (client.set_nodelay(true), server.set_nodelay(true));
    let going: Arc<Mutex<Option<Going>>> = Default::default();
    let (mut up_from, mut up_to) = (client.try_clone()?, server.try_clone()?);
    let (ends, asked) = ([client.try_clone()?, server.try_clone()?], going.clone());
    let up = std::thread::Builder::new().name("nex-gate-up".into()).stack_size(256 << 10).spawn(move || {
        let mut who = None;
        let mut block = vec![0u8; 64 << 10];
        while let Ok(n @ 1..) = up_from.read(&mut block) {
            if asks_the_model(&block[..n]) {
                let who = who.get_or_insert_with(|| name_of(from));
                let line = ends[0].try_clone().ok().zip(ends[1].try_clone().ok()).map(|(a, b)| [a, b]);
                *asked.lck() = Some(LIVE.begin(who, line));
            }
            if up_to.write_all(&block[..n]).is_err() {
                break;
            }
        }
        let _ = up_to.shutdown(Shutdown::Write);
    })?;
    let (mut down_from, mut down_to) = (server, client);
    let mut counter = Counter::default();
    let mut block = vec![0u8; 64 << 10];
    while let Ok(n @ 1..) = down_from.read(&mut block) {
        let seen = counter.feed(&block[..n]);
        let mut g = going.lck();
        if let Some(one) = g.as_ref() {
            (0..seen.pieces).for_each(|_| one.token());
        }
        if seen.over {
            *g = None;
        }
        drop(g);
        if down_to.write_all(&block[..n]).is_err() {
            break;
        }
    }
    let _ = (down_to.shutdown(Shutdown::Both), down_from.shutdown(Shutdown::Both));
    let _ = up.join();
    Ok(())
}
fn asks_the_model(data: &[u8]) -> bool {
    let head = &data[..data.len().min(200)];
    head.starts_with(b"POST ") && ["/chat/completions", "/completions", "/completion", "/messages", "/responses"].iter().any(|p| {
        let p = format!("{p} ");
        head.windows(p.len()).any(|w| w == p.as_bytes())
    })
}
#[derive(Default)]
struct Seen {
    pieces: usize,
    over: bool,
}
#[derive(Default)]
struct Counter {
    /// The end of the last block: a marker can be cut in two.
    rest: Vec<u8>,
}
impl Counter {
    fn feed(&mut self, data: &[u8]) -> Seen {
        const MARK: &[u8] = b"data: {";
        const DONE: &[u8] = b"data: [DONE]";
        let mut all = std::mem::take(&mut self.rest);
        let old = all.len();
        all.extend_from_slice(data);
        // Only what ends in the new part was not seen before.
        let count = |mark: &[u8]| all.windows(mark.len()).enumerate().filter(|(i, w)| *w == mark && i + mark.len() > old).count();
        let lower = all[..all.len().min(600)].to_ascii_lowercase();
        // An answer in one piece is finished when it arrives.
        let whole = lower.starts_with(b"http/1.") && lower.windows(30).any(|w| w == b"content-type: application/json");
        let seen = Seen { pieces: count(MARK), over: whole || count(DONE) > 0 };
        self.rest = all[all.len().saturating_sub(DONE.len() - 1)..].to_vec();
        seen
    }
}
/// Which program sits at the other end of this connection.
fn name_of(port: u16) -> String {
    let Some(pid) = os::owner_of(port) else { return "An app".into() };
    let line = os::command_line(pid).unwrap_or_default();
    let exe = os::processes().by_name.into_iter().find(|(_, pids)| pids.contains(&pid)).map(|(n, _)| n).unwrap_or_default();
    friendly(&exe, &line)
}
fn friendly(exe: &str, line: &str) -> String {
    let (exe, line) = (exe.trim_end_matches(".exe").to_lowercase(), line.to_lowercase());
    if exe.contains("hermes") || line.contains("hermes") {
        return "Hermes".into();
    }
    match exe.as_str() {
        "code" | "code - insiders" => "VS Code".into(),
        "nexcore" => "NexCore".into(),
        "" => "An app".into(),
        "python" | "pythonw" | "python3" => "A Python program".into(),
        "node" => if line.contains("cline") { "Cline" } else { "A Node program" }.into(),
        other => {
            let mut c = other.chars();
            c.next().map(|f| f.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_default()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn counts_pieces_cut_anywhere() {
        let text = b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: {\"a\":1}\n\ndata: {\"b\":2}\n\ndata: [DONE]\n\n";
        for size in 1..40 {
            let mut c = Counter::default();
            let all: Vec<Seen> = text.chunks(size).map(|b| c.feed(b)).collect();
            assert_eq!((all.iter().map(|s| s.pieces).sum::<usize>(), all.iter().filter(|s| s.over).count()), (2, 1), "in pieces of {size}");
        }
        assert!(Counter::default().feed(b"HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n\r\n{}").over);
    }
    #[test]
    fn what_counts_as_a_question() {
        assert!(asks_the_model(b"POST /v1/chat/completions HTTP/1.1\r\n"));
        assert!(asks_the_model(b"POST /v1/messages HTTP/1.1\r\n"));
        assert!(!asks_the_model(b"GET /health HTTP/1.1\r\n") && !asks_the_model(b"POST /tokenize HTTP/1.1\r\n") && !asks_the_model(b"{\"a\": \"POST /v1/messages \"}"));
    }
    #[test]
    fn names() {
        assert_eq!(friendly("python.exe", r"C:\hermes\venv\python.exe -m gateway"), "Hermes");
        assert_eq!((friendly("Code.exe", ""), friendly("msedge.exe", ""), friendly("", "")), ("VS Code".into(), "Msedge".into(), "An app".into()));
    }
}
