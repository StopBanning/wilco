//! Wilco.exe: menubar.swift for Windows. An icon in the notification area (Wilco's tick-w, solid while listening,
//! faint when off or asleep) and the same menu: start, pause and stop listening, the apps Wilco may use, the voice,
//! the Claude model, open at login, settings, a setup check and the log.
//!
//! It runs talk.ps1 in hands-free mode (which runs hear.py) with the same VD_ variables the Mac app sets. Writing a
//! line to its input turns listening on or off; closing the input stops it. Everything it starts is in one job object,
//! so nothing is left running if Wilco.exe ends.
//!
//! The Mac's Settings window is here as submenus of choices (each one a radio group), which Narrator and the keyboard
//! reach like any menu. Its name, the one setting that is typed, is in settings.json ("Edit settings file…").
//! Settings live in %APPDATA%\Wilco\settings.json with the Mac's keys; logs in %APPDATA%\Wilco\wilco.log.

use super::apps::{self, wide};
use crate::again::Again;
use crate::alone::{self, Other, Verdict};
use crate::notify;
use crate::opening::{Next, Opening};
use crate::python;
use serde_json::{json, Map, Value};
use std::cell::RefCell;
use std::fs::OpenOptions;
use std::io::Write;
use std::os::windows::io::AsRawHandle;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::time::{Duration, Instant};
use windows::core::PCWSTR;
use windows::Win32::Foundation::{CloseHandle, HANDLE, HWND, LPARAM, LRESULT, POINT, WAIT_ABANDONED, WAIT_OBJECT_0, WPARAM};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::Com::{CoInitializeEx, COINIT_APARTMENTTHREADED};
use windows::Win32::System::JobObjects::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Registry::*;
use windows::Win32::System::Threading::{CreateMutexW, WaitForSingleObject};
use windows::Win32::UI::Controls::Dialogs::{GetOpenFileNameW, OFN_FILEMUSTEXIST, OFN_NOCHANGEDIR, OPENFILENAMEW};
use windows::Win32::UI::Shell::*;
use windows::Win32::UI::WindowsAndMessaging::*;

const WM_TRAY: u32 = WM_APP + 1;
const WM_ENDED: u32 = WM_APP + 2;
/// Sent by a second Wilco before it ends. HERE: this one is open and shows itself.
const WM_OPENED_AGAIN: u32 = WM_APP + 3;
const WM_SHOW: u32 = WM_APP + 4;
const HERE: usize = 1;
const TIMER_RESTART: usize = 1;
const TIMER_KILL: usize = 2;
const TIMER_AGAIN: usize = 3;
const TIMER_OPENING: usize = 4;
const FIRST_CMD: usize = 1000;
const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const RUN_KEY: &str = "Software\\Microsoft\\Windows\\CurrentVersion\\Run";

/// Choices that become the helpers' VD_ variables: (setting, variable, menu title, [(value, label)]). The first value
/// is the default; only a changed value is passed on.
const CHOICES: &[(&str, &str, &str, &[(&str, &str)])] = &[
    ("yes", "VD_YES", "Before it buys, sends or deletes", &[("", "Ask; a plain \u{201C}yes\u{201D} is enough"), ("named", "Ask; I say the action (\u{201C}yes, delete\u{201D})")]),
    ("confirmS", "VD_CONFIRM_S", "Wait for my answer", &[("25", "25 seconds"), ("15", "15 seconds"), ("45", "45 seconds"), ("90", "90 seconds")]),
    ("stopKey", "VD_STOP_KEY", "Key that stops it", &[("", "Esc"), ("f13", "F13, for a switch or a spare key"), ("off", "No key")]),
    ("rate", "VD_RATE", "Speaking speed", &[("", "Normal"), ("150", "Slower"), ("230", "Faster")]),
    ("patience", "VD_PATIENCE", "Wait for the rest of a sentence", &[("2", "2 s"), ("1", "1 s"), ("3", "3 s"), ("5", "5 s")]),
    ("pause", "VD_PAUSE", "A pause this long ends what I said", &[("800", "0.8 s"), ("600", "0.6 s"), ("1200", "1.2 s"), ("1600", "1.6 s")]),
    ("minLevel", "VD_MIN_LEVEL", "Microphone", &[("0.004", "Normal"), ("0.003", "I speak softly"), ("0.006", "A TV or radio is often on")]),
    ("sleepMin", "VD_SLEEP_MIN", "Fall asleep after", &[("5", "5 minutes with no request"), ("2", "2 minutes"), ("10", "10 minutes"), ("30", "30 minutes")]),
    ("closeMin", "VD_CLOSE_MIN", "Microphone while asleep", &[("0", "Stays on, to hear its name"), ("20", "Turns off after 20 minutes")]),
    ("theme", "VD_THEME", "The pill", &[("black", "Dark"), ("white", "White")]),
    ("textScale", "VD_TEXT_SCALE", "Text size", &[("1", "Normal"), ("1.4", "Larger"), ("1.8", "Largest")]),
];
/// Typed settings, from settings.json only.
const TYPED: &[(&str, &str)] = &[("name", "VD_NAME")];
/// On unless turned off.
const FLAGS: &[(&str, &str, &str)] = &[("sounds", "VD_SOUNDS", "Sounds")];

#[derive(Clone)]
enum Act {
    Start,
    Toggle,
    Stop,
    ToggleAny,
    ToggleApp(String),
    PickApp,
    Voice(Option<String>),
    GetVoices,
    Model(String),
    Login,
    Listens,
    Set(&'static str, &'static str),
    Flag(&'static str),
    EditSettings,
    Check,
    Heard,
    Quit,
}

#[derive(Default)]
struct Tray {
    hwnd: HWND,
    icon_on: HICON,
    icon_off: HICON,
    status: String,
    child_stdin: Option<ChildStdin>,
    job: Option<HANDLE>,
    running: bool,
    started: Option<Instant>,
    /// It was asked to end: Stop, or a changed setting.
    asked: bool,
    quitting: bool,
    restart_when_done: bool,
    again: Again,
    /// It ended by itself and starts again when the timer rings, as it was.
    waiting: Option<&'static str>,
    /// It opened then, is set to listen by itself, and something was still missing.
    opening: Option<(Opening, Instant)>,
    acts: Vec<Act>,
    taskbar_created: u32,
    overlay_id: String,
}

thread_local! {
    static TRAY: RefCell<Tray> = RefCell::new(Tray::default());
}

// ---------------------------------------------------------------- where things are

/// The scripts and helpers: the folder Wilco.exe is in.
fn helpers() -> PathBuf {
    std::env::current_exe().ok().and_then(|p| p.parent().map(Path::to_path_buf)).unwrap_or_else(|| PathBuf::from("."))
}

/// Logs, settings and sound pieces: %APPDATA%\Wilco (VD_HOME overrides it, for tests).
fn home() -> PathBuf {
    let h = std::env::var("VD_HOME").ok().filter(|s| !s.is_empty()).map(PathBuf::from).unwrap_or_else(|| {
        PathBuf::from(std::env::var("APPDATA").unwrap_or_else(|_| ".".into())).join("Wilco")
    });
    let _ = std::fs::create_dir_all(&h);
    h
}

/// "Show what it heard": the last lines with their words, for the person, as long as Wilco is open. wilco.log, which stays,
/// only counts words.
fn heard_file() -> PathBuf {
    home().join("run").join("what-it-heard.log")
}
fn forget_heard() {
    let _ = std::fs::remove_file(heard_file());
}

fn on_path(names: &[&str]) -> Option<PathBuf> {
    let path = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path) {
        for n in names {
            let p = dir.join(n);
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}

/// Claude Code: the native installer's place first, then PATH (claude.exe before an npm .cmd shim).
pub fn claude_path() -> Option<PathBuf> {
    let home = std::env::var("USERPROFILE").unwrap_or_default();
    let local = PathBuf::from(&home).join(".local").join("bin").join("claude.exe");
    if local.is_file() {
        return Some(local);
    }
    on_path(&["claude.exe"]).or_else(|| on_path(&["claude.cmd"]))
}

/// Speech to text: Larynx with `serve` (VD_LARYNX), else Windows' own recognizer through stt.ps1.
fn recognizer() -> Option<String> {
    if let Ok(l) = std::env::var("VD_LARYNX") {
        if !l.is_empty() {
            return Some(format!("Larynx ({l})"));
        }
    }
    let key = wide("SOFTWARE\\Microsoft\\Speech\\Recognizers\\Tokens");
    unsafe {
        let mut h = HKEY::default();
        if RegOpenKeyExW(HKEY_LOCAL_MACHINE, PCWSTR(key.as_ptr()), Some(0), KEY_READ, &mut h).is_err() {
            return None;
        }
        let mut n = 0u32;
        let _ = RegQueryInfoKeyW(h, None, None, None, Some(&mut n), None, None, None, None, None, None, None);
        let _ = RegCloseKey(h);
        (n > 0).then(|| "Windows speech recognition".to_string())
    }
}

// ---------------------------------------------------------------- settings

fn settings_path() -> PathBuf {
    home().join("settings.json")
}

fn load() -> Map<String, Value> {
    std::fs::read_to_string(settings_path()).ok().and_then(|s| serde_json::from_str::<Value>(&s).ok()).and_then(|v| v.as_object().cloned()).unwrap_or_default()
}

fn save(m: &Map<String, Value>) {
    let p = settings_path();
    let tmp = p.with_extension("json.tmp");
    if std::fs::write(&tmp, serde_json::to_string_pretty(&Value::Object(m.clone())).unwrap_or_default()).is_ok() {
        let _ = std::fs::rename(&tmp, &p);
    }
}

fn get_str(m: &Map<String, Value>, k: &str) -> String {
    m.get(k).and_then(|v| v.as_str()).unwrap_or("").to_string()
}

fn chosen_apps(m: &Map<String, Value>) -> Vec<String> {
    m.get("apps").and_then(|v| v.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(String::from)).collect()).unwrap_or_default()
}

/// Any app on the PC (the default), or only the ones chosen.
fn any_app(m: &Map<String, Value>) -> bool {
    m.get("anyApp").and_then(|v| v.as_bool()).unwrap_or(true)
}

fn model(m: &Map<String, Value>) -> String {
    let v = get_str(m, "model");
    if v.is_empty() { "sonnet".into() } else { v }
}

// ---------------------------------------------------------------- the icon: Wilco's tick-w

fn light_taskbar() -> bool {
    let key = wide("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize");
    let name = wide("SystemUsesLightTheme");
    let mut v = 0u32;
    let mut n = 4u32;
    unsafe {
        RegGetValueW(HKEY_CURRENT_USER, PCWSTR(key.as_ptr()), PCWSTR(name.as_ptr()), RRF_RT_REG_DWORD, None,
                     Some(&mut v as *mut _ as *mut _), Some(&mut n)).is_ok() && v == 1
    }
}

/// assets/mark.svg: M14,41 L30.5,72 L47,46 L63.5,72 L88,24 in a 7 17 88 62 box, stroke 13, round ends.
fn mark_icon(filled: bool) -> HICON {
    let size = unsafe { GetSystemMetrics(SM_CXSMICON) }.max(16) as usize;
    let pts = [(14.0, 41.0), (30.5, 72.0), (47.0, 46.0), (63.5, 72.0), (88.0, 24.0)];
    let s = size as f64 / 88.0 * 0.95;
    let (ox, oy) = ((size as f64 - 81.0 * s) / 2.0, (size as f64 - 62.0 * s) / 2.0);
    let p: Vec<(f64, f64)> = pts.iter().map(|(x, y)| (ox + (x - 7.0) * s, oy + (y - 17.0) * s)).collect();
    let half = 13.0 * s / 2.0;
    let (r, g, b) = if light_taskbar() { (0u32, 0u32, 0u32) } else { (255, 255, 255) };
    let alpha = if filled { 255.0 } else { 115.0 };
    let mut px = vec![0u32; size * size];
    for yy in 0..size {
        for xx in 0..size {
            let (cx, cy) = (xx as f64 + 0.5, yy as f64 + 0.5);
            let mut d = f64::MAX;
            for w in p.windows(2) {
                let ((ax, ay), (bx, by)) = (w[0], w[1]);
                let (vx, vy) = (bx - ax, by - ay);
                let t = (((cx - ax) * vx + (cy - ay) * vy) / (vx * vx + vy * vy)).clamp(0.0, 1.0);
                let (qx, qy) = (ax + t * vx - cx, ay + t * vy - cy);
                d = d.min((qx * qx + qy * qy).sqrt());
            }
            let cover = (half - d + 0.5).clamp(0.0, 1.0);
            let a = (alpha * cover) as u32;
            px[yy * size + xx] = (a << 24) | (r << 16) | (g << 8) | b;
        }
    }
    unsafe {
        let bi = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: size as i32,
                biHeight: -(size as i32),
                biPlanes: 1,
                biBitCount: 32,
                ..Default::default()
            },
            ..Default::default()
        };
        let mut bits: *mut core::ffi::c_void = std::ptr::null_mut();
        let Ok(color) = CreateDIBSection(None, &bi, DIB_RGB_COLORS, &mut bits, None, 0) else { return HICON::default() };
        std::ptr::copy_nonoverlapping(px.as_ptr(), bits as *mut u32, px.len());
        let mask = CreateBitmap(size as i32, size as i32, 1, 1, None);
        let info = ICONINFO { fIcon: true.into(), xHotspot: 0, yHotspot: 0, hbmMask: mask, hbmColor: color };
        let icon = CreateIconIndirect(&info).unwrap_or_default();
        let _ = DeleteObject(color.into());
        let _ = DeleteObject(mask.into());
        icon
    }
}

fn tip_data(hwnd: HWND, icon: HICON, tip: &str) -> NOTIFYICONDATAW {
    let mut d = NOTIFYICONDATAW {
        cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
        hWnd: hwnd,
        uID: 1,
        uFlags: NIF_ICON | NIF_MESSAGE | NIF_TIP | NIF_SHOWTIP,
        uCallbackMessage: WM_TRAY,
        hIcon: icon,
        ..Default::default()
    };
    for (i, c) in tip.encode_utf16().take(127).enumerate() {
        d.szTip[i] = c;
    }
    d
}

// While Windows shows an icon, it can hand this thread a message, and `proc` needs TRAY: it is never held meanwhile.
fn add_icon() {
    let mut d = TRAY.with(|t| {
        let t = t.borrow();
        tip_data(t.hwnd, t.icon_off, &format!("Wilco: {}", t.status))
    });
    unsafe {
        let _ = Shell_NotifyIconW(NIM_ADD, &d);
        d.Anonymous.uVersion = NOTIFYICON_VERSION_4;
        let _ = Shell_NotifyIconW(NIM_SETVERSION, &d);
    }
}

fn set_status(s: &str) {
    let d = TRAY.with(|t| {
        let mut t = t.borrow_mut();
        t.status = s.to_string();
        let low = s.to_lowercase();
        let on = t.running && !low.starts_with("asleep") && !low.starts_with("not listening") && s != "Off";
        tip_data(t.hwnd, if on { t.icon_on } else { t.icon_off }, &format!("Wilco: {s}"))
    });
    unsafe {
        let _ = Shell_NotifyIconW(NIM_MODIFY, &d);
    }
}

/// A few words beside the clock that go away by themselves: nobody has to close them, and the keyboard stays where it is.
fn balloon(title: &str, text: &str) {
    let mut d = TRAY.with(|t| {
        let t = t.borrow();
        tip_data(t.hwnd, t.icon_on, &format!("Wilco: {}", t.status))
    });
    d.uFlags = NIF_INFO;
    d.dwInfoFlags = NIIF_INFO | NIIF_NOSOUND;
    for (i, c) in title.encode_utf16().take(63).enumerate() {
        d.szInfoTitle[i] = c;
    }
    for (i, c) in text.encode_utf16().take(255).enumerate() {
        d.szInfo[i] = c;
    }
    unsafe {
        let _ = Shell_NotifyIconW(NIM_MODIFY, &d);
    }
}

// ---------------------------------------------------------------- the menu, built fresh each time it opens

fn item(menu: HMENU, acts: &mut Vec<Act>, title: &str, act: Act, checked: bool, enabled: bool, radio: bool) {
    acts.push(act);
    let id = FIRST_CMD + acts.len() - 1;
    let t = wide(title);
    let mut f = MF_STRING;
    if checked {
        f |= MF_CHECKED;
    }
    if !enabled {
        f |= MF_GRAYED;
    }
    unsafe {
        let _ = AppendMenuW(menu, f, id, PCWSTR(t.as_ptr()));
        if radio && checked {
            let mut mi = MENUITEMINFOW {
                cbSize: std::mem::size_of::<MENUITEMINFOW>() as u32,
                fMask: MIIM_FTYPE,
                fType: MFT_RADIOCHECK,
                ..Default::default()
            };
            let _ = SetMenuItemInfoW(menu, id as u32, false, &mut mi);
        }
    }
}

fn label(menu: HMENU, title: &str) {
    let t = wide(title);
    unsafe {
        let _ = AppendMenuW(menu, MF_STRING | MF_GRAYED, 0, PCWSTR(t.as_ptr()));
    }
}

fn sep(menu: HMENU) {
    unsafe {
        let _ = AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null());
    }
}

fn sub(menu: HMENU, title: &str, s: HMENU) {
    let t = wide(title);
    unsafe {
        let _ = AppendMenuW(menu, MF_POPUP, s.0 as usize, PCWSTR(t.as_ptr()));
    }
}

fn build_menu() -> HMENU {
    let m = load();
    let (status, running, waiting) = TRAY.with(|t| (t.borrow().status.clone(), t.borrow().running, t.borrow().waiting.is_some()));
    let mut acts = vec![];
    unsafe {
        let menu = CreatePopupMenu().unwrap_or_default();
        label(menu, &format!("Wilco: {status}"));
        sep(menu);
        if waiting {
            item(menu, &mut acts, "Start now", Act::Start, false, true, false);
            item(menu, &mut acts, "Don't start again", Act::Stop, false, true, false);
        } else if !running {
            item(menu, &mut acts, "Start listening", Act::Start, false, true, false);
        } else {
            let asleep = status.to_lowercase().starts_with("asleep") || status.starts_with("Not listening");
            item(menu, &mut acts, if asleep { "Listen again" } else { "Pause listening" }, Act::Toggle, false, true, false);
            item(menu, &mut acts, "Stop Wilco", Act::Stop, false, true, false);
        }
        sep(menu);

        // Apps it may use: only these, never anything else.
        let am = CreatePopupMenu().unwrap_or_default();
        let any = any_app(&m);
        item(am, &mut acts, "Any app (not terminals or password managers)", Act::ToggleAny, any, true, false);
        sep(am);
        label(am, "Or only these:");
        let chosen = chosen_apps(&m);
        let mut names = chosen.clone();
        for w in apps::app_windows() {
            if !w.name.eq_ignore_ascii_case("wilco") && !names.iter().any(|n| n.eq_ignore_ascii_case(&w.name)) && !crate::gates::never_exe(&w.exe) {
                names.push(w.name);
            }
        }
        names.sort_by_key(|n| n.to_lowercase());
        for n in names {
            let on = chosen.contains(&n);
            item(am, &mut acts, &n, Act::ToggleApp(n.clone()), on, !any, false);
        }
        sep(am);
        item(am, &mut acts, "Another app\u{2026}", Act::PickApp, false, true, false);
        sub(menu, "Apps Wilco may use", am);

        // The voice it answers in.
        let vm = CreatePopupMenu().unwrap_or_default();
        let voice = get_str(&m, "voice");
        item(vm, &mut acts, "Windows' default voice", Act::Voice(None), voice.is_empty(), true, true);
        for (name, _) in super::vd_main::voices() {
            let on = voice == name;
            item(vm, &mut acts, &name, Act::Voice(Some(name.clone())), on, true, true);
        }
        item(vm, &mut acts, "Don't speak", Act::Voice(Some("-".into())), voice == "-", true, true);
        sep(vm);
        item(vm, &mut acts, "Get more voices\u{2026}", Act::GetVoices, false, true, false);
        sub(menu, "Voice", vm);

        let mm = CreatePopupMenu().unwrap_or_default();
        let cur = model(&m);
        for (k, l) in [("sonnet", "Sonnet (fastest in our tests)"), ("haiku", "Haiku"), ("opus", "Opus")] {
            item(mm, &mut acts, l, Act::Model(k.into()), cur == k, true, true);
        }
        sub(menu, "Claude model", mm);
        sep(menu);

        item(menu, &mut acts, "Open at login", Act::Login, login_on(), true, false);
        item(menu, &mut acts, "Start listening when Wilco opens", Act::Listens, listens_when_opened(&m), true, false);
        // Settings: the Mac's Settings window, as submenus of choices.
        let sm = CreatePopupMenu().unwrap_or_default();
        for (key, _, title, opts) in CHOICES {
            let c = CreatePopupMenu().unwrap_or_default();
            let mut cur = get_str(&m, key);
            if !opts.iter().any(|(v, _)| *v == cur) {
                cur = opts[0].0.to_string();
            }
            for (v, l) in opts.iter() {
                item(c, &mut acts, l, Act::Set(key, v), cur == *v, true, true);
            }
            sub(sm, title, c);
        }
        for (key, _, title) in FLAGS {
            let on = m.get(*key).and_then(|v| v.as_bool()).unwrap_or(true);
            item(sm, &mut acts, title, Act::Flag(key), on, true, false);
        }
        sep(sm);
        item(sm, &mut acts, "Edit settings file (its name and more)\u{2026}", Act::EditSettings, false, true, false);
        label(sm, "Changes apply the next time it starts listening; if it is listening now, it restarts.");
        sub(menu, "Settings", sm);
        item(menu, &mut acts, "Check setup\u{2026}", Act::Check, false, true, false);
        item(menu, &mut acts, "Show what it heard", Act::Heard, false, true, false);
        sep(menu);
        item(menu, &mut acts, "Quit Wilco", Act::Quit, false, true, false);
        TRAY.with(|t| t.borrow_mut().acts = acts);
        menu
    }
}

fn show_menu(hwnd: HWND) {
    let menu = build_menu();
    unsafe {
        let mut pt = POINT::default();
        let _ = GetCursorPos(&mut pt);
        // The menu closes when the person clicks elsewhere only if this window is in front.
        let _ = SetForegroundWindow(hwnd);
        let cmd = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, pt.x, pt.y, None, hwnd, None);
        let _ = PostMessageW(Some(hwnd), WM_NULL, WPARAM(0), LPARAM(0));
        let _ = DestroyMenu(menu);
        let n = cmd.0 as usize;
        if n >= FIRST_CMD {
            let act = TRAY.with(|t| t.borrow().acts.get(n - FIRST_CMD).cloned());
            if let Some(a) = act {
                run_act(a);
            }
        }
    }
}

fn message(title: &str, text: &str, buttons: MESSAGEBOX_STYLE) -> MESSAGEBOX_RESULT {
    let (t, x) = (wide(title), wide(text));
    let hwnd = TRAY.with(|t| t.borrow().hwnd);
    unsafe { MessageBoxW(Some(hwnd), PCWSTR(x.as_ptr()), PCWSTR(t.as_ptr()), buttons | MB_SETFOREGROUND) }
}

fn open(target: &str) {
    let t = wide(target);
    let verb = wide("open");
    unsafe {
        ShellExecuteW(None, PCWSTR(verb.as_ptr()), PCWSTR(t.as_ptr()), PCWSTR::null(), PCWSTR::null(), SW_SHOWNORMAL);
    }
}

fn run_act(a: Act) {
    let mut m = load();
    match a {
        Act::Start => start(),
        Act::Toggle => toggle(),
        Act::Stop => stop(),
        Act::ToggleAny => {
            m.insert("anyApp".into(), json!(!any_app(&m)));
            save(&m);
            restart_if_running();
        }
        Act::ToggleApp(n) => {
            let mut a = chosen_apps(&m);
            if let Some(i) = a.iter().position(|x| *x == n) {
                a.remove(i);
            } else {
                a.push(n);
            }
            m.insert("apps".into(), json!(a));
            save(&m);
            restart_if_running();
        }
        Act::PickApp => {
            if let Some(name) = pick_app() {
                let mut a = chosen_apps(&m);
                if !a.contains(&name) {
                    a.push(name);
                    m.insert("apps".into(), json!(a));
                    save(&m);
                    restart_if_running();
                }
            }
        }
        Act::Voice(v) => {
            m.insert("voice".into(), json!(v.clone().unwrap_or_default()));
            save(&m);
            if let Some(v) = v.filter(|v| v != "-") {
                let _ = Command::new(helpers().join("vd.exe")).args(["say", "-v", &v, "--", "Hello. This is how I sound."])
                    .creation_flags(CREATE_NO_WINDOW).spawn();
            }
            restart_if_running();
        }
        Act::GetVoices => {
            let r = message("Get more voices", "Windows' voices are in Settings: Time & language > Speech > Manage voices > Add voices. Natural voices that Narrator uses may not be offered to other apps; Wilco lists every voice it can use under Voice.", MB_OKCANCEL);
            if r == IDOK {
                open("ms-settings:speech");
            }
        }
        Act::Model(k) => {
            m.insert("model".into(), json!(k));
            save(&m);
            restart_if_running();
        }
        Act::Login => {
            let on = !login_on();
            set_login(on);
            if on {
                say_if_blocked();
            }
        }
        Act::Listens => toggle_listens(),
        Act::Set(k, v) => {
            m.insert(k.into(), json!(v));
            save(&m);
            settings_changed();
        }
        Act::Flag(k) => {
            let on = m.get(k).and_then(|v| v.as_bool()).unwrap_or(true);
            m.insert(k.into(), json!(!on));
            save(&m);
            settings_changed();
        }
        Act::EditSettings => {
            if !settings_path().exists() {
                m.insert("name".into(), json!(""));
                save(&m);
            }
            let _ = Command::new("notepad.exe").arg(settings_path()).spawn();
        }
        Act::Check => welcome(),
        Act::Heard => {
            let f = heard_file();
            if !f.exists() {
                let _ = std::fs::create_dir_all(home().join("run"));
                let _ = std::fs::write(&f, "What Wilco hears is written here while it is open, and deleted when you quit it.\r\n");
            }
            open(&f.to_string_lossy());
        }
        Act::Quit => quit(),
    }
}

/// A burst of changes restarts listening once.
fn settings_changed() {
    let hwnd = TRAY.with(|t| t.borrow().hwnd);
    unsafe {
        SetTimer(Some(hwnd), TIMER_RESTART, 1500, None);
    }
}

fn pick_app() -> Option<String> {
    let mut buf = vec![0u16; 1024];
    let filter: Vec<u16> = "Apps\0*.exe;*.lnk\0".encode_utf16().chain([0]).collect();
    let title = wide("Choose an app Wilco may use");
    let hwnd = TRAY.with(|t| t.borrow().hwnd);
    let start = wide(&format!("{}\\Microsoft\\Windows\\Start Menu\\Programs", std::env::var("ProgramData").unwrap_or_default()));
    let mut ofn = OPENFILENAMEW {
        lStructSize: std::mem::size_of::<OPENFILENAMEW>() as u32,
        hwndOwner: hwnd,
        lpstrFilter: PCWSTR(filter.as_ptr()),
        lpstrFile: windows::core::PWSTR(buf.as_mut_ptr()),
        nMaxFile: buf.len() as u32,
        lpstrTitle: PCWSTR(title.as_ptr()),
        lpstrInitialDir: PCWSTR(start.as_ptr()),
        Flags: OFN_FILEMUSTEXIST | OFN_NOCHANGEDIR,
        ..Default::default()
    };
    unsafe {
        if !GetOpenFileNameW(&mut ofn).as_bool() {
            return None;
        }
    }
    let n = buf.iter().position(|c| *c == 0).unwrap_or(0);
    let path = PathBuf::from(String::from_utf16_lossy(&buf[..n]));
    let stem = path.file_stem()?.to_string_lossy().to_string();
    if path.extension().map(|e| e.eq_ignore_ascii_case("exe")).unwrap_or(false) {
        return Some(apps::description(&path.to_string_lossy()).unwrap_or(stem));
    }
    Some(stem) // a shortcut's name is what the Start menu shows
}

// ---------------------------------------------------------------- open at login: HKCU ...\Run

fn login_on() -> bool {
    let key = wide(RUN_KEY);
    let name = wide("Wilco");
    unsafe { RegGetValueW(HKEY_CURRENT_USER, PCWSTR(key.as_ptr()), PCWSTR(name.as_ptr()), RRF_RT_REG_SZ, None, None, None).is_ok() }
}

/// Windows has its own switch for what opens at login (Settings > Apps > Startup). Off there, the entry above does nothing.
fn login_blocked() -> bool {
    let key = wide("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\Run");
    let name = wide("Wilco");
    let (mut buf, mut len) = ([0u8; 12], 12u32);
    let r = unsafe { RegGetValueW(HKEY_CURRENT_USER, PCWSTR(key.as_ptr()), PCWSTR(name.as_ptr()), RRF_RT_REG_BINARY, None, Some(buf.as_mut_ptr().cast()), Some(&mut len)) };
    r.is_ok() && buf[0] & 1 == 1
}

fn set_login(on: bool) {
    let key = wide(RUN_KEY);
    let name = wide("Wilco");
    unsafe {
        if on {
            let exe = std::env::current_exe().map(|p| p.to_string_lossy().to_string()).unwrap_or_default();
            let val: Vec<u16> = format!("\"{exe}\"").encode_utf16().chain([0]).collect();
            let bytes = std::slice::from_raw_parts(val.as_ptr() as *const u8, val.len() * 2);
            let mut h = HKEY::default();
            if RegCreateKeyExW(HKEY_CURRENT_USER, PCWSTR(key.as_ptr()), Some(0), PCWSTR::null(), REG_OPTION_NON_VOLATILE, KEY_SET_VALUE, None, &mut h, None).is_ok() {
                let _ = RegSetValueExW(h, PCWSTR(name.as_ptr()), Some(0), REG_SZ, Some(bytes));
                let _ = RegCloseKey(h);
            }
        } else {
            let _ = RegDeleteKeyValueW(HKEY_CURRENT_USER, PCWSTR(key.as_ptr()), PCWSTR(name.as_ptr()));
        }
    }
}

// ---------------------------------------------------------------- listening as soon as it opens

/// Off until somebody turns it on: a microphone never opens by itself unless a person chose that.
fn listens_when_opened(m: &Map<String, Value>) -> bool {
    m.get("listenOnOpening").and_then(|v| v.as_bool()).unwrap_or(false)
}

/// For somebody who can't click: after a restart Wilco opens and listens. That takes both, so it turns on "Open at login"
/// too. Nothing changes for the Wilco that runs now.
fn toggle_listens() {
    let mut m = load();
    let on = !listens_when_opened(&m);
    m.insert("listenOnOpening".into(), json!(on));
    save(&m);
    if on {
        if !login_on() {
            set_login(true);
        }
        say_if_blocked();
    }
}

fn say_if_blocked() {
    if login_blocked() && message("Windows doesn't let Wilco open at login", "Somebody turned that off in Settings. Turn on Wilco there, under Apps > Startup. Open it now?", MB_YESNO) == IDYES {
        open("ms-settings:startupapps");
    }
}

/// It opened and is set to listen: it starts once nothing is missing. A person who starts or stops it, or turns this off
/// meanwhile, ends that.
fn look() {
    let m = load();
    let (hwnd, waited) = TRAY.with(|t| {
        let t = t.borrow();
        (t.hwnd, t.opening.as_ref().map(|o| o.1.elapsed()))
    });
    let Some(waited) = waited.filter(|_| listens_when_opened(&m)) else {
        TRAY.with(|t| t.borrow_mut().opening = None);
        return;
    };
    let mut needs: Vec<&str> = missing().iter().map(|n| n.what).collect();
    if !any_app(&m) && chosen_apps(&m).is_empty() {
        needs.push("choose the apps it may use, in its menu");
    }
    match TRAY.with(|t| t.borrow_mut().opening.as_mut().map(|o| o.0.next(waited, &needs))) {
        Some(Next::Start) => {
            TRAY.with(|t| t.borrow_mut().opening = None);
            if listen(None).is_err() {
                come_back(Duration::ZERO, "Starting"); // a little later once more
            }
        }
        Some(Next::Look { after, say }) => {
            if let Some(s) = say {
                say_aloud(&s);
            }
            unsafe {
                SetTimer(Some(hwnd), TIMER_OPENING, after.as_millis() as u32, None);
            }
        }
        None => {}
    }
}

// ---------------------------------------------------------------- setup: what is missing, in plain words

struct Need {
    what: &'static str,
    fix: &'static str,
    url: &'static str,
}

fn reg_str(root: HKEY, key: &str, name: &str) -> Option<String> {
    let (k, n) = (wide(key), wide(name));
    let mut buf = [0u16; 64];
    let mut len = (buf.len() * 2) as u32;
    unsafe {
        RegGetValueW(root, PCWSTR(k.as_ptr()), PCWSTR(n.as_ptr()), RRF_RT_REG_SZ, None, Some(buf.as_mut_ptr() as *mut _), Some(&mut len)).ok().ok()?;
    }
    let n = buf.iter().position(|c| *c == 0).unwrap_or(0);
    Some(String::from_utf16_lossy(&buf[..n]))
}

/// The privacy switches for the microphone (the whole PC, this person, and desktop apps), read without opening it
/// (the Mac app only reads the permission too). A switch never set counts as on.
fn mic_allowed() -> bool {
    let base = "Software\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\microphone";
    let off = |root: HKEY, key: &str| reg_str(root, key, "Value").map(|v| v.eq_ignore_ascii_case("Deny")).unwrap_or(false);
    !(off(HKEY_LOCAL_MACHINE, base) || off(HKEY_CURRENT_USER, base) || off(HKEY_CURRENT_USER, &format!("{base}\\NonPackaged")))
}

fn missing() -> Vec<Need> {
    let mut out = vec![];
    if !mic_allowed() {
        out.push(Need { what: "Microphone", fix: "so Wilco can hear you (Settings > Privacy & security > Microphone: let desktop apps use it)", url: "ms-settings:privacy-microphone" });
    }
    if recognizer().is_none() {
        out.push(Need { what: "Speech recognition", fix: "turns your speech into words on this PC (Settings > Time & language > Speech)", url: "ms-settings:speech" });
    }
    if claude_path().is_none() {
        out.push(Need { what: "Claude Code", fix: "does the work; signs in with your Claude account", url: "https://docs.claude.com/en/docs/claude-code/setup" });
    }
    if python::find().is_none() {
        out.push(Need { what: "Python", fix: "Wilco's listening runs on it: version 3.9 or newer (python.org)", url: "https://www.python.org/downloads/windows/" });
    }
    out
}

fn welcome() {
    let needs = missing();
    let m = load();
    let any = any_app(&m);
    let chosen = chosen_apps(&m);
    let running = TRAY.with(|t| t.borrow().running);
    if needs.is_empty() && (any || !chosen.is_empty()) {
        let who = if any { "It may use any app except terminals and password managers".to_string() } else { format!("It may use: {}", chosen.join(", ")) };
        let key = match get_str(&m, "stopKey").as_str() {
            "off" => "",
            "f13" => ", or press F13",
            _ => ", or press Esc",
        };
        let text = format!("{who}.\n\nChoose Start listening in Wilco's menu (the tick-w by the clock), then just talk. When you pause, what you said is sent. Say \u{201C}stop\u{201D} at any time{key}. Anything that spends, sends or deletes waits for your yes.{}",
            if running { "" } else { "\n\nStart listening now?" });
        let r = message("Wilco is ready", &text, if running { MB_OK } else { MB_YESNO });
        if r == IDYES && !running {
            start();
        }
        return;
    }
    if let Some(n) = needs.first() {
        let list: Vec<String> = needs.iter().map(|x| format!("\u{2022} {}: {}", x.what, x.fix)).collect();
        let head = if needs.len() == 1 { "One thing before Wilco can work".to_string() } else { format!("{} things before Wilco can work", needs.len()) };
        let text = format!("{}\n\nNext: {}. Set it up now? Come back to this from Wilco's menu (Check setup\u{2026}) after each one.", list.join("\n"), n.what);
        if message(&head, &text, MB_YESNO) == IDYES {
            open(n.url);
        }
        return;
    }
    message("Which apps may Wilco use?", "Wilco only touches the apps you choose, under \u{201C}Apps Wilco may use\u{201D} in its menu. Pick one or two to start, for example your web browser.", MB_OK);
}

// ---------------------------------------------------------------- listening

/// A person's choice: what is missing, or went wrong, is said in a window.
fn start() {
    if TRAY.with(|t| t.borrow().running) {
        return;
    }
    let m = load();
    if !missing().is_empty() || (!any_app(&m) && chosen_apps(&m).is_empty()) {
        welcome();
        return;
    }
    no_longer_waiting();
    TRAY.with(|t| {
        let mut t = t.borrow_mut();
        t.again.by_hand();
        t.opening = None;
    });
    if let Err(e) = listen(None) {
        set_status("Off");
        message("Wilco could not start", &e.to_string(), MB_OK | MB_ICONWARNING);
    }
}

/// Runs its own program (talk.ps1, then hear.py) with the settings as they are now. `back`: it ended by itself, and was
/// like this. No window from here: when it starts again by itself, nobody may be able to close one.
fn listen(back: Option<&'static str>) -> std::io::Result<()> {
    let m = load();
    let any = any_app(&m);
    let chosen = chosen_apps(&m);
    let h = home();
    let id = TRAY.with(|t| t.borrow().overlay_id.clone());
    let mut cmd = Command::new("powershell.exe");
    cmd.args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File"]).arg(helpers().join("talk.ps1"));
    if !any {
        cmd.args(&chosen);
    }
    // An app started at login has the PATH it had then: Claude Code's folder goes first.
    if let Some(c) = claude_path().and_then(|p| p.parent().map(Path::to_path_buf)) {
        let path = std::env::var_os("PATH").unwrap_or_default();
        let mut parts = vec![c];
        parts.extend(std::env::split_paths(&path));
        if let Ok(p) = std::env::join_paths(parts) {
            cmd.env("PATH", p);
        }
    }
    if let Some(p) = python::find() {
        cmd.env("VD_PYTHON", p.path); // talk.ps1 takes this one, and looks for none itself
    }
    cmd.env("VD_LISTEN", "1").env("VD_LISTEN_NOW", if back == Some("paused") { "0" } else { "1" });
    cmd.env("VD_HOME", &h).env("VD_ID", &id).env("VD_MODEL", model(&m)).env("VD_CAME_BACK", back.unwrap_or_default());
    cmd.env("VD_HEARD", heard_file());
    let voice = get_str(&m, "voice");
    if voice == "-" {
        cmd.env("VD_SPEAK", "0");
    } else if !voice.is_empty() {
        cmd.env("VD_VOICE", &voice);
    }
    for (key, env, _, opts) in CHOICES {
        let v = get_str(&m, key);
        if !v.is_empty() && opts.iter().any(|(o, _)| *o == v) && v != opts[0].0 {
            cmd.env(env, &v);
        }
    }
    for (key, env) in TYPED {
        let v = get_str(&m, key);
        if !v.is_empty() {
            cmd.env(env, &v);
        }
    }
    for (key, env, _) in FLAGS {
        if m.get(*key).and_then(|v| v.as_bool()) == Some(false) {
            cmd.env(env, "0");
        }
    }
    if any {
        cmd.env("VD_ANY", "1");
    }
    cmd.env_remove("CLAUDECODE");
    if std::env::var("VD_NO_LOG").is_ok_and(|v| v == "1") {
        cmd.stdout(Stdio::null()).stderr(Stdio::null());
    } else {
        let log = h.join("wilco.log");
        let mut f = OpenOptions::new().create(true).append(true).open(&log)?;
        let when = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
        let why = back.map(|b| format!(" again, it ended by itself ({b})")).unwrap_or_default();
        let _ = writeln!(f, "\n--- {when} start{why}: {} ({})", if any { "any app".to_string() } else { chosen.join(", ") }, model(&m));
        let (out, err) = (f.try_clone()?, f.try_clone()?);
        cmd.stdout(Stdio::from(out)).stderr(Stdio::from(err));
    }
    cmd.stdin(Stdio::piped()).creation_flags(CREATE_NO_WINDOW);
    let mut child: Child = cmd.spawn()?;
    let job = unsafe {
        let job = CreateJobObjectW(None, PCWSTR::null()).ok();
        if let Some(j) = job {
            let mut lim = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
            lim.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            let _ = SetInformationJobObject(j, JobObjectExtendedLimitInformation, &lim as *const _ as *const _, std::mem::size_of_val(&lim) as u32);
            let _ = AssignProcessToJobObject(j, HANDLE(child.as_raw_handle()));
        }
        job
    };
    let stdin = child.stdin.take();
    let hwnd = TRAY.with(|t| t.borrow().hwnd);
    let hw = hwnd.0 as isize;
    std::thread::spawn(move || {
        let code = child.wait().ok().and_then(|s| s.code()).unwrap_or(1); // 0: "goodbye", or its input was closed
        unsafe {
            let _ = PostMessageW(Some(HWND(hw as *mut _)), WM_ENDED, WPARAM(code as u32 as usize), LPARAM(0));
        }
    });
    TRAY.with(|t| {
        let mut t = t.borrow_mut();
        t.child_stdin = stdin;
        t.job = job;
        t.running = true;
        t.started = Some(Instant::now());
        t.asked = false;
        t.restart_when_done = false;
    });
    set_status("Starting\u{2026}");
    Ok(())
}

/// Its program ended without being asked to.
fn come_back(ran: Duration, status: &str) {
    let (hwnd, next) = TRAY.with(|t| {
        let mut t = t.borrow_mut();
        let next = t.again.next(ran, status);
        t.waiting = Some(next.back);
        (t.hwnd, next)
    });
    if next.say_so {
        say_aloud("Wilco keeps stopping. I'll keep trying, and tell you when it's back.");
    }
    set_status("Starting again\u{2026}");
    unsafe {
        SetTimer(Some(hwnd), TIMER_AGAIN, next.wait.as_millis() as u32, None);
    }
}

fn no_longer_waiting() -> bool {
    let (hwnd, was) = TRAY.with(|t| {
        let mut t = t.borrow_mut();
        (t.hwnd, t.waiting.take().is_some())
    });
    if was {
        unsafe {
            let _ = KillTimer(Some(hwnd), TIMER_AGAIN);
        }
    }
    was
}

/// In the person's own voice, while its own program does not run.
fn say_aloud(text: &str) {
    let voice = get_str(&load(), "voice");
    if voice == "-" {
        return;
    }
    let mut cmd = Command::new(helpers().join("vd.exe"));
    cmd.arg("say");
    if !voice.is_empty() {
        cmd.args(["-v", voice.as_str()]);
    }
    let _ = cmd.args(["--", text]).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).creation_flags(CREATE_NO_WINDOW).spawn();
}

/// Enter, as in the terminal: listening on or off, or wake it from sleep.
fn toggle() {
    TRAY.with(|t| {
        if let Some(i) = t.borrow_mut().child_stdin.as_mut() {
            let _ = i.write_all(b"\n");
            let _ = i.flush();
        }
    });
}

fn stop() {
    TRAY.with(|t| {
        let mut t = t.borrow_mut();
        t.restart_when_done = false;
        t.opening = None;
    });
    if no_longer_waiting() {
        set_status("Off");
    } else {
        end();
    }
}

fn end() {
    let hwnd = TRAY.with(|t| {
        let mut t = t.borrow_mut();
        t.asked = true;
        t.child_stdin = None; // hear.py ends cleanly when its input ends
        t.hwnd
    });
    unsafe {
        SetTimer(Some(hwnd), TIMER_KILL, 3000, None);
    }
}

fn kill_job() {
    TRAY.with(|t| {
        if let Some(j) = t.borrow_mut().job.take() {
            unsafe {
                let _ = TerminateJobObject(j, 1);
                let _ = CloseHandle(j);
            }
        }
    });
}

fn restart_if_running() {
    let running = TRAY.with(|t| t.borrow().running);
    if running {
        TRAY.with(|t| t.borrow_mut().restart_when_done = true);
        end();
    }
}

fn quit() {
    TRAY.with(|t| {
        let mut t = t.borrow_mut();
        t.quitting = true;
        t.child_stdin = None;
    });
    let deadline = Instant::now() + Duration::from_secs(3);
    while TRAY.with(|t| t.borrow().running) && Instant::now() < deadline {
        unsafe {
            let mut msg = MSG::default();
            while PeekMessageW(&mut msg, None, WM_ENDED, WM_ENDED, PM_REMOVE).as_bool() {
                TRAY.with(|t| t.borrow_mut().running = false);
            }
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    kill_job();
    forget_heard();
    let d = TRAY.with(|t| {
        let t = t.borrow();
        tip_data(t.hwnd, t.icon_off, "")
    });
    unsafe {
        let _ = Shell_NotifyIconW(NIM_DELETE, &d);
    }
    std::process::exit(0);
}

// ---------------------------------------------------------------- one Wilco at a time

/// Whether this is the only Wilco of this person. If not, the one that is open shows itself, and this one ends.
fn the_only_one() -> bool {
    let (name, class) = (wide("Local\\WilcoIsOpen"), wide("WilcoTray"));
    // Held until this program ends, however it ends. Without one (a Wilco with more rights made it), the window decides.
    let lock = unsafe { CreateMutexW(None, false, PCWSTR(name.as_ptr())) }.ok();
    let mut ours = false;
    let free = || {
        match lock.filter(|_| !ours) {
            Some(l) => ours = matches!(unsafe { WaitForSingleObject(l, 100) }, WAIT_OBJECT_0 | WAIT_ABANDONED),
            None if ours => std::thread::sleep(Duration::from_millis(100)), // a second look at the other one's window
            None => ours = true,
        }
        ours
    };
    let other = || unsafe {
        let Ok(w) = FindWindowW(PCWSTR(class.as_ptr()), PCWSTR::null()) else { return Other::None };
        let (mut pid, mut said) = (0u32, 0usize);
        GetWindowThreadProcessId(w, Some(&mut pid));
        let _ = AllowSetForegroundWindow(pid); // this one was just opened by the person, so it may pass that on
        let _ = SendMessageTimeoutW(w, WM_OPENED_AGAIN, WPARAM(0), LPARAM(0), SMTO_ABORTIFHUNG, 1000, Some(&mut said));
        if said == HERE { Other::ShowsItself } else { Other::Silent }
    };
    let from = Instant::now();
    let more = || from.elapsed() < Duration::from_secs(6); // quitting takes 3 at most
    match alone::verdict(more, free, other) {
        Verdict::GoOn => true,
        Verdict::End => false,
        Verdict::SayAndEnd => {
            message("Wilco is open already", "Its tick-w is by the clock, maybe behind the small arrow (^). To open this Wilco instead, choose Quit Wilco in that one's menu first, then open this one again.", MB_OK);
            false
        }
    }
}

/// Somebody opened Wilco while it was open.
fn show_itself() {
    let (hwnd, running, status) = TRAY.with(|t| {
        let t = t.borrow();
        (t.hwnd, t.running, t.status.clone())
    });
    unsafe {
        let window = GetLastActivePopup(hwnd);
        if window != hwnd && IsWindowVisible(window).as_bool() {
            let _ = SetForegroundWindow(window); // what it asked is still open
            return;
        }
    }
    if running {
        balloon("Wilco is open already", &format!("{status}. Its menu is at the tick-w, here by the clock."));
    } else {
        welcome();
    }
}

unsafe extern "system" fn proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    let created = TRAY.with(|t| t.borrow().taskbar_created);
    if msg == created && created != 0 {
        add_icon(); // Explorer restarted
        return LRESULT(0);
    }
    match msg {
        WM_TRAY => {
            // NOTIFYICON_VERSION_4: the event is in the low word of lParam (NIN_SELECT + 1 is NIN_KEYSELECT).
            let ev = (lp.0 & 0xFFFF) as u32;
            // A left click also sends WM_LBUTTONUP before NIN_SELECT: answering both would open the menu twice.
            if ev == WM_CONTEXTMENU || ev == NIN_SELECT || ev == NIN_SELECT + 1 {
                show_menu(hwnd);
            }
            LRESULT(0)
        }
        WM_COPYDATA => {
            // The pill's news, mirrored here: what state it is in, in words.
            if let Some(j) = notify::win::received(lp) {
                if let Ok(Value::Object(d)) = serde_json::from_str::<Value>(&j) {
                    if let Some(s) = d.get("status").and_then(|v| v.as_str()) {
                        if !s.is_empty() && !d.contains_key("level") {
                            set_status(s);
                        }
                    }
                }
                return LRESULT(1);
            }
            LRESULT(0)
        }
        WM_OPENED_AGAIN => {
            // Answered at once, because the other one waits for it; shown after that.
            if TRAY.with(|t| t.borrow().quitting) {
                return LRESULT(0);
            }
            let _ = PostMessageW(Some(hwnd), WM_SHOW, WPARAM(0), LPARAM(0));
            LRESULT(HERE as isize)
        }
        WM_SHOW => {
            show_itself();
            LRESULT(0)
        }
        WM_ENDED => {
            let _ = KillTimer(Some(hwnd), TIMER_KILL);
            kill_job();
            let (new, asked, ran, status) = TRAY.with(|t| {
                let mut t = t.borrow_mut();
                t.running = false;
                t.child_stdin = None;
                let ran = t.started.take().map(|s| s.elapsed()).unwrap_or_default();
                (std::mem::take(&mut t.restart_when_done), std::mem::take(&mut t.asked), ran, t.status.clone())
            });
            set_status("Off");
            if new {
                start(); // with the settings as they are now
            } else if !asked && wp.0 != 0 {
                come_back(ran, &status);
            }
            LRESULT(0)
        }
        WM_TIMER => {
            let _ = KillTimer(Some(hwnd), wp.0);
            if wp.0 == TIMER_RESTART {
                restart_if_running();
            } else if wp.0 == TIMER_KILL {
                kill_job(); // it did not end by itself in 3 s
            } else if wp.0 == TIMER_AGAIN {
                let back = TRAY.with(|t| t.borrow_mut().waiting.take());
                if back.is_some() && listen(back).is_err() {
                    come_back(Duration::ZERO, "Starting"); // not even that: later once more
                }
            } else if wp.0 == TIMER_OPENING {
                look();
            }
            LRESULT(0)
        }
        WM_ENDSESSION => {
            // The PC is shut down or its person signs out: Windows ends this program after this, without another word.
            if wp.0 != 0 {
                kill_job();
                forget_heard();
            }
            LRESULT(0)
        }
        WM_DESTROY => {
            PostQuitMessage(0);
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wp, lp),
    }
}

/// `Wilco.exe --check`: what is missing, in words, and nothing on screen (for tests and for help by email).
fn check() -> i32 {
    unsafe {
        let _ = windows::Win32::System::Console::AttachConsole(windows::Win32::System::Console::ATTACH_PARENT_PROCESS);
    }
    let m = load();
    let show = |p: Option<PathBuf>| p.map(|p| p.to_string_lossy().to_string()).unwrap_or_else(|| "missing".into());
    println!("helpers: {}", helpers().display());
    println!("home: {}", home().display());
    println!("claude: {}", show(claude_path()));
    println!("python: {}", python::find().map(|p| format!("{} ({})", p.path.display(), p.version)).unwrap_or_else(|| "missing".into()));
    println!("speech to text: {}", recognizer().unwrap_or_else(|| "missing".into()));
    println!("microphone switches: {}", if mic_allowed() { "on" } else { "off" });
    println!("microphone: {}", match super::mic::check() { Ok(n) => format!("allowed ({n})"), Err(e) => format!("not allowed ({e})") });
    println!("apps: {}", if any_app(&m) { "any".to_string() } else { chosen_apps(&m).join(", ") });
    let v: Vec<String> = super::vd_main::voices().into_iter().map(|(n, _)| n).collect();
    println!("voices: {}", v.join(", "));
    0
}

pub fn main() -> i32 {
    apps::dpi_aware();
    unsafe {
        let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
    }
    if std::env::args().any(|a| a == "--check") {
        return check();
    }
    if !the_only_one() {
        return 0;
    }
    forget_heard(); // left by a Wilco that was killed, or by a PC that was switched off
    let id = format!("wilco{}", std::process::id());
    unsafe {
        let hinst = GetModuleHandleW(None).unwrap_or_default();
        let class = wide("WilcoTray");
        let wc = WNDCLASSW { lpfnWndProc: Some(proc), hInstance: hinst.into(), lpszClassName: PCWSTR(class.as_ptr()), ..Default::default() };
        RegisterClassW(&wc);
        // Titled like the pill's window, so the pill's news reaches it too (never shown).
        let title = wide(&notify::window_title(&id));
        let Ok(hwnd) = CreateWindowExW(WS_EX_TOOLWINDOW, PCWSTR(class.as_ptr()), PCWSTR(title.as_ptr()), WS_POPUP, 0, 0, 0, 0, None, None, Some(hinst.into()), None) else {
            return 1;
        };
        let tc = wide("TaskbarCreated");
        TRAY.with(|t| {
            let mut t = t.borrow_mut();
            t.hwnd = hwnd;
            t.overlay_id = id;
            t.status = "Off".into();
            t.icon_on = mark_icon(true);
            t.icon_off = mark_icon(false);
            t.taskbar_created = RegisterWindowMessageW(PCWSTR(tc.as_ptr()));
        });
        add_icon();
        if listens_when_opened(&load()) {
            TRAY.with(|t| t.borrow_mut().opening = Some((Opening::default(), Instant::now())));
            look(); // before the message below, which waits for a click
        }
        if !missing().is_empty() {
            welcome();
        }
        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    kill_job(); // closed, not quit: what it had started must not write another line
    forget_heard();
    0
}
