//! Apps and their windows on Windows: which app owns which window (a Store app's window belongs to
//! ApplicationFrameHost, its content to the app's own process), app names, opening an app by name, bringing a window
//! to the front, and keys and clicks with SendInput.

use crate::gates::Key;
use windows::core::{BOOL, PCWSTR, PWSTR};
use windows::Win32::Foundation::{CloseHandle, HANDLE, HWND, LPARAM, POINT, RECT, WAIT_OBJECT_0};
use windows::Win32::Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_CLOAKED, DWMWA_EXTENDED_FRAME_BOUNDS};
use windows::Win32::Storage::FileSystem::{GetFileVersionInfoSizeW, GetFileVersionInfoW, VerQueryValueW};
use windows::Win32::System::Diagnostics::ToolHelp::{
    CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W, TH32CS_SNAPPROCESS,
};
use windows::Win32::System::Threading::{
    AttachThreadInput, GetCurrentThreadId, OpenProcess, QueryFullProcessImageNameW, WaitForSingleObject,
    PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_SYNCHRONIZE,
};
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::Shell::ShellExecuteW;
use windows::Win32::UI::WindowsAndMessaging::*;

pub fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

/// One app window, as a person sees it.
#[derive(Clone, Debug)]
pub struct AppWin {
    /// The top-level window (for a Store app, the frame).
    pub hwnd: HWND,
    /// The process that draws the content (for a Store app, the app itself, not ApplicationFrameHost).
    pub pid: u32,
    pub title: String,
    pub class: String,
    pub exe: String,
    /// What a person calls it: the program's description ("Google Chrome"), a Store app's title ("Calculator"),
    /// or the program's file name.
    pub name: String,
}

pub fn class_of(h: HWND) -> String {
    let mut b = [0u16; 256];
    let n = unsafe { GetClassNameW(h, &mut b) };
    String::from_utf16_lossy(&b[..n.max(0) as usize])
}

pub fn title_of(h: HWND) -> String {
    let mut b = [0u16; 512];
    let n = unsafe { GetWindowTextW(h, &mut b) };
    String::from_utf16_lossy(&b[..n.max(0) as usize])
}

pub fn pid_of(h: HWND) -> u32 {
    let mut pid = 0u32;
    unsafe { GetWindowThreadProcessId(h, Some(&mut pid)) };
    pid
}

/// The process that owns what is drawn in this top-level window: a Store app's CoreWindow child, else the window's own.
pub fn content_pid(h: HWND) -> u32 {
    if class_of(h) == "ApplicationFrameWindow" {
        let core = wide("Windows.UI.Core.CoreWindow");
        if let Ok(c) = unsafe { FindWindowExW(Some(h), None, PCWSTR(core.as_ptr()), PCWSTR::null()) } {
            if !c.is_invalid() {
                return pid_of(c);
            }
        }
    }
    pid_of(h)
}

pub fn exe_of(pid: u32) -> String {
    unsafe {
        let Ok(p) = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) else { return String::new() };
        let mut buf = [0u16; 1024];
        let mut n = buf.len() as u32;
        let ok = QueryFullProcessImageNameW(p, PROCESS_NAME_WIN32, PWSTR(buf.as_mut_ptr()), &mut n).is_ok();
        let _ = CloseHandle(p);
        if ok { String::from_utf16_lossy(&buf[..n as usize]) } else { String::new() }
    }
}

pub fn alive(pid: u32) -> bool {
    unsafe {
        match OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) {
            Ok(p) => {
                let mut code = 0u32;
                let r = windows::Win32::System::Threading::GetExitCodeProcess(p, &mut code).is_ok() && code == 259; // STILL_ACTIVE
                let _ = CloseHandle(p);
                r
            }
            Err(_) => false,
        }
    }
}

/// Whether the program that started this one has ended (Claude Code, for `vd mcp`). Windows gives an orphan no new
/// parent, and a number can be used again, so a handle to it is kept from the first call on: call this once at the start.
pub fn asker_gone() -> bool {
    static ASKER: std::sync::OnceLock<usize> = std::sync::OnceLock::new();
    ended(*ASKER.get_or_init(|| parent_pid().map_or(0, hold)))
}

fn hold(pid: u32) -> usize {
    unsafe { OpenProcess(PROCESS_SYNCHRONIZE, false, pid) }.map_or(0, |h| h.0 as usize)
}

fn ended(handle: usize) -> bool {
    handle != 0 && unsafe { WaitForSingleObject(HANDLE(handle as *mut core::ffi::c_void), 0) } == WAIT_OBJECT_0
}

fn parent_pid() -> Option<u32> {
    unsafe {
        let all = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0).ok()?;
        let mut e = PROCESSENTRY32W { dwSize: std::mem::size_of::<PROCESSENTRY32W>() as u32, ..Default::default() };
        let mut more = Process32FirstW(all, &mut e).is_ok();
        while more && e.th32ProcessID != std::process::id() {
            more = Process32NextW(all, &mut e).is_ok();
        }
        let _ = CloseHandle(all);
        more.then_some(e.th32ParentProcessID)
    }
}

/// The program's FileDescription ("Google Chrome"), or None.
pub fn description(exe: &str) -> Option<String> {
    unsafe {
        let w = wide(exe);
        let size = GetFileVersionInfoSizeW(PCWSTR(w.as_ptr()), None);
        if size == 0 {
            return None;
        }
        let mut data = vec![0u8; size as usize];
        GetFileVersionInfoW(PCWSTR(w.as_ptr()), None, size, data.as_mut_ptr() as *mut _).ok()?;
        let mut p: *mut core::ffi::c_void = std::ptr::null_mut();
        let mut len = 0u32;
        let tr = wide("\\VarFileInfo\\Translation");
        if !VerQueryValueW(data.as_ptr() as *const _, PCWSTR(tr.as_ptr()), &mut p, &mut len).as_bool() || len < 4 {
            return None;
        }
        let lang = *(p as *const u16);
        let cp = *(p as *const u16).add(1);
        let key = wide(&format!("\\StringFileInfo\\{lang:04x}{cp:04x}\\FileDescription"));
        if !VerQueryValueW(data.as_ptr() as *const _, PCWSTR(key.as_ptr()), &mut p, &mut len).as_bool() || len == 0 {
            return None;
        }
        let s = std::slice::from_raw_parts(p as *const u16, len as usize);
        let s = String::from_utf16_lossy(s).trim_end_matches('\0').trim().to_string();
        if s.is_empty() { None } else { Some(s) }
    }
}

fn cloaked(h: HWND) -> bool {
    let mut c = 0u32;
    unsafe { DwmGetWindowAttribute(h, DWMWA_CLOAKED, &mut c as *mut _ as *mut _, 4).is_ok() && c != 0 }
}

fn stem(exe: &str) -> String {
    let base = exe.rsplit(['\\', '/']).next().unwrap_or(exe);
    base.strip_suffix(".exe").or(base.strip_suffix(".EXE")).unwrap_or(base).to_string()
}

/// Every app window a person could pick, front-most first (EnumWindows goes in z-order).
pub fn app_windows() -> Vec<AppWin> {
    unsafe extern "system" fn each(h: HWND, l: LPARAM) -> BOOL {
        let v = &mut *(l.0 as *mut Vec<HWND>);
        v.push(h);
        BOOL(1)
    }
    let mut all: Vec<HWND> = vec![];
    unsafe {
        let _ = EnumWindows(Some(each), LPARAM(&mut all as *mut _ as isize));
    }
    let mut out = vec![];
    let mut names: std::collections::HashMap<String, String> = Default::default();
    for h in all {
        unsafe {
            if !IsWindowVisible(h).as_bool() || cloaked(h) {
                continue;
            }
            if GetWindow(h, GW_OWNER).map(|o| !o.is_invalid()).unwrap_or(false) {
                continue;
            }
            let ex = GetWindowLongW(h, GWL_EXSTYLE) as u32;
            if ex & WS_EX_TOOLWINDOW.0 != 0 {
                continue;
            }
        }
        let title = title_of(h);
        if title.is_empty() {
            continue;
        }
        let class = class_of(h);
        if class == "Progman" || class == "Shell_TrayWnd" || class == "WorkerW" {
            continue;
        }
        let pid = content_pid(h);
        let exe = exe_of(pid);
        let name = if class == "ApplicationFrameWindow" {
            title.clone()
        } else {
            names.entry(exe.clone()).or_insert_with(|| description(&exe).unwrap_or_else(|| stem(&exe))).clone()
        };
        out.push(AppWin { hwnd: h, pid, title, class, exe, name });
    }
    out
}

/// A running app by name: exact name or program file first, else the only app whose name holds the word.
pub fn running(name: &str) -> Option<AppWin> {
    let n = name.trim().to_lowercase();
    let wins = app_windows();
    if let Some(w) = wins.iter().find(|w| w.name.to_lowercase() == n || stem(&w.exe).to_lowercase() == n.trim_end_matches(".exe")) {
        return Some(w.clone());
    }
    let mut pids: Vec<&AppWin> = wins.iter().filter(|w| w.name.to_lowercase().split_whitespace().any(|x| x == n)).collect();
    pids.dedup_by_key(|w| w.pid);
    let distinct: std::collections::HashSet<u32> = pids.iter().map(|w| w.pid).collect();
    if distinct.len() == 1 {
        return Some(pids[0].clone());
    }
    None
}

/// The front-most window of that process.
pub fn main_window(pid: u32) -> Option<AppWin> {
    app_windows().into_iter().find(|w| w.pid == pid)
}

/// The window's visible frame in screen pixels (without the invisible resize border).
pub fn frame(h: HWND) -> Option<RECT> {
    let mut r = RECT::default();
    unsafe {
        if DwmGetWindowAttribute(h, DWMWA_EXTENDED_FRAME_BOUNDS, &mut r as *mut _ as *mut _, std::mem::size_of::<RECT>() as u32).is_ok() {
            return Some(r);
        }
        GetWindowRect(h, &mut r).ok()?;
    }
    Some(r)
}

/// Names Windows opens by a different name.
const ALIASES: &[(&str, &str)] = &[
    ("calculator", "calc.exe"), ("notepad", "notepad.exe"), ("paint", "mspaint.exe"), ("wordpad", "write.exe"),
    ("file explorer", "explorer.exe"), ("explorer", "explorer.exe"), ("settings", "ms-settings:"),
    ("microsoft edge", "msedge.exe"), ("edge", "msedge.exe"), ("google chrome", "chrome.exe"), ("chrome", "chrome.exe"),
    ("firefox", "firefox.exe"), ("mozilla firefox", "firefox.exe"), ("word", "winword.exe"), ("microsoft word", "winword.exe"),
    ("excel", "excel.exe"), ("microsoft excel", "excel.exe"), ("outlook", "outlook.exe"), ("powerpoint", "powerpnt.exe"),
    ("mail", "outlookmail:"), ("calendar", "outlookcal:"), ("photos", "ms-photos:"), ("clock", "ms-clock:"),
    ("snipping tool", "ms-screenclip:"), ("microsoft store", "ms-windows-store:"),
];

fn app_path_exists(exe: &str) -> bool {
    use windows::Win32::System::Registry::*;
    let key = wide(&format!("SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\App Paths\\{exe}"));
    [HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE].iter().any(|root| unsafe {
        RegGetValueW(*root, PCWSTR(key.as_ptr()), PCWSTR::null(), RRF_RT_REG_SZ, None, None, None).is_ok()
    })
}

fn find_shortcut(dir: &std::path::Path, name: &str, depth: usize) -> Option<std::path::PathBuf> {
    let rd = std::fs::read_dir(dir).ok()?;
    let mut subdirs = vec![];
    for e in rd.flatten() {
        let p = e.path();
        if p.is_dir() {
            subdirs.push(p);
        } else if p.extension().map(|x| x.eq_ignore_ascii_case("lnk")).unwrap_or(false)
            && p.file_stem().map(|s| s.to_string_lossy().eq_ignore_ascii_case(name)).unwrap_or(false)
        {
            return Some(p);
        }
    }
    if depth == 0 {
        return None;
    }
    subdirs.iter().find_map(|d| find_shortcut(d, name, depth - 1))
}

/// What to open for a name: a known alias, a registered program ("chrome.exe"), or a Start-menu shortcut.
pub fn resolve(name: &str) -> Option<String> {
    let n = name.trim().to_lowercase();
    if let Some((_, t)) = ALIASES.iter().find(|(a, _)| *a == n) {
        if !t.ends_with(".exe") || app_path_exists(t) || system_exe(t) {
            return Some(t.to_string());
        }
    }
    let exe = if n.ends_with(".exe") { n.clone() } else { format!("{n}.exe") };
    if app_path_exists(&exe) || system_exe(&exe) {
        return Some(exe);
    }
    let mut roots = vec![];
    if let Ok(p) = std::env::var("APPDATA") {
        roots.push(std::path::PathBuf::from(p).join("Microsoft\\Windows\\Start Menu\\Programs"));
    }
    if let Ok(p) = std::env::var("ProgramData") {
        roots.push(std::path::PathBuf::from(p).join("Microsoft\\Windows\\Start Menu\\Programs"));
    }
    roots.iter().find_map(|r| find_shortcut(r, name.trim(), 3)).map(|p| p.to_string_lossy().to_string())
}

fn system_exe(exe: &str) -> bool {
    let root = std::env::var("SystemRoot").unwrap_or_else(|_| "C:\\Windows".into());
    [format!("{root}\\System32\\{exe}"), format!("{root}\\{exe}")].iter().any(|p| std::path::Path::new(p).exists())
}

pub fn launch(name: &str) -> bool {
    let Some(target) = resolve(name) else { return false };
    let t = wide(&target);
    let open = wide("open");
    let h = unsafe { ShellExecuteW(None, PCWSTR(open.as_ptr()), PCWSTR(t.as_ptr()), PCWSTR::null(), PCWSTR::null(), SW_SHOWNOACTIVATE) };
    h.0 as isize > 32
}

pub fn foreground_pid() -> Option<u32> {
    let h = unsafe { GetForegroundWindow() };
    if h.is_invalid() {
        return None;
    }
    Some(content_pid(unsafe { GetAncestor(h, GA_ROOT) }))
}

/// Brings the app's window to the front if it is not, and says whether it is in front now. Windows only lets a
/// program do this in some cases; when it refuses, the step that needed it is refused.
pub fn front(pid: u32) -> bool {
    if foreground_pid() == Some(pid) {
        return true;
    }
    let Some(w) = main_window(pid) else { return false };
    unsafe {
        if IsIconic(w.hwnd).as_bool() {
            let _ = ShowWindow(w.hwnd, SW_RESTORE);
        }
        if !SetForegroundWindow(w.hwnd).as_bool() {
            // The usual way round Windows' focus rule: share input with the window in front for a moment.
            let fg = GetForegroundWindow();
            let them = GetWindowThreadProcessId(fg, None);
            let me = GetCurrentThreadId();
            if them != 0 && them != me {
                let _ = AttachThreadInput(me, them, true);
                let _ = BringWindowToTop(w.hwnd);
                let _ = SetForegroundWindow(w.hwnd);
                let _ = AttachThreadInput(me, them, false);
            }
        }
    }
    for _ in 0..10 {
        std::thread::sleep(std::time::Duration::from_millis(30));
        if foreground_pid() == Some(pid) {
            return true;
        }
    }
    false
}

/// Tags Wilco's own input, so it can be told apart from the person's.
const OURS: usize = 0x5743_4F31;

fn key_input(vk: u16, up: bool) -> INPUT {
    let extended = matches!(vk, 0x21..=0x28 | 0x2D | 0x2E); // page up/down, end, home, arrows, insert, delete
    let mut flags = if up { KEYEVENTF_KEYUP } else { KEYBD_EVENT_FLAGS(0) };
    if extended {
        flags |= KEYEVENTF_EXTENDEDKEY;
    }
    INPUT { r#type: INPUT_KEYBOARD, Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: VIRTUAL_KEY(vk), wScan: 0, dwFlags: flags, time: 0, dwExtraInfo: OURS } } }
}

pub fn send_key(k: Key) {
    super::stopkey::own_press(k);
    let mut seq = vec![];
    let mods: Vec<u16> = [(k.ctrl, 0x11u16), (k.shift, 0x10), (k.alt, 0x12)].iter().filter(|(on, _)| *on).map(|(_, v)| *v).collect();
    for m in &mods {
        seq.push(key_input(*m, false));
    }
    seq.push(key_input(k.vk, false));
    seq.push(key_input(k.vk, true));
    for m in mods.iter().rev() {
        seq.push(key_input(*m, true));
    }
    unsafe { SendInput(&seq, std::mem::size_of::<INPUT>() as i32) };
}

/// Types text as Unicode characters, one at a time, until `stop` says so; how many it typed.
pub fn type_text(text: &str, stop: &dyn Fn() -> bool) -> usize {
    let mut typed = 0;
    for c in text.chars() {
        if typed % 8 == 0 && stop() {
            break;
        }
        for unit in c.encode_utf16(&mut [0; 2]) {
            let mk = |up: bool| INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: VIRTUAL_KEY(0), wScan: *unit, dwFlags: if up { KEYEVENTF_UNICODE | KEYEVENTF_KEYUP } else { KEYEVENTF_UNICODE }, time: 0, dwExtraInfo: OURS } },
            };
            unsafe { SendInput(&[mk(false), mk(true)], std::mem::size_of::<INPUT>() as i32) };
            std::thread::sleep(std::time::Duration::from_millis(4));
        }
        typed += 1;
    }
    typed
}

/// The app whose window is at this screen point.
pub fn point_owner(x: f64, y: f64) -> Option<u32> {
    let h = unsafe { WindowFromPoint(POINT { x: x as i32, y: y as i32 }) };
    if h.is_invalid() {
        return None;
    }
    Some(content_pid(unsafe { GetAncestor(h, GA_ROOT) }))
}

pub fn mouse_click(x: f64, y: f64) {
    mouse(x, y, false, 1)
}

fn mouse_input(f: MOUSE_EVENT_FLAGS, dx: i32, dy: i32) {
    let i = INPUT { r#type: INPUT_MOUSE, Anonymous: INPUT_0 { mi: MOUSEINPUT { dx, dy, mouseData: 0, dwFlags: f, time: 0, dwExtraInfo: OURS } } };
    unsafe { SendInput(&[i], std::mem::size_of::<INPUT>() as i32) };
}

/// Moves the pointer as a real mouse would (an absolute move over all displays), so a drag in progress follows it.
fn move_to(x: f64, y: f64) {
    let (vx, vy, vw, vh) = unsafe {
        (GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN), GetSystemMetrics(SM_CXVIRTUALSCREEN).max(2), GetSystemMetrics(SM_CYVIRTUALSCREEN).max(2))
    };
    let nx = ((x - vx as f64) * 65535.0 / (vw - 1) as f64).round() as i32;
    let ny = ((y - vy as f64) * 65535.0 / (vh - 1) as f64).round() as i32;
    mouse_input(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK, nx, ny);
}

/// A click at a screen point: the right button once, or the left `clicks` times (two is a double-click).
pub fn mouse(x: f64, y: f64, right: bool, clicks: u32) {
    let ms = |n| std::thread::sleep(std::time::Duration::from_millis(n));
    unsafe {
        let _ = SetCursorPos(x as i32, y as i32);
    }
    ms(30);
    let (down, up) = if right { (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP) } else { (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP) };
    for _ in 0..clicks.max(1) {
        mouse_input(down, 0, 0);
        ms(20);
        mouse_input(up, 0, 0);
        ms(40);
    }
}

/// A drag with the left button, in small steps, as a hand would.
pub fn drag(from: (f64, f64), to: (f64, f64)) {
    let ms = |n| std::thread::sleep(std::time::Duration::from_millis(n));
    move_to(from.0, from.1);
    ms(40);
    mouse_input(MOUSEEVENTF_LEFTDOWN, 0, 0);
    ms(120);
    for i in 1..=12 {
        let f = i as f64 / 12.0;
        move_to(from.0 + (to.0 - from.0) * f, from.1 + (to.1 - from.1) * f);
        ms(25);
    }
    ms(120);
    mouse_input(MOUSEEVENTF_LEFTUP, 0, 0);
}

/// Every display's work area (without the taskbar), in screen pixels.
pub fn displays() -> Vec<RECT> {
    use windows::Win32::Graphics::Gdi::{EnumDisplayMonitors, GetMonitorInfoW, HDC, HMONITOR, MONITORINFO};
    unsafe extern "system" fn each(m: HMONITOR, _: HDC, _: *mut RECT, data: LPARAM) -> BOOL {
        let v = unsafe { &mut *(data.0 as *mut Vec<RECT>) };
        let mut mi = MONITORINFO { cbSize: std::mem::size_of::<MONITORINFO>() as u32, ..Default::default() };
        if unsafe { GetMonitorInfoW(m, &mut mi) }.as_bool() {
            v.push(mi.rcWork);
        }
        true.into()
    }
    let mut v: Vec<RECT> = vec![];
    unsafe {
        let _ = EnumDisplayMonitors(None, None, Some(each), LPARAM(&mut v as *mut Vec<RECT> as isize));
    }
    v
}

/// Moves and sizes the app's main window so its visible frame is `r` (left, top, right, bottom). A maximized or
/// minimized window is restored first. False when Windows refuses (an app run as administrator).
pub fn set_frame(pid: u32, r: RECT) -> bool {
    let Some(w) = main_window(pid) else { return false };
    let h = w.hwnd;
    unsafe {
        if IsZoomed(h).as_bool() || IsIconic(h).as_bool() {
            let _ = ShowWindow(h, SW_RESTORE);
            std::thread::sleep(std::time::Duration::from_millis(150));
        }
        // The visible frame sits inside the window's rectangle by an invisible resize border: add it back.
        let mut outer = RECT::default();
        if GetWindowRect(h, &mut outer).is_err() {
            return false;
        }
        let vis = frame(h).unwrap_or(outer);
        let (l, t, rr, b) = (vis.left - outer.left, vis.top - outer.top, outer.right - vis.right, outer.bottom - vis.bottom);
        let place = || SetWindowPos(h, None, r.left - l, r.top - t, r.right - r.left + l + rr, r.bottom - r.top + t + b, SWP_NOZORDER | SWP_NOACTIVATE);
        let ok = place().is_ok();
        // Onto a display with another scale the size changes as the window arrives: set it once more there.
        let _ = place();
        ok
    }
}

/// Shows the app's main window maximized or minimized, and says whether it is now.
pub fn show(pid: u32, maximize: bool) -> bool {
    let Some(w) = main_window(pid) else { return false };
    unsafe {
        let _ = ShowWindowAsync(w.hwnd, if maximize { SW_MAXIMIZE } else { SW_MINIMIZE });
        for _ in 0..10 {
            std::thread::sleep(std::time::Duration::from_millis(50));
            if (maximize && IsZoomed(w.hwnd).as_bool()) || (!maximize && IsIconic(w.hwnd).as_bool()) {
                return true;
            }
        }
    }
    false
}

pub fn is_maximized(pid: u32) -> bool {
    main_window(pid).map(|w| unsafe { IsZoomed(w.hwnd).as_bool() }).unwrap_or(false)
}

/// Full screen: the window covers its whole display, with no title bar.
pub fn is_full_screen(pid: u32) -> Option<bool> {
    use windows::Win32::Graphics::Gdi::{GetMonitorInfoW, MonitorFromWindow, MONITORINFO, MONITOR_DEFAULTTONEAREST};
    let w = main_window(pid)?;
    unsafe {
        let mut r = RECT::default();
        GetWindowRect(w.hwnd, &mut r).ok()?;
        let mut mi = MONITORINFO { cbSize: std::mem::size_of::<MONITORINFO>() as u32, ..Default::default() };
        if !GetMonitorInfoW(MonitorFromWindow(w.hwnd, MONITOR_DEFAULTTONEAREST), &mut mi).as_bool() {
            return None;
        }
        let m = mi.rcMonitor;
        let covers = r.left <= m.left && r.top <= m.top && r.right >= m.right && r.bottom >= m.bottom;
        let caption = (GetWindowLongW(w.hwnd, GWL_STYLE) as u32 & WS_CAPTION.0) == WS_CAPTION.0;
        Some(covers && !caption)
    }
}

/// Opens a website, file or folder in the app Windows uses for it. The session has already checked it is not a
/// program, a script or a link that starts one.
pub fn shell_open(what: &str) -> bool {
    // Windows' own list of dangerous file types, behind the session's: a file of one is not opened.
    let low = what.to_lowercase();
    if !low.starts_with("http://") && !low.starts_with("https://") {
        let leaf = what.rsplit(['\\', '/']).next().unwrap_or("");
        if let Some((_, ext)) = leaf.rsplit_once('.') {
            let e = wide(&format!(".{ext}"));
            if unsafe { windows::Win32::UI::Shell::AssocIsDangerous(PCWSTR(e.as_ptr())) }.as_bool() {
                return false;
            }
        }
    }
    let t = wide(what);
    let open = wide("open");
    let h = unsafe { ShellExecuteW(None, PCWSTR(open.as_ptr()), PCWSTR(t.as_ptr()), PCWSTR::null(), PCWSTR::null(), SW_SHOWNORMAL) };
    h.0 as isize > 32
}

/// Screen coordinates in real pixels on every monitor, the same as UI Automation's.
pub fn dpi_aware() {
    use windows::Win32::UI::HiDpi::*;
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn it_notices_when_a_program_ends() {
        let mut c = std::process::Command::new("cmd")
            .args(["/C", "set /p x="])
            .stdin(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        let h = hold(c.id());
        assert!(h != 0 && !ended(h));
        drop(c.stdin.take()); // it waits for a line, so without its input it ends
        c.wait().unwrap();
        assert!(ended(h));
        assert!(alive(parent_pid().expect("something started this test")));
        assert!(!asker_gone());
    }
}
