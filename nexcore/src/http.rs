//! The web server: one small thread per connection, HTTP/1.1 with keep-alive.
//! It serves a handful of devices, so it stays simple; what it is strict
//! about are limits, so that nobody can fill the memory or hang a thread.

use crate::util::*;
use serde_json::json;
use std::collections::HashMap;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// The line to the other side: plain, or encrypted for the home network.
/// Both ends of it are only ever used by the one thread of its connection.
#[derive(Clone)]
enum Wire {
    Plain(Arc<TcpStream>),
    Tls(Arc<Mutex<rustls::StreamOwned<rustls::ServerConnection, TcpStream>>>),
}
impl Read for Wire {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        match self {
            Wire::Plain(s) => s.as_ref().read(buf),
            Wire::Tls(s) => s.lck().read(buf),
        }
    }
}
impl Write for Wire {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self {
            Wire::Plain(s) => s.as_ref().write(buf),
            Wire::Tls(s) => s.lck().write(buf),
        }
    }
    fn flush(&mut self) -> io::Result<()> {
        match self {
            Wire::Plain(s) => s.as_ref().flush(),
            Wire::Tls(s) => s.lck().flush(),
        }
    }
}
impl Wire {
    /// Nothing more will be sent; what the other side still sends may take
    /// a moment.
    fn close(&self) -> io::Result<()> {
        let end = |s: &TcpStream| s.shutdown(Shutdown::Write).and_then(|_| s.set_read_timeout(Some(Duration::from_millis(300))));
        match self {
            Wire::Plain(s) => end(s),
            Wire::Tls(s) => {
                let mut s = s.lck();
                s.conn.send_close_notify();
                s.flush()?;
                end(&s.sock)
            }
        }
    }
}

const IDLE: Duration = Duration::from_secs(60);
const MAX_HEAD: usize = 32 * 1024;
const MAX_HEADERS: usize = 100;
pub const MAX_BODY: u64 = 25 << 20;
const MAX_CONNECTIONS: usize = 256;

pub struct ApiError {
    pub status: u16,
    pub code: &'static str,
    pub message: String,
    pub extra: J,
}
pub fn err(status: u16, code: &'static str, message: impl Into<String>) -> ApiError {
    ApiError { status, code, message: message.into(), extra: J::Null }
}
pub fn bad(message: impl Into<String>) -> ApiError {
    err(400, "bad_request", message)
}
pub type Send<'a> = &'a mut dyn FnMut(&str) -> io::Result<()>;
type Stream = Box<dyn FnOnce(Send) -> io::Result<()>>;
pub enum Out {
    Json(u16, J),
    /// JSON that is already text.
    Text(String),
    File(PathBuf, &'static str),
    Page(&'static str),
    /// A JPEG, and what it shows as JSON in the header X-Frame.
    Picture(String, Vec<u8>),
    Stream(Stream),
}
pub fn ok(v: J) -> Reply {
    Ok(Out::Json(200, v))
}
pub type Reply = Result<Out, ApiError>;

pub struct Req {
    pub method: String,
    pub path: String,
    pub query: HashMap<String, String>,
    pub ip: String,
    pub token: Option<String>,
    pub length: u64,
    left: u64,
    gzip: bool,
    head: bool,
    keep: bool,
    expects: bool,
    from: BufReader<Wire>,
}
impl Req {
    /// The body as it comes, for uploads.
    pub fn body(&mut self) -> io::Result<impl Read + '_> {
        if std::mem::take(&mut self.expects) {
            self.from.get_mut().write_all(b"HTTP/1.1 100 Continue\r\n\r\n")?;
        }
        Ok(Body(self))
    }
    /// The body as JSON; anything but an object counts as empty.
    pub fn json(&mut self) -> Result<J, ApiError> {
        if self.length > MAX_BODY {
            return Err(err(413, "too_large", "body larger than 25 MB"));
        }
        let mut data = Vec::with_capacity(self.length as usize);
        self.body().and_then(|mut b| b.read_to_end(&mut data)).map_err(|_| bad("the body did not arrive completely"))?;
        if self.left > 0 {
            return Err(bad("the body did not arrive completely"));
        }
        if data.is_empty() {
            return Ok(json!({}));
        }
        let value = parse_json(&data).map_err(|_| bad("invalid JSON body"))?;
        Ok(if value.is_object() { value } else { json!({}) })
    }
    pub fn text(&self, key: &str) -> &str {
        self.query.get(key).map(|s| s.as_str()).unwrap_or("")
    }
    pub fn number(&self, key: &str, otherwise: i64, low: i64, high: i64) -> i64 {
        self.text(key).trim().parse().unwrap_or(otherwise).clamp(low, high)
    }
}
struct Body<'a>(&'a mut Req);
impl Read for Body<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let most = (buf.len() as u64).min(self.0.left) as usize;
        if most == 0 {
            return Ok(0);
        }
        let n = self.0.from.read(&mut buf[..most])?;
        self.0.left -= n as u64;
        Ok(n)
    }
}

pub trait App: std::marker::Send + Sync + 'static {
    fn answer(&self, req: &mut Req) -> Reply;
    fn finished(&self, _path: &str, _took: Duration) {}
}

pub fn bind(host: &str, port: u16) -> io::Result<TcpListener> {
    let end = Instant::now() + Duration::from_secs(10);
    loop {
        // After a restart the old copy may need a moment to let go of it.
        match TcpListener::bind((host.trim_matches(['[', ']']), port)) {
            Err(e) if Instant::now() < end && e.kind() != io::ErrorKind::PermissionDenied => sleep(0.2 + 0.0 * e.raw_os_error().unwrap_or(0) as f64),
            other => return other,
        }
    }
}
/// Addresses of a home network; nothing from the internet, and nothing of
/// Tailscale, which has its own way in.
pub fn is_home(ip: std::net::IpAddr) -> bool {
    match ip {
        std::net::IpAddr::V4(a) => a.is_private() || a.is_loopback() || a.is_link_local(),
        std::net::IpAddr::V6(a) => a.to_ipv4_mapped().map_or(a.is_loopback() || (a.segments()[0] & 0xffc0) == 0xfe80 || (a.segments()[0] & 0xfe00) == 0xfc00, |a| is_home(a.into())),
    }
}
/// With `tls` only devices of the home network get in, and encrypted.
pub fn serve(listener: TcpListener, app: Arc<impl App>, tls: Option<Arc<rustls::ServerConfig>>) {
    static OPEN: AtomicUsize = AtomicUsize::new(0);
    struct Count;
    impl Drop for Count {
        fn drop(&mut self) {
            OPEN.fetch_sub(1, Ordering::Relaxed);
        }
    }
    for stream in listener.incoming() {
        let Ok(mut stream) = stream else {
            sleep(0.05); // out of handles: give the others time to end
            continue;
        };
        if tls.is_some() && !stream.peer_addr().is_ok_and(|a| is_home(a.ip())) {
            continue;
        }
        let count = OPEN.fetch_add(1, Ordering::Relaxed);
        let guard = Count;
        if count >= MAX_CONNECTIONS {
            let _ = stream.set_write_timeout(Some(Duration::from_secs(1)));
            if tls.is_none() {
                let _ = stream.write_all(b"HTTP/1.1 503 Busy\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            }
            continue;
        }
        let (app, tls) = (app.clone(), tls.clone());
        let _ = std::thread::Builder::new().name("nex-http".into()).stack_size(1 << 20).spawn(move || {
            let _count = guard;
            let _ = connection(stream, &*app, tls);
        });
    }
}
fn reason(status: u16) -> &'static str {
    match status {
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        409 => "Conflict",
        411 => "Length Required",
        413 => "Content Too Large",
        429 => "Too Many Requests",
        431 => "Request Header Fields Too Large",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        _ => "Unknown",
    }
}
fn decode(text: &str) -> String {
    let b = text.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        let hexed = (b[i] == b'%').then(|| b.get(i + 1..i + 3)).flatten().and_then(|h| std::str::from_utf8(h).ok()).and_then(|h| u8::from_str_radix(h, 16).ok());
        match (b[i], hexed) {
            (_, Some(c)) => {
                out.push(c);
                i += 2;
            }
            (b'+', _) => out.push(b' '),
            (c, _) => out.push(c),
        }
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}
enum Head {
    Request(Box<Req>),
    Refused(u16, &'static str, &'static str),
}
/// None = the other side is done.
fn read_head(mut from: BufReader<Wire>) -> io::Result<Option<Head>> {
    let mut data = Vec::with_capacity(1024);
    let began = Instant::now();
    loop {
        // One byte more than allowed is enough to know.
        let room = (MAX_HEAD * 2 - data.len()) as u64;
        let n = (&mut from).take(room).read_until(b'\n', &mut data)?;
        if n == 0 {
            return Ok(None);
        }
        if data == b"\r\n" || data == b"\n" {
            data.clear(); // an empty line before a request is allowed
            continue;
        }
        if data.ends_with(b"\r\n\r\n") || data.ends_with(b"\n\n") {
            break;
        }
        if data.len() >= MAX_HEAD * 2 {
            return Ok(Some(Head::Refused(431, "too_large", "request headers too large")));
        }
        // Slowly dripping in one letter at a time does not hold a thread.
        if began.elapsed() > IDLE {
            return Ok(None);
        }
    }
    let mut headers = [httparse::EMPTY_HEADER; MAX_HEADERS + 1];
    let mut parsed = httparse::Request::new(&mut headers);
    match parsed.parse(&data) {
        Ok(httparse::Status::Complete(_)) => {}
        Err(httparse::Error::TooManyHeaders) => return Ok(Some(Head::Refused(431, "too_large", "request headers too large"))),
        _ => return Ok(Some(Head::Refused(400, "bad_request", "not a valid request"))),
    }
    if data.len() > MAX_HEAD || parsed.headers.len() > MAX_HEADERS {
        return Ok(Some(Head::Refused(431, "too_large", "request headers too large")));
    }
    let header = |name: &str| parsed.headers.iter().find(|h| h.name.eq_ignore_ascii_case(name)).and_then(|h| std::str::from_utf8(h.value).ok()).map(str::trim);
    if header("transfer-encoding").is_some() {
        return Ok(Some(Head::Refused(411, "bad_request", "send a Content-Length")));
    }
    let lengths: Vec<&[u8]> = parsed.headers.iter().filter(|h| h.name.eq_ignore_ascii_case("content-length")).map(|h| h.value).collect();
    let length = match lengths.as_slice() {
        [] => 0,
        [one] => match std::str::from_utf8(one).ok().and_then(|s| s.trim().parse::<u64>().ok()) {
            Some(n) => n,
            None => return Ok(Some(Head::Refused(400, "bad_request", "not a valid Content-Length"))),
        },
        _ => return Ok(Some(Head::Refused(400, "bad_request", "more than one Content-Length"))),
    };
    let target = parsed.path.unwrap_or("/");
    let (path, query) = target.split_once('?').unwrap_or((target, ""));
    let mut found = HashMap::new();
    for pair in query.split('&').filter(|p| !p.is_empty()) {
        let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
        found.entry(decode(k)).or_insert_with(|| decode(v));
    }
    let method = parsed.method.unwrap_or("").to_string();
    let connection = header("connection").unwrap_or("").to_ascii_lowercase();
    let head = method == "HEAD";
    Ok(Some(Head::Request(Box::new(Req {
        head,
        method: if head { "GET".into() } else { method },
        path: path.into(),
        query: found,
        ip: String::new(),
        token: header("authorization").and_then(|a| a.strip_prefix("Bearer ")).map(|t| t.trim().to_string()),
        gzip: header("accept-encoding").is_some_and(|e| e.contains("gzip")),
        expects: header("expect").is_some_and(|e| e.eq_ignore_ascii_case("100-continue")),
        keep: if parsed.version == Some(0) { connection.contains("keep-alive") } else { !connection.contains("close") },
        length,
        left: length,
        from,
    }))))
}
fn connection(stream: TcpStream, app: &impl App, tls: Option<Arc<rustls::ServerConfig>>) -> io::Result<()> {
    stream.set_read_timeout(Some(IDLE))?;
    stream.set_write_timeout(Some(IDLE))?;
    let _ = stream.set_nodelay(true);
    let ip = stream.peer_addr().map(|a| a.ip().to_string()).unwrap_or_default();
    let mut to = match tls {
        None => Wire::Plain(Arc::new(stream)),
        Some(tls) => {
            stream.set_read_timeout(Some(Duration::from_secs(10)))?;
            let mut s = rustls::StreamOwned::new(rustls::ServerConnection::new(tls).map_err(io::Error::other)?, stream);
            // Dripping in the greeting does not hold a thread either.
            let began = Instant::now();
            while s.conn.is_handshaking() {
                s.conn.complete_io(&mut s.sock)?;
                if began.elapsed() > Duration::from_secs(20) {
                    return Ok(());
                }
            }
            s.sock.set_read_timeout(Some(IDLE))?;
            Wire::Tls(Arc::new(Mutex::new(s)))
        }
    };
    let mut from = BufReader::with_capacity(16 * 1024, to.clone());
    loop {
        let mut req = match read_head(from)? {
            None => return Ok(()),
            Some(Head::Refused(status, code, text)) => {
                write_json_answer(&mut to, status, &json!({"error": code, "message": text}).to_string(), false, true, false)?;
                return drain(&to);
            }
            Some(Head::Request(r)) => r,
        };
        req.ip = ip.clone();
        let began = Instant::now();
        // A bug in one request answers 500 and touches nothing else.
        let reply = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| app.answer(&mut req)))
            .unwrap_or_else(|_| Err(err(500, "internal", "internal error, see the bridge's log")));
        // An unread body would be taken for the next request.
        let close = !req.keep || req.left > 0;
        let done = write_reply(&mut to, reply, &req, close);
        app.finished(&req.path, began.elapsed());
        if done? || close {
            return drain(&to);
        }
        from = req.from;
    }
}
/// Closes so that the answer still arrives: closing with unread bytes would
/// throw it away.
fn drain(stream: &Wire) -> io::Result<()> {
    stream.close()?;
    let mut left = 1 << 20;
    let mut block = [0u8; 8192];
    let mut s = stream.clone();
    while left > 0 {
        match s.read(&mut block) {
            Ok(n) if n > 0 => left -= n.min(left),
            _ => break,
        }
    }
    Ok(())
}
fn write_json_answer(to: &mut Wire, status: u16, body: &str, gzip: bool, close: bool, head: bool) -> io::Result<()> {
    write_whole(to, status, "application/json; charset=utf-8", "", body.as_bytes(), gzip, close, head)
}
#[allow(clippy::too_many_arguments)]
fn write_whole(to: &mut Wire, status: u16, kind: &str, more: &str, body: &[u8], gzip: bool, close: bool, head: bool) -> io::Result<()> {
    // Pays off for lists and graphs: a day of numbers shrinks to a tenth.
    let packed = if gzip && body.len() > 1400 {
        let mut e = flate2::write::GzEncoder::new(Vec::with_capacity(body.len() / 4), flate2::Compression::fast());
        e.write_all(body)?;
        Some(e.finish()?)
    } else {
        None
    };
    let data = packed.as_deref().unwrap_or(body);
    let mut out = format!("HTTP/1.1 {status} {}\r\nContent-Type: {kind}\r\nContent-Length: {}\r\nX-Nex-Bridge: {VERSION}\r\n{more}{}{}\r\n", reason(status), data.len(),
        if packed.is_some() { "Content-Encoding: gzip\r\n" } else { "" }, if close { "Connection: close\r\n" } else { "" }).into_bytes();
    if !head {
        out.extend_from_slice(data);
    }
    to.write_all(&out)
}
/// True = the connection is over.
fn write_reply(to: &mut Wire, reply: Reply, req: &Req, close: bool) -> io::Result<bool> {
    let json = |to: &mut Wire, status, text: &str| write_json_answer(to, status, text, req.gzip, close, req.head).map(|_| false);
    match reply {
        Ok(Out::Json(status, v)) => json(to, status, &v.to_string()),
        Ok(Out::Text(text)) => json(to, 200, &text),
        Ok(Out::Page(html)) => {
            const SAFE: &str = "Cache-Control: no-cache\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; img-src data:; base-uri 'none'; form-action 'none'\r\n";
            write_whole(to, 200, "text/html; charset=utf-8", SAFE, html.as_bytes(), req.gzip, close, req.head).map(|_| false)
        }
        Ok(Out::Picture(about, jpeg)) => write_whole(to, 200, "image/jpeg", &format!("Cache-Control: no-store\r\nX-Frame: {about}\r\n"), &jpeg, false, close, req.head).map(|_| false),
        Err(e) => {
            let mut body = json!({"error": e.code, "message": e.message});
            for (k, v) in e.extra.as_object().into_iter().flatten() {
                body[k] = v.clone();
            }
            json(to, e.status, &body.to_string())
        }
        Ok(Out::File(path, kind)) => {
            let mut file = match std::fs::File::open(&path) {
                Ok(f) => f,
                Err(e) => {
                    let gone = e.kind() == io::ErrorKind::NotFound;
                    let (status, code, text) = if gone { (404, "gone", "This file is no longer on the laptop.".into()) } else { (400, "file", format!("Could not open it: {e}")) };
                    return json(to, status, &json!({"error": code, "message": text}).to_string());
                }
            };
            let size = file.metadata()?.len();
            to.write_all(format!("HTTP/1.1 200 OK\r\nContent-Type: {kind}\r\nContent-Length: {size}\r\nX-Content-Type-Options: nosniff\r\nX-Nex-Bridge: {VERSION}\r\n{}\r\n", if close { "Connection: close\r\n" } else { "" }).as_bytes())?;
            if req.head {
                return Ok(false);
            }
            let sent = io::copy(&mut (&mut file).take(size), to)?;
            Ok(sent < size) // it shrank meanwhile
        }
        Ok(Out::Stream(run)) => {
            to.write_all(format!("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nConnection: close\r\nX-Nex-Bridge: {VERSION}\r\n\r\n").as_bytes())?;
            if !req.head {
                run(&mut |text| to.write_all(text.as_bytes()))?;
            }
            Ok(true)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    struct Echo;
    impl App for Echo {
        fn answer(&self, req: &mut Req) -> Reply {
            match req.path.as_str() {
                "/panic" => panic!("on purpose"),
                "/big" => Ok(Out::Text(format!("\"{}\"", "a".repeat(5000)))),
                "/unread" => Err(err(401, "unauthorized", "")),
                _ => ok(json!({"q": req.query.get("q"), "body": req.json()?})),
            }
        }
    }
    fn talk(text: &str) -> String {
        static PORT: std::sync::OnceLock<u16> = std::sync::OnceLock::new();
        let port = *PORT.get_or_init(|| {
            let l = bind("127.0.0.1", 0).unwrap();
            let p = l.local_addr().unwrap().port();
            std::thread::spawn(move || serve(l, Arc::new(Echo), None));
            p
        });
        let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
        s.write_all(text.as_bytes()).unwrap();
        s.shutdown(Shutdown::Write).unwrap();
        let mut all = vec![];
        s.read_to_end(&mut all).unwrap();
        String::from_utf8_lossy(&all).into_owned()
    }
    #[test]
    fn keep_alive_and_queries() {
        let r = talk("GET /?q=a%20b+%C3%BC HTTP/1.1\r\n\r\nPOST / HTTP/1.1\r\nContent-Length: 7\r\n\r\n{\"a\":1}GET / HTTP/1.1\r\nConnection: close\r\n\r\nGET / HTTP/1.1\r\n\r\n");
        assert_eq!(r.matches("HTTP/1.1 200").count(), 3, "{r}");
        assert!(r.contains("\"q\":\"a b ü\"") && r.contains("\"body\":{\"a\":1}"));
    }
    #[test]
    fn a_bug_answers_500() {
        let r = talk("GET /panic HTTP/1.1\r\n\r\nGET / HTTP/1.1\r\n\r\n");
        assert!(r.starts_with("HTTP/1.1 500") && r.contains("HTTP/1.1 200"));
    }
    #[test]
    fn strange_requests() {
        for (text, code) in [("nonsense\r\n\r\n", 400), ("POST / HTTP/1.1\r\nContent-Length: x\r\n\r\n", 400), ("POST / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\nab", 400),
            ("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", 411), ("POST / HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n", 413), ("POST / HTTP/1.1\r\nContent-Length: 9\r\n\r\n{}", 400),
            ("POST / HTTP/1.1\r\nContent-Length: 1\r\n\r\n{", 400)] {
            assert!(talk(text).starts_with(&format!("HTTP/1.1 {code}")), "{text}: {}", talk(text));
        }
        let many: String = (0..120).map(|n| format!("X-{n}: a\r\n")).collect();
        assert!(talk(&format!("GET / HTTP/1.1\r\n{many}\r\n")).starts_with("HTTP/1.1 431"));
        assert!(talk(&format!("GET / HTTP/1.1\r\nX: {}\r\n\r\n", "a".repeat(200_000))).starts_with("HTTP/1.1 431"));
    }
    #[test]
    fn unread_bodies_and_gzip() {
        let r = talk("POST /unread HTTP/1.1\r\nContent-Length: 4\r\n\r\nGET GET / HTTP/1.1\r\n\r\n");
        assert_eq!(r.matches("HTTP/1.1").count(), 1);
        let r = talk("GET /big HTTP/1.1\r\nAccept-Encoding: gzip, br\r\n\r\n");
        assert!(r.contains("Content-Encoding: gzip") && r.len() < 1000);
        assert!(!talk("GET /big HTTP/1.1\r\n\r\n").contains("gzip"));
        assert!(talk("HEAD /big HTTP/1.1\r\n\r\n").ends_with("\r\n\r\n"));
    }
}
