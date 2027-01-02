//! How a phone gets to this laptop: at home straight over the Wi-Fi, from
//! everywhere through Tailscale, which is kept running here.
//!
//! The way at home is encrypted with a certificate this laptop makes for
//! itself. The app knows its fingerprint and accepts no other, so nobody on
//! the same network can listen or pretend to be the laptop. Only addresses
//! of a home network get in; nothing is opened to the internet.

use crate::config::Cfg;
use crate::http::{serve, App};
use crate::laptop::{run_tailscale, tailscale};
use crate::os;
use crate::util::*;
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use serde_json::json;
use std::path::Path;
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub const PORT: i64 = 8766;
const RULE: &str = "NexCore at home";

pub struct Home {
    /// SHA-256 of the certificate.
    pub fingerprint: String,
    tls: Arc<rustls::ServerConfig>,
    port: u16,
    listening: AtomicBool,
    /// Whether Windows' firewall lets the phone through.
    allowed: AtomicBool,
    /// Tailscale's own word for how it is: "Running", "Stopped", ...
    state: Mutex<String>,
    opening: Mutex<()>,
}

fn identity(path: &Path) -> Result<(Vec<u8>, Vec<u8>), String> {
    let saved = read_json(path).unwrap_or(J::Null);
    let part = |key: &str| B64.decode(txt(&saved, key)).ok().filter(|d| !d.is_empty());
    if let (Some(cert), Some(key)) = (part("certificate"), part("key")) {
        return Ok((cert, key));
    }
    let new = rcgen::generate_simple_self_signed(vec!["nexcore.home".to_string()]).map_err(|e| e.to_string())?;
    let (cert, key) = (new.cert.der().to_vec(), new.signing_key.serialize_der());
    write_json(path, &json!({"certificate": B64.encode(&cert), "key": B64.encode(&key)})).map_err(|e| e.to_string())?;
    #[cfg(unix)]
    let _ = std::fs::set_permissions(path, std::os::unix::fs::PermissionsExt::from_mode(0o600));
    Ok((cert, key))
}
// The post-quantum variant would need a C compiler and CMake for Windows.
#[allow(deprecated)]
fn config(cert: &[u8], key: &[u8]) -> Result<rustls::ServerConfig, rustls::Error> {
    let mut c = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions()?
        .with_no_client_auth()
        .with_single_cert(vec![CertificateDer::from(cert.to_vec())], PrivateKeyDer::from(PrivatePkcs8KeyDer::from(key.to_vec())))?;
    c.alpn_protocols = vec![b"http/1.1".to_vec()];
    Ok(c)
}

impl Home {
    pub fn new(path: &Path, port: i64) -> Result<Home, String> {
        let (mut cert, mut key) = identity(path)?;
        let tls = match config(&cert, &key) {
            Ok(c) => c,
            Err(_) => {
                // A damaged file: a new certificate. The app learns it the
                // next time it comes in through Tailscale.
                let _ = std::fs::remove_file(path);
                (cert, key) = identity(path)?;
                config(&cert, &key).map_err(|e| e.to_string())?
            }
        };
        Ok(Home { fingerprint: sha256(&cert), tls: Arc::new(tls), port: port.clamp(1, 65535) as u16, listening: AtomicBool::new(false),
                  allowed: AtomicBool::new(false), state: Mutex::default(), opening: Mutex::default() })
    }
    /// Opens the door as soon as it may be open. Windows would ask by itself
    /// when a program listens without a rule, and a "Cancel" there blocks it
    /// for good; so it only listens once the rule is there.
    pub fn work(&self, cfg: &Cfg, app: Arc<impl App>) {
        let mut said = false;
        loop {
            if cfg.on("home_access") && self.check() {
                match std::net::TcpListener::bind(("0.0.0.0", self.port)) {
                    Ok(l) => {
                        self.listening.store(true, Ordering::Relaxed);
                        say(&format!("[home] phones on this network can connect on port {}", self.port));
                        serve(l, app.clone(), Some(self.tls.clone()));
                        self.listening.store(false, Ordering::Relaxed);
                    }
                    Err(e) if !said => {
                        said = true;
                        eprintln!("[home] port {} can't be used: {e}", self.port);
                    }
                    Err(_) => {}
                }
            }
            sleep(15.0);
        }
    }
    fn check(&self) -> bool {
        let yes = allowed(self.port);
        self.allowed.store(yes, Ordering::Relaxed);
        yes
    }
    pub fn public(&self, cfg: &Cfg) -> J {
        let installed = tailscale().is_some();
        let state = self.state.lck().clone();
        json!({
            "home": {"on": cfg.on("home_access"), "ready": self.listening.load(Ordering::Relaxed), "allowed": self.allowed.load(Ordering::Relaxed),
                     "port": self.port, "fp": self.fingerprint},
            "tailscale": {"installed": installed, "connected": state == "Running", "state": state, "keep": cfg.on("tailscale_keep"),
                          "message": if installed { words(&state) } else { "Tailscale is not installed on the laptop." }}})
    }
    /// The addresses the app needs, each with all it takes to use it.
    pub fn complete(&self, cfg: &Cfg, addresses: J) -> J {
        let public = regex::Regex::new(r"^(https?)://([^/:]+)(?::(\d+))?").unwrap().captures(&cfg.text("public_url"))
            .map(|c| (c[1].to_string(), c[2].to_string(), c.get(3).and_then(|p| p.as_str().parse::<u16>().ok()).unwrap_or(if &c[1] == "https" { 443 } else { 80 })));
        let mut all: Vec<J> = addresses.as_array().cloned().unwrap_or_default();
        for a in all.iter_mut() {
            if a["kind"] == "lan" && self.listening.load(Ordering::Relaxed) && cfg.on("home_access") {
                a["port"] = json!(self.port);
                a["scheme"] = json!("https");
                a["fp"] = json!(self.fingerprint);
            }
            if let Some((scheme, host, port)) = public.as_ref().filter(|p| a["host"] == p.1) {
                a["port"] = json!(port);
                a["scheme"] = json!(scheme);
                let _ = host;
            }
        }
        // Known although Tailscale is off right now.
        if let Some((scheme, host, port)) = public.filter(|p| !all.iter().any(|a| a["host"] == p.1)) {
            all.push(json!({"kind": if host.ends_with(".ts.net") { "tailscale_dns" } else { "custom" }, "host": host, "port": port, "scheme": scheme}));
        }
        json!(all)
    }
    pub fn blocked(&self, cfg: &Cfg) -> bool {
        cfg.on("home_access") && !self.allowed.load(Ordering::Relaxed)
    }
    /// None = nothing known yet, or nothing wrong.
    pub fn tailscale_problem(&self) -> Option<&'static str> {
        let state = self.state.lck();
        (!state.is_empty() && *state != "Running" && *state != "Starting" && tailscale().is_some()).then(|| words(&state))
    }

    // ------------------------------------------------------------ Tailscale

    pub fn look(&self) -> String {
        let state = if tailscale().is_some() { backend(&run_tailscale(&["status", "--json"])) } else { String::new() };
        *self.state.lck() = state.clone();
        state
    }
    /// Every minute. On Windows, Tailscale only connects once its own window
    /// was opened; that is done here. What the owner switched off in
    /// Tailscale itself stays off, except right after the laptop started.
    pub fn keep(&self, cfg: &Cfg, first: bool) {
        let state = self.look();
        if !cfg.on("tailscale_keep") || tailscale().is_none() {
            return;
        }
        match state.as_str() {
            "Running" => self.without_login(cfg),
            "Stopped" if !first && (!os::WINDOWS || os::processes().by_name.contains_key("tailscale-ipn.exe")) => {}
            "NeedsLogin" | "NeedsMachineAuth" | "Starting" => {}
            _ => {
                if let Err(e) = self.open(cfg) {
                    eprintln!("[home] Tailscale was not started: {e}");
                }
            }
        }
    }
    /// Does by itself what opening Tailscale on the laptop does.
    pub fn open(&self, cfg: &Cfg) -> Result<(), String> {
        let exe = tailscale().ok_or("Tailscale is not installed on the laptop.")?;
        let Ok(_one) = self.opening.try_lock() else { return Err("It is just being started.".into()) };
        if os::WINDOWS {
            let window = Path::new(&exe).with_file_name("tailscale-ipn.exe");
            if window.is_file() && !os::processes().by_name.contains_key("tailscale-ipn.exe") {
                quiet(&mut Command::new(window)).spawn().map_err(|e| format!("Tailscale could not be opened: {e}"))?;
            }
        }
        let end = Instant::now() + Duration::from_secs(25);
        let mut asked = false;
        loop {
            match self.look().as_str() {
                "Running" => {
                    self.without_login(cfg);
                    return Ok(());
                }
                s @ ("NeedsLogin" | "NeedsMachineAuth") => return Err(words(s).into()),
                "Starting" => {}
                _ if !asked => {
                    asked = true;
                    let _ = run_tailscale(&["up", "--timeout=10s"]);
                    continue;
                }
                _ => {}
            }
            if Instant::now() > end {
                return Err(words(&self.look()).into());
            }
            sleep(1.0);
        }
    }
    /// Windows only: stay connected also when nobody is signed in. Once is
    /// enough, Tailscale remembers it; who turns it off later keeps it off.
    fn without_login(&self, cfg: &Cfg) {
        if os::WINDOWS && !cfg.on("tailscale_unattended_done") && run_tailscale(&["set", "--unattended=true"]).is_ok() {
            cfg.put("tailscale_unattended_done", json!(true));
        }
    }
}

/// The state out of `tailscale status --json`, also when it ends with an error.
fn backend(answer: &Result<String, String>) -> String {
    let text = match answer {
        Ok(t) => t,
        Err(_) => return "NoState".into(),
    };
    let json = text.find('{').and_then(|i| parse_json(&text.as_bytes()[i..]).ok()).unwrap_or(J::Null);
    Some(txt(&json, "BackendState")).filter(|s| !s.is_empty()).unwrap_or("NoState".into())
}
fn words(state: &str) -> &'static str {
    match state {
        "Running" => "Connected",
        "Starting" => "Connecting",
        "Stopped" => "Switched off on the laptop",
        "NeedsLogin" => "Tailscale wants you to sign in on the laptop.",
        "NeedsMachineAuth" => "This laptop still has to be approved in Tailscale.",
        "" => "Not checked yet",
        _ => "Not running on the laptop",
    }
}

// ---------------------------------------------------------------- firewall

pub fn allowed(port: u16) -> bool {
    if !os::WINDOWS {
        return true;
    }
    // Ends with an error when there is no such rule.
    matches!(capture(Command::new("netsh").args(["advfirewall", "firewall", "show", "rule", &format!("name={RULE}")]), 10.0), Ok((Some(0), text)) if text.contains(&port.to_string()))
}
/// Windows asks on the laptop's screen whether that is all right.
pub fn ask(port: u16) -> bool {
    if allowed(port) {
        return true;
    }
    let rule = format!("advfirewall firewall add rule name=\"{RULE}\" dir=in action=allow protocol=TCP localport={port} remoteip=localsubnet");
    let line = format!("Start-Process netsh -Verb RunAs -WindowStyle Hidden -Wait -ArgumentList '{rule}'");
    let _ = capture(Command::new("powershell").args(["-NoProfile", "-NonInteractive", "-Command", &line]), 120.0);
    allowed(port)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn keeps_its_certificate() {
        let dir = std::env::temp_dir().join(format!("nex-home-{}", token(6)));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("home.json");
        let one = Home::new(&file, PORT).unwrap().fingerprint;
        assert_eq!(one.len(), 64);
        assert_eq!(Home::new(&file, PORT).unwrap().fingerprint, one);
        for broken in ["{", r#"{"certificate": "AAAA", "key": "AAAA"}"#] {
            std::fs::write(&file, broken).unwrap();
            assert_ne!(Home::new(&file, PORT).unwrap().fingerprint, one, "a damaged file is replaced");
        }
        let _ = std::fs::remove_dir_all(dir);
    }
    #[test]
    fn tailscale_states() {
        assert_eq!(backend(&Ok("# Health\n{\"BackendState\": \"Stopped\"}".into())), "Stopped");
        assert_eq!(backend(&Ok("unexpected state: NoState".into())), "NoState");
        assert_eq!(backend(&Err("no".into())), "NoState");
    }
    #[test]
    fn addresses_have_all_it_takes() {
        let dir = std::env::temp_dir().join(format!("nex-home-{}", token(6)));
        std::fs::create_dir_all(&dir).unwrap();
        let cfg = Cfg::load(&dir.join("config.json")).unwrap();
        cfg.set("public_url", json!("https://legion.x.ts.net:8443"));
        let h = Home::new(&dir.join("home.json"), 9000).unwrap();
        let found = json!([{"kind": "lan", "host": "192.168.0.24"}, {"kind": "tailscale_dns", "host": "legion.x.ts.net"}]);
        assert!(h.complete(&cfg, found.clone())[0]["port"].is_null(), "not open yet");
        h.listening.store(true, Ordering::Relaxed);
        let all = h.complete(&cfg, found);
        assert_eq!((&all[0]["port"], &all[0]["fp"]), (&json!(9000), &json!(h.fingerprint)));
        assert_eq!((&all[1]["port"], &all[1]["scheme"]), (&json!(8443), &json!("https")));
        assert_eq!(h.complete(&cfg, json!([]))[0]["host"], "legion.x.ts.net", "also while Tailscale is off");
        let _ = std::fs::remove_dir_all(dir);
    }
    #[test]
    fn only_home_addresses() {
        let yes = |a: &str| crate::http::is_home(a.parse().unwrap());
        assert!(["192.168.0.5", "10.1.2.3", "172.20.10.2", "169.254.1.1", "::ffff:192.168.1.9", "fe80::1", "fd00::1"].iter().all(|a| yes(a)));
        assert!(!["8.8.8.8", "100.101.102.103", "172.32.0.1", "2a02::1", "::ffff:8.8.8.8"].iter().any(|a| yes(a)));
    }
}
