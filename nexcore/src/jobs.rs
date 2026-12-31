//! Chat jobs: one reply each, independent of any connection, so the phone can
//! go away and come back with `from`. Only one of them uses the model at a
//! time, in the order they were asked.
//!
//! With tools one reply is several rounds: the model asks for a tool, the
//! bridge does it and answers, until the model is done. What happened travels
//! in the same numbered stream as the text, as `e` (one step, updated by id).

use crate::chattools::{ChatTools, Step};
use crate::engine::{Chunk, Engine};
use crate::util::*;
use regex::Regex;
use serde_json::json;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::io;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, LazyLock, Mutex, MutexGuard};
use std::time::{Duration, Instant};

const MAX_JOBS: usize = 200;
const KEEP_S: f64 = 2.0 * 3600.0;
const MAX_ROUNDS: usize = 24;
const ANSWER_WAIT: Duration = Duration::from_secs(3600);
const MAX_SAME: usize = 3; // the same failing call

#[derive(Clone, Copy, PartialEq)]
pub enum State {
    Queued,
    Running,
    Done,
    Error,
    Cancelled,
}
impl State {
    fn name(self) -> &'static str {
        match self {
            State::Queued => "queued",
            State::Running => "running",
            State::Done => "done",
            State::Error => "error",
            State::Cancelled => "cancelled",
        }
    }
    fn over(self) -> bool {
        !matches!(self, State::Queued | State::Running)
    }
}
struct Inner {
    state: State,
    /// Each delta as JSON text, written once and sent as it is to everybody.
    deltas: Vec<String>,
    content: String,
    reasoning: String,
    stats: J,
    error: Option<String>,
    finish: Option<String>,
    usage: Option<J>,
    timings: Option<J>,
    started: Option<Instant>,
    first: Option<Instant>,
    last: Option<Instant>,
    ended: Option<f64>,
    written: i64, // tokens of finished rounds
    busy_s: f64,  // their writing time
    call_chunks: i64,
    waiting: Option<String>,
    answers: HashMap<String, String>,
}
pub struct Job {
    pub id: String,
    model: J,
    messages: Mutex<Vec<J>>,
    params: J,
    tools: Option<ChatTools>,
    pictures: usize,
    created: f64,
    inner: Mutex<Inner>,
    news: Condvar,
    cancel: AtomicBool,
}
impl Job {
    pub fn cancelled(&self) -> bool {
        self.cancel.load(Ordering::Relaxed)
    }
    pub fn public(&self, most: usize) -> J {
        let s = self.inner.lck();
        json!({"id": self.id, "state": s.state.name(), "content": cut(&s.content, most), "reasoning": s.reasoning,
               "stats": s.stats, "error": s.error, "model": self.model, "created": self.created})
    }
    fn push(&self, s: &mut MutexGuard<Inner>, c: &str, r: &str, e: Option<&J>) {
        let mut delta = json!({"i": s.deltas.len(), "c": c, "r": r});
        if let Some(e) = e {
            delta["e"] = e.clone();
        }
        s.deltas.push(delta.to_string());
        self.news.notify_all();
    }
    fn absorb(&self, chunk: Chunk) {
        let mut s = self.inner.lck();
        if chunk.usage.is_some() {
            s.usage = chunk.usage;
        }
        if chunk.timings.is_some() {
            s.timings = chunk.timings;
        }
        if chunk.finish.is_some() {
            s.finish = chunk.finish;
        }
        if !chunk.c.is_empty() || !chunk.r.is_empty() {
            let t = Instant::now();
            s.first.get_or_insert(t);
            s.last = Some(t);
            s.content += &chunk.c;
            s.reasoning += &chunk.r;
            self.push(&mut s, &chunk.c, &chunk.r, None);
        }
    }
    fn write(&self, text: &str) {
        self.absorb(Chunk { c: text.into(), ..Default::default() });
    }
    // ------------------------------------------------------------- numbers
    fn tokens(&self, s: &Inner) -> (i64, bool) {
        if self.tools.is_some() {
            return if s.state.over() { (s.written, false) } else { (s.deltas.len() as i64 + s.call_chunks, true) };
        }
        match s.usage.as_ref().and_then(|u| int_of(&u["completion_tokens"])) {
            Some(n) => (n, false),
            None => (s.deltas.len() as i64, true),
        }
    }
    fn speed(&self, s: &Inner) -> f64 {
        // The server's own number is better than ours.
        if let Some(n) = s.timings.as_ref().and_then(|t| t["predicted_per_second"].as_f64()).filter(|n| *n > 0.0) {
            return r1(n);
        }
        if self.tools.is_some() && s.busy_s > 0.0 {
            return r1(s.written as f64 / s.busy_s); // waiting for a tool is not writing
        }
        let (Some(first), Some(last)) = (s.first, s.last) else { return 0.0 };
        let (tokens, span) = (self.tokens(s).0 as f64, (last - first).as_secs_f64());
        if span > 0.0 { r1(tokens / span) } else { tokens }
    }
    fn ttft(s: &Inner) -> Option<f64> {
        Some(r1((s.first? - s.started?).as_secs_f64() * 1000.0))
    }
    fn final_stats(&self, s: &Inner) -> J {
        let (tokens, estimated) = self.tokens(s);
        let usage = s.usage.clone().unwrap_or(J::Null);
        let number = |k: &str| int_of(&usage[k]);
        let total = s.started.map_or(0.0, |b| (s.last.unwrap_or_else(Instant::now) - b).as_secs_f64() * 1000.0);
        let memory = number("prompt_tokens").unwrap_or(0) + number("completion_tokens").unwrap_or(0);
        json!({"prompt_tokens": usage["prompt_tokens"],
               "completion_tokens": if self.tools.is_some() { json!(tokens) } else { usage["completion_tokens"].clone() },
               "ttft_ms": Self::ttft(s), "tokens_per_s": self.speed(s), "total_ms": r1(total), "tokens_estimated": estimated,
               "context_tokens": Some(memory).filter(|m| *m > 0)})
    }
    fn live_stats(&self, s: &Inner) -> J {
        json!({"ttft_ms": Self::ttft(s), "tokens": self.tokens(s).0, "tokens_per_s": self.speed(s),
               "elapsed_ms": r1(s.started.map_or(0.0, |b| b.elapsed().as_secs_f64() * 1000.0))})
    }
    // -------------------------------------------------------------- stream
    /// Everything from delta `from` on, then live, until the reply is over.
    pub fn stream(&self, from: usize, send: &mut dyn FnMut(&str) -> io::Result<()>) -> io::Result<()> {
        let mut cursor = from;
        let mut last_stats: Option<Instant> = None;
        let mut last_ping = Instant::now();
        loop {
            let mut out = String::new();
            let mut s = self.inner.lck();
            while let Some(delta) = s.deltas.get(cursor) {
                cursor += 1;
                out += "event: delta\ndata: ";
                out += delta;
                out += "\n\n";
            }
            let over = s.state.over();
            if over {
                out += &match s.state {
                    State::Error => sse("error", &json!({"message": s.error.as_deref().unwrap_or("unknown error")})),
                    _ => sse("done", &json!({"state": s.state.name(), "finish_reason": s.finish, "stats": s.stats})),
                };
            } else {
                if s.state == State::Running && last_stats.is_none_or(|t| t.elapsed().as_secs() >= 1) {
                    out += &sse("stats", &self.live_stats(&s));
                    last_stats = Some(Instant::now());
                }
                if out.is_empty() && last_ping.elapsed().as_secs() >= 15 {
                    out += ": ping\n\n";
                }
                if out.is_empty() {
                    s = self.news.wait_timeout(s, Duration::from_millis(500)).unwrap_or_else(|e| e.into_inner()).0;
                }
            }
            drop(s);
            if !out.is_empty() {
                send(&out)?;
                last_ping = Instant::now();
            }
            if over {
                return Ok(());
            }
        }
    }
}
pub fn sse(event: &str, data: &J) -> String {
    let mut data = data.to_string();
    // Signs that the phone takes for the end of a line would cut the event.
    if data.contains(['\u{85}', '\u{2028}', '\u{2029}']) {
        data = data.replace('\u{85}', "\\u0085").replace('\u{2028}', "\\u2028").replace('\u{2029}', "\\u2029");
    }
    format!("event: {event}\ndata: {data}\n\n")
}

/// First come, first served for the one model.
#[derive(Default)]
struct Queue {
    line: Mutex<(VecDeque<u64>, bool)>,
    moved: Condvar,
    next: AtomicU64,
}
struct Turn<'a>(&'a Queue);
impl Drop for Turn<'_> {
    fn drop(&mut self) {
        self.0.line.lck().1 = false;
        self.0.moved.notify_all();
    }
}
impl Queue {
    fn ticket(&self) -> u64 {
        let n = self.next.fetch_add(1, Ordering::Relaxed);
        self.line.lck().0.push_back(n);
        n
    }
    fn wait(&self, ticket: u64, cancelled: &dyn Fn() -> bool) -> Option<Turn<'_>> {
        let mut line = self.line.lck();
        loop {
            if cancelled() {
                line.0.retain(|t| *t != ticket);
                drop(line);
                self.moved.notify_all();
                return None;
            }
            if !line.1 && line.0.front() == Some(&ticket) {
                line.0.pop_front();
                line.1 = true;
                return Some(Turn(self));
            }
            line = self.moved.wait_timeout(line, Duration::from_millis(50)).unwrap_or_else(|e| e.into_inner()).0;
        }
    }
}

type Hook = Box<dyn Fn() + Send + Sync>;
pub struct Jobs {
    engine: Arc<Engine>,
    all: Mutex<Vec<Arc<Job>>>, // oldest first
    queue: Queue,
    /// Called when a job starts or ends, and when a script needs the owner.
    pub on_change: std::sync::OnceLock<Hook>,
    pub on_waiting: std::sync::OnceLock<Hook>,
}
struct Call {
    id: String,
    name: String,
    text: String,
    step: Option<Line>,
    shown: Option<Instant>,
}
impl Jobs {
    pub fn new(engine: Arc<Engine>) -> Jobs {
        Jobs { engine, all: Default::default(), queue: Default::default(), on_change: Default::default(), on_waiting: Default::default() }
    }
    pub fn submit(self: &Arc<Self>, model: J, messages: Vec<J>, mut params: J, tools: Option<ChatTools>, pictures: usize) -> Arc<Job> {
        if let Some(p) = params.as_object_mut() {
            p.shift_remove("tools"); // only the bridge decides about tools
        }
        let job = Arc::new(Job {
            id: uuid(), model, messages: Mutex::new(messages), params, tools, pictures, created: now(),
            inner: Mutex::new(Inner {
                state: State::Queued, deltas: vec![], content: String::new(), reasoning: String::new(), stats: J::Null, error: None,
                finish: None, usage: None, timings: None, started: None, first: None, last: None, ended: None, written: 0, busy_s: 0.0,
                call_chunks: 0, waiting: None, answers: HashMap::new(),
            }),
            news: Condvar::new(), cancel: AtomicBool::new(false),
        });
        let ticket = self.queue.ticket();
        let mut all = self.all.lck();
        all.push(job.clone());
        all.retain(|j| j.inner.lck().ended.is_none_or(|t| now() - t < KEEP_S));
        while all.len() > MAX_JOBS {
            let Some(at) = all.iter().position(|j| j.inner.lck().state.over()) else { break };
            all.remove(at);
        }
        drop(all);
        let (me, work) = (self.clone(), job.clone());
        once("job", move || {
            let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| me.run(&work, ticket)))
                .unwrap_or_else(|_| Err("internal error, see the bridge's log".into()));
            me.end(&work, result);
        });
        job
    }
    pub fn get(&self, id: &str) -> Option<Arc<Job>> {
        self.all.lck().iter().find(|j| j.id == id).cloned()
    }
    pub fn recent(&self, most: usize) -> J {
        let all = self.all.lck();
        all[all.len().saturating_sub(most)..].iter().map(|j| j.public(200)).collect()
    }
    pub fn running(&self) -> usize {
        self.all.lck().iter().filter(|j| !j.inner.lck().state.over()).count()
    }
    pub fn cancel(&self, job: &Job) {
        if !job.inner.lck().state.over() {
            job.cancel.store(true, Ordering::Relaxed);
            job.news.notify_all();
            self.queue.moved.notify_all();
        }
    }
    /// The owner's decision about a script. False: nobody waits.
    pub fn answer(&self, id: &str, step: &str, answer: &str) -> bool {
        let Some(job) = self.get(id).filter(|_| matches!(answer, "allow" | "always" | "deny")) else { return false };
        let mut s = job.inner.lck();
        if s.waiting.as_deref() != Some(step) {
            return false;
        }
        s.answers.insert(step.into(), answer.into());
        job.news.notify_all();
        true
    }
    fn changed(&self) {
        if let Some(f) = self.on_change.get() {
            f();
        }
    }
    fn begin(&self, job: &Job) {
        let mut s = job.inner.lck();
        if s.started.is_none() {
            s.started = Some(Instant::now());
            s.state = State::Running;
            job.news.notify_all();
        }
    }
    fn run(&self, job: &Arc<Job>, ticket: u64) -> Result<(), String> {
        self.changed();
        let messages = std::mem::take(&mut *job.messages.lck());
        if job.tools.is_none() {
            return self.round(job, &messages, &job.params, ticket).map(|_| ());
        }
        self.begin(job);
        self.with_tools(job, messages, ticket)
    }
    fn end(&self, job: &Job, result: Result<(), String>) {
        let mut s = job.inner.lck();
        s.state = match &result {
            _ if job.cancelled() => State::Cancelled,
            Ok(()) => State::Done,
            Err(_) => State::Error,
        };
        if let (State::Error, Err(mut text)) = (s.state, result) {
            if job.pictures > 0 && text.contains("HTTP ") {
                text = format!("The model server did not take the picture. If vision is off there, start Basalt with --vision dynamic. It said: {text}");
            }
            s.error = Some(text);
        }
        s.stats = job.final_stats(&s);
        s.ended = Some(now());
        job.news.notify_all();
        drop(s);
        self.changed();
    }
    /// One request to the model. Returns the tool calls it made.
    fn round(&self, job: &Arc<Job>, messages: &[J], params: &J, ticket: u64) -> Result<Vec<Call>, String> {
        let Some(_turn) = self.queue.wait(ticket, &|| job.cancelled()) else { return Ok(vec![]) };
        self.begin(job);
        {
            let mut s = job.inner.lck();
            s.usage = None;
            s.finish = None;
        }
        let mut calls: BTreeMap<u64, Call> = BTreeMap::new();
        let (mut first, mut last, mut chunks) = (None, None, 0);
        let result = self.engine.chat(&job.model, messages, params, &|| job.cancelled(), &mut |mut chunk| {
            if job.cancelled() {
                return;
            }
            let parts = std::mem::take(&mut chunk.tools);
            if !chunk.c.is_empty() || !chunk.r.is_empty() || !parts.is_empty() {
                last = Some(Instant::now());
                first = first.or(last);
                chunks += 1;
            }
            job.absorb(chunk);
            for part in parts {
                collect(job, &mut calls, &part);
            }
        });
        if job.tools.is_some() {
            let mut s = job.inner.lck();
            s.written += s.usage.as_ref().and_then(|u| int_of(&u["completion_tokens"])).filter(|n| *n > 0).unwrap_or(chunks);
            if let (Some(a), Some(b)) = (first, last) {
                s.busy_s += (b - a).as_secs_f64();
            }
        }
        result.map(|_| calls.into_values().collect())
    }
    fn with_tools(&self, job: &Arc<Job>, original: Vec<J>, first_ticket: u64) -> Result<(), String> {
        let tools = job.tools.as_ref().unwrap();
        let mut messages = tools.messages(&original);
        let mut params = job.params.clone();
        if !params.is_object() {
            params = json!({});
        }
        params["tools"] = tools.specs();
        let mut failed: HashMap<String, usize> = HashMap::new();
        let mut ticket = Some(first_ticket);
        for number in 0..MAX_ROUNDS {
            let (content, reasoning) = {
                let s = job.inner.lck();
                (s.content.len(), s.reasoning.len())
            };
            let mut calls = match self.round(job, &messages, &params, ticket.take().unwrap_or_else(|| self.queue.ticket())) {
                // A server without tool support still gives an answer.
                Err(e) if number == 0 && e.contains("HTTP 400") && e.to_lowercase().contains("tool") => {
                    return self.round(job, &original, &job.params, self.queue.ticket()).map(|_| ());
                }
                other => other?,
            };
            if job.cancelled() || calls.is_empty() {
                return Ok(());
            }
            let mut message = json!({"role": "assistant"});
            let cut_off = {
                let s = job.inner.lck();
                message["content"] = json!(s.content[content..]);
                if s.reasoning.len() > reasoning {
                    message["reasoning_content"] = json!(s.reasoning[reasoning..]);
                }
                s.finish.as_deref() == Some("length")
            };
            for (i, call) in calls.iter_mut().enumerate() {
                if call.id.is_empty() {
                    call.id = format!("call_{number}_{i}");
                }
            }
            message["tool_calls"] = calls.iter().map(|c| {
                let valid = parse(&c.text).is_some_and(|a| a.is_object());
                json!({"id": c.id, "type": "function", "function": {"name": c.name, "arguments": if valid && !c.text.is_empty() { &c.text } else { "{}" }}})
            }).collect();
            messages.push(message);
            for call in calls {
                let arguments = parse(&call.text);
                let args = arguments.clone().unwrap_or(J::Null);
                let title = ChatTools::title(&call.name, &args);
                let line = match call.step {
                    Some(line) => {
                        line.set(json!({"title": title, "detail": ""}));
                        line
                    }
                    None => Line::new(job, json!({"kind": "tool", "state": "running", "title": title, "detail": ""})),
                };
                let live = Live { line: &line, jobs: self };
                let result = tools.run(&call.name, &args, &live);
                let state = line.state();
                if job.cancelled() {
                    if matches!(state.as_str(), "running" | "waiting") {
                        line.set(json!({"state": "stopped"}));
                    }
                    return Ok(());
                }
                messages.push(json!({"role": "tool", "tool_call_id": call.id, "content": result}));
                if state != "failed" {
                    continue;
                }
                // Trying the same thing again and again helps nobody.
                let too_long = cut_off && arguments.is_none();
                let key = if too_long { "cut".into() } else { format!("{}\n{}", call.name, call.text) };
                let count = failed.entry(key).or_insert(0);
                *count += 1;
                if *count >= if too_long { 2 } else { MAX_SAME } {
                    job.write(if too_long {
                        "\n\nThe file is longer than the length limit allows. Choose a higher \"Longest reply\" in the chat settings and ask again."
                    } else {
                        "\n\nI stopped, because the same step failed several times."
                    });
                    job.inner.lck().finish = Some("stop".into());
                    return Ok(());
                }
            }
        }
        job.write("\n\nI stopped here, because this took too many steps. Say \"continue\" to go on.");
        Ok(())
    }
}
fn parse(text: &str) -> Option<J> {
    serde_json::from_str(if text.is_empty() { "{}" } else { text }).ok()
}
/// Tool calls arrive in pieces, like the text.
fn collect(job: &Arc<Job>, calls: &mut BTreeMap<u64, Call>, part: &J) {
    let index = part["index"].as_u64().unwrap_or(calls.len() as u64);
    let call = calls.entry(index).or_insert(Call { id: String::new(), name: String::new(), text: String::new(), step: None, shown: None });
    if let Some(id) = part["id"].as_str().filter(|i| !i.is_empty()) {
        call.id = id.into();
    }
    let function = &part["function"];
    call.name += function["name"].as_str().unwrap_or("");
    match &function["arguments"] {
        J::String(s) => call.text += s,
        J::Null => {}
        other => call.text += &other.to_string(),
    }
    job.inner.lck().call_chunks += 1;
    // A long file takes a while to write: show that it is growing.
    if !call.name.is_empty() && call.shown.is_none_or(|t| t.elapsed().as_secs() >= 1) {
        call.shown = Some(Instant::now());
        let title = ChatTools::title(&call.name, &partial(&call.text));
        let n = call.text.chars().count();
        let detail = if n > 400 { format!("{} characters", thousands(n)) } else { String::new() };
        match &call.step {
            Some(line) => line.set(json!({"title": title, "detail": detail})),
            None => call.step = Some(Line::new(job, json!({"kind": "tool", "state": "running", "title": title, "detail": detail}))),
        }
    }
}
fn thousands(n: usize) -> String {
    let digits = n.to_string();
    let mut out = String::new();
    for (i, c) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i) % 3 == 0 {
            out.push(',');
        }
        out.push(c);
    }
    out
}
/// The file name or title, readable before the call is complete.
fn partial(text: &str) -> J {
    static FIELD: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#""(path|title)"\s*:\s*("(?:[^"\\]|\\.)*")"#).unwrap());
    let mut found = json!({});
    for c in FIELD.captures_iter(&cut(text, 2000)) {
        if let (None, Ok(value)) = (found.get(&c[1]), serde_json::from_str::<J>(&c[2])) {
            found[&c[1]] = value;
        }
    }
    found
}

/// One line of what the model did, as the phone shows it.
struct Line {
    job: Arc<Job>,
    fields: Mutex<J>,
}
impl Line {
    fn new(job: &Arc<Job>, fields: J) -> Line {
        let mut all = json!({"id": hex(&random(6))});
        merge(&mut all, fields);
        let line = Line { job: job.clone(), fields: Mutex::new(all) };
        line.set(json!({}));
        line
    }
    fn set(&self, changes: J) {
        let mut fields = self.fields.lck();
        merge(&mut fields, changes);
        let mut s = self.job.inner.lck();
        self.job.push(&mut s, "", "", Some(&fields));
    }
    fn state(&self) -> String {
        txt(&self.fields.lck(), "state")
    }
}
fn merge(into: &mut J, from: J) {
    if let J::Object(from) = from {
        for (k, v) in from {
            into[k] = v;
        }
    }
}
struct Live<'a> {
    line: &'a Line,
    jobs: &'a Jobs,
}
impl Step for Live<'_> {
    fn set(&self, changes: J) {
        self.line.set(changes);
    }
    fn add(&self, fields: J) {
        Line::new(&self.line.job, fields);
    }
    fn stopped(&self) -> bool {
        self.line.job.cancelled()
    }
    fn ask(&self, code: &str, first_time: bool) -> String {
        let job = &self.line.job;
        let id = txt(&self.line.fields.lck(), "id");
        job.inner.lck().waiting = Some(id.clone());
        self.line.set(json!({"state": "waiting", "code": code, "first_time": first_time}));
        if let Some(f) = self.jobs.on_waiting.get() {
            f();
        }
        let end = Instant::now() + ANSWER_WAIT;
        let mut s = job.inner.lck();
        while !s.answers.contains_key(&id) && !job.cancelled() && Instant::now() < end {
            s = job.news.wait_timeout(s, Duration::from_millis(500)).unwrap_or_else(|e| e.into_inner()).0;
        }
        s.waiting = None;
        s.answers.get(&id).cloned().unwrap_or_else(|| "deny".into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn wait(job: &Job) -> String {
        let mut all = String::new();
        job.stream(0, &mut |t| {
            all += t;
            Ok(())
        }).unwrap();
        all
    }
    fn ask(text: &str) -> Vec<J> {
        vec![json!({"role": "user", "content": text})]
    }
    #[test]
    fn one_after_the_other_and_cancel_in_the_queue() {
        let jobs = Arc::new(Jobs::new(Arc::new(Engine::Fake)));
        let a = jobs.submit(json!("m"), ask("a"), json!({}), None, 0);
        let b = jobs.submit(json!("m"), ask("b"), json!({}), None, 0);
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(b.public(9)["state"], "queued");
        assert_eq!(jobs.running(), 2);
        jobs.cancel(&b);
        let began = Instant::now();
        assert!(wait(&b).contains("\"state\":\"cancelled\""));
        assert!(began.elapsed().as_millis() < 300);
        let text = wait(&a);
        assert_eq!(text.matches("event: done").count(), 1);
        assert_eq!(a.public(usize::MAX)["state"], "done");
        assert!(a.public(usize::MAX)["stats"]["tokens_per_s"].as_f64().unwrap() > 5.0);
        // From the middle on, without a gap.
        let mut rest = String::new();
        a.stream(10, &mut |t| { rest += t; Ok(()) }).unwrap();
        assert!(rest.starts_with("event: delta\ndata: {\"i\":10,"));
        assert_eq!(jobs.running(), 0);
    }
    #[test]
    fn small_things() {
        assert_eq!(thousands(1234567), "1,234,567");
        assert_eq!(thousands(12), "12");
        assert_eq!(partial(r#"{"path": "a\"b.txt", "content": "xy"#)["path"], "a\"b.txt");
    }
}
