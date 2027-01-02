//! The open windows of the laptop: see them, switch to them, close them. And
//! Windows' power mode, which has no command of its own.

use crate::util::*;
use serde_json::json;

#[derive(Debug, Clone, PartialEq)]
pub struct Window {
    pub id: u64,
    pub title: String,
    pub pid: u32,
    pub small: bool,
    pub front: bool,
}
pub fn public(fake: bool) -> J {
    let all = if fake { examples() } else { imp::all() };
    let names = if fake { Default::default() } else { crate::os::processes().by_name };
    let name = |pid: u32| names.iter().find(|(_, pids)| pids.contains(&pid)).map(|(n, _)| n.trim_end_matches(".exe").to_string());
    json!({"windows": all.iter().map(|w| json!({"id": w.id.to_string(), "title": cut(&w.title, 200), "program": name(w.pid), "pid": w.pid, "small": w.small, "front": w.front})).collect::<Vec<J>>()})
}
fn examples() -> Vec<Window> {
    vec![Window { id: 11, title: "Example, an open window".into(), pid: 1, small: false, front: true }, Window { id: 12, title: "Notes.txt - Editor".into(), pid: 2, small: true, front: false }]
}
pub fn act(id: &str, action: &str, fake: bool) -> Result<J, String> {
    if !matches!(action, "front" | "small" | "large" | "close") {
        return Err("action must be front, small, large or close".into());
    }
    let id: u64 = id.parse().map_err(|_| "id is required")?;
    // Only what is in the list: the number of a closed window can belong to
    // anything by now.
    let all = if fake { examples() } else { imp::all() };
    let w = all.iter().find(|w| w.id == id).ok_or("This window is closed already.")?;
    if !fake {
        imp::act(w, action)?;
    }
    Ok(json!({"ok": true, "message": match action { "close" => "Asked it to close. If something is not saved, it asks on the laptop.", "small" => "Minimised", "large" => "Maximised", _ => "In front now" }}))
}

/// (id, name, Windows' number for it)
pub const MODES: &[(&str, &str, u128)] = &[
    ("saver", "Best battery life", 0x961cc777_2547_4f9d_8174_7d86181b8a7a),
    ("balanced", "Balanced", 0),
    ("fast", "Best performance", 0xded574b5_45a0_4f42_8737_46345c09c238),
];
pub fn mode() -> Option<&'static str> {
    let now = imp::mode()?;
    MODES.iter().find(|m| m.2 == now).map(|m| m.0)
}
pub fn set_mode(id: &str) -> Result<(), String> {
    let m = MODES.iter().find(|m| m.0 == id).ok_or("mode must be saver, balanced or fast")?;
    imp::set_mode(m.2)
}

#[cfg(not(windows))]
mod imp {
    use super::Window;
    pub fn all() -> Vec<Window> {
        vec![]
    }
    pub fn act(_w: &Window, _action: &str) -> Result<(), String> {
        Err("this works on Windows only".into())
    }
    pub fn mode() -> Option<u128> {
        None
    }
    pub fn set_mode(_mode: u128) -> Result<(), String> {
        Err("this works on Windows only".into())
    }
}
#[cfg(windows)]
mod imp {
    use super::Window;
    use std::ptr::null_mut;
    use windows_sys::core::GUID;
    use windows_sys::Win32::Foundation::*;
    use windows_sys::Win32::Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_CLOAKED};
    use windows_sys::Win32::System::LibraryLoader::*;
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::keybd_event;
    use windows_sys::Win32::UI::WindowsAndMessaging::*;

    pub fn all() -> Vec<Window> {
        unsafe extern "system" fn found(w: HWND, to: LPARAM) -> i32 {
            // What Alt+Tab shows: visible, with a title, no helper window,
            // not hidden by Windows itself.
            if IsWindowVisible(w) == 0 || GetWindowLongW(w, GWL_EXSTYLE) as u32 & WS_EX_TOOLWINDOW != 0 {
                return 1;
            }
            let mut hidden = 0u32;
            DwmGetWindowAttribute(w, DWMWA_CLOAKED as u32, &mut hidden as *mut u32 as *mut _, 4);
            let mut text = [0u16; 512];
            let n = GetWindowTextW(w, text.as_mut_ptr(), 512);
            if hidden != 0 || n <= 0 {
                return 1;
            }
            let title = String::from_utf16_lossy(&text[..n as usize]);
            let mut pid = 0;
            GetWindowThreadProcessId(w, &mut pid);
            if title != "Program Manager" {
                (*(to as *mut Vec<Window>)).push(Window { id: w as usize as u64, title, pid, small: IsIconic(w) != 0, front: GetForegroundWindow() == w });
            }
            1
        }
        let mut all: Vec<Window> = vec![];
        unsafe { EnumWindows(Some(found), &mut all as *mut _ as LPARAM) };
        all
    }
    pub fn act(w: &Window, action: &str) -> Result<(), String> {
        let h = w.id as usize as HWND;
        unsafe {
            match action {
                "close" => {
                    if PostMessageW(h, WM_CLOSE, 0, 0) == 0 {
                        return Err("Windows blocked it. Windows of programs that run as administrator can't be closed from outside.".into());
                    }
                }
                "small" => {
                    ShowWindowAsync(h, SW_MINIMIZE);
                }
                _ => {
                    ShowWindowAsync(h, if action == "large" { SW_MAXIMIZE } else if IsIconic(h) != 0 { SW_RESTORE } else { SW_SHOW });
                    // Windows lets a program come to the front only after a
                    // key was pressed.
                    keybd_event(0x12, 0, 0, 0);
                    let good = SetForegroundWindow(h);
                    keybd_event(0x12, 0, 2, 0);
                    if good == 0 && GetForegroundWindow() != h {
                        return Err("Windows did not let it come to the front.".into());
                    }
                }
            }
        }
        Ok(())
    }
    fn wide(s: &str) -> Vec<u16> {
        s.encode_utf16().chain([0]).collect()
    }
    /// "Power mode" in Windows' settings. Not in the headers, so the
    /// two functions are looked up.
    fn lookup(name: &[u8]) -> Option<unsafe extern "system" fn() -> isize> {
        unsafe {
            let lib = LoadLibraryExW(wide("powrprof.dll").as_ptr(), null_mut(), LOAD_LIBRARY_SEARCH_SYSTEM32);
            if lib.is_null() { None } else { GetProcAddress(lib, name.as_ptr()) }
        }
    }
    pub fn mode() -> Option<u128> {
        let f = lookup(b"PowerGetEffectiveOverlayScheme\0")?;
        let f: unsafe extern "system" fn(*mut GUID) -> u32 = unsafe { std::mem::transmute(f) };
        let mut g = GUID::from_u128(0);
        if unsafe { f(&mut g) } != 0 {
            return None;
        }
        let tail = u64::from_be_bytes(g.data4) as u128;
        Some((g.data1 as u128) << 96 | (g.data2 as u128) << 80 | (g.data3 as u128) << 64 | tail)
    }
    pub fn set_mode(mode: u128) -> Result<(), String> {
        let f = lookup(b"PowerSetActiveOverlayScheme\0").ok_or("This Windows has no power modes.")?;
        let f: unsafe extern "system" fn(*const GUID) -> u32 = unsafe { std::mem::transmute(f) };
        match unsafe { f(&GUID::from_u128(mode)) } {
            0 => Ok(()),
            code => Err(format!("Windows refused (code {code}). It may be locked by the maker's own power program.")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn windows_and_modes() {
        assert_eq!(list(&public(true), "windows").len(), 2);
        assert!(act("11", "close", true).is_ok());
        for (id, what) in [("11", "explode"), ("99", "close"), ("x", "close")] {
            assert!(act(id, what, true).is_err(), "{id} {what}");
        }
        assert!(set_mode("turbo").is_err());
    }
    #[cfg(windows)]
    #[test]
    fn inside_of_this_windows_too() {
        println!("INSIDE windows: {}", cut(&public(false).to_string(), 600));
        println!("INSIDE mode: {:?}, set: {:?}", mode(), set_mode("balanced"));
    }
}
