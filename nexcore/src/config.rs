//! config.json: read once, changed under a lock, written in one step.

use crate::util::*;
use serde_json::json;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

pub struct Cfg {
    map: Mutex<J>,
    path: PathBuf,
}
/// Where things are. `home` is the folder "bridge" of the project.
#[derive(Clone)]
pub struct Places {
    pub home: PathBuf,
    pub data: PathBuf,
    pub cfg_dir: PathBuf,
}
impl Places {
    /// With --data-dir everything lives there; otherwise config.json is in
    /// bridge/ and the data in bridge/data.
    pub fn new(data_dir: Option<&str>) -> Places {
        let home = home();
        match data_dir {
            Some(d) => {
                let d = std::path::absolute(d).unwrap_or_else(|_| d.into());
                Places { home, data: d.clone(), cfg_dir: d }
            }
            None => Places { data: home.join("data"), cfg_dir: home.clone(), home },
        }
    }
    pub fn config(&self) -> PathBuf {
        self.cfg_dir.join("config.json")
    }
}
pub fn exe() -> PathBuf {
    static EXE: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();
    EXE.get_or_init(|| std::env::current_exe().unwrap_or_else(|_| "nexcore".into())).clone()
}
fn home() -> PathBuf {
    if let Some(h) = std::env::var_os("NEX_HOME").filter(|h| !h.is_empty()) {
        return h.into();
    }
    let beside = exe().parent().map(Path::to_path_buf).unwrap_or_default();
    let is_home = |p: &Path| p.join("services.example.json").is_file() || p.join("config.json").is_file();
    if is_home(&beside) {
        return beside;
    }
    // Started from cargo's target folder: use the project's bridge folder.
    beside.ancestors().map(|a| a.join("bridge")).find(|p| is_home(p)).unwrap_or(beside)
}
pub fn hostname() -> String {
    let name = std::env::var("COMPUTERNAME").unwrap_or_default();
    if !name.is_empty() {
        return name;
    }
    std::fs::read_to_string("/etc/hostname").map(|s| s.trim().to_string()).ok().filter(|s| !s.is_empty())
        .unwrap_or_else(|| output("hostname", &[], 3.0).trim().to_string())
}
fn defaults() -> J {
    json!({
        "port": 8765, "bind_host": "127.0.0.1", "public_url": "",
        "home_access": true, "home_port": crate::home::PORT, "tailscale_keep": true, "gate_port": crate::live::PORT,
        "token": token(32), "device_name": hostname(),
        "engine": "llamacpp", "llamacpp_url": "http://127.0.0.1:8080/v1",
        "keep_awake_when_connected": true, "terminal_enabled": false,
        "commands_editable": false, "chat_model": "", "basalt_log": "",
        "basalt_metrics_url": "", "ntfy_enabled": false, "ntfy_topic": "",
        "watchdog_enabled": false,
        "watchdog_services": {
            "basalt": {"enabled": true, "max_restarts_per_hour": 3},
            "hermes-gateway": {"enabled": true, "max_restarts_per_hour": 3}},
        "watchdog_ram_alert_mb": 1024, "watchdog_gpu_alert_c": 87,
        "watchdog_disk_alert_gb": 10, "stack_services": [],
        "updates_check_daily": true, "basalt_repo": "jesdga95/basalt",
        "nexcore_repo": "Diam0ndNEX/NexCore", "download_folders": [], "project_folders": [],
        "speedtest_daily": false, "speedtest_daily_at": "09:30"
    })
}
impl Cfg {
    pub fn load(path: &Path) -> std::io::Result<Cfg> {
        let mut map = defaults();
        let cfg = |map| Cfg { map: Mutex::new(map), path: path.to_path_buf() };
        if !path.is_file() {
            if let Some(dir) = path.parent() {
                std::fs::create_dir_all(dir)?;
            }
            let new = cfg(map);
            new.write()?;
            return Ok(new);
        }
        match read_json(path) {
            Some(J::Object(stored)) => {
                for (key, value) in stored {
                    map[key] = value;
                }
            }
            _ => {
                // Never write over a file somebody made a typo in: the token
                // and all settings are still in there.
                let aside = path.with_file_name(format!("config.broken-{}.json", now() as i64));
                std::fs::copy(path, &aside)?;
                eprintln!("config.json can't be read. A copy is in {}. Starting with the default settings.", aside.display());
            }
        }
        Ok(cfg(map))
    }
    pub fn get(&self, key: &str) -> J {
        self.map.lck()[key].clone()
    }
    pub fn text(&self, key: &str) -> String {
        txt(&self.map.lck(), key)
    }
    pub fn on(&self, key: &str) -> bool {
        flag(&self.map.lck(), key)
    }
    pub fn int(&self, key: &str, otherwise: i64) -> i64 {
        int_of(&self.map.lck()[key]).unwrap_or(otherwise)
    }
    pub fn set(&self, key: &str, value: J) {
        self.map.lck()[key] = value;
    }
    /// Change and write.
    pub fn put(&self, key: &str, value: J) {
        self.set(key, value);
        self.save();
    }
    fn write(&self) -> std::io::Result<()> {
        // The lock is held while writing, so two changes can't mix.
        let map = self.map.lck();
        write_json_pretty(&self.path, &map)
    }
    pub fn save(&self) {
        if let Err(e) = self.write() {
            eprintln!("config.json was not saved: {e}");
        }
    }
    #[cfg(test)]
    pub fn test(value: J) -> Cfg {
        let mut map = defaults();
        for (k, v) in value.as_object().unwrap() {
            map[k] = v.clone();
        }
        let path = std::env::temp_dir().join(format!("nex-test-{}.json", hex(&random(6))));
        Cfg { map: Mutex::new(map), path }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn a_broken_file_is_kept() {
        let dir = std::env::temp_dir().join(format!("nex-cfg-{}", hex(&random(6))));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("config.json");
        std::fs::write(&path, "{\"token\": \"abc\",").unwrap();
        let cfg = Cfg::load(&path).unwrap();
        assert_ne!(cfg.text("token"), "abc");
        let kept = std::fs::read_dir(&dir).unwrap().flatten().any(|f| f.file_name().to_string_lossy().starts_with("config.broken-"));
        assert!(kept);
        std::fs::write(&path, "\u{feff}{\"token\": \"abc\", \"mine\": 1}").unwrap();
        let cfg = Cfg::load(&path).unwrap();
        assert_eq!(cfg.text("token"), "abc");
        cfg.put("port", json!(9));
        let back = read_json(&path).unwrap();
        assert_eq!((back["mine"].as_i64(), back["port"].as_i64()), (Some(1), Some(9)));
        std::fs::remove_dir_all(dir).unwrap();
    }
}
