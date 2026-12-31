//! A real console for a program: ConPTY on Windows, a pty elsewhere. The
//! program believes it runs in a window, so colours, progress bars, questions
//! and full-screen tools work as they do at the laptop.

use std::collections::BTreeMap;
use std::fs::File;
use std::io;

pub struct Start<'a> {
    /// The whole line on Windows; elsewhere it is split at spaces.
    pub line: &'a str,
    pub cwd: Option<&'a str>,
    pub env: &'a [(String, String)],
    pub cols: u16,
    pub rows: u16,
}
fn environment(more: &[(String, String)]) -> BTreeMap<String, String> {
    // What the guard tells the bridge is nobody else's business, and a parent
    // that is not a terminal must not switch the colours off.
    let mut all: BTreeMap<String, String> = std::env::vars().filter(|(k, _)| !k.starts_with("NEX_") && !matches!(k.as_str(), "NO_COLOR" | "CI" | "PYTHONUNBUFFERED")).collect();
    all.insert("TERM".into(), "xterm-256color".into());
    all.insert("COLORTERM".into(), "truecolor".into());
    all.insert("TERM_PROGRAM".into(), "NexCore".into());
    all.insert("TERM_PROGRAM_VERSION".into(), crate::util::VERSION.into());
    for (k, v) in more {
        all.insert(k.clone(), v.clone());
    }
    all
}
pub use imp::Pty;

#[cfg(unix)]
mod imp {
    use super::*;
    use std::os::fd::{AsRawFd, FromRawFd};
    use std::os::unix::process::CommandExt;
    use std::process::{Child, Command};
    use std::sync::Mutex;

    pub struct Pty {
        main: File,
        child: Mutex<Child>,
        pub pid: u32,
    }
    impl Pty {
        /// The console and what comes out of it.
        pub fn open(s: &Start) -> io::Result<(Pty, File)> {
            let size = libc::winsize { ws_row: s.rows, ws_col: s.cols, ws_xpixel: 0, ws_ypixel: 0 };
            let (mut main, mut side) = (0, 0);
            #[allow(clippy::unnecessary_mut_passed)]
            if unsafe { libc::openpty(&mut main, &mut side, std::ptr::null_mut(), std::ptr::null_mut(), &size as *const _ as *mut _) } != 0 {
                return Err(io::Error::last_os_error());
            }
            let (main, side) = unsafe { (File::from_raw_fd(main), File::from_raw_fd(side)) };
            unsafe { libc::fcntl(main.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC) };
            let mut words = s.line.split_whitespace();
            let mut cmd = Command::new(words.next().unwrap_or("/bin/sh"));
            cmd.args(words).env_clear().envs(environment(s.env)).stdin(side.try_clone()?).stdout(side.try_clone()?).stderr(side);
            if let Some(cwd) = s.cwd {
                cmd.current_dir(cwd);
            }
            unsafe {
                cmd.pre_exec(|| {
                    libc::setsid();
                    libc::ioctl(0, libc::TIOCSCTTY as _, 0);
                    Ok(())
                });
            }
            let child = cmd.spawn()?;
            let out = main.try_clone()?;
            Ok((Pty { main, pid: child.id(), child: Mutex::new(child) }, out))
        }
        pub fn input(&self) -> io::Result<File> {
            self.main.try_clone()
        }
        pub fn resize(&self, cols: u16, rows: u16) {
            let size = libc::winsize { ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0 };
            unsafe { libc::ioctl(self.main.as_raw_fd(), libc::TIOCSWINSZ as _, &size) };
        }
        /// The exit code once the program has ended.
        pub fn ended(&self) -> Option<i32> {
            match self.child.lock().unwrap_or_else(|e| e.into_inner()).try_wait() {
                Ok(None) => None,
                Ok(Some(status)) => Some(crate::util::code_of(status)),
                Err(_) => Some(-1),
            }
        }
        /// Closes the window: everything in it ends.
        pub fn close(&self) {
            unsafe {
                libc::killpg(self.pid as i32, libc::SIGHUP);
                libc::killpg(self.pid as i32, libc::SIGKILL);
            }
        }
    }
}

#[cfg(windows)]
mod imp {
    use super::*;
    use std::os::windows::io::{AsRawHandle, FromRawHandle};
    use std::ptr::{null, null_mut};
    use std::sync::Mutex;
    use windows_sys::Win32::Foundation::*;
    use windows_sys::Win32::System::Console::*;
    use windows_sys::Win32::System::Pipes::CreatePipe;
    use windows_sys::Win32::System::Threading::*;

    fn wide(text: &str) -> Vec<u16> {
        text.encode_utf16().chain([0]).collect()
    }
    fn pipe() -> io::Result<(File, File)> {
        let (mut read, mut write): (HANDLE, HANDLE) = (null_mut(), null_mut());
        if unsafe { CreatePipe(&mut read, &mut write, null(), 0) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(unsafe { (File::from_raw_handle(read as _), File::from_raw_handle(write as _)) })
    }
    pub struct Pty {
        console: Mutex<Option<HPCON>>,
        process: File, // a handle that closes itself
        to: File,
        pub pid: u32,
    }
    unsafe impl Send for Pty {}
    unsafe impl Sync for Pty {}
    impl Pty {
        pub fn open(s: &Start) -> io::Result<(Pty, File)> {
            let (in_read, in_write) = pipe()?;
            let (out_read, out_write) = pipe()?;
            let mut console: HPCON = 0 as _;
            let size = COORD { X: s.cols as i16, Y: s.rows as i16 };
            let r = unsafe { CreatePseudoConsole(size, in_read.as_raw_handle() as _, out_write.as_raw_handle() as _, 0, &mut console) };
            if r != 0 {
                return Err(io::Error::from_raw_os_error(r));
            }
            // The console has its own copies now.
            drop((in_read, out_write));
            let started = (|| unsafe {
                let mut need = 0usize;
                InitializeProcThreadAttributeList(null_mut(), 1, 0, &mut need);
                let mut room = vec![0usize; need.div_ceil(size_of::<usize>())];
                let attributes = room.as_mut_ptr() as LPPROC_THREAD_ATTRIBUTE_LIST;
                if InitializeProcThreadAttributeList(attributes, 1, 0, &mut need) == 0
                    || UpdateProcThreadAttribute(attributes, 0, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE as usize, console as _, size_of::<HPCON>(), null_mut(), null()) == 0
                {
                    return Err(io::Error::last_os_error());
                }
                let mut info: STARTUPINFOEXW = std::mem::zeroed();
                info.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
                // Without this the program would write into the bridge's log.
                info.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
                info.lpAttributeList = attributes;
                let mut line = wide(s.line);
                let mut env: Vec<u16> = vec![];
                for (k, v) in environment(s.env) {
                    env.extend(format!("{k}={v}").encode_utf16().chain([0]));
                }
                env.push(0);
                let cwd = s.cwd.map(wide);
                let mut made: PROCESS_INFORMATION = std::mem::zeroed();
                // A parent that ignores Ctrl+C hands that down; the terminal needs it.
                SetConsoleCtrlHandler(None, 0);
                let good = CreateProcessW(null(), line.as_mut_ptr(), null(), null(), 0, EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT, env.as_ptr() as _,
                    cwd.as_ref().map_or(null(), |c| c.as_ptr()), &info as *const _ as _, &mut made);
                let error = io::Error::last_os_error();
                DeleteProcThreadAttributeList(attributes);
                if good == 0 {
                    return Err(error);
                }
                CloseHandle(made.hThread);
                Ok((File::from_raw_handle(made.hProcess as _), made.dwProcessId))
            })();
            match started {
                Ok((process, pid)) => Ok((Pty { console: Mutex::new(Some(console)), process, to: in_write, pid }, out_read)),
                Err(e) => {
                    // Nobody reads: closing waits for the reader on older Windows.
                    drop(out_read);
                    unsafe { ClosePseudoConsole(console) };
                    Err(e)
                }
            }
        }
        pub fn input(&self) -> io::Result<File> {
            self.to.try_clone()
        }
        pub fn resize(&self, cols: u16, rows: u16) {
            if let Some(c) = *self.console.lock().unwrap_or_else(|e| e.into_inner()) {
                unsafe { ResizePseudoConsole(c, COORD { X: cols as i16, Y: rows as i16 }) };
            }
        }
        pub fn ended(&self) -> Option<i32> {
            unsafe {
                let handle = self.process.as_raw_handle() as HANDLE;
                if WaitForSingleObject(handle, 0) == WAIT_TIMEOUT {
                    return None;
                }
                let mut code = 0;
                Some(if GetExitCodeProcess(handle, &mut code) == 0 { -1 } else { code as i32 })
            }
        }
        /// Closes the window: everything in it ends, and so does the output.
        pub fn close(&self) {
            let console = self.console.lock().unwrap_or_else(|e| e.into_inner()).take();
            if let Some(c) = console {
                unsafe { ClosePseudoConsole(c) };
            }
        }
    }
    impl Drop for Pty {
        fn drop(&mut self) {
            self.close();
        }
    }
}
