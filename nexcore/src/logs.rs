//! All logs of the laptop at one glance, and a report to hand on when
//! something does not work. Nothing that opens a door leaves the laptop.

use crate::util::*;
use regex::Regex;
use serde_json::json;
use std::path::Path;
use std::sync::LazyLock;

/// bad, warn, or nothing special.
pub fn level(line: &str) -> Option<&'static str> {
    static BAD: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)\b(error|fatal|panicked|panic|traceback|exception|critical|failed|failure)\b").unwrap());
    static WARN: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)\b(warn|warning)\b").unwrap());
    // "0 errors", "error: none" and "failed=0" are good news.
    static FINE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"(?i)\b(no|0|without)\s+(error|failure|exception|failed|warning)s?\b|\b(error|errors|failed|failure|failures|exception)["']?\s*[=:]\s*["']?(none|null|0|false|no)\b"#).unwrap());
    let rest = FINE.replace_all(line, "");
    if BAD.is_match(&rest) { Some("bad") } else if WARN.is_match(&rest) { Some("warn") } else { None }
}
pub fn about(id: &str, name: &str, path: &Path) -> J {
    let info = path.metadata().ok();
    let text = read_tail(path, 512 << 10).unwrap_or_default();
    let mut found = json!({"id": id, "name": name, "path": path.to_string_lossy(), "size": info.as_ref().map(|i| i.len()), "modified": info.as_ref().map(crate::chatfiles::modified)});
    summary(&mut found, text.lines());
    found
}
/// How many of the last lines are errors, and the newest of them.
pub fn summary<'a>(found: &mut J, lines: impl Iterator<Item = &'a str>) {
    let (mut bad, mut warn, mut last) = (0, 0, None);
    for l in lines {
        match level(l) {
            Some("bad") => {
                bad += 1;
                last = Some(l);
            }
            Some(_) => warn += 1,
            None => {}
        }
    }
    found["errors"] = json!(bad);
    found["warnings"] = json!(warn);
    found["last_error"] = json!(last.map(|l| cut(l.trim(), 300)));
}
/// Without passwords, tokens, keys and PINs.
pub fn without_secrets(text: &str) -> String {
    static NAMED: LazyLock<Regex> = LazyLock::new(|| Regex::new(r#"(?i)((?:token|api[_-]?key|key|secret|password|passwort|passwd|pwd|authorization|bearer|cookie|pin|ntfy_topic|topic)["']?\s*(?:[=:]|\s)\s*["']?)(?:bearer\s+)?([^\s"',;&]{4,})"#).unwrap());
    static IN_URL: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)(://[^/\s:@]+:)[^/\s@]+@").unwrap());
    static LONG: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\b(?:gh[pousr]_\w{20,}|github_pat_\w{20,}|sk-[\w-]{16,}|hf_\w{16,}|eyJ[\w-]{10,}\.[\w-]+\.[\w-]*|[A-Za-z0-9_-]{40,}|[A-Fa-f0-9]{32,})\b").unwrap());
    static PIN: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?m)^\|\s*\d{6}\s*\|").unwrap());
    let text = PIN.replace_all(text, "| ****** |");
    let text = IN_URL.replace_all(&text, "$1****@");
    let text = LONG.replace_all(&text, "****");
    // Only values that look like one: "key pressed" and "tokens 300" stay.
    NAMED.replace_all(&text, |c: &regex::Captures| {
        let value = &c[2];
        let plain = value.chars().all(|x| x.is_ascii_lowercase()) || value.parse::<f64>().is_ok() && !c[1].to_lowercase().starts_with("pin");
        let marked = c[1].contains(['=', ':']);
        if plain && !marked { c[0].to_string() } else { format!("{}****", &c[1]) }
    }).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn levels() {
        for (line, want) in [("2026 ERROR x", Some("bad")), ("build failed", Some("bad")), ("WARNING: y", Some("warn")), ("0 errors, 3 warnings", None), ("error: none", None), ("\"error\": null", None),
            ("done, failed=0", None), ("mirror terror", None), ("no error but a warning here", Some("warn")), ("thread 'x' panicked at", Some("bad"))] {
            assert_eq!(level(line), want, "{line}");
        }
    }
    #[test]
    fn secrets_stay() {
        for (text, gone) in [("token=abcDEF123", "abcDEF123"), ("Authorization: Bearer abc.def-1", "abc.def-1"), ("\"api_key\": \"xyz98765\"", "xyz98765"), ("https://me:hunter22@host/x", "hunter22"),
            ("ghp_abcdefghijklmnopqrstuvwxyz0123456789", "ghp_"), ("|   123456   |", "123456"), ("password: geheim", "geheim"), ("PIN: 482913", "482913")] {
            let out = without_secrets(text);
            assert!(!out.contains(gone) && out.contains("****"), "{text} -> {out}");
        }
        for fine in ["key pressed again", "300 tokens in 2 s", "the model wrote tokens 4000", "GET /v1/status 200"] {
            assert_eq!(without_secrets(fine), fine);
        }
    }
}
