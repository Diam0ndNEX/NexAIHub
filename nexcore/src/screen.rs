//! The laptop's screen on the phone: pictures of it, and the mouse and
//! keyboard. The app asks for the next picture and gets it as soon as
//! something changed, so a slow connection gets fewer, never old ones.

use crate::util::*;
use serde_json::json;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

pub struct Monitor {
    pub left: i32,
    pub top: i32,
    pub width: i32,
    pub height: i32,
    pub main: bool,
}
/// Blue, green, red, nothing: four bytes for each point.
pub struct Shot {
    pub width: usize,
    pub height: usize,
    pub points: Vec<u8>,
}
pub struct Picture {
    pub about: J,
    pub jpeg: Vec<u8>,
}
/// Which part of which screen, and how large to send it.
pub struct Wish {
    pub screen: usize,
    pub width: usize,
    pub quality: u8,
    /// Left, top, width, height; 1 is the whole screen.
    pub part: [f64; 4],
    /// The picture the phone has.
    pub seen: String,
    /// Which phone asks. Its next question ends the one before.
    pub who: String,
}

pub struct Screen {
    fake: bool,
    /// For tests: the made-up screen is off.
    pub dark: std::sync::atomic::AtomicBool,
    one: Mutex<()>,
    /// Counts what came from the phone: after it, looking is quick again.
    touched: Arc<AtomicU64>,
    down: Mutex<Vec<&'static str>>,
    asked: Mutex<std::collections::HashMap<String, u64>>,
}
impl Screen {
    pub fn new(fake: bool) -> Screen {
        Screen { fake, dark: Default::default(), one: Mutex::new(()), touched: Default::default(), down: Default::default(), asked: Default::default() }
    }
    fn monitors(&self) -> Vec<Monitor> {
        if self.fake { vec![Monitor { left: 0, top: 0, width: 1600, height: 1000, main: true }] } else { imp::monitors() }
    }
    fn is_dark(&self) -> bool {
        if self.fake { self.dark.load(Ordering::Relaxed) } else { crate::os::screen_is_on() == Some(false) }
    }
    /// Windows draws nothing while the screen is off.
    pub fn wake(&self) -> bool {
        let _one = self.one.lck();
        if self.fake {
            self.dark.store(false, Ordering::Relaxed);
            return true;
        }
        let on = crate::laptop::wake_screen();
        if imp::other_desktop().is_some() {
            // On, but something else is shown: somebody at the mouse ends a
            // screen saver.
            crate::os::screen_on(true);
            sleep(0.6);
        }
        on
    }
    /// Why there is no picture, if there is none.
    fn problem(&self) -> Option<(&'static str, &'static str)> {
        if self.fake {
            self.is_dark().then_some(("dark", "The laptop's screen is off."))
        } else if !crate::os::WINDOWS {
            Some(("unsupported", "The screen can only be shown on Windows."))
        } else if !crate::os::has_desktop() {
            Some(("no_desktop", "The bridge was started before login, so it can't see the screen. Log in, then restart it from Start Everything.bat."))
        } else if self.is_dark() {
            Some(("dark", "The laptop's screen is off."))
        } else {
            match imp::other_desktop()?.to_lowercase().as_str() {
                "screen-saver" => Some(("saver", "The screen saver is on.")),
                _ if crate::os::session_locked() == Some(false) => Some(("asking", "Windows is asking for permission on the laptop's screen. Only somebody at the laptop can see and answer that; after two minutes it goes away by itself.")),
                _ => Some(("locked", "Windows locked itself, and nobody can see or unlock that from outside. To stop it from locking when the screen goes off: on the laptop, Settings > Accounts > Sign-in options, and choose Never where it asks when to sign in again.")),
            }
        }
    }
    pub fn public(&self) -> J {
        let problem = self.problem();
        json!({"state": problem.map_or("ok", |p| p.0), "message": problem.map_or("", |p| p.1),
               "screens": self.monitors().iter().enumerate().map(|(i, m)| json!({"id": i, "width": m.width, "height": m.height, "main": m.main})).collect::<Vec<J>>()})
    }
    /// Waits until the picture differs from the one the phone has, 8 s at
    /// the longest; then it comes without a picture.
    pub fn next(&self, wish: &Wish) -> Result<Picture, String> {
        let began = Instant::now();
        let mine = {
            let mut asked = self.asked.lck();
            if asked.len() > 50 {
                asked.clear();
            }
            let n = asked.entry(wish.who.clone()).or_default();
            *n += 1;
            *n
        };
        // Somebody starts to watch: that is what a screen is on for. Turned
        // off while watching, it stays off until the phone asks for it.
        if wish.seen.is_empty() && self.problem().is_some_and(|p| matches!(p.0, "dark" | "saver" | "locked")) {
            self.wake();
        }
        let mut pause = 30;
        let mut touched = self.touched.load(Ordering::Relaxed);
        loop {
            if !wish.who.is_empty() && self.asked.lck().get(&wish.who) != Some(&mine) {
                return Ok(Picture { about: json!({"n": wish.seen, "state": "ok"}), jpeg: vec![] });
            }
            if let Some((state, message)) = self.problem() {
                if wish.seen == state && began.elapsed() < Duration::from_secs(8) {
                    sleep(0.5);
                    continue;
                }
                return Ok(Picture { about: json!({"n": state, "state": state, "message": message}), jpeg: vec![] });
            }
            if !self.fake {
                crate::os::keep_screen_on();
            }
            let monitors = self.monitors();
            let m = monitors.get(wish.screen).or(monitors.first()).ok_or("There is no screen. The lid may be closed without a monitor.")?;
            let [x, y, w, h] = wish.part;
            let (w, h) = (w.clamp(0.05, 1.0), h.clamp(0.05, 1.0));
            let (x, y) = (x.clamp(0.0, 1.0 - w), y.clamp(0.0, 1.0 - h));
            let cut = [m.left + (x * m.width as f64) as i32, m.top + (y * m.height as f64) as i32, (w * m.width as f64) as i32, (h * m.height as f64) as i32];
            // Never larger than it is: that would only cost time.
            let width = (wish.width.clamp(200, 3840)).min(cut[2] as usize) & !1;
            let height = ((width as f64 * cut[3] as f64 / cut[2] as f64).round() as usize).max(2);
            let shot = {
                let _one = self.one.lck();
                if self.fake { self.painted(width, height) } else { imp::shoot(cut, width, height)? }
            };
            let pointer = if self.fake { Some((800, 500)) } else { imp::pointer() };
            let n = format!("{:016x}", sum(&shot.points) ^ ((width as u64) << 40 | wish.quality as u64));
            let spot = pointer.map(|(px, py)| json!([r4((px - m.left) as f64 / m.width as f64), r4((py - m.top) as f64 / m.height as f64)]));
            let about = |n: &str| json!({"n": n, "state": "ok", "width": m.width, "height": m.height, "pointer": spot, "part": [r4(x), r4(y), r4(w), r4(h)]});
            if n != wish.seen {
                return Ok(Picture { about: about(&n), jpeg: jpeg(&shot, wish.quality)? });
            }
            if began.elapsed() > Duration::from_secs(8) {
                return Ok(Picture { about: about(&n), jpeg: vec![] });
            }
            // Nothing moves: look less often, until the phone does something.
            let until = Instant::now() + Duration::from_millis(pause);
            pause = (pause * 3 / 2).min(200);
            while Instant::now() < until {
                let now = self.touched.load(Ordering::Relaxed);
                if now != touched {
                    touched = now;
                    pause = 30;
                    break;
                }
                sleep(0.01);
            }
        }
    }
    /// For tests and the simulator: a desktop that moves and answers.
    fn painted(&self, width: usize, height: usize) -> Shot {
        let step = (now() * 2.0) as usize + self.touched.load(Ordering::Relaxed) as usize * 7;
        let mut points = vec![0u8; width * height * 4];
        for (i, p) in points.chunks_exact_mut(4).enumerate() {
            let (x, y) = (i % width * 100 / width, i / width * 100 / height);
            let window = (15..70).contains(&x) && (12..75).contains(&y);
            let c: [u8; 3] = if y > 94 { [40, 34, 30] } else if window && y < 17 { [70, 62, 56] } else if window && y > 20 && (y / 3) % 2 == 0 && x < 20 + (y * 7 + step) % 45 { [160, 214, 91] } else if window { [30, 25, 22] } else { [90 + (x / 2) as u8, 60 + (y / 3) as u8, 40] };
            p[..3].copy_from_slice(&c);
        }
        Shot { width, height, points }
    }

    // ---------------------------------------------------- mouse and keyboard

    pub fn input(self: &Arc<Self>, body: &J) -> Result<J, String> {
        if let Some((_, message)) = self.problem() {
            return Err(message.into());
        }
        let events = list(body, "events");
        if events.is_empty() || events.len() > 500 {
            return Err("events are required".into());
        }
        let monitors = self.monitors();
        let m = monitors.get(int_of(&body["screen"]).unwrap_or(0) as usize).or(monitors.first()).ok_or("There is no screen.")?;
        // All of it is understood before any of it happens.
        let steps: Vec<Step> = events.iter().map(|e| step(e, m)).collect::<Result<_, _>>()?;
        for s in &steps {
            match s {
                Step::Button(name, true) => self.down.lck().push(name),
                Step::Button(name, false) => self.down.lck().retain(|d| d != name),
                _ => {}
            }
            if !self.fake {
                imp::act(s)?;
            }
        }
        let mine = self.touched.fetch_add(1, Ordering::Relaxed) + 1;
        if !self.down.lck().is_empty() {
            // The phone lost its connection while dragging: let go.
            let me = self.clone();
            once("let go", move || {
                sleep(10.0);
                if me.touched.load(Ordering::Relaxed) == mine {
                    for name in std::mem::take(&mut *me.down.lck()) {
                        if !me.fake {
                            let _ = imp::act(&Step::Button(name, false));
                        }
                    }
                }
            });
        }
        Ok(json!({"ok": true, "count": steps.len()}))
    }
}
fn r4(x: f64) -> f64 {
    round(x, 4)
}
fn sum(points: &[u8]) -> u64 {
    points.chunks(8).fold(0xcbf29ce484222325, |h, c| {
        let mut b = [0u8; 8];
        b[..c.len()].copy_from_slice(c);
        (h ^ u64::from_le_bytes(b)).wrapping_mul(0x100000001b3).rotate_left(23)
    })
}
fn jpeg(shot: &Shot, quality: u8) -> Result<Vec<u8>, String> {
    let mut out = Vec::with_capacity(shot.width * shot.height / 6);
    let mut e = jpeg_encoder::Encoder::new(&mut out, quality.clamp(10, 95));
    // Small letters stay readable when the colours are not halved.
    e.set_sampling_factor(if quality >= 70 { jpeg_encoder::SamplingFactor::F_1_1 } else { jpeg_encoder::SamplingFactor::F_2_2 });
    e.encode(&shot.points, shot.width as u16, shot.height as u16, jpeg_encoder::ColorType::Bgra).map_err(|e| e.to_string())?;
    Ok(out)
}

#[derive(Debug, PartialEq)]
pub enum Step {
    Move(i32, i32),
    Button(&'static str, bool),
    Scroll(i32, i32),
    Text(String),
    /// Keys that are held, and the one that is pressed.
    Key(Vec<u16>, u16),
}
fn step(e: &J, m: &Monitor) -> Result<Step, String> {
    let on = |key: &str, from: i32, size: i32| -> Result<i32, String> {
        let v = e[key].as_f64().ok_or("x and y are required")?;
        Ok(from + (v.clamp(0.0, 1.0) * (size - 1) as f64).round() as i32)
    };
    Ok(match txt(e, "do").as_str() {
        "move" => Step::Move(on("x", m.left, m.width)?, on("y", m.top, m.height)?),
        what @ ("down" | "up") => {
            let button = match txt(e, "button").as_str() {
                "" | "left" => "left",
                "right" => "right",
                "middle" => "middle",
                _ => return Err("button must be left, right or middle".into()),
            };
            Step::Button(button, what == "down")
        }
        "scroll" => {
            let n = |key: &str| (e[key].as_f64().unwrap_or(0.0).clamp(-50.0, 50.0) * 120.0) as i32;
            Step::Scroll(n("dx"), n("dy"))
        }
        "text" => {
            let text = e["text"].as_str().filter(|t| !t.is_empty() && t.len() <= 20_000).ok_or("text is required")?;
            Step::Text(text.into())
        }
        "key" => {
            let held = list(e, "with").iter().map(|k| key(&text_of(k)).filter(|k| (0x10..=0x12).contains(k) || *k == 0x5B).ok_or("with can hold ctrl, alt, shift and win")).collect::<Result<Vec<_>, _>>()?;
            Step::Key(held, key(&txt(e, "key")).ok_or_else(|| format!("unknown key: {}", cut(&txt(e, "key"), 20)))?)
        }
        _ => return Err("do must be move, down, up, scroll, text or key".into()),
    })
}
/// Windows' own numbers for the keys.
fn key(name: &str) -> Option<u16> {
    let name = name.to_lowercase();
    let mut letters = name.chars();
    if let (Some(c), None) = (letters.next(), letters.next()) {
        return match c {
            'a'..='z' => Some(c.to_ascii_uppercase() as u16),
            '0'..='9' => Some(c as u16),
            '+' => Some(0xBB),
            '-' => Some(0xBD),
            ',' => Some(0xBC),
            '.' => Some(0xBE),
            _ => None,
        };
    }
    if let Some(n) = name.strip_prefix('f').and_then(|n| n.parse::<u16>().ok()) {
        return (1..=24).contains(&n).then_some(0x6F + n);
    }
    Some(match name.as_str() {
        "backspace" => 0x08,
        "tab" => 0x09,
        "enter" => 0x0D,
        "shift" => 0x10,
        "ctrl" => 0x11,
        "alt" => 0x12,
        "pause" => 0x13,
        "capslock" => 0x14,
        "esc" => 0x1B,
        "space" => 0x20,
        "pageup" => 0x21,
        "pagedown" => 0x22,
        "end" => 0x23,
        "home" => 0x24,
        "left" => 0x25,
        "up" => 0x26,
        "right" => 0x27,
        "down" => 0x28,
        "printscreen" => 0x2C,
        "insert" => 0x2D,
        "delete" => 0x2E,
        "win" => 0x5B,
        "menu" => 0x5D,
        _ => return None,
    })
}

#[cfg(not(windows))]
mod imp {
    use super::*;
    pub fn monitors() -> Vec<Monitor> {
        vec![]
    }
    pub fn other_desktop() -> Option<String> {
        None
    }
    pub fn shoot(_cut: [i32; 4], _width: usize, _height: usize) -> Result<Shot, String> {
        Err("the screen can only be shown on Windows".into())
    }
    pub fn pointer() -> Option<(i32, i32)> {
        None
    }
    pub fn act(_step: &Step) -> Result<(), String> {
        Ok(())
    }
}

#[cfg(windows)]
mod imp {
    use super::*;
    use std::mem::{size_of, zeroed};
    use std::ptr::{null, null_mut};
    use windows_sys::Win32::Foundation::*;
    use windows_sys::Win32::Graphics::Gdi::*;
    use windows_sys::Win32::System::StationsAndDesktops::*;
    use windows_sys::Win32::UI::HiDpi::*;
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::*;
    use windows_sys::Win32::UI::WindowsAndMessaging::*;

    /// Real points instead of the ones Windows makes up for old programs.
    fn sharp() {
        unsafe { SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
    }
    pub fn monitors() -> Vec<Monitor> {
        unsafe extern "system" fn found(monitor: HMONITOR, _: HDC, _: *mut RECT, to: LPARAM) -> i32 {
            let mut info: MONITORINFO = zeroed();
            info.cbSize = size_of::<MONITORINFO>() as u32;
            if GetMonitorInfoW(monitor, &mut info) != 0 {
                let r = info.rcMonitor;
                (*(to as *mut Vec<Monitor>)).push(Monitor { left: r.left, top: r.top, width: r.right - r.left, height: r.bottom - r.top, main: info.dwFlags & 1 != 0 });
            }
            1
        }
        sharp();
        let mut all: Vec<Monitor> = vec![];
        unsafe { EnumDisplayMonitors(null_mut(), null(), Some(found), &mut all as *mut _ as LPARAM) };
        all.retain(|m| m.width > 0 && m.height > 0);
        all.sort_by_key(|m| (!m.main, m.left, m.top));
        all
    }
    /// The lock screen, Windows' questions and the screen saver have a
    /// desktop of their own. Its name, empty when it is not even told.
    pub fn other_desktop() -> Option<String> {
        unsafe {
            let desk = OpenInputDesktop(0, 0, 1);
            if desk.is_null() {
                return Some(String::new());
            }
            let mut name = [0u16; 64];
            let mut needed = 0;
            let good = GetUserObjectInformationW(desk as HANDLE, UOI_NAME, name.as_mut_ptr().cast(), 128, &mut needed) != 0;
            CloseDesktop(desk);
            let end = name.iter().position(|c| *c == 0).unwrap_or(name.len());
            Some(String::from_utf16_lossy(&name[..end])).filter(|n| good && !n.eq_ignore_ascii_case("default"))
        }
    }
    pub fn shoot(cut: [i32; 4], width: usize, height: usize) -> Result<Shot, String> {
        sharp();
        let mut points = vec![0u8; width * height * 4];
        let done = unsafe {
            let screen = GetDC(null_mut());
            if screen.is_null() {
                return Err("Windows does not give out the screen right now.".into());
            }
            let to = CreateCompatibleDC(screen);
            let map = CreateCompatibleBitmap(screen, width as i32, height as i32);
            let before = SelectObject(to, map);
            let drawn = if cut[2] as usize == width && cut[3] as usize == height {
                BitBlt(to, 0, 0, width as i32, height as i32, screen, cut[0], cut[1], SRCCOPY | CAPTUREBLT)
            } else {
                SetStretchBltMode(to, HALFTONE);
                SetBrushOrgEx(to, 0, 0, null_mut());
                StretchBlt(to, 0, 0, width as i32, height as i32, screen, cut[0], cut[1], cut[2], cut[3], SRCCOPY | CAPTUREBLT)
            };
            SelectObject(to, before);
            let mut info: BITMAPINFO = zeroed();
            info.bmiHeader.biSize = size_of::<BITMAPINFOHEADER>() as u32;
            info.bmiHeader.biWidth = width as i32;
            info.bmiHeader.biHeight = -(height as i32); // from the top down
            info.bmiHeader.biPlanes = 1;
            info.bmiHeader.biBitCount = 32;
            let rows = if drawn != 0 { GetDIBits(to, map, 0, height as u32, points.as_mut_ptr().cast(), &mut info, DIB_RGB_COLORS) } else { 0 };
            DeleteObject(map);
            DeleteDC(to);
            ReleaseDC(null_mut(), screen);
            rows as usize == height
        };
        if done { Ok(Shot { width, height, points }) } else { Err("Windows did not hand over a picture of the screen.".into()) }
    }
    pub fn pointer() -> Option<(i32, i32)> {
        sharp();
        let mut info: CURSORINFO = unsafe { zeroed() };
        info.cbSize = size_of::<CURSORINFO>() as u32;
        (unsafe { GetCursorInfo(&mut info) } != 0 && info.flags & CURSOR_SHOWING != 0).then_some((info.ptScreenPos.x, info.ptScreenPos.y))
    }
    fn mouse(dx: i32, dy: i32, data: i32, flags: u32) -> INPUT {
        let mut i: INPUT = unsafe { zeroed() };
        i.r#type = INPUT_MOUSE;
        i.Anonymous.mi = MOUSEINPUT { dx, dy, mouseData: data as _, dwFlags: flags, time: 0, dwExtraInfo: 0 };
        i
    }
    fn press(vk: u16, scan: u16, flags: u32) -> INPUT {
        let mut i: INPUT = unsafe { zeroed() };
        i.r#type = INPUT_KEYBOARD;
        i.Anonymous.ki = KEYBDINPUT { wVk: vk, wScan: scan, dwFlags: flags, time: 0, dwExtraInfo: 0 };
        i
    }
    /// One real key; arrows and the like need a mark of their own.
    fn real(vk: u16, up: bool) -> INPUT {
        let extended = matches!(vk, 0x21..=0x28 | 0x2C..=0x2E | 0x5B | 0x5D);
        let scan = unsafe { MapVirtualKeyW(vk as u32, 0) } as u16;
        press(vk, scan, if extended { KEYEVENTF_EXTENDEDKEY } else { 0 } | if up { KEYEVENTF_KEYUP } else { 0 })
    }
    pub fn act(step: &Step) -> Result<(), String> {
        sharp();
        let all: Vec<INPUT> = match step {
            Step::Move(x, y) => unsafe {
                let (left, top) = (GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN));
                let (w, h) = (GetSystemMetrics(SM_CXVIRTUALSCREEN).max(2), GetSystemMetrics(SM_CYVIRTUALSCREEN).max(2));
                // The middle of the point, so that rounding hits it.
                let to = |v: i32, from: i32, size: i32| (((v - from) as f64 + 0.5) * 65536.0 / size as f64) as i32;
                vec![mouse(to(*x, left, w), to(*y, top, h), 0, MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK)]
            },
            Step::Button(name, down) => vec![mouse(0, 0, 0, match (*name, *down) {
                ("right", true) => MOUSEEVENTF_RIGHTDOWN,
                ("right", false) => MOUSEEVENTF_RIGHTUP,
                ("middle", true) => MOUSEEVENTF_MIDDLEDOWN,
                ("middle", false) => MOUSEEVENTF_MIDDLEUP,
                (_, true) => MOUSEEVENTF_LEFTDOWN,
                (_, false) => MOUSEEVENTF_LEFTUP,
            })],
            Step::Scroll(dx, dy) => [(*dy, MOUSEEVENTF_WHEEL), (*dx, MOUSEEVENTF_HWHEEL)].into_iter().filter(|s| s.0 != 0).map(|(n, f)| mouse(0, 0, n, f)).collect(),
            Step::Text(text) => text.replace("\r\n", "\n").encode_utf16().flat_map(|u| match u {
                0x0A => [real(0x0D, false), real(0x0D, true)],
                0x09 => [real(0x09, false), real(0x09, true)],
                u => [press(0, u, KEYEVENTF_UNICODE), press(0, u, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP)],
            }).collect(),
            Step::Key(held, key) => held.iter().map(|k| real(*k, false)).chain([real(*key, false), real(*key, true)]).chain(held.iter().rev().map(|k| real(*k, true))).collect(),
        };
        for some in all.chunks(200) {
            if unsafe { SendInput(some.len() as u32, some.as_ptr(), size_of::<INPUT>() as i32) } as usize != some.len() {
                return Err("Windows blocked it. Windows that run as administrator can't be controlled from outside.".into());
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn wish(seen: &str) -> Wish {
        Wish { screen: 0, width: 800, quality: 50, part: [0.0, 0.0, 1.0, 1.0], seen: seen.into(), who: String::new() }
    }
    #[test]
    fn pictures() {
        let s = Arc::new(Screen::new(true));
        let a = s.next(&wish("")).unwrap();
        assert!(a.jpeg.starts_with(b"\xff\xd8") && a.jpeg.ends_with(b"\xff\xd9"));
        assert_eq!((a.about["width"].as_i64(), a.about["state"].as_str()), (Some(1600), Some("ok")));
        // The next one is another one, and input makes it come at once.
        let b = s.next(&wish(&txt(&a.about, "n"))).unwrap();
        assert!(!b.jpeg.is_empty() && a.about["n"] != b.about["n"]);
        let c = s.next(&Wish { part: [0.9, 0.9, 0.5, 0.5], ..wish("") }).unwrap();
        assert_eq!(c.about["part"], json!([0.5, 0.5, 0.5, 0.5]));
    }
    #[test]
    fn a_dark_screen() {
        let s = Screen::new(true);
        // Off when somebody starts to watch: it goes on.
        s.dark.store(true, Ordering::Relaxed);
        assert_eq!(s.public()["state"], "dark");
        let a = s.next(&wish("")).unwrap();
        assert!(a.about["state"] == "ok" && !a.jpeg.is_empty());
        // Turned off while watching: it stays off until asked.
        s.dark.store(true, Ordering::Relaxed);
        let b = s.next(&wish(&txt(&a.about, "n"))).unwrap();
        assert!(b.about["state"] == "dark" && b.jpeg.is_empty());
        assert!(s.wake() && s.public()["state"] == "ok");
    }
    #[test]
    fn what_the_phone_sends() {
        let m = Monitor { left: -1920, top: 100, width: 1920, height: 1080, main: false };
        let s = |v: J| step(&v, &m);
        assert_eq!(s(json!({"do": "move", "x": 0, "y": 1})), Ok(Step::Move(-1920, 1179)));
        assert_eq!(s(json!({"do": "move", "x": 7, "y": 0})), Ok(Step::Move(-1, 100)));
        assert_eq!(s(json!({"do": "down"})), Ok(Step::Button("left", true)));
        assert_eq!(s(json!({"do": "scroll", "dy": -1.5})), Ok(Step::Scroll(0, -180)));
        assert_eq!(s(json!({"do": "key", "key": "c", "with": ["ctrl"]})), Ok(Step::Key(vec![0x11], 0x43)));
        assert_eq!(s(json!({"do": "key", "key": "F5"})), Ok(Step::Key(vec![], 0x74)));
        for bad in [json!({"do": "move"}), json!({"do": "key", "key": "nope"}), json!({"do": "key", "key": "a", "with": ["b"]}), json!({"do": "text"}), json!({}), json!({"do": "key", "key": "f99"})] {
            assert!(s(bad.clone()).is_err(), "{bad}");
        }
        let s = Arc::new(Screen::new(true));
        assert_eq!(s.input(&json!({"events": [{"do": "move", "x": 0.5, "y": 0.5}, {"do": "down"}, {"do": "up"}]})).unwrap()["count"], 3);
        assert!(s.down.lck().is_empty() && s.input(&json!({"events": []})).is_err());
    }
    #[cfg(windows)]
    #[test]
    fn the_real_screen() {
        let s = Screen::new(false);
        println!("{} screen on: {:?}, locked: {:?}, desktop: {:?}, woken: {}", s.public(), crate::os::screen_is_on(), crate::os::session_locked(), imp::other_desktop(), s.wake());
        if s.problem().is_none() && !s.monitors().is_empty() {
            let p = s.next(&wish("")).unwrap();
            println!("{} {}", p.about, p.jpeg.len());
            assert!(p.jpeg.starts_with(b"\xff\xd8"));
        }
    }
}
