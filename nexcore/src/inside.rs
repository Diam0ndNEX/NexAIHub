//! A look inside the laptop: battery, hardware, what went wrong, programs,
//! Windows services, what starts by itself, and the network. Windows is asked
//! through PowerShell, which takes a second or two, so answers are kept for a
//! while. Values from the phone go in as environment variables, never as part
//! of a script.

use crate::laptop;
use crate::os;
use crate::util::*;
use regex::Regex;
use serde_json::json;
use std::collections::HashMap;
use std::io::{Read, Write};
use std::process::Command;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};

type Res<T> = Result<T, String>;

/// Runs a script whose last line is JSON.
fn ask(script: &str, values: &[(&str, &str)], limit: f64) -> Res<J> {
    let mut cmd = Command::new("powershell");
    cmd.args(["-NoProfile", "-NonInteractive", "-Command"]).arg(format!("{PS_UTF8}$ProgressPreference='SilentlyContinue'; $ErrorActionPreference='SilentlyContinue'; $WarningPreference='SilentlyContinue'; function T($d) {{ if ($d) {{ ([DateTimeOffset]$d).ToUnixTimeSeconds() }} }}; {script}"));
    for (k, v) in values {
        cmd.env(k, v);
    }
    match capture(&mut cmd, limit).map_err(|e| format!("PowerShell did not start: {e}"))? {
        (None, _) => Err("Windows took too long to answer.".into()),
        (_, text) => {
            let line = text.lines().rev().map(str::trim).find(|l| l.starts_with('{')).ok_or_else(|| format!("Windows gave no answer. {}", cut(text.trim(), 200)))?;
            parse_json(line.as_bytes()).map_err(|_| "Windows' answer could not be read.".into())
        }
    }
}
/// PowerShell turns a list of one into the one.
fn all(v: &J) -> Vec<J> {
    match v {
        J::Array(a) => a.clone(),
        J::Null => vec![],
        one => vec![one.clone()],
    }
}

pub struct Inside {
    fake: bool,
    known: Mutex<HashMap<String, (Instant, J)>>,
    asking: Mutex<HashMap<String, Arc<Mutex<()>>>>,
}
impl Inside {
    pub fn new(fake: bool) -> Inside {
        // On Windows the test bridge shows the real thing.
        Inside { fake: fake && !os::WINDOWS, known: Default::default(), asking: Default::default() }
    }
    /// The last answer while it is younger than `seconds`; two phones that ask
    /// at the same time ask Windows once.
    fn keep(&self, key: &str, seconds: u64, fresh: bool, f: impl FnOnce() -> Res<J>) -> Res<J> {
        let old = |most: u64| self.known.lck().get(key).filter(|k| k.0.elapsed().as_secs() < most).map(|k| k.1.clone());
        if let Some(v) = (!fresh).then(|| old(seconds)).flatten() {
            return Ok(v);
        }
        let one = self.asking.lck().entry(key.into()).or_default().clone();
        let _one = one.lck();
        if let Some(v) = old(if fresh { 3 } else { seconds }) {
            return Ok(v);
        }
        let v = f()?;
        self.known.lck().insert(key.into(), (Instant::now(), v.clone()));
        Ok(v)
    }
    fn forget(&self, key: &str) {
        self.known.lck().remove(key);
    }
    pub fn get(&self, what: &str, days: i64, fresh: bool) -> Option<Res<J>> {
        let (seconds, key): (u64, String) = match what {
            "battery" => (20, what.into()),
            "about" | "programs" => (600, what.into()),
            "updates" => (1800, what.into()),
            "problems" => (120, format!("problems {days}")),
            "services" | "startup" | "network" => (15, what.into()),
            "apps" => (600, what.into()),
            "display" => (3, what.into()),
            _ => return None,
        };
        if self.fake {
            return Some(Ok(example(what)));
        }
        if !os::WINDOWS {
            return Some(Err("This works on Windows only.".into()));
        }
        Some(self.keep(&key, seconds, fresh, || match what {
            "battery" => battery(),
            "about" => about(),
            "programs" => programs(),
            "updates" => updates(),
            "problems" => problems(days),
            "services" => services(),
            "startup" => startup(),
            "apps" => apps(),
            "display" => display(),
            _ => network(),
        }))
    }

    pub fn service(&self, name: &str, action: &str) -> Res<J> {
        let verb = match action {
            "start" => "Start-Service -Name $env:NEX_NAME",
            "stop" => "Stop-Service -Name $env:NEX_NAME -Force",
            "restart" => "Restart-Service -Name $env:NEX_NAME -Force",
            _ => return Err("action must be start, stop or restart".into()),
        };
        if name.is_empty() || name.len() > 256 || name.contains(['*', '?', '[', ']']) {
            return Err("That is not the name of a service.".into());
        }
        if self.fake {
            return Ok(json!({"ok": true, "message": "Done"}));
        }
        self.try_it(verb, &[("NEX_NAME", name)], "services")
    }
    /// The same switch as in the Task Manager, tab "Startup apps".
    pub fn start_by_itself(&self, place: &str, name: &str, on: bool) -> Res<J> {
        let Some(key) = STARTUP.iter().find(|s| s.0 == place).map(|s| s.2) else { return Err("unknown place".into()) };
        if name.is_empty() {
            return Err("name is required".into());
        }
        if self.fake {
            return Ok(json!({"ok": true, "message": "Done"}));
        }
        self.try_it("if (-not (Test-Path $env:NEX_KEY)) { New-Item -Path $env:NEX_KEY -Force | Out-Null }; \
            if ($env:NEX_ON -eq '1') { $b = [byte[]](2,0,0,0,0,0,0,0,0,0,0,0) } else { $b = [byte[]](3,0,0,0) + [BitConverter]::GetBytes([DateTime]::UtcNow.ToFileTimeUtc()) }; \
            New-ItemProperty -LiteralPath $env:NEX_KEY -Name $env:NEX_NAME -PropertyType Binary -Value ([byte[]]$b) -Force | Out-Null",
            &[("NEX_KEY", key), ("NEX_NAME", name), ("NEX_ON", if on { "1" } else { "0" })], "startup")
    }
    fn try_it(&self, what: &str, values: &[(&str, &str)], changes: &str) -> Res<J> {
        let script = format!("$ErrorActionPreference='Stop'; try {{ {what}; @{{ok=$true; message='Done'}} | ConvertTo-Json -Compress }} catch {{ @{{ok=$false; message=$_.Exception.Message}} | ConvertTo-Json -Compress }}");
        let mut r = ask(&script, values, 60.0)?;
        self.forget(changes);
        if r["ok"] != true {
            let text = txt(&r, "message");
            // In every language of Windows the same way out.
            r["message"] = json!(format!("Windows refused. Most of these need administrator rights, which NexCore does not have.\n{}", cut(text.trim(), 300)));
        }
        Ok(r)
    }
    /// Starts what the Start menu has, like a click there.
    pub fn launch(&self, id: &str) -> Res<J> {
        let known = self.get("apps", 1, false).ok_or("no apps")??;
        let Some(app) = list(&known, "apps").iter().find(|a| a["id"] == id).filter(|_| !id.is_empty()) else { return Err("This program is no longer in the Start menu.".into()) };
        if !self.fake {
            if !os::has_desktop() {
                return Err("The bridge was started before login, so it can't open windows. Log in, then restart it from Start Everything.bat.".into());
            }
            let r = self.try_it("Start-Process -FilePath ('shell:AppsFolder\\' + $env:NEX_ID)", &[("NEX_ID", id)], "")?;
            if r["ok"] != true {
                return Ok(r);
            }
        }
        Ok(json!({"ok": true, "message": format!("{} starts on the laptop", txt(app, "name"))}))
    }
    pub fn set_display(&self, body: &J) -> Res<J> {
        if let Some(mode) = body["mode"].as_str() {
            if !self.fake {
                crate::windows::set_mode(mode)?;
            }
        }
        if let Some(b) = body["brightness"].as_i64() {
            let level = b.clamp(0, 100).to_string();
            if !self.fake {
                let r = self.try_it("$m=@(Get-CimInstance -Namespace root/WMI WmiMonitorBrightnessMethods); if (-not $m.Count) { throw 'This screen has no brightness that Windows can change.' }; \
                    foreach ($x in $m) { Invoke-CimMethod -InputObject $x -MethodName WmiSetBrightness -Arguments @{Timeout=[uint32]0; Brightness=[byte]$env:NEX_LEVEL} | Out-Null }", &[("NEX_LEVEL", &level)], "display")?;
                if r["ok"] != true {
                    return Ok(r);
                }
            }
        }
        self.forget("display");
        Ok(json!({"ok": true, "message": "Done"}))
    }
    /// Which program listens on which port.
    pub fn ports(&self) -> J {
        let found = os::listeners();
        let names: HashMap<u32, String> = os::processes().by_name.into_iter().flat_map(|(n, pids)| pids.into_iter().map(move |p| (p, n.clone()))).collect();
        let mut rows: Vec<(u16, u32)> = found.into_iter().collect();
        rows.sort();
        json!({"ports": rows.iter().map(|(port, pid)| json!({"port": port, "pid": pid, "name": names.get(pid).map(|n| n.trim_end_matches(".exe")), "what": known_port(*port)})).collect::<Vec<J>>()})
    }
    /// Down and up, each for some seconds.
    pub fn speed(&self) -> Res<J> {
        if self.fake {
            return Ok(json!({"down_bps": 31_250_000, "up_bps": 5_000_000, "ping_ms": 9.0, "used_mb": 120}));
        }
        let ping = ping().ok_or("There is no internet connection.")?;
        let agent = ureq::AgentBuilder::new().timeout_connect(Duration::from_secs(8)).timeout_read(Duration::from_secs(10)).timeout_write(Duration::from_secs(10)).build();
        let mut used = 0u64;
        let began = Instant::now();
        let mut first = None;
        let (mut counted, mut block) = (0u64, vec![0u8; 256 << 10]);
        'down: while began.elapsed().as_secs_f64() < 7.0 && used < 250_000_000 {
            let r = agent.get("https://speed.cloudflare.com/__down?bytes=50000000").call().map_err(|_| "The test server did not answer.")?;
            let mut from = r.into_reader();
            loop {
                let n = from.read(&mut block).map_err(|_| "The connection broke off.")?;
                if n == 0 {
                    break;
                }
                used += n as u64;
                // A connection needs a second to get going.
                match first {
                    None if began.elapsed().as_secs_f64() > 1.0 => first = Some(Instant::now()),
                    Some(_) => counted += n as u64,
                    _ => {}
                }
                if began.elapsed().as_secs_f64() > 7.0 || used > 250_000_000 {
                    break 'down;
                }
            }
        }
        let down = first.map(|f| counted as f64 / f.elapsed().as_secs_f64().max(0.001)).filter(|d| *d > 0.0).unwrap_or(used as f64 / began.elapsed().as_secs_f64());
        let data = random(1 << 20);
        let (began, mut sent) = (Instant::now(), 0u64);
        while began.elapsed().as_secs_f64() < 5.0 && sent < 60_000_000 {
            agent.post("https://speed.cloudflare.com/__up").set("Content-Type", "application/octet-stream").send_bytes(&data).map_err(|_| "Sending did not work.")?;
            sent += data.len() as u64;
        }
        let up = sent as f64 / began.elapsed().as_secs_f64().max(0.001);
        Ok(json!({"down_bps": down.round(), "up_bps": up.round(), "ping_ms": ping, "used_mb": (used + sent) / 1_000_000}))
    }
}
/// Milliseconds to the nearest server of Cloudflare and back.
fn ping() -> Option<f64> {
    let to = std::net::SocketAddr::from(([1, 1, 1, 1], 443));
    (0..4).filter_map(|_| {
        let began = Instant::now();
        let mut s = std::net::TcpStream::connect_timeout(&to, Duration::from_secs(3)).ok()?;
        let _ = s.flush();
        Some(r1(began.elapsed().as_secs_f64() * 1000.0))
    }).min_by(f64::total_cmp)
}
fn known_port(port: u16) -> Option<&'static str> {
    Some(match port {
        22 => "SSH",
        80 | 443 => "web server",
        135 | 139 | 445 => "Windows file sharing",
        1234 => "LM Studio",
        3389 => "Remote Desktop",
        5040 | 7680 => "Windows itself",
        5432 => "PostgreSQL",
        8080 => "Basalt (the model)",
        8765 => "NexCore",
        9119 => "Hermes",
        11434 => "Ollama",
        _ => return None,
    })
}

// ----------------------------------------------------------------- battery

fn battery() -> Res<J> {
    let path = std::env::temp_dir().join(format!("nex-battery-{}.xml", hex(&random(6))));
    let _ = capture(Command::new("powercfg").args(["/batteryreport", "/xml", "/duration", "14", "/output"]).arg(&path), 40.0);
    let report = std::fs::read(&path).ok().map(|d| decode_xml(&d)).unwrap_or_default();
    let _ = std::fs::remove_file(&path);
    let live = ask("$b=Get-CimInstance -Namespace root/wmi BatteryStatus | Select-Object -First 1; \
        @{charging=$b.Charging; on_ac=$b.PowerOnline; in_mw=$b.ChargeRate; out_mw=$b.DischargeRate; left_mwh=$b.RemainingCapacity; millivolt=$b.Voltage} | ConvertTo-Json -Compress", &[], 20.0).unwrap_or(json!({}));
    let mut r = read_report(&report);
    let n = |k: &str| live[k].as_f64().filter(|v| *v > 0.0 && *v < 1e7);
    r["watts_in"] = json!(n("in_mw").map(|v| r1(v / 1000.0)));
    r["watts_out"] = json!(n("out_mw").map(|v| r1(v / 1000.0)));
    r["volt"] = json!(n("millivolt").map(|v| round(v / 1000.0, 2)));
    r["left_wh"] = json!(n("left_mwh").map(|v| r1(v / 1000.0)));
    r["on_ac"] = live["on_ac"].clone();
    r["percent"] = json!(os::battery().and_then(|b| b.percent));
    Ok(r)
}
fn decode_xml(data: &[u8]) -> String {
    if let Some(rest) = data.strip_prefix(b"\xff\xfe") {
        return String::from_utf16_lossy(&rest.chunks_exact(2).map(|c| u16::from_le_bytes([c[0], c[1]])).collect::<Vec<u16>>());
    }
    String::from_utf8_lossy(data.strip_prefix(b"\xef\xbb\xbf").unwrap_or(data)).into_owned()
}
/// What `powercfg /batteryreport /xml` says. Some values are attributes and
/// some are elements, depending on the version of Windows.
fn read_report(xml: &str) -> J {
    let Ok(doc) = roxmltree::Document::parse(xml) else { return json!({"there": false, "history": []}) };
    let value = |n: roxmltree::Node, name: &str| -> Option<String> {
        n.attribute(name).map(str::to_string).or_else(|| n.children().find(|c| c.tag_name().name() == name).and_then(|c| c.text()).map(|t| t.trim().to_string())).filter(|t| !t.is_empty())
    };
    let number = |n, name: &str| value(n, name).and_then(|t| t.parse::<f64>().ok()).filter(|v| *v > 0.0);
    let wh = |v: f64| r1(v / 1000.0);
    let Some(b) = doc.descendants().find(|n| n.tag_name().name() == "Battery") else { return json!({"there": false, "history": []}) };
    let (design, full) = (number(b, "DesignCapacity"), number(b, "FullChargeCapacity"));
    let mut history: Vec<J> = vec![];
    for e in doc.descendants().filter(|n| n.tag_name().name() == "HistoryEntry") {
        let day = value(e, "LocalStartDate").or_else(|| value(e, "StartDate")).map(|d| cut(&d, 10));
        let (Some(day), Some(full)) = (day, number(e, "FullChargeCapacity")) else { continue };
        history.push(json!({"day": day, "full_wh": wh(full)}));
    }
    json!({"there": true, "maker": value(b, "Manufacturer"), "kind": value(b, "Chemistry"), "design_wh": design.map(wh), "full_wh": full.map(wh),
           "cycles": number(b, "CycleCount"), "health_pct": design.zip(full).map(|(d, f)| r1((f / d * 100.0).min(100.0))), "history": history})
}

// ---------------------------------------------------------------- hardware

fn about() -> Res<J> {
    ask("$c=Get-CimInstance Win32_ComputerSystem; $o=Get-CimInstance Win32_OperatingSystem; $b=Get-CimInstance Win32_BIOS; $p=Get-CimInstance Win32_Processor | Select-Object -First 1; $n=Get-ItemProperty 'HKLM:\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion'; \
        @{maker=$c.Manufacturer; model=$c.Model; family=$c.SystemFamily; bios=$b.SMBIOSBIOSVersion; bios_date=(T $b.ReleaseDate); \
        cpu=$p.Name; cores=$p.NumberOfCores; threads=$p.NumberOfLogicalProcessors; \
        windows=$o.Caption; release=$n.DisplayVersion; build=($o.BuildNumber + '.' + $n.UBR); installed=(T $o.InstallDate); boot=(T $o.LastBootUpTime); \
        gpus=@(Get-CimInstance Win32_VideoController | ForEach-Object { @{name=$_.Name; driver=$_.DriverVersion; date=(T $_.DriverDate)} }); \
        memory=@(Get-CimInstance Win32_PhysicalMemory | ForEach-Object { @{bytes=[int64]$_.Capacity; mhz=$_.ConfiguredClockSpeed; maker=$_.Manufacturer; slot=$_.DeviceLocator} }); \
        disks=@(Get-PhysicalDisk | ForEach-Object { @{name=$_.FriendlyName; bytes=[int64]$_.Size; kind=[string]$_.MediaType; bus=[string]$_.BusType; health=[string]$_.HealthStatus} })} | ConvertTo-Json -Depth 4 -Compress", &[], 45.0)
        .map(|mut v| {
            for list in ["gpus", "memory", "disks"] {
                v[list] = json!(all(&v[list]));
            }
            v
        })
}

// --------------------------------------------------------- what went wrong

fn problems(days: i64) -> Res<J> {
    let days = days.clamp(1, 90).to_string();
    let v = ask("$from=(Get-Date).AddDays(-[int]$env:NEX_DAYS); \
        $s=@(Get-WinEvent -FilterHashtable @{LogName='System'; StartTime=$from; Id=41,1001,6008,7031,7034,4101,7,51,153,17,18,19,47} -MaxEvents 600); \
        $a=@(Get-WinEvent -FilterHashtable @{LogName='Application'; StartTime=$from; Id=1000,1002} -MaxEvents 400); \
        @{events=@(($s + $a) | Where-Object { $_ } | ForEach-Object { @{t=(T $_.TimeCreated); id=$_.Id; from=$_.ProviderName; p=@($_.Properties | Select-Object -First 6 | ForEach-Object { [string]$_.Value })} })} | ConvertTo-Json -Depth 4 -Compress", &[("NEX_DAYS", &days)], 60.0)?;
    Ok(json!({"problems": in_words(&all(&v["events"])), "days": days.parse::<i64>().unwrap_or(7)}))
}
/// Windows' numbers as sentences; the same again is counted, not repeated.
fn in_words(events: &[J]) -> Vec<J> {
    let sudden: Vec<f64> = events.iter().filter(|e| e["id"] == 41).filter_map(|e| e["t"].as_f64()).collect();
    let mut rows: Vec<J> = vec![];
    let mut sorted: Vec<&J> = events.iter().collect();
    sorted.sort_by(|a, b| b["t"].as_f64().unwrap_or(0.0).total_cmp(&a["t"].as_f64().unwrap_or(0.0)));
    for e in sorted {
        let t = e["t"].as_f64().unwrap_or(0.0);
        let parts: Vec<String> = all(&e["p"]).iter().map(text_of).collect();
        let p = |i: usize| parts.get(i).map(|s| s.trim()).unwrap_or("");
        let from = txt(e, "from");
        let (kind, level, title, more) = match (int_of(&e["id"]).unwrap_or(0), from.as_str()) {
            (41, _) => match p(0).parse::<u64>().unwrap_or(0) {
                0 => ("power", "bad", "The laptop went off without shutting down".to_string(), "No power, a freeze, or the power button was held.".to_string()),
                code => ("crash", "bad", format!("Blue screen {code:#x}"), reason(code).into()),
            },
            // The same thing twice: 41 says more.
            (6008, _) if sudden.iter().any(|s| (s - t).abs() < 600.0) => continue,
            (6008, _) => ("power", "bad", "The laptop went off without shutting down".into(), String::new()),
            (1001, f) if f.contains("SystemErrorReporting") || f == "BugCheck" => {
                let code = p(0).split_whitespace().next().and_then(|c| u64::from_str_radix(c.trim_start_matches("0x"), 16).ok()).unwrap_or(0);
                ("crash", "bad", format!("Blue screen {code:#x}"), reason(code).into())
            }
            (7031 | 7034, _) => ("service", "warn", format!("The Windows service \"{}\" crashed", p(0)), String::new()),
            (4101, f) if f.eq_ignore_ascii_case("display") => ("hardware", "warn", "The graphics driver stopped answering and was restarted".into(), p(0).into()),
            (7 | 51 | 153, f) if f.eq_ignore_ascii_case("disk") => ("hardware", "bad", "A drive had trouble reading or writing".into(), "If this comes more often, back up your files and check the drive.".into()),
            (17 | 18 | 19 | 47, f) if f.contains("WHEA") => {
                let fixed = e["id"] == 17 || e["id"] == 19 || e["id"] == 47;
                ("hardware", if fixed { "warn" } else { "bad" }, if fixed { "The hardware corrected an error by itself" } else { "A serious hardware error" }.into(), "Processor, memory or a PCI Express device.".into())
            }
            (1000, f) if f == "Application Error" => ("program", "warn", format!("{} crashed", p(0)), if p(3).is_empty() { String::new() } else { format!("In {}", p(3)) }),
            (1002, f) if f == "Application Hang" => ("program", "warn", format!("{} stopped answering", p(0)), String::new()),
            _ => continue,
        };
        if let Some(same) = rows.iter_mut().find(|r| r["title"] == title.as_str() && r["more"] == more.as_str()) {
            same["count"] = json!(same["count"].as_i64().unwrap_or(1) + 1);
            same["first"] = json!(t);
        } else {
            rows.push(json!({"t": t, "first": t, "count": 1, "kind": kind, "level": level, "title": title, "more": more}));
        }
    }
    // What took the whole laptop down comes first.
    rows.sort_by_key(|r| r["level"] != "bad");
    rows.truncate(200);
    rows
}
fn reason(code: u64) -> &'static str {
    match code {
        0x133 | 0x9f | 0xa | 0xd1 | 0x7e | 0x3b | 0x1e | 0xc2 | 0x139 | 0xc4 => "Usually a driver. Look for updates of Windows and of the drivers.",
        0x116 | 0x117 | 0x119 | 0x113 | 0x10e => "The graphics card or its driver.",
        0x124 => "A hardware error: processor, memory, heat or power.",
        0x1a | 0x50 | 0x4e | 0x12b => "Often faulty memory, sometimes a driver.",
        0x7a | 0x77 | 0xf4 | 0x24 | 0x7b => "Often the drive.",
        0xef => "A program Windows can't do without ended.",
        _ => "",
    }
}

// ---------------------------------------------------------------- programs

fn programs() -> Res<J> {
    let v = ask("$k='HKLM:\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\*','HKLM:\\Software\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\*','HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\*'; \
        @{programs=@(Get-ItemProperty $k | Where-Object { $_.DisplayName -and -not $_.SystemComponent -and -not $_.ParentKeyName } | ForEach-Object { @{name=[string]$_.DisplayName; version=[string]$_.DisplayVersion; maker=[string]$_.Publisher; kb=$_.EstimatedSize; date=[string]$_.InstallDate} })} | ConvertTo-Json -Depth 3 -Compress", &[], 45.0)?;
    let mut seen = std::collections::HashSet::new();
    let mut rows: Vec<J> = all(&v["programs"]).into_iter().filter(|p| seen.insert((txt(p, "name"), txt(p, "version")))).map(|p| {
        let d = txt(&p, "date");
        let day = (d.len() == 8 && d.bytes().all(|b| b.is_ascii_digit())).then(|| format!("{}-{}-{}", &d[..4], &d[4..6], &d[6..]));
        json!({"name": p["name"], "version": p["version"], "maker": p["maker"], "bytes": p["kb"].as_f64().map(|k| (k * 1024.0) as u64), "installed": day})
    }).collect();
    rows.sort_by_key(|p| txt(p, "name").to_lowercase());
    Ok(json!({"programs": rows}))
}
fn updates() -> Res<J> {
    let text = match capture(Command::new("winget").args(["upgrade", "--include-unknown", "--accept-source-agreements", "--disable-interactivity"]), 120.0) {
        Ok((Some(_), text)) => text,
        Ok((None, _)) => return Err("winget took too long.".into()),
        Err(_) => return Err("winget is not installed. It comes with \"App Installer\" from the Microsoft Store.".into()),
    };
    Ok(json!({"updates": winget_table(&text)}))
}
/// winget prints a table in the language of Windows, so the columns are found
/// by where their headings begin: name, id, version, available, source.
fn winget_table(text: &str) -> Vec<J> {
    // The turning stick it draws while loading ends with a carriage return.
    let lines: Vec<String> = text.lines().map(|l| l.rsplit('\r').find(|p| !p.trim().is_empty()).unwrap_or("").to_string()).collect();
    let mut rows = vec![];
    for (i, line) in lines.iter().enumerate() {
        if i == 0 || line.len() < 20 || !line.trim().chars().all(|c| c == '-') {
            continue;
        }
        let head: Vec<char> = lines[i - 1].chars().collect();
        let starts: Vec<usize> = (0..head.len()).filter(|k| head[*k] != ' ' && (*k == 0 || head[k - 1] == ' ')).collect();
        if starts.len() < 4 {
            continue;
        }
        for row in &lines[i + 1..] {
            let c: Vec<char> = row.chars().collect();
            let cell = |n: usize| -> String {
                let Some(from) = starts.get(n).filter(|s| **s < c.len()) else { return String::new() };
                c[*from..starts.get(n + 1).copied().unwrap_or(c.len()).min(c.len())].iter().collect::<String>().trim().to_string()
            };
            let (id, new) = (cell(1), cell(3));
            // The sentence after the table, or an id that was cut off.
            if new.is_empty() || id.is_empty() || id.contains([' ', '…']) {
                if row.trim().is_empty() || id.contains(' ') { break } else { continue }
            }
            rows.push(json!({"name": cell(0), "id": id, "version": cell(2), "available": new}));
        }
        break; // a second table lists what needs to be named explicitly
    }
    rows
}

// ------------------------------------------------- services, what starts up

fn services() -> Res<J> {
    let v = ask("@{services=@(Get-CimInstance Win32_Service | ForEach-Object { @{id=$_.Name; name=$_.DisplayName; running=($_.State -eq 'Running'); state=$_.State; start=$_.StartMode; about=$_.Description; pid=$_.ProcessId} })} | ConvertTo-Json -Depth 3 -Compress", &[], 45.0)?;
    let mut rows = all(&v["services"]);
    for r in &mut rows {
        r["about"] = json!(cut(&txt(r, "about"), 300));
        if r["pid"] == 0 {
            r["pid"] = J::Null;
        }
    }
    rows.sort_by_key(|r| txt(r, "name").to_lowercase());
    Ok(json!({"services": rows}))
}
/// (place, where the entries are, where Windows keeps the switch, in words)
const STARTUP: &[(&str, &str, &str, &str)] = &[
    ("user", r"HKCU:\Software\Microsoft\Windows\CurrentVersion\Run", r"HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run", "your account"),
    ("all", r"HKLM:\Software\Microsoft\Windows\CurrentVersion\Run", r"HKLM:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run", "everybody"),
    ("all32", r"HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run", r"HKLM:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run32", "everybody"),
    ("folder", "Startup", r"HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder", "your Startup folder"),
    ("folder_all", "CommonStartup", r"HKLM:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder", "everybody's Startup folder"),
];
fn startup() -> Res<J> {
    let places: Vec<String> = STARTUP.iter().map(|s| format!("@('{}','{}','{}')", s.0, s.1, s.2)).collect();
    let v = ask(&format!("$r=@(); foreach ($p in @({})) {{ $a=$null; $a=Get-Item -LiteralPath $p[2]; \
        if ($p[0] -like 'folder*') {{ $n=@(Get-ChildItem -LiteralPath ([Environment]::GetFolderPath($p[1])) -File | Where-Object {{ $_.Name -ne 'desktop.ini' }} | ForEach-Object {{ ,@($_.Name, $_.FullName) }}) }} \
        else {{ $k=$null; $k=Get-Item -LiteralPath $p[1]; $n=@(); if ($k) {{ $n=@($k.GetValueNames() | Where-Object {{ $_ }} | ForEach-Object {{ ,@($_, [string]$k.GetValue($_)) }}) }} }}; \
        foreach ($e in $n) {{ $b=$null; if ($a) {{ $b=$a.GetValue($e[0]) }}; $r += @{{place=$p[0]; name=$e[0]; command=$e[1]; on=(-not $b -or ($b[0] % 2) -eq 0)}} }} }}; \
        @{{items=@($r)}} | ConvertTo-Json -Depth 3 -Compress", places.join(",")), &[], 30.0)?;
    let rows: Vec<J> = all(&v["items"]).into_iter().map(|mut r| {
        r["where"] = json!(STARTUP.iter().find(|s| r["place"] == s.0).map(|s| s.3));
        r["command"] = json!(cut(&txt(&r, "command"), 400));
        r
    }).collect();
    Ok(json!({"items": rows}))
}

fn apps() -> Res<J> {
    let v = ask("@{apps=@(Get-StartApps | ForEach-Object { @{name=$_.Name; id=$_.AppID} })} | ConvertTo-Json -Depth 3 -Compress", &[], 30.0)?;
    let mut rows: Vec<J> = all(&v["apps"]).into_iter().filter(|a| !txt(a, "name").is_empty() && !txt(a, "id").is_empty()).collect();
    rows.sort_by_key(|a| txt(a, "name").to_lowercase());
    rows.dedup_by_key(|a| txt(a, "id"));
    Ok(json!({"apps": rows}))
}
fn display() -> Res<J> {
    let v = ask("$b=Get-CimInstance -Namespace root/WMI WmiMonitorBrightness | Select-Object -First 1; @{brightness=$b.CurrentBrightness} | ConvertTo-Json -Compress", &[], 15.0).unwrap_or(json!({}));
    Ok(json!({"brightness": v["brightness"].as_i64(), "mode": crate::windows::mode(), "modes": modes()}))
}
fn modes() -> Vec<J> {
    crate::windows::MODES.iter().map(|m| json!({"id": m.0, "name": m.1})).collect()
}

// ----------------------------------------------------------------- network

fn network() -> Res<J> {
    let mut v = ask("@{adapters=@(Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | ForEach-Object { $i=$_.ifIndex; @{name=$_.Name; device=$_.InterfaceDescription; bps=[int64]$_.ReceiveLinkSpeed; \
        ip=@(Get-NetIPAddress -InterfaceIndex $i -AddressFamily IPv4 | ForEach-Object { $_.IPAddress }); network=[string](Get-NetConnectionProfile -InterfaceIndex $i | Select-Object -First 1).Name} }); \
        gateway=[string](Get-NetRoute -DestinationPrefix '0.0.0.0/0' | Sort-Object RouteMetric | Select-Object -First 1).NextHop; \
        dns=@(Get-DnsClientServerAddress -AddressFamily IPv4 | ForEach-Object { $_.ServerAddresses } | Select-Object -Unique -First 4)} | ConvertTo-Json -Depth 4 -Compress", &[], 30.0)?;
    let mut adapters = all(&v["adapters"]);
    for a in &mut adapters {
        a["ip"] = json!(all(&a["ip"]));
    }
    v["adapters"] = json!(adapters);
    v["dns"] = json!(all(&v["dns"]));
    v["wifi"] = wifi(&output("netsh", &["wlan", "show", "interfaces"], 8.0));
    v["ping_ms"] = json!(ping());
    v["devices"] = json!(tailnet(&laptop::run_tailscale(&["status", "--json"]).ok().and_then(|t| parse_json(t.as_bytes()).ok()).unwrap_or(J::Null)));
    Ok(v)
}
/// netsh speaks the language of Windows, but these words are the same in all.
fn wifi(text: &str) -> J {
    static LINE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?m)^\s*(SSID|BSSID|AP BSSID|Signal|Rssi|Band)\s*:\s*(.+?)\s*$").unwrap());
    let found: HashMap<String, String> = LINE.captures_iter(text).map(|c| (c[1].to_lowercase(), c[2].to_string())).collect();
    match found.get("ssid") {
        Some(name) => json!({"name": name, "signal_pct": found.get("signal").and_then(|s| s.trim_end_matches('%').trim().parse::<i64>().ok()), "band": found.get("band")}),
        None => J::Null,
    }
}
fn tailnet(v: &J) -> Vec<J> {
    let row = |p: &J, own: bool| {
        let seen = p["LastSeen"].as_str().and_then(|t| chrono::DateTime::parse_from_rfc3339(t).ok()).map(|t| t.timestamp()).filter(|t| *t > 0);
        let name = txt(p, "DNSName").split('.').next().filter(|n| !n.is_empty()).map(str::to_string).unwrap_or_else(|| txt(p, "HostName"));
        json!({"name": name, "system": p["OS"], "ip": all(&p["TailscaleIPs"]).first(), "online": own || flag(p, "Online"), "seen": seen, "own": own,
               "direct": !txt(p, "CurAddr").is_empty()})
    };
    let mut rows: Vec<J> = (!v["Self"].is_null()).then(|| row(&v["Self"], true)).into_iter().collect();
    rows.extend(v["Peer"].as_object().into_iter().flat_map(|p| p.values()).map(|p| row(p, false)));
    rows.sort_by_key(|r| (r["own"] != true, r["online"] != true, txt(r, "name")));
    rows
}

// -------------------------------------------------- for the simulator only

fn example(what: &str) -> J {
    let t = now();
    match what {
        "battery" => json!({"there": true, "maker": "Example", "kind": "LiP", "design_wh": 80.0, "full_wh": 74.2, "cycles": 131.0, "health_pct": 92.8, "percent": 81, "on_ac": true,
            "watts_in": 38.4, "watts_out": null, "volt": 16.42, "left_wh": 60.1,
            "history": (0..20).map(|n| json!({"day": format!("2026-{:02}-{:02}", 8 + n / 5, 1 + n % 5 * 6), "full_wh": 80.0 - n as f64 * 0.3})).collect::<Vec<J>>()}),
        "about" => json!({"maker": "LENOVO", "model": "83XX", "family": "Example 15", "bios": "ABC12WW", "bios_date": t - 2e7, "cpu": "Example CPU with 8 cores", "cores": 8, "threads": 16,
            "windows": "Microsoft Windows 11 Home", "release": "25H2", "build": "26200.1", "installed": t - 3e7, "boot": t - 90000.0,
            "gpus": [{"name": "Example GPU", "driver": "1.2.3", "date": t - 5e6}], "memory": [{"bytes": 17179869184u64, "mhz": 5600, "maker": "Example", "slot": "DIMM 0"}, {"bytes": 17179869184u64, "mhz": 5600, "maker": "Example", "slot": "DIMM 1"}],
            "disks": [{"name": "Example SSD", "bytes": 1024209543168u64, "kind": "SSD", "bus": "NVMe", "health": "Healthy"}]}),
        "problems" => json!({"days": 30, "problems": in_words(&[json!({"t": t - 170000.0, "id": 41, "from": "Microsoft-Windows-Kernel-Power", "p": ["0"]}), json!({"t": t - 5000.0, "id": 1000, "from": "Application Error", "p": ["example.exe", "1", "", "ntdll.dll"]}),
            json!({"t": t - 9000.0, "id": 1000, "from": "Application Error", "p": ["example.exe", "1", "", "ntdll.dll"]}), json!({"t": t - 400000.0, "id": 4101, "from": "Display", "p": ["nvlddmkm"]})])}),
        "programs" => json!({"programs": [{"name": "Example Editor", "version": "3.1", "maker": "Example", "bytes": 210000000, "installed": "2026-11-02"}, {"name": "Git", "version": "2.52", "maker": "The Git Development Community", "bytes": 330000000, "installed": null}]}),
        "updates" => json!({"updates": [{"name": "Git", "id": "Git.Git", "version": "2.52", "available": "2.53"}]}),
        "services" => json!({"services": [{"id": "Spooler", "name": "Print Spooler", "running": true, "state": "Running", "start": "Auto", "about": "Prints in the background.", "pid": 4}, {"id": "Fax", "name": "Fax", "running": false, "state": "Stopped", "start": "Manual", "about": "", "pid": null}]}),
        "apps" => json!({"apps": [{"name": "Calculator", "id": "calc"}, {"name": "Example Editor", "id": "editor"}, {"name": "Settings", "id": "settings"}]}),
        "display" => json!({"brightness": 60, "mode": "balanced", "modes": modes()}),
        "startup" => json!({"items": [{"place": "user", "name": "Example", "command": "C:\\Example\\example.exe", "on": true, "where": "your account"}, {"place": "folder", "name": "NexBridge.lnk", "command": "C:\\NexBridge.lnk", "on": true, "where": "your Startup folder"}]}),
        _ => json!({"adapters": [{"name": "Wi-Fi", "device": "Example Wi-Fi 7", "bps": 1201000000, "ip": ["192.168.0.20"], "network": "Home"}], "gateway": "192.168.0.1", "dns": ["192.168.0.1"],
            "wifi": {"name": "Home", "signal_pct": 84, "band": "5 GHz"}, "ping_ms": 8.4,
            "devices": [{"name": "laptop", "system": "windows", "ip": "100.1.1.1", "online": true, "seen": null, "own": true, "direct": false}, {"name": "iphone", "system": "iOS", "ip": "100.1.1.2", "online": true, "seen": null, "own": false, "direct": true},
                {"name": "ipad", "system": "iOS", "ip": "100.1.1.3", "online": false, "seen": t as i64 - 90000, "own": false, "direct": false}]}),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn battery_report() {
        let xml = r#"<?xml version="1.0"?><BatteryReport xmlns="http://schemas.microsoft.com/battery/2012"><Batteries><Battery><Id>L</Id><Manufacturer>SMP</Manufacturer><Chemistry>LiP</Chemistry>
            <DesignCapacity>80000</DesignCapacity><FullChargeCapacity>72000</FullChargeCapacity><CycleCount>120</CycleCount></Battery></Batteries>
            <History><HistoryEntry StartDate="2026-12-01T00:00:00Z" FullChargeCapacity="73000" DesignCapacity="80000"/><HistoryEntry StartDate="2026-12-08T00:00:00Z" FullChargeCapacity="0"/></History></BatteryReport>"#;
        let b = read_report(xml);
        assert_eq!((b["health_pct"].as_f64(), b["cycles"].as_f64(), b["full_wh"].as_f64()), (Some(90.0), Some(120.0), Some(72.0)), "{b}");
        assert_eq!(b["history"], json!([{"day": "2026-12-01", "full_wh": 73.0}]));
        assert_eq!(read_report("<BatteryReport/>")["there"], false);
        assert_eq!(read_report("nonsense")["there"], false);
    }
    #[test]
    fn what_windows_noted() {
        let e = |t: f64, id: i64, from: &str, p: J| json!({"t": t, "id": id, "from": from, "p": p});
        let w = in_words(&[e(100.0, 41, "Microsoft-Windows-Kernel-Power", json!(["0", "x"])), e(110.0, 6008, "EventLog", json!([])), e(5000.0, 6008, "EventLog", json!([])),
            e(200.0, 41, "Microsoft-Windows-Kernel-Power", json!(["307"])), e(300.0, 1000, "Application Error", json!(["a.exe", "", "", "b.dll"])), e(400.0, 1000, "Application Error", json!(["a.exe", "", "", "b.dll"])),
            e(500.0, 7, "disk", json!("x")), e(500.0, 7, "Something else", json!([])), e(600.0, 1001, "Windows Error Reporting", json!([]))]);
        let titles: Vec<(String, i64)> = w.iter().map(|r| (txt(r, "title"), r["count"].as_i64().unwrap())).collect();
        assert_eq!(titles, [("The laptop went off without shutting down".into(), 1), ("A drive had trouble reading or writing".into(), 1), ("Blue screen 0x133".into(), 1),
            ("The laptop went off without shutting down".into(), 1), ("a.exe crashed".into(), 2)], "{w:?}");
        assert!(txt(&w[2], "more").contains("driver"));
    }
    #[test]
    fn updates_of_winget() {
        let text = "\r   - \r   \\ \r                                        \rName              ID                 Version  Verfügbar Quelle\n\
                    ---------------------------------------------------------------\n\
                    Git               Git.Git            2.52.0   2.53.0    winget\n\
                    Größe für alles   Some.Tool          < 1.0    1.1       winget\n\
                    Cut off           Microsoft.VisualS… 1.0      1.1       winget\n\
                    3 Aktualisierungen verfügbar.\n";
        let u = winget_table(text);
        assert_eq!(u.iter().map(|r| (txt(r, "name"), txt(r, "id"), txt(r, "available"))).collect::<Vec<_>>(),
            [("Git".into(), "Git.Git".into(), "2.53.0".into()), ("Größe für alles".into(), "Some.Tool".to_string(), "1.1".to_string())], "{u:?}");
        assert!(winget_table("Es wurde kein installiertes Paket gefunden.").is_empty());
    }
    #[test]
    fn networks() {
        assert_eq!(wifi("    Name                   : WLAN\n    SSID                   : Mein Netz\n    AP BSSID               : aa:bb\n    Signal                 : 84% \n"), json!({"name": "Mein Netz", "signal_pct": 84, "band": null}));
        assert!(wifi("nothing").is_null());
        let t = tailnet(&json!({"Self": {"DNSName": "legion.x.ts.net.", "OS": "windows"}, "Peer": {"a": {"HostName": "off", "Online": false, "LastSeen": "2026-12-31T00:00:00Z"}, "b": {"DNSName": "phone.x.", "Online": true, "TailscaleIPs": ["100.1.1.2"]}}}));
        assert_eq!(t.iter().map(|d| txt(d, "name")).collect::<Vec<_>>(), ["legion", "phone", "off"]);
        assert_eq!(t[2]["seen"], 1798675200);
    }
    #[test]
    fn examples_have_everything() {
        let i = Inside::new(true);
        if !os::WINDOWS {
            for what in ["battery", "about", "problems", "programs", "updates", "services", "startup", "network", "apps", "display"] {
                assert!(i.get(what, 7, false).unwrap().unwrap().is_object());
            }
        }
        assert!(i.get("x", 7, false).is_none());
        assert!(i.service("a*", "stop").is_err() && i.service("a", "delete").is_err() && i.start_by_itself("x", "a", true).is_err());
    }
    /// Shown by CI: what a real Windows answers.
    #[cfg(windows)]
    #[test]
    fn inside_of_this_windows() {
        let i = Inside::new(false);
        for what in ["battery", "about", "problems", "programs", "services", "startup", "network", "apps", "display"] {
            let r = i.get(what, 30, false).unwrap();
            println!("INSIDE {what}: {}", cut(&format!("{r:?}"), 900));
            assert!(r.is_ok(), "{what}: {r:?}");
        }
        println!("INSIDE updates: {}", cut(&format!("{:?}", i.get("updates", 1, false)), 600));
        println!("INSIDE ports: {}", cut(&i.ports().to_string(), 600));
        let programs = i.get("programs", 1, false).unwrap().unwrap();
        assert!(list(&programs, "programs").len() > 5);
        // The switch of one entry, there and back.
        let on = |i: &Inside| i.get("startup", 1, true).unwrap().unwrap();
        println!("INSIDE switch: {:?}", i.start_by_itself("user", "nexcore test", false));
        let _ = on(&i);
        println!("INSIDE spooler: {:?}", i.service("Spooler", "restart"));
        assert_eq!(i.service("no such service", "stop").unwrap()["ok"], false);
    }
}
