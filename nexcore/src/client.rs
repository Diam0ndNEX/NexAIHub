//! Asking other servers. Plain http (the model server on this laptop) goes
//! over an own small client that can be cut off from another thread, so
//! "Stop" works at once; https (GitHub, ntfy) goes through ureq.

use crate::util::{parse_json, J};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{Shutdown, TcpStream, ToSocketAddrs};
use std::time::Duration;

pub struct Url {
    pub host: String,
    pub port: u16,
    pub path: String,
    pub tls: bool,
}
pub fn split(url: &str) -> io::Result<Url> {
    let bad = || io::Error::new(io::ErrorKind::InvalidInput, format!("not a web address: {url}"));
    let (scheme, rest) = url.split_once("://").ok_or_else(bad)?;
    let tls = match scheme.to_ascii_lowercase().as_str() {
        "http" => false,
        "https" => true,
        _ => return Err(bad()),
    };
    let at = rest.find(['/', '?']).unwrap_or(rest.len());
    let (place, path) = rest.split_at(at);
    let place = place.rsplit('@').next().unwrap_or(place);
    let (host, port) = match place.rsplit_once(':') {
        Some((h, p)) if !p.ends_with(']') => (h, p.parse().map_err(|_| bad())?),
        _ => (place, if tls { 443 } else { 80 }),
    };
    if host.is_empty() {
        return Err(bad());
    }
    let path = if path.starts_with('/') { path.to_string() } else { format!("/{path}") };
    Ok(Url { host: host.trim_matches(['[', ']']).to_string(), port, path, tls })
}
pub fn connect(host: &str, port: u16, limit: Duration) -> io::Result<TcpStream> {
    let mut last = io::Error::new(io::ErrorKind::NotFound, "no address");
    for address in (host, port).to_socket_addrs()? {
        match TcpStream::connect_timeout(&address, limit) {
            Ok(stream) => return Ok(stream),
            Err(e) => last = e,
        }
    }
    Err(last)
}
/// Is something listening? Quick, also for a closed port on Windows.
pub fn listening(host: &str, port: u16, limit: Duration) -> bool {
    connect(host, port, limit).is_ok()
}

enum Kind {
    Length(u64),
    Chunked { left: u64, done: bool },
    ToEnd,
}
enum Source {
    Plain { reader: BufReader<TcpStream>, kind: Kind },
    Tls(Box<dyn Read + Send + Sync>),
}
pub struct Answer {
    pub status: u16,
    source: Source,
}
impl Read for Answer {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let (reader, kind) = match &mut self.source {
            Source::Tls(r) => return r.read(buf),
            Source::Plain { reader, kind } => (reader, kind),
        };
        let early = || io::Error::new(io::ErrorKind::UnexpectedEof, "the connection ended early");
        match kind {
            Kind::ToEnd => reader.read(buf),
            Kind::Length(0) => Ok(0),
            Kind::Length(left) => {
                let n = reader.take(*left).read(buf)?;
                if n == 0 && !buf.is_empty() {
                    return Err(early());
                }
                *left -= n as u64;
                Ok(n)
            }
            Kind::Chunked { left, done } => {
                if *done || buf.is_empty() {
                    return Ok(0);
                }
                if *left == 0 {
                    let mut line = String::new();
                    if reader.take(1024).read_line(&mut line)? == 0 {
                        return Err(early());
                    }
                    let size = line.trim().split(';').next().unwrap_or("");
                    *left = u64::from_str_radix(size, 16).map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "a broken chunk"))?;
                    if *left == 0 {
                        *done = true;
                        return Ok(0);
                    }
                }
                let n = reader.take(*left).read(buf)?;
                if n == 0 {
                    return Err(early());
                }
                *left -= n as u64;
                if *left == 0 {
                    let mut end = [0u8; 2];
                    reader.read_exact(&mut end)?;
                }
                Ok(n)
            }
        }
    }
}
pub struct Ask<'a> {
    pub method: &'a str,
    pub url: &'a str,
    pub headers: &'a [(&'a str, &'a str)],
    pub body: Option<&'a [u8]>,
    pub timeout: Duration,
}
/// Sends one request. `opened` gets the connection as soon as there is one,
/// to be able to shut it down from outside.
pub fn send(ask: &Ask, opened: impl FnOnce(TcpStream)) -> io::Result<Answer> {
    let url = split(ask.url)?;
    if url.tls {
        return send_tls(ask);
    }
    let mut stream = connect(&url.host, url.port, ask.timeout.min(Duration::from_secs(10)))?;
    stream.set_read_timeout(Some(ask.timeout))?;
    stream.set_write_timeout(Some(ask.timeout))?;
    let _ = stream.set_nodelay(true);
    opened(stream.try_clone()?);
    let mut head = format!("{} {} HTTP/1.1\r\nHost: {}:{}\r\nConnection: close\r\n", ask.method, url.path, url.host, url.port);
    for (name, value) in ask.headers {
        head += &format!("{name}: {}\r\n", value.replace(['\r', '\n'], " "));
    }
    if ask.body.is_some() || ask.method == "POST" {
        head += &format!("Content-Length: {}\r\n", ask.body.map_or(0, |b| b.len()));
    }
    head += "\r\n";
    let mut data = head.into_bytes();
    data.extend_from_slice(ask.body.unwrap_or(b""));
    stream.write_all(&data)?;
    let mut reader = BufReader::with_capacity(16 * 1024, stream);
    loop {
        let (status, kind) = read_head(&mut reader)?;
        if status != 100 {
            return Ok(Answer { status, source: Source::Plain { reader, kind } });
        }
    }
}
fn read_head(reader: &mut BufReader<TcpStream>) -> io::Result<(u16, Kind)> {
    let broken = || io::Error::new(io::ErrorKind::InvalidData, "not a web server's answer");
    let mut line = String::new();
    reader.take(8192).read_line(&mut line)?;
    if line.is_empty() {
        return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "it closed the connection without an answer"));
    }
    if !line.starts_with("HTTP/1.") {
        return Err(broken());
    }
    let status: u16 = line.split(' ').nth(1).and_then(|s| s.trim().parse().ok()).ok_or_else(broken)?;
    let mut kind = Kind::ToEnd;
    for _ in 0..200 {
        line.clear();
        reader.take(64 * 1024).read_line(&mut line)?;
        if line.trim().is_empty() {
            if matches!(status, 204 | 304) {
                kind = Kind::Length(0);
            }
            return Ok((status, kind));
        }
        let Some((name, value)) = line.split_once(':') else { continue };
        if name.eq_ignore_ascii_case("transfer-encoding") && value.to_ascii_lowercase().contains("chunked") {
            kind = Kind::Chunked { left: 0, done: false };
        } else if name.eq_ignore_ascii_case("content-length") && !matches!(kind, Kind::Chunked { .. }) {
            kind = Kind::Length(value.trim().parse().map_err(|_| broken())?);
        }
    }
    Err(broken())
}
fn send_tls(ask: &Ask) -> io::Result<Answer> {
    let agent = ureq::AgentBuilder::new()
        .timeout_connect(Duration::from_secs(15))
        .timeout_read(ask.timeout)
        .timeout_write(ask.timeout)
        .try_proxy_from_env(true)
        .user_agent("nex-bridge")
        .build();
    let mut request = agent.request(ask.method, ask.url);
    for (name, value) in ask.headers {
        request = request.set(name, value);
    }
    let answer = match ask.body {
        Some(body) => request.send_bytes(body),
        None => request.call(),
    };
    match answer {
        Ok(a) | Err(ureq::Error::Status(_, a)) => Ok(Answer { status: a.status(), source: Source::Tls(a.into_reader()) }),
        Err(e) => Err(io::Error::other(e.to_string())),
    }
}
/// Ends the connection from another thread, also under a read that waits.
pub fn cut_off(stream: &TcpStream) {
    let _ = stream.shutdown(Shutdown::Both);
    // On Windows a shutdown does not wake a read that is already waiting.
    #[cfg(windows)]
    unsafe {
        use std::os::windows::io::AsRawSocket;
        windows_sys::Win32::System::IO::CancelIoEx(stream.as_raw_socket() as _, std::ptr::null());
    }
}
/// A whole small answer: (status, body).
pub fn fetch(method: &str, url: &str, headers: &[(&str, &str)], body: Option<&[u8]>, seconds: f64) -> io::Result<(u16, Vec<u8>)> {
    let ask = Ask { method, url, headers, body, timeout: Duration::from_secs_f64(seconds) };
    let answer = send(&ask, |_| ())?;
    let status = answer.status;
    let mut data = Vec::new();
    answer.take(64 << 20).read_to_end(&mut data)?;
    Ok((status, data))
}
pub fn get_json(url: &str, seconds: f64) -> io::Result<J> {
    let (status, data) = fetch("GET", url, &[("Accept", "application/json")], None, seconds)?;
    if !(200..300).contains(&status) {
        return Err(io::Error::other(format!("HTTP {status}")));
    }
    parse_json(&data).map_err(io::Error::other)
}
/// For addresses: everything but letters, digits and -_.~ is escaped.
pub fn escape(text: &str) -> String {
    text.bytes().map(|b| if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) { (b as char).to_string() } else { format!("%{b:02X}") }).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn addresses() {
        let u = split("http://127.0.0.1:8080/v1/models?x=1").unwrap();
        assert_eq!((u.host.as_str(), u.port, u.path.as_str()), ("127.0.0.1", 8080, "/v1/models?x=1"));
        let u = split("https://ntfy.sh").unwrap();
        assert_eq!((u.port, u.path.as_str(), u.tls), (443, "/", true));
        assert_eq!(split("http://[::1]:9/").unwrap().host, "::1");
        assert!(split("ftp://x").is_err() && split("nothing").is_err() && split("http://").is_err());
    }
    #[test]
    fn chunked_answers() {
        let server = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = server.local_addr().unwrap().port();
        std::thread::spawn(move || {
            let (mut s, _) = server.accept().unwrap();
            let mut b = [0u8; 2048];
            let _ = s.read(&mut b);
            s.write_all(b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n{\"a\"\r\n3;x=y\r\n:1}\r\n0\r\n\r\n").unwrap();
        });
        assert_eq!(get_json(&format!("http://127.0.0.1:{port}/"), 5.0).unwrap()["a"], 1);
    }
}
