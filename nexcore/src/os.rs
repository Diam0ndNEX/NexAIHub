//! What only the operating system knows. On Windows everything comes straight
//! from its own functions instead of starting tasklist, netstat or PowerShell
//! each time; Linux reads /proc; macOS (tests only) asks lsof and pgrep.

use crate::util::*;
use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::path::Path;

pub const WINDOWS: bool = cfg!(windows);

#[derive(Clone, Default)]
pub struct Procs {
    pub by_name: HashMap<String, Vec<u32>>,
    pub all: HashSet<u32>,
}
#[derive(Clone, Default)]
pub struct Memory {
    pub total: u64,
    pub free: u64,
}
pub struct Battery {
    pub percent: Option<i64>,
    pub charging: bool,
    pub on_ac: Option<bool>,
    pub none: bool,
    pub seconds_left: Option<i64>,
}
/// name, pid, bytes of RAM, seconds of CPU used so far
pub struct Usage {
    pub pid: u32,
    pub name: String,
    pub ram: u64,
    pub cpu_s: f64,
    pub parent: u32,
}

/// The open, locked file; None when somebody else holds it. The system lets
/// go of it when the process ends, however it ends. Same lock as the Python
/// guard used, so the two never run side by side.
pub fn lock_file(path: &Path) -> std::io::Result<Option<File>> {
    let file = std::fs::OpenOptions::new().read(true).append(true).create(true).open(path)?;
    Ok(imp::try_lock(&file).then_some(file))
}

pub use imp::*;

#[cfg(unix)]
mod imp {
    use super::*;

    pub fn try_lock(file: &File) -> bool {
        use std::os::fd::AsRawFd;
        unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) == 0 }
    }
    #[cfg(target_os = "linux")]
    pub fn processes() -> Procs {
        let mut found = Procs::default();
        for entry in std::fs::read_dir("/proc").into_iter().flatten().flatten() {
            let Some(pid) = entry.file_name().to_str().and_then(|n| n.parse::<u32>().ok()) else { continue };
            let Ok(name) = std::fs::read_to_string(entry.path().join("comm")) else { continue };
            found.all.insert(pid);
            found.by_name.entry(name.trim().to_lowercase()).or_default().push(pid);
        }
        found
    }
    #[cfg(not(target_os = "linux"))]
    pub fn processes() -> Procs {
        let mut found = Procs::default();
        for line in output("ps", &["-axo", "pid=,comm="], 8.0).lines() {
            let Some((pid, name)) = line.trim().split_once(' ') else { continue };
            let Ok(pid) = pid.parse() else { continue };
            let name = name.trim().rsplit('/').next().unwrap_or("").to_lowercase();
            found.all.insert(pid);
            found.by_name.entry(name).or_default().push(pid);
        }
        found
    }
    #[cfg(target_os = "linux")]
    pub fn listeners() -> HashMap<u16, u32> {
        // port -> inode from the socket tables, inode -> pid from /proc/*/fd
        let mut inodes: HashMap<String, u16> = HashMap::new();
        for table in ["/proc/net/tcp", "/proc/net/tcp6"] {
            for line in std::fs::read_to_string(table).unwrap_or_default().lines().skip(1) {
                let parts: Vec<&str> = line.split_whitespace().collect();
                if parts.len() > 9 && parts[3] == "0A" {
                    if let Some(port) = parts[1].rsplit(':').next().and_then(|p| u16::from_str_radix(p, 16).ok()) {
                        inodes.insert(format!("socket:[{}]", parts[9]), port);
                    }
                }
            }
        }
        let mut found = HashMap::new();
        for entry in std::fs::read_dir("/proc").into_iter().flatten().flatten() {
            let Some(pid) = entry.file_name().to_str().and_then(|n| n.parse::<u32>().ok()) else { continue };
            for fd in std::fs::read_dir(entry.path().join("fd")).into_iter().flatten().flatten() {
                if let Ok(target) = std::fs::read_link(fd.path()) {
                    if let Some(port) = target.to_str().and_then(|t| inodes.get(t)) {
                        let slot = found.entry(*port).or_insert(pid);
                        *slot = (*slot).min(pid);
                    }
                }
            }
        }
        found
    }
    #[cfg(not(target_os = "linux"))]
    pub fn listeners() -> HashMap<u16, u32> {
        let mut found = HashMap::new();
        let mut pid = 0;
        for line in output("lsof", &["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpn"], 8.0).lines() {
            if let Some(p) = line.strip_prefix('p') {
                pid = p.parse().unwrap_or(0);
            } else if let Some(port) = line.strip_prefix('n').and_then(|n| n.rsplit(':').next()).and_then(|p| p.parse().ok()) {
                found.entry(port).or_insert(pid);
            }
        }
        found
    }
    pub fn owner_of(_port: u16) -> Option<u32> {
        None
    }
    /// program -> the one that started it
    pub fn parents() -> HashMap<u32, u32> {
        let ppid = |pid: u32| -> Option<u32> {
            let stat = std::fs::read(format!("/proc/{pid}/stat")).ok()?;
            String::from_utf8_lossy(&stat).rsplit_once(')')?.1.split_whitespace().nth(1)?.parse().ok()
        };
        processes().all.into_iter().filter_map(|p| Some((p, ppid(p)?))).collect()
    }
    pub fn alive(pid: u32) -> bool {
        unsafe {
            // Our own dead child counts as alive until it is collected.
            let mut status = 0;
            libc::waitpid(pid as i32, &mut status, libc::WNOHANG);
            libc::kill(pid as i32, 0) == 0
        }
    }
    pub fn started(pid: u32) -> Option<f64> {
        let stat = std::fs::read(format!("/proc/{pid}/stat")).ok()?;
        let text = String::from_utf8_lossy(&stat).into_owned();
        let ticks: f64 = text.rsplit_once(')')?.1.split_whitespace().nth(19)?.parse().ok()?;
        let boot: f64 = std::fs::read_to_string("/proc/stat").ok()?.lines().find_map(|l| l.strip_prefix("btime "))?.trim().parse().ok()?;
        Some(boot + ticks / unsafe { libc::sysconf(libc::_SC_CLK_TCK) } as f64)
    }
    pub fn end_nicely(pid: u32) {
        unsafe { libc::kill(pid as i32, libc::SIGTERM) };
    }
    pub fn end_now(pid: u32) {
        unsafe { libc::kill(pid as i32, libc::SIGKILL) };
    }
    /// Only this process, not what it started.
    pub fn end_one(pid: u32) {
        end_now(pid);
    }
    /// RAM of this program in bytes.
    pub fn own_memory() -> Option<u64> {
        let pages: u64 = std::fs::read_to_string("/proc/self/statm").ok()?.split(' ').nth(1)?.parse().ok()?;
        Some(pages * unsafe { libc::sysconf(libc::_SC_PAGESIZE) } as u64)
    }
    pub fn uptime() -> Option<f64> {
        std::fs::read_to_string("/proc/uptime").ok()?.split_whitespace().next()?.parse().ok().map(r1)
    }
    pub fn disk(path: &Path) -> Option<(u64, u64)> {
        use std::os::unix::ffi::OsStrExt;
        let path = std::ffi::CString::new(path.as_os_str().as_bytes()).ok()?;
        let mut s: libc::statvfs = unsafe { std::mem::zeroed() };
        if unsafe { libc::statvfs(path.as_ptr(), &mut s) } != 0 {
            return None;
        }
        #[allow(clippy::unnecessary_cast)]
        Some((s.f_bavail as u64 * s.f_frsize as u64, s.f_blocks as u64 * s.f_frsize as u64))
    }
    pub fn drives() -> J {
        let (free, total) = disk(Path::new("/")).unwrap_or((0, 0));
        serde_json::json!([{"path": "/", "name": "Disk", "kind": "fixed", "free": free, "total": total}])
    }
    pub fn exchange(new: &Path, old: &Path) -> std::io::Result<()> {
        let _ = std::fs::set_permissions(new, std::fs::metadata(old)?.permissions());
        std::fs::rename(new, old)
    }
    pub fn open_with_default(_path: &Path) -> Result<(), String> {
        Err("this works on Windows only".into())
    }
    pub fn bin_takes(_path: &Path, _size: u64) -> bool {
        true
    }
    /// Only for the tests: into a folder of its own.
    pub fn recycle(path: &Path) -> Result<(), String> {
        let bin = std::env::temp_dir().join("nexcore-bin").join(hex(&random(6)));
        std::fs::create_dir_all(&bin).map_err(|e| e.to_string())?;
        std::fs::rename(path, bin.join(path.file_name().unwrap_or_default())).map_err(|e| e.to_string())
    }
    pub fn network() -> Option<(u64, u64)> {
        let mut sum = (0, 0);
        for line in std::fs::read_to_string("/proc/net/dev").ok()?.lines().skip(2) {
            let (name, numbers) = line.split_once(':')?;
            if name.trim() != "lo" {
                let n: Vec<u64> = numbers.split_whitespace().filter_map(|x| x.parse().ok()).collect();
                sum = (sum.0 + n.first()?, sum.1 + n.get(8)?);
            }
        }
        Some(sum)
    }
    /// The numbers below only exist on the laptop itself.
    pub fn cpu_times() -> Option<(u64, u64)> {
        None
    }
    pub fn memory() -> Option<Memory> {
        None
    }
    pub fn battery() -> Option<Battery> {
        None
    }
    pub fn usage() -> Vec<Usage> {
        vec![]
    }
    pub fn command_line(_pid: u32) -> Option<String> {
        None
    }
    pub fn has_desktop() -> bool {
        false
    }
    pub fn stay_awake(_on: bool) {}
    pub fn suspend() -> bool {
        false
    }
    pub fn lock_screen() -> bool {
        false
    }
    pub fn message(_title: &str, _text: &str) {}
    pub fn screen_off() {}
    pub fn screen_is_on() -> Option<bool> {
        None
    }
    pub fn screen_on(_keys: bool) {}
    pub fn session_locked() -> Option<bool> {
        None
    }
    pub fn keep_screen_on() {}
    pub fn press(_key: u8, _times: u32) {}
    pub fn beep(_tone: u32, _ms: u32) {}
    pub fn clipboard() -> Option<String> {
        None
    }
    pub fn set_clipboard(_text: &str) -> bool {
        false
    }
    pub struct Counter;
    impl Counter {
        pub fn new(_paths: &'static [&'static str]) -> Counter {
            Counter
        }
        pub fn read(&mut self) -> Option<f64> {
            None
        }
    }
    pub fn gpu() -> Option<J> {
        None
    }
    pub fn gpu_processes() -> Vec<(u32, u64)> {
        vec![]
    }
    pub fn keep_output_private() {}
    pub fn console_text(_data: &[u8]) -> Option<String> {
        None
    }
}

#[cfg(windows)]
mod imp {
    use super::*;
    use serde_json::json;
    use std::ffi::c_void;
    use std::mem::{size_of, zeroed};
    use std::ptr::{null, null_mut};
    use std::sync::atomic::{AtomicU32, Ordering};
    use windows_sys::core::PCSTR;
    use windows_sys::Win32::Foundation::*;
    use windows_sys::Win32::NetworkManagement::IpHelper::*;
    use windows_sys::Win32::Storage::FileSystem::*;
    use windows_sys::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED};
    use windows_sys::Win32::System::DataExchange::*;
    use windows_sys::Win32::System::Diagnostics::ToolHelp::*;
    use windows_sys::Win32::System::LibraryLoader::*;
    use windows_sys::Win32::System::Memory::*;
    use windows_sys::Win32::System::Performance::*;
    use windows_sys::Win32::System::Power::*;
    use windows_sys::Win32::System::ProcessStatus::*;
    use windows_sys::Win32::System::RemoteDesktop::*;
    use windows_sys::Win32::System::Shutdown::LockWorkStation;
    use windows_sys::Win32::System::SystemInformation::*;
    use windows_sys::Win32::System::Threading::*;
    use windows_sys::Win32::System::IO::OVERLAPPED;
    use windows_sys::Win32::System::Diagnostics::Debug::{SetThreadErrorMode, SEM_FAILCRITICALERRORS};
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{keybd_event, mouse_event};
    use windows_sys::Win32::UI::Shell::*;
    use windows_sys::Win32::UI::WindowsAndMessaging::{MessageBoxW, PostMessageW};

    fn wide(text: &str) -> Vec<u16> {
        text.encode_utf16().chain([0]).collect()
    }
    fn narrow(text: &[u16]) -> String {
        String::from_utf16_lossy(&text[..text.iter().position(|c| *c == 0).unwrap_or(text.len())])
    }
    fn time_of(t: FILETIME) -> u64 {
        ((t.dwHighDateTime as u64) << 32) | t.dwLowDateTime as u64
    }
    struct Handle(HANDLE);
    impl Drop for Handle {
        fn drop(&mut self) {
            unsafe { CloseHandle(self.0) };
        }
    }
    fn open(pid: u32, rights: u32) -> Option<Handle> {
        let h = unsafe { OpenProcess(rights, 0, pid) };
        (!h.is_null()).then_some(Handle(h))
    }

    pub fn try_lock(file: &File) -> bool {
        use std::os::windows::io::AsRawHandle;
        let mut place: OVERLAPPED = unsafe { zeroed() };
        unsafe { LockFileEx(file.as_raw_handle() as HANDLE, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &mut place) != 0 }
    }
    #[link(name = "ntdll")]
    extern "system" {
        fn NtQueryInformationProcess(process: HANDLE, what: i32, to: *mut c_void, size: u32, needed: *mut u32) -> i32;
    }
    /// How a program was started, with everything behind its name.
    pub fn command_line(pid: u32) -> Option<String> {
        const COMMAND_LINE: i32 = 60;
        let h = open(pid, PROCESS_QUERY_LIMITED_INFORMATION)?;
        // A UNICODE_STRING (length in bytes, room, pointer) and its text.
        let mut room = vec![0u64; 9000];
        let mut needed = 0;
        if unsafe { NtQueryInformationProcess(h.0, COMMAND_LINE, room.as_mut_ptr().cast(), (room.len() * 8) as u32, &mut needed) } < 0 {
            return None;
        }
        let bytes = (room[0] & 0xFFFF) as usize;
        let text = room[1] as *const u16;
        let start = room.as_ptr() as usize;
        // The pointer has to lie inside what was just filled.
        if (text as usize) < start || text as usize + bytes > start + room.len() * 8 {
            return None;
        }
        Some(String::from_utf16_lossy(unsafe { std::slice::from_raw_parts(text, bytes / 2) }))
    }
    fn each_process(mut f: impl FnMut(u32, String)) {
        each_with_parent(|pid, name, _| f(pid, name));
    }
    fn each_with_parent(mut f: impl FnMut(u32, String, u32)) {
        unsafe {
            let snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
            if snap == INVALID_HANDLE_VALUE {
                return;
            }
            let snap = Handle(snap);
            let mut entry: PROCESSENTRY32W = zeroed();
            entry.dwSize = size_of::<PROCESSENTRY32W>() as u32;
            let mut more = Process32FirstW(snap.0, &mut entry);
            while more != 0 {
                f(entry.th32ProcessID, narrow(&entry.szExeFile), entry.th32ParentProcessID);
                more = Process32NextW(snap.0, &mut entry);
            }
        }
    }
    pub fn parents() -> HashMap<u32, u32> {
        let mut found = HashMap::new();
        each_with_parent(|pid, _, parent| {
            found.insert(pid, parent);
        });
        found
    }
    pub fn processes() -> Procs {
        let mut found = Procs::default();
        each_process(|pid, name| {
            found.all.insert(pid);
            found.by_name.entry(name.to_lowercase()).or_default().push(pid);
        });
        found
    }
    pub fn listeners() -> HashMap<u16, u32> {
        ports(TCP_TABLE_OWNER_PID_LISTENER)
    }
    /// The program whose own end of a connection has this port.
    pub fn owner_of(port: u16) -> Option<u32> {
        ports(TCP_TABLE_OWNER_PID_CONNECTIONS).get(&port).copied()
    }
    fn ports(which: TCP_TABLE_CLASS) -> HashMap<u16, u32> {
        let mut found = HashMap::new();
        for family in [2u32, 23] {
            // AF_INET, AF_INET6
            let mut size = 0u32;
            let mut buffer: Vec<u64> = vec![];
            for _ in 0..5 {
                let code = unsafe {
                    let at = if buffer.is_empty() { null_mut() } else { buffer.as_mut_ptr() as *mut c_void };
                    GetExtendedTcpTable(at, &mut size, 0, family, which, 0)
                };
                if code == 0 {
                    break;
                }
                // It grew in the meantime, or this was the question how big.
                buffer = vec![0; size as usize / 8 + 64];
                size = (buffer.len() * 8) as u32;
            }
            if buffer.is_empty() {
                continue;
            }
            unsafe {
                if family == 2 {
                    let table = &*(buffer.as_ptr() as *const MIB_TCPTABLE_OWNER_PID);
                    for row in std::slice::from_raw_parts(table.table.as_ptr(), table.dwNumEntries as usize) {
                        found.entry(u16::from_be(row.dwLocalPort as u16)).or_insert(row.dwOwningPid);
                    }
                } else {
                    let table = &*(buffer.as_ptr() as *const MIB_TCP6TABLE_OWNER_PID);
                    for row in std::slice::from_raw_parts(table.table.as_ptr(), table.dwNumEntries as usize) {
                        found.entry(u16::from_be(row.dwLocalPort as u16)).or_insert(row.dwOwningPid);
                    }
                }
            }
        }
        found
    }
    pub fn alive(pid: u32) -> bool {
        match open(pid, PROCESS_QUERY_LIMITED_INFORMATION) {
            Some(h) => {
                let mut code = 0;
                unsafe { GetExitCodeProcess(h.0, &mut code) != 0 && code == STILL_ACTIVE as u32 }
            }
            // Another user's process can't be opened, but it is there.
            None => unsafe { GetLastError() == ERROR_ACCESS_DENIED },
        }
    }
    fn times(h: &Handle) -> Option<[FILETIME; 4]> {
        unsafe {
            let mut t: [FILETIME; 4] = zeroed();
            let [a, b, c, d] = &mut t;
            (GetProcessTimes(h.0, a, b, c, d) != 0).then_some(t)
        }
    }
    pub fn started(pid: u32) -> Option<f64> {
        let t = times(&open(pid, PROCESS_QUERY_LIMITED_INFORMATION)?)?;
        Some(time_of(t[0]) as f64 / 1e7 - 11_644_473_600.0)
    }
    fn taskkill(args: &[&str]) {
        let _ = capture(std::process::Command::new("taskkill").args(args), 10.0);
    }
    pub fn end_nicely(pid: u32) {
        taskkill(&["/PID", &pid.to_string(), "/T"]);
    }
    pub fn end_now(pid: u32) {
        taskkill(&["/F", "/PID", &pid.to_string(), "/T"]);
    }
    /// Only this process: Basalt and Hermes are its children and go on.
    pub fn end_one(pid: u32) {
        if let Some(h) = open(pid, PROCESS_TERMINATE) {
            unsafe { TerminateProcess(h.0, 1) };
        }
    }
    /// RAM of this program in bytes.
    pub fn own_memory() -> Option<u64> {
        let mut m: PROCESS_MEMORY_COUNTERS = unsafe { zeroed() };
        let size = size_of::<PROCESS_MEMORY_COUNTERS>() as u32;
        unsafe { (K32GetProcessMemoryInfo(GetCurrentProcess(), &mut m, size) != 0).then_some(m.WorkingSetSize as u64) }
    }
    pub fn uptime() -> Option<f64> {
        Some(r1(unsafe { GetTickCount64() } as f64 / 1000.0))
    }
    pub fn disk(path: &Path) -> Option<(u64, u64)> {
        let path = wide(&path.to_string_lossy());
        let (mut free, mut total) = (0, 0);
        unsafe { (GetDiskFreeSpaceExW(path.as_ptr(), &mut free, &mut total, null_mut()) != 0).then_some((free, total)) }
    }
    pub fn drives() -> J {
        let mut found = vec![];
        // An empty card reader must not open a window that asks for a card.
        unsafe { SetThreadErrorMode(SEM_FAILCRITICALERRORS, null_mut()) };
        let all = unsafe { GetLogicalDrives() };
        for i in 0..26u8 {
            if all & (1 << i) == 0 {
                continue;
            }
            let path = format!("{}:\\", (b'A' + i) as char);
            let root = wide(&path);
            let kind = match unsafe { GetDriveTypeW(root.as_ptr()) } {
                2 => "removable",
                3 => "fixed",
                4 => "network",
                5 => "disc",
                6 => "ram",
                _ => continue,
            };
            let Some((free, total)) = disk(Path::new(&path)) else { continue };
            let mut name = [0u16; 256];
            unsafe { GetVolumeInformationW(root.as_ptr(), name.as_mut_ptr(), 256, null_mut(), null_mut(), null_mut(), null_mut(), 0) };
            found.push(json!({"path": path, "name": narrow(&name), "kind": kind, "free": free, "total": total}));
        }
        json!(found)
    }
    /// Puts `new` in the place of `old`, which keeps its rights and dates.
    pub fn exchange(new: &Path, old: &Path) -> std::io::Result<()> {
        let (to, from) = (wide(&old.to_string_lossy()), wide(&new.to_string_lossy()));
        // 2 | 4: rights that can't be carried over are no reason to fail.
        if unsafe { ReplaceFileW(to.as_ptr(), from.as_ptr(), null(), 2 | 4, null(), null()) } != 0 {
            return Ok(());
        }
        std::fs::rename(new, old)
    }
    /// Like a double click on it.
    pub fn open_with_default(path: &Path) -> Result<(), String> {
        let path = wide(&path.to_string_lossy());
        // On a thread of its own, because some programs are started through COM.
        let code = std::thread::spawn(move || unsafe {
            CoInitializeEx(null(), COINIT_APARTMENTTHREADED as u32);
            let code = ShellExecuteW(null_mut(), null(), path.as_ptr(), null(), null(), 1) as usize;
            CoUninitialize();
            code
        }).join().unwrap_or(0);
        match code {
            33.. => Ok(()),
            31 => Err("Windows has no program for this kind of file.".into()),
            _ => Err(format!("Windows did not open it (code {code}).")),
        }
    }
    /// The Recycle Bin is only for drives of the laptop, and a file larger than
    /// the bin would be deleted for good without a word.
    pub fn bin_takes(path: &Path, size: u64) -> bool {
        let text = path.to_string_lossy();
        let Some(root) = text.get(..3).filter(|r| r.ends_with(":\\")) else { return false };
        let total = disk(Path::new(root)).map_or(0, |d| d.1);
        const GB40: u64 = 40 << 30;
        let bin = total.min(GB40) / 10 + total.saturating_sub(GB40) / 20;
        let fixed = unsafe { GetDriveTypeW(wide(root).as_ptr()) } == 3;
        fixed && size < bin && text.encode_utf16().count() < 259
    }
    pub fn recycle(path: &Path) -> Result<(), String> {
        // The list of names ends with an empty one.
        let names: Vec<u16> = path.as_os_str().to_string_lossy().encode_utf16().chain([0, 0]).collect();
        let mut what: SHFILEOPSTRUCTW = unsafe { zeroed() };
        what.wFunc = FO_DELETE;
        what.pFrom = names.as_ptr();
        what.fFlags = (FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT | FOF_NOERRORUI) as u16;
        let code = unsafe { SHFileOperationW(&mut what) };
        if code != 0 || what.fAnyOperationsAborted != 0 || path.symlink_metadata().is_ok() {
            return Err(match code {
                0x78 | 5 => "Windows does not allow it.".into(),
                0x20 | 0 => "a program has it open.".into(),
                _ => format!("Windows says code {code:#x}."),
            });
        }
        Ok(())
    }
    pub fn network() -> Option<(u64, u64)> {
        unsafe {
            let mut table: *mut MIB_IF_TABLE2 = null_mut();
            if GetIfTable2(&mut table) != 0 || table.is_null() {
                return None;
            }
            let rows = std::slice::from_raw_parts((*table).Table.as_ptr(), (*table).NumEntries as usize);
            // Up, Ethernet or Wi-Fi, and not a filter that repeats another one.
            let up: Vec<(bool, u64, u64)> = rows
                .iter()
                .map(|r| (r.InterfaceAndOperStatusFlags._bitfield, r))
                .filter(|(flags, r)| r.OperStatus == 1 && matches!(r.Type, 6 | 71) && flags & 2 == 0)
                .map(|(flags, r)| (flags & 1 != 0, r.InOctets, r.OutOctets))
                .collect();
            FreeMibTable(table as *const c_void);
            // Virtual adapters (VPN, virtual machines) send through a real one.
            let real = up.iter().any(|r| r.0);
            Some(up.iter().filter(|r| r.0 || !real).fold((0, 0), |a, r| (a.0 + r.1, a.1 + r.2)))
        }
    }
    /// (idle, everything) since the start
    pub fn cpu_times() -> Option<(u64, u64)> {
        unsafe {
            let (mut idle, mut kernel, mut user): (FILETIME, FILETIME, FILETIME) = zeroed();
            (GetSystemTimes(&mut idle, &mut kernel, &mut user) != 0).then(|| (time_of(idle), time_of(kernel) + time_of(user)))
        }
    }
    pub fn memory() -> Option<Memory> {
        unsafe {
            let mut m: MEMORYSTATUSEX = zeroed();
            m.dwLength = size_of::<MEMORYSTATUSEX>() as u32;
            (GlobalMemoryStatusEx(&mut m) != 0).then_some(Memory { total: m.ullTotalPhys, free: m.ullAvailPhys })
        }
    }
    pub fn battery() -> Option<Battery> {
        unsafe {
            let mut s: SYSTEM_POWER_STATUS = zeroed();
            if GetSystemPowerStatus(&mut s) == 0 {
                return None;
            }
            Some(Battery {
                percent: (s.BatteryLifePercent != 255).then_some(s.BatteryLifePercent as i64),
                charging: s.BatteryFlag & 8 != 0,
                on_ac: match s.ACLineStatus {
                    0 => Some(false),
                    1 => Some(true),
                    _ => None,
                },
                none: s.BatteryFlag & 0x80 != 0,
                seconds_left: (s.BatteryLifeTime != u32::MAX).then_some(s.BatteryLifeTime as i64),
            })
        }
    }
    pub fn usage() -> Vec<Usage> {
        let mut found = vec![];
        each_with_parent(|pid, name, parent| {
            let Some(h) = (pid != 0).then(|| open(pid, PROCESS_QUERY_LIMITED_INFORMATION)).flatten() else { return };
            let mut m: PROCESS_MEMORY_COUNTERS = unsafe { zeroed() };
            let size = size_of::<PROCESS_MEMORY_COUNTERS>() as u32;
            if unsafe { K32GetProcessMemoryInfo(h.0, &mut m, size) } == 0 {
                return;
            }
            let cpu_s = times(&h).map_or(0.0, |t| (time_of(t[2]) + time_of(t[3])) as f64 / 1e7);
            let name = name.strip_suffix(".exe").unwrap_or(&name).to_string();
            found.push(Usage { pid, name, ram: m.WorkingSetSize as u64, cpu_s, parent });
        });
        found
    }
    /// False in session 0 (started before login).
    pub fn has_desktop() -> bool {
        let mut session = 0;
        unsafe { ProcessIdToSessionId(GetCurrentProcessId(), &mut session) == 0 || session != 0 }
    }
    /// Belongs to the calling thread: always call it from the same one.
    pub fn stay_awake(on: bool) {
        unsafe { SetThreadExecutionState(if on { ES_CONTINUOUS | ES_SYSTEM_REQUIRED } else { ES_CONTINUOUS }) };
    }
    pub fn suspend() -> bool {
        unsafe { SetSuspendState(0, 1, 0) != 0 }
    }
    pub fn lock_screen() -> bool {
        unsafe { LockWorkStation() != 0 }
    }
    pub fn message(title: &str, text: &str) {
        let wide = |t: &str| t.encode_utf16().chain([0]).collect::<Vec<u16>>();
        unsafe { MessageBoxW(null_mut(), wide(text).as_ptr(), wide(title).as_ptr(), 0x30) };
    }
    pub fn screen_off() {
        // Broadcast, WM_SYSCOMMAND, SC_MONITORPOWER, 2 = off. Posted, so a
        // hung window can't block the bridge.
        unsafe { PostMessageW(0xFFFF as HWND, 0x0112, 0xF170, 2) };
    }
    /// 0 off, 1 on, 2 dimmed; 9 while Windows has not told yet.
    static SCREEN: AtomicU32 = AtomicU32::new(9);
    unsafe extern "system" fn screen_changed(_: *const c_void, kind: u32, setting: *const c_void) -> u32 {
        if kind == 0x8013 && !setting.is_null() {
            let s = &*(setting as *const POWERBROADCAST_SETTING);
            if s.DataLength >= 1 {
                SCREEN.store(s.Data[0] as u32, Ordering::Relaxed);
            }
        }
        0
    }
    /// Windows tells each change by itself, and how it is right away.
    pub fn screen_is_on() -> Option<bool> {
        #[repr(C)]
        struct Subscription(unsafe extern "system" fn(*const c_void, u32, *const c_void) -> u32, *mut c_void);
        // GUID_CONSOLE_DISPLAY_STATE
        const STATE: windows_sys::core::GUID = windows_sys::core::GUID::from_u128(0x6fe69556_704a_47a0_8f24_c28d936fda47);
        static ONCE: std::sync::Once = std::sync::Once::new();
        ONCE.call_once(|| {
            // For as long as the program runs.
            let s = Box::leak(Box::new(Subscription(screen_changed, null_mut())));
            let mut handle = null_mut();
            unsafe { PowerSettingRegisterNotification(&STATE, 2, s as *mut _ as HANDLE, &mut handle) };
            for _ in 0..20 {
                if SCREEN.load(Ordering::Relaxed) != 9 {
                    break;
                }
                sleep(0.01);
            }
        });
        match SCREEN.load(Ordering::Relaxed) {
            0 => Some(false),
            1 | 2 => Some(true),
            _ => None,
        }
    }
    /// Whether Windows itself says that the session is locked.
    pub fn session_locked() -> Option<bool> {
        unsafe {
            let (mut data, mut size) = (null_mut(), 0);
            if WTSQuerySessionInformationW(null_mut(), WTS_CURRENT_SESSION, WTSSessionInfoEx, &mut data, &mut size) == 0 || data.is_null() {
                return None;
            }
            let info = &*(data as *const WTSINFOEXW);
            let flags = (size as usize >= size_of::<WTSINFOEXW>() && info.Level == 1).then(|| info.Data.WTSInfoExLevel1.SessionFlags);
            WTSFreeMemory(data.cast());
            match flags {
                Some(0) => Some(true),
                Some(1) => Some(false),
                _ => None,
            }
        }
    }
    /// What wakes it is somebody at the mouse: one point there and back. A
    /// key nobody has (F15) helps where the mouse alone does not.
    pub fn screen_on(keys: bool) {
        unsafe {
            SetThreadExecutionState(ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED);
            mouse_event(1, 1, 0, 0, 0);
            mouse_event(1, -1, 0, 0, 0);
            if keys {
                PostMessageW(0xFFFF as HWND, 0x0112, 0xF170, -1);
                keybd_event(0x7E, 0, 0, 0);
                keybd_event(0x7E, 0, 2, 0);
            }
        }
    }
    /// Starts Windows' own count to "screen off" again, nothing more: when
    /// nobody calls this any longer, it goes off as always.
    pub fn keep_screen_on() {
        unsafe { SetThreadExecutionState(ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED) };
    }
    pub fn beep(tone: u32, ms: u32) {
        unsafe { windows_sys::Win32::System::Diagnostics::Debug::Beep(tone, ms) };
    }
    pub fn press(key: u8, times: u32) {
        for _ in 0..times {
            unsafe {
                keybd_event(key, 0, 1, 0);
                keybd_event(key, 0, 3, 0);
            }
            sleep(0.01);
        }
    }
    struct Clipboard;
    impl Clipboard {
        fn open() -> Option<Clipboard> {
            // Another program may have it open for a moment.
            for _ in 0..20 {
                if unsafe { OpenClipboard(null_mut()) } != 0 {
                    return Some(Clipboard);
                }
                sleep(0.025);
            }
            None
        }
    }
    impl Drop for Clipboard {
        fn drop(&mut self) {
            unsafe { CloseClipboard() };
        }
    }
    const UNICODE_TEXT: u32 = 13;
    pub fn clipboard() -> Option<String> {
        let _open = Clipboard::open()?;
        unsafe {
            let handle = GetClipboardData(UNICODE_TEXT);
            if handle.is_null() {
                return Some(String::new()); // empty, or a picture
            }
            let at = GlobalLock(handle) as *const u16;
            if at.is_null() {
                return None;
            }
            let most = GlobalSize(handle) / 2;
            let text = narrow(std::slice::from_raw_parts(at, most));
            GlobalUnlock(handle);
            Some(text)
        }
    }
    pub fn set_clipboard(text: &str) -> bool {
        let data = wide(&text.replace("\r\n", "\n").replace('\n', "\r\n"));
        let Some(_open) = Clipboard::open() else { return false };
        unsafe {
            EmptyClipboard();
            let memory = GlobalAlloc(GMEM_MOVEABLE, data.len() * 2);
            if memory.is_null() {
                return false;
            }
            let at = GlobalLock(memory) as *mut u16;
            if at.is_null() {
                GlobalFree(memory);
                return false;
            }
            std::ptr::copy_nonoverlapping(data.as_ptr(), at, data.len());
            GlobalUnlock(memory);
            // From here on the memory belongs to Windows.
            if SetClipboardData(UNICODE_TEXT, memory).is_null() {
                GlobalFree(memory);
                return false;
            }
        }
        true
    }

    /// Reads the first performance counter of a list that this Windows has.
    /// The English names work on every display language.
    pub struct Counter {
        paths: &'static [&'static str],
        open: Option<(PDH_HQUERY, PDH_HCOUNTER)>,
        retry: Option<std::time::Instant>,
    }
    unsafe impl Send for Counter {}
    impl Counter {
        pub fn new(paths: &'static [&'static str]) -> Counter {
            Counter { paths, open: None, retry: None }
        }
        fn ready(&mut self) -> Option<(PDH_HQUERY, PDH_HCOUNTER)> {
            if self.open.is_some() {
                return self.open;
            }
            if self.retry.is_some_and(|t| t.elapsed().as_secs() < 300) {
                return None;
            }
            self.retry = Some(std::time::Instant::now());
            unsafe {
                let mut query: PDH_HQUERY = zeroed();
                if PdhOpenQueryW(null(), 0, &mut query) != 0 {
                    return None;
                }
                for path in self.paths {
                    let mut counter: PDH_HCOUNTER = zeroed();
                    // Adding one that does not exist can succeed: it only
                    // counts when a first reading works.
                    if PdhAddEnglishCounterW(query, wide(path).as_ptr(), 0, &mut counter) == 0 && PdhCollectQueryData(query) == 0 {
                        self.open = Some((query, counter));
                        return self.open;
                    }
                }
                PdhCloseQuery(query);
            }
            None
        }
        pub fn read(&mut self) -> Option<f64> {
            let (query, counter) = self.ready()?;
            unsafe {
                if PdhCollectQueryData(query) != 0 {
                    return None;
                }
                let mut value: PDH_FMT_COUNTERVALUE = zeroed();
                if PdhGetFormattedCounterValue(counter, PDH_FMT_DOUBLE, null_mut(), &mut value) != 0 || value.CStatus > 1 {
                    return None;
                }
                Some(value.Anonymous.doubleValue).filter(|v| *v >= 0.0)
            }
        }
    }

    /// Graphics memory of each process, in bytes: Windows' own counter. The
    /// driver only says "[N/A]" for that on laptops.
    pub fn gpu_processes() -> Vec<(u32, u64)> {
        let mut found: HashMap<u32, u64> = HashMap::new();
        unsafe {
            let mut query: PDH_HQUERY = zeroed();
            if PdhOpenQueryW(null(), 0, &mut query) != 0 {
                return vec![];
            }
            let mut counter: PDH_HCOUNTER = zeroed();
            let path = wide(r"\GPU Process Memory(*)\Dedicated Usage");
            if PdhAddEnglishCounterW(query, path.as_ptr(), 0, &mut counter) == 0 && PdhCollectQueryData(query) == 0 {
                let (mut size, mut count) = (0u32, 0u32);
                PdhGetFormattedCounterArrayW(counter, PDH_FMT_LARGE, &mut size, &mut count, null_mut());
                let mut buffer = vec![0u64; size as usize / 8 + 1];
                let items = buffer.as_mut_ptr() as *mut PDH_FMT_COUNTERVALUE_ITEM_W;
                if size > 0 && PdhGetFormattedCounterArrayW(counter, PDH_FMT_LARGE, &mut size, &mut count, items) == 0 {
                    for item in std::slice::from_raw_parts(items, count as usize) {
                        let length = (0..260).take_while(|i| *item.szName.add(*i) != 0).count();
                        let name = String::from_utf16_lossy(std::slice::from_raw_parts(item.szName, length));
                        let pid = name.strip_prefix("pid_").and_then(|n| n.split('_').next()).and_then(|n| n.parse().ok());
                        if let (Some(pid), true) = (pid, item.FmtValue.CStatus <= 1) {
                            *found.entry(pid).or_default() += item.FmtValue.Anonymous.largeValue.max(0) as u64;
                        }
                    }
                }
            }
            PdhCloseQuery(query);
        }
        found.into_iter().collect()
    }
    pub fn console_text(data: &[u8]) -> Option<String> {
        use windows_sys::Win32::Globalization::MultiByteToWideChar;
        const CP_OEMCP: u32 = 1;
        let size = i32::try_from(data.len()).ok()?;
        unsafe {
            let count = MultiByteToWideChar(CP_OEMCP, 0, data.as_ptr(), size, null_mut(), 0);
            let mut text = vec![0u16; usize::try_from(count).ok()?];
            (MultiByteToWideChar(CP_OEMCP, 0, data.as_ptr(), size, text.as_mut_ptr(), count) > 0).then(|| String::from_utf16_lossy(&text))
        }
    }
    /// Programs started from here must not hold on to our own output: whoever
    /// reads it would wait for them to end.
    pub fn keep_output_private() {
        use windows_sys::Win32::System::Console::*;
        for which in [STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE] {
            unsafe { SetHandleInformation(GetStdHandle(which), HANDLE_FLAG_INHERIT, 0) };
        }
    }

    // NVIDIA's own library, the one nvidia-smi uses. It is part of the driver
    // and is loaded once, instead of starting nvidia-smi every two seconds.
    type Device = *mut c_void;
    struct Nvml {
        device: Device,
        name: String,
        lib: HMODULE,
    }
    unsafe impl Send for Nvml {}
    impl Nvml {
        fn call<T>(&self, name: &str) -> Option<T> {
            sym(self.lib, name)
        }
        fn load() -> Option<Nvml> {
            unsafe {
                let lib = LoadLibraryExW(wide("nvml.dll").as_ptr(), null_mut(), LOAD_LIBRARY_SEARCH_SYSTEM32);
                if lib.is_null() {
                    return None;
                }
                let init: unsafe extern "C" fn() -> i32 = sym(lib, "nvmlInit_v2")?;
                let by_index: unsafe extern "C" fn(u32, *mut Device) -> i32 = sym(lib, "nvmlDeviceGetHandleByIndex_v2")?;
                let get_name: unsafe extern "C" fn(Device, *mut u8, u32) -> i32 = sym(lib, "nvmlDeviceGetName")?;
                let mut device = null_mut();
                if init() != 0 || by_index(0, &mut device) != 0 {
                    return None;
                }
                let mut name = [0u8; 96];
                get_name(device, name.as_mut_ptr(), 96);
                let end = name.iter().position(|c| *c == 0).unwrap_or(0);
                Some(Nvml { device, name: String::from_utf8_lossy(&name[..end]).into_owned(), lib })
            }
        }
        fn number(&self, name: &str) -> Option<u32> {
            let f: unsafe extern "C" fn(Device, *mut u32) -> i32 = self.call(name)?;
            let mut value = 0;
            (unsafe { f(self.device, &mut value) } == 0).then_some(value)
        }
        fn kind(&self, name: &str, kind: u32) -> Option<u32> {
            let f: unsafe extern "C" fn(Device, u32, *mut u32) -> i32 = self.call(name)?;
            let mut value = 0;
            (unsafe { f(self.device, kind, &mut value) } == 0).then_some(value)
        }
        fn read(&self) -> Option<J> {
            const MB: f64 = 1024.0 * 1024.0;
            let memory: unsafe extern "C" fn(Device, *mut [u64; 3]) -> i32 = self.call("nvmlDeviceGetMemoryInfo")?;
            let mut m = [0u64; 3]; // total, free, used
            if unsafe { memory(self.device, &mut m) } != 0 {
                return None;
            }
            let load: unsafe extern "C" fn(Device, *mut [u32; 2]) -> i32 = self.call("nvmlDeviceGetUtilizationRates")?;
            let mut u = [0u32; 2];
            let busy = (unsafe { load(self.device, &mut u) } == 0).then_some(u[0]);
            let why: Option<unsafe extern "C" fn(Device, *mut u64) -> i32> = self.call("nvmlDeviceGetCurrentClocksThrottleReasons");
            let mut bits = 0u64;
            let bits = why.filter(|f| unsafe { f(self.device, &mut bits) } == 0).map(|_| bits);
            Some(json!({
                "name": self.name, "util_pct": busy,
                "vram_used_mb": (m[2] as f64 / MB).round(), "vram_total_mb": (m[0] as f64 / MB).round(),
                "temp_c": self.kind("nvmlDeviceGetTemperature", 0),
                "power_w": self.number("nvmlDeviceGetPowerUsage").map(|mw| round(mw as f64 / 1000.0, 2)),
                "clock_mhz": self.kind("nvmlDeviceGetClockInfo", 1),
                "slowed_by": bits.and_then(crate::sampler::slowed_by),
            }))
        }
    }
    fn sym<T>(lib: HMODULE, name: &str) -> Option<T> {
        assert_eq!(size_of::<T>(), size_of::<usize>());
        let name = format!("{name}\0");
        let found = unsafe { GetProcAddress(lib, name.as_ptr() as PCSTR) }?;
        Some(unsafe { std::mem::transmute_copy(&found) })
    }
    /// None when there is no NVIDIA library; the sampler then asks nvidia-smi.
    pub fn gpu() -> Option<J> {
        static NVML: std::sync::Mutex<Option<Option<Nvml>>> = std::sync::Mutex::new(None);
        let mut nvml = NVML.lck();
        nvml.get_or_insert_with(Nvml::load).as_ref()?.read()
    }
}
