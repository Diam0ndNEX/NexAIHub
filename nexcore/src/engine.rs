//! The model server: Basalt or llama-server, both speak OpenAI's protocol.
//! `Fake` answers without a model, for tests.

use crate::client;
use crate::config::Cfg;
use crate::util::*;
use serde_json::json;
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const CACHE: Duration = Duration::from_secs(5);
const IDLE: Duration = Duration::from_secs(600);

#[derive(Default, Clone)]
pub struct Chunk {
    pub c: String,
    pub r: String,
    pub usage: Option<J>,
    pub timings: Option<J>,
    pub finish: Option<String>,
    pub tools: Vec<J>,
}
pub type Sink<'a> = &'a mut dyn FnMut(Chunk);
pub type Stop<'a> = &'a (dyn Fn() -> bool + Sync);

pub enum Engine {
    Real(Real),
    Fake,
}
#[derive(Default)]
struct Cached<T>(Option<(Instant, T)>);
impl<T: Clone> Cached<T> {
    fn get(&self, age: Duration) -> Option<T> {
        self.0.as_ref().filter(|(t, _)| t.elapsed() < age).map(|(_, v)| v.clone())
    }
}
pub struct Real {
    pub url: String,
    place: Option<(String, u16)>,
    port: Mutex<Cached<bool>>,
    health: Mutex<Cached<bool>>,
    context: Mutex<Cached<Option<i64>>>,
    models: Mutex<Cached<Vec<String>>>,
    counts: Mutex<HashMap<String, i64>>,
}
impl Real {
    fn new(cfg: &Cfg) -> Real {
        let mut url = cfg.text("llamacpp_url").trim_end_matches('/').to_string();
        if url.is_empty() {
            url = "http://127.0.0.1:8080/v1".into();
        }
        let place = client::split(&url).ok().map(|u| (u.host, u.port));
        Real { url, place, port: Default::default(), health: Default::default(), context: Default::default(), models: Default::default(), counts: Default::default() }
    }
    /// Health and the like live above /v1.
    fn root(&self) -> &str {
        self.url.strip_suffix("/v1").unwrap_or(&self.url)
    }
    /// Asked first: Windows needs two seconds to say that a port is closed.
    fn listening(&self) -> bool {
        // The lock is held while asking, so ten requests ask once.
        let mut cache = self.port.lck();
        if let Some(up) = cache.get(Duration::from_secs(2)) {
            return up;
        }
        let up = self.place.as_ref().is_some_and(|(host, port)| {
            let local = matches!(host.as_str(), "127.0.0.1" | "localhost" | "::1");
            client::listening(host, *port, Duration::from_millis(if local { 400 } else { 3000 }))
        });
        cache.0 = Some((Instant::now(), up));
        up
    }
    fn healthy(&self) -> bool {
        let mut cache = self.health.lck();
        if let Some(ok) = cache.get(CACHE) {
            return ok;
        }
        let ok = self.listening() && matches!(client::fetch("GET", &format!("{}/health", self.root()), &[], None, 5.0), Ok((200, _)));
        cache.0 = Some((Instant::now(), ok));
        ok
    }
    fn context(&self) -> Option<i64> {
        let mut cache = self.context.lck();
        if let Some(n) = cache.get(CACHE) {
            return n;
        }
        let n = self.listening().then(|| client::get_json(&format!("{}/props", self.root()), 5.0).ok()).flatten()
            .and_then(|d| int_of(&d["n_ctx"])).filter(|n| *n > 0);
        cache.0 = Some((Instant::now(), n));
        n
    }
    fn models(&self) -> Vec<String> {
        let mut cache = self.models.lck();
        if let Some(m) = cache.get(CACHE) {
            return m;
        }
        let data = self.listening().then(|| client::get_json(&format!("{}/models", self.url), 5.0).ok()).flatten().unwrap_or(J::Null);
        let found: Vec<String> = list(&data, "data").iter().map(|m| txt(m, "id")).filter(|i| !i.is_empty()).collect();
        cache.0 = Some((Instant::now(), found.clone()));
        found
    }
    fn count(&self, text: &str) -> Option<i64> {
        if text.is_empty() {
            return Some(0);
        }
        let key = sha256(text.as_bytes());
        if let Some(n) = self.counts.lck().get(&key) {
            return Some(*n);
        }
        if !self.listening() {
            return None;
        }
        let body = json!({"content": text, "parse_special": false}).to_string();
        let (status, data) = client::fetch("POST", &format!("{}/tokenize", self.root()), &[("Content-Type", "application/json")], Some(body.as_bytes()), 15.0).ok()?;
        if status != 200 {
            return None;
        }
        let n = parse_json(&data).ok()?["tokens"].as_array()?.len() as i64;
        let mut counts = self.counts.lck();
        if counts.len() > 2000 {
            counts.clear();
        }
        counts.insert(key, n);
        Some(n)
    }
    fn chat(&self, model: &J, messages: &[J], params: &J, stop: Stop, sink: Sink) -> Result<(), String> {
        let mut body = json!({"model": model, "messages": messages, "stream": true, "stream_options": {"include_usage": true}});
        for key in ["temperature", "top_p", "top_k", "min_p", "repeat_penalty", "max_tokens"] {
            if !params[key].is_null() {
                body[key] = params[key].clone();
            }
        }
        for key in ["chat_template_kwargs", "tools"] {
            if truthy(&params[key]) {
                body[key] = params[key].clone();
            }
        }
        let body = serde_json::to_vec(&body).map_err(|e| e.to_string())?;
        let going = crate::live::LIVE.begin("NexCore", None);
        let sink: Sink = &mut |c: Chunk| {
            if !c.c.is_empty() || !c.r.is_empty() || !c.tools.is_empty() {
                going.token();
            }
            sink(c);
        };
        let url = format!("{}/chat/completions", self.url);
        let ask = client::Ask { method: "POST", url: &url, headers: &[("Content-Type", "application/json"), ("Accept", "text/event-stream")], body: Some(&body), timeout: IDLE };
        let over = Arc::new(AtomicBool::new(false));
        let line: Arc<Mutex<Option<std::net::TcpStream>>> = Default::default();
        std::thread::scope(|scope| {
            let (over2, line2) = (over.clone(), line.clone());
            // Cuts the connection on "Stop": the server then stops writing.
            scope.spawn(move || {
                while !over2.load(Ordering::Relaxed) {
                    if stop() {
                        if let Some(s) = line2.lck().as_ref() {
                            // Again and again until the reader has seen it.
                            client::cut_off(s);
                        }
                    }
                    std::thread::park_timeout(Duration::from_millis(40));
                }
            });
            let result = read_stream(&ask, &line, stop, sink);
            over.store(true, Ordering::Relaxed);
            if stop() { Ok(()) } else { result }
        })
    }
}
fn read_stream(ask: &client::Ask, line: &Mutex<Option<std::net::TcpStream>>, stop: Stop, sink: Sink) -> Result<(), String> {
    let gone = |e: std::io::Error| match e.kind() {
        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut => format!("the model server went silent for {} s", IDLE.as_secs()),
        _ => format!("model server is not reachable: {e}"),
    };
    let mut answer = client::send(ask, |s| *line.lck() = Some(s)).map_err(gone)?;
    if answer.status >= 400 {
        let mut detail = Vec::new();
        let _ = (&mut answer).take(500).read_to_end(&mut detail);
        let detail = String::from_utf8_lossy(&detail).trim().to_string();
        return Err(format!("model server answered HTTP {}{}{detail}", answer.status, if detail.is_empty() { "" } else { ": " }));
    }
    let mut reader = BufReader::new(answer);
    let mut text = Vec::new();
    loop {
        text.clear();
        if reader.read_until(b'\n', &mut text).map_err(gone)? == 0 || stop() {
            return Ok(());
        }
        let Some(data) = text.trim_ascii().strip_prefix(b"data:") else { continue };
        let data = data.trim_ascii();
        if data == b"[DONE]" {
            return Ok(());
        }
        if let Ok(value) = serde_json::from_slice::<J>(data) {
            sink(parse_chunk(&value));
        }
    }
}
pub fn parse_chunk(v: &J) -> Chunk {
    let choice = &v["choices"][0];
    let delta = &choice["delta"];
    let text = |key: &str| delta[key].as_str().map(str::to_string);
    let object = |x: &J| x.is_object().then(|| x.clone());
    Chunk {
        c: text("content").unwrap_or_default(),
        r: text("reasoning_content").or_else(|| text("reasoning")).unwrap_or_default(),
        usage: object(&v["usage"]),
        timings: object(&v["timings"]),
        finish: choice["finish_reason"].as_str().map(str::to_string),
        tools: list(delta, "tool_calls").iter().filter(|c| c.is_object()).cloned().collect(),
    }
}

impl Engine {
    pub fn new(cfg: &Cfg, fake: bool) -> Engine {
        if fake { Engine::Fake } else { Engine::Real(Real::new(cfg)) }
    }
    pub fn url(&self) -> &str {
        match self {
            Engine::Real(r) => &r.url,
            Engine::Fake => "fake://local",
        }
    }
    pub fn reachable(&self) -> bool {
        match self {
            Engine::Real(r) => r.healthy(),
            Engine::Fake => true,
        }
    }
    pub fn default_model(&self) -> String {
        match self {
            Engine::Real(r) => r.models().into_iter().next().unwrap_or_else(|| "default".into()),
            Engine::Fake => "fakellm_qwen4-8b-instruct".into(),
        }
    }
    pub fn loaded(&self) -> J {
        match self {
            Engine::Real(r) => {
                let models = r.models();
                let n = if models.is_empty() { None } else { r.context() };
                models.iter().map(|m| json!({"key": m, "context_length": n})).collect()
            }
            Engine::Fake => json!([{"key": "fakellm_qwen4-8b-instruct", "context_length": 8192}]),
        }
    }
    pub fn context_limit(&self) -> Option<i64> {
        match self {
            Engine::Real(r) => r.context(),
            Engine::Fake => Some(8192),
        }
    }
    /// The model's own count; None when it can't say.
    pub fn count(&self, text: &str) -> Option<i64> {
        match self {
            Engine::Real(r) => r.count(text),
            Engine::Fake => Some((text.chars().count() as i64 + 3) / 4),
        }
    }
    pub fn chat(&self, model: &J, messages: &[J], params: &J, stop: Stop, sink: Sink) -> Result<(), String> {
        match self {
            Engine::Real(r) => r.chat(model, messages, params, stop, sink),
            Engine::Fake => {
                fake_chat(messages, params, stop, sink);
                Ok(())
            }
        }
    }
}

// -------------------------------------------------------------- the fake one

const THINKING: &str = "Let me think about this step by step. First, the user wants to see that \
streaming works, then that reasoning deltas arrive separately, and finally that a disconnected \
client can resume with the from parameter. I will write a small markdown answer that contains a \
heading, a bullet list, a python code block and a table, so the app can render every block type. \
The answer must be long enough to observe steady streaming at roughly thirty tokens per second \
while the stats event reports tokens per second live.";
const ANSWER: &str = "# Nex Bridge fake answer

This answer was generated by **fake LM Studio**, so the whole pipeline can be
tested without touching the real model.

## What this proves

- SSE streaming works
- Reasoning deltas work
- Resume with `from` works
- Stats and usage are reported

```python
def hello(name: str) -> str:
    return f\"Hello, {name}!\"
```

| Feature | Status |
|---------|--------|
| Streaming | OK |
| Resume | OK |
| Cancel | OK |

Everything is ready for the real model.
";
fn words(text: &str) -> Vec<String> {
    let mut out: Vec<String> = vec![];
    let mut space = true;
    for c in text.chars() {
        if c.is_whitespace() || !space {
            if out.is_empty() {
                out.push(String::new());
            }
            out.last_mut().unwrap().push(c);
        } else {
            out.push(c.to_string());
        }
        space = c.is_whitespace();
    }
    out
}
fn fake_chat(messages: &[J], params: &J, stop: Stop, sink: Sink) {
    let end = Instant::now() + Duration::from_millis(600);
    while Instant::now() < end {
        if stop() {
            return;
        }
        sleep(0.02);
    }
    let usage = |p: i64, c: i64| Some(json!({"prompt_tokens": p, "completion_tokens": c, "total_tokens": p + c}));
    let say = |c: &str| Chunk { c: c.into(), ..Default::default() };
    let pictures: Vec<&str> = messages.iter().flat_map(|m| list(m, "content")).filter(|p| p["type"] == "image_url").filter_map(|p| p["image_url"]["url"].as_str()).collect();
    if !pictures.is_empty() {
        let seen: Vec<String> = pictures.iter().map(|u| format!("{}, {} characters", u.split(';').next().unwrap_or(""), u.len())).collect();
        sink(say(&format!("I see {}: {}", pictures.len(), seen.join(", "))));
        sink(Chunk { usage: usage(1000, 5), finish: Some("stop".into()), ..Default::default() });
        return;
    }
    if truthy(&params["tools"]) && fake_calls(messages, sink) {
        return;
    }
    let thoughts = words(THINKING);
    for piece in thoughts.chunks(thoughts.len().div_ceil(25)) {
        if stop() {
            return;
        }
        sink(Chunk { r: piece.concat(), ..Default::default() });
        sleep(0.02);
    }
    let answer = words(ANSWER);
    for piece in &answer {
        if stop() {
            return;
        }
        sink(say(piece));
        sleep(1.0 / 30.0);
    }
    let asked: usize = messages.iter().map(|m| text_of(&m["content"]).chars().count() + 1).sum();
    sink(Chunk { usage: usage((asked as i64 / 4).max(1), answer.len() as i64), finish: Some("stop".into()), ..Default::default() });
}
/// Uses the tools when the last question says so.
fn fake_calls(messages: &[J], sink: Sink) -> bool {
    let question = messages.iter().rev().find(|m| m["role"] == "user").map(|m| m["content"].to_string().to_lowercase()).unwrap_or_default();
    let answered = messages.iter().rev().take_while(|m| m["role"] != "user").any(|m| m["role"] == "tool");
    let call = |f: J| Chunk { tools: vec![f], ..Default::default() };
    let finish = |why: &str| Chunk { finish: Some(why.into()), usage: Some(json!({"prompt_tokens": 50, "completion_tokens": 20, "total_tokens": 70})), ..Default::default() };
    let (name, arguments) = if question.contains("make a page") {
        ("write_file", json!({"path": "page.html", "content": "<!DOCTYPE html>\n<title>Hi</title>\n<h1>Grüß dich</h1>\n"}))
    } else if question.contains("make a zip") {
        ("run_python", json!({"title": "Make archive.zip", "code": "import zipfile\nwith zipfile.ZipFile('archive.zip', 'w') as z:\n    z.writestr('a.txt', 'ä')\nprint('made it')\n"}))
    } else if question.contains("make it too long") {
        sink(call(json!({"index": 0, "id": "c", "function": {"name": "write_file", "arguments": "{\"path\": \"long.txt\", \"content\": \"abc"}})));
        sink(Chunk { finish: Some("length".into()), ..Default::default() });
        return true;
    } else if question.contains("fail again and again") {
        sink(call(json!({"index": 0, "id": "c", "function": {"name": "read_file", "arguments": "{\"path\": \"missing.txt\"}"}})));
        return true;
    } else {
        return false;
    };
    if answered {
        let refused = messages.last().is_some_and(|m| text_of(&m["content"]).contains("did not allow"));
        sink(Chunk { c: if refused { "All right, no file." } else { "Here it is." }.into(), ..Default::default() });
        sink(finish("stop"));
        return true;
    }
    sink(Chunk { c: "On it.\n\n".into(), ..Default::default() });
    sink(call(json!({"index": 0, "id": "call_1", "type": "function", "function": {"name": name, "arguments": ""}})));
    let text: Vec<char> = arguments.to_string().chars().collect();
    for part in text.chunks(40) {
        sink(call(json!({"index": 0, "function": {"arguments": part.iter().collect::<String>()}})));
        sleep(0.01);
    }
    sink(finish("tool_calls"));
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::net::TcpListener;

    fn server(answer: &'static [&'static str], pause: f64) -> (Real, std::thread::JoinHandle<bool>) {
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://127.0.0.1:{}/v1", server.local_addr().unwrap().port());
        let done = std::thread::spawn(move || {
            let (mut s, _) = server.accept().unwrap();
            let mut b = [0u8; 4096];
            let _ = s.read(&mut b);
            for part in answer {
                if s.write_all(part.as_bytes()).is_err() {
                    return false;
                }
                sleep(pause);
            }
            // True when the other side is still there.
            s.set_read_timeout(Some(Duration::from_millis(200))).unwrap();
            !matches!(s.read(&mut b), Ok(0))
        });
        (Real::new(&Cfg::test(json!({"llamacpp_url": url}))), done)
    }
    #[test]
    fn a_pause_does_not_end_the_reply() {
        let (engine, _) = server(&["HTTP/1.1 200 OK\r\n\r\n", "data: {\"choices\":[{\"delta\":{\"reasoning\":\"hm\"}}]}\n\n: x\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"a\"},\"finish_reason\":\"stop\"}],\"usage\":{\"completion_tokens\":2}}\n\ndata: [DONE]\n\n"], 0.7);
        let mut got = vec![];
        engine.chat(&json!("m"), &[], &json!({}), &|| false, &mut |c| got.push(c)).unwrap();
        assert_eq!((got[0].r.as_str(), got[1].c.as_str(), got[1].finish.as_deref()), ("hm", "a", Some("stop")));
        assert_eq!(got[1].usage.as_ref().unwrap()["completion_tokens"], 2);
    }
    #[test]
    fn stop_is_quick() {
        let (engine, _) = server(&["HTTP/1.1 200 OK\r\n\r\n", "", "", "", "", "", "", "", ""], 0.5);
        let began = Instant::now();
        let stop = move || began.elapsed().as_millis() > 300;
        engine.chat(&json!("m"), &[], &json!({}), &stop, &mut |_| ()).unwrap();
        assert!(began.elapsed().as_millis() < 700);
    }
    #[test]
    fn errors_say_what_the_server_said() {
        let (engine, _) = server(&["HTTP/1.1 400 Bad\r\nContent-Length: 8\r\n\r\nno tools"], 0.0);
        let e = engine.chat(&json!("m"), &[], &json!({}), &|| false, &mut |_| ()).unwrap_err();
        assert_eq!(e, "model server answered HTTP 400: no tools");
    }
    #[test]
    fn word_pieces() {
        assert_eq!(words("a b\n\n c"), ["a ", "b\n\n ", "c"]);
        assert_eq!(words(ANSWER).concat(), ANSWER);
    }
}
