//! The pill (`vd overlay --id X [--parent PID]`), for Windows: a small window at the top of the screen that stays in
//! front without taking the keyboard. It shows the state (a coloured dot: green hearing, blue busy, orange needs you,
//! grey paused or asleep), what Wilco is doing, its last few steps and its answer, with a Stop button while there is
//! something to stop; when the screen tool asks first, the question and Yes / No buttons. The buttons are real Windows
//! buttons, so Narrator and the keyboard reach them. It hears vd.swift's messages (WM_COPYDATA, see notify.rs).
//!
//! TODO (Windows): the pointer that shows where Wilco presses, the glow around the screen's edge (VD_GLOW), the
//! level meter and VD_MARK; Narrator announcements ("announce": hear.py speaks with `vd say` instead for now).

use super::apps::{self, wide};
use crate::notify;
use crate::pill::{dot, shows_stop, Dot};
use crate::signals::Signals;
use crate::words::clip;
use serde_json::Value;
use std::cell::RefCell;
use windows::core::PCWSTR;
use windows::Win32::Foundation::{COLORREF, HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::HiDpi::GetDpiForWindow;
use windows::Win32::UI::WindowsAndMessaging::*;

const ID_STOP: usize = 101;
const ID_YES: usize = 102;
const ID_NO: usize = 103;
const TIMER_PARENT: usize = 1;
const TIMER_ANSWER: usize = 2;

#[derive(Default)]
struct Pill {
    hwnd: HWND,
    stop: HWND,
    yes: HWND,
    no: HWND,
    state: String,
    status: String,
    title: String,
    saved_title: String,
    steps: Vec<(String, &'static str)>,
    answer: String,
    question: String,
    nonce: String,
    parent: Option<u32>,
    light: bool,
    text_scale: f64,
}

thread_local! {
    static PILL: RefCell<Pill> = RefCell::new(Pill::default());
    static SIG: RefCell<Option<Signals>> = const { RefCell::new(None) };
}

fn colour(dot: Dot) -> COLORREF {
    match dot {
        Dot::Green => rgb(77, 219, 120),
        Dot::Blue => rgb(92, 176, 255),
        Dot::Orange => rgb(255, 168, 51),
        Dot::Grey => rgb(158, 158, 158),
    }
}

fn rgb(r: u32, g: u32, b: u32) -> COLORREF {
    COLORREF(r | (g << 8) | (b << 16))
}

pub fn run(id: &str, parent: Option<u32>) -> i32 {
    let env = |k: &str| std::env::var(k).ok();
    SIG.with(|s| *s.borrow_mut() = Some(Signals::from_env(Some(id))));
    PILL.with(|p| {
        let mut p = p.borrow_mut();
        p.state = "ready".into();
        p.status = "Starting".into();
        p.parent = parent;
        p.light = env("VD_THEME").as_deref() == Some("white");
        p.text_scale = env("VD_TEXT_SCALE").and_then(|s| s.parse().ok()).unwrap_or(1.0f64).clamp(0.6, 3.0);
    });
    unsafe {
        let hinst = GetModuleHandleW(None).unwrap_or_default();
        let class = wide("WilcoPill");
        let wc = WNDCLASSW {
            lpfnWndProc: Some(proc),
            hInstance: hinst.into(),
            lpszClassName: PCWSTR(class.as_ptr()),
            hCursor: LoadCursorW(None, IDC_ARROW).unwrap_or_default(),
            ..Default::default()
        };
        RegisterClassW(&wc);
        let title = wide(&notify::window_title(id));
        let Ok(hwnd) = CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
            PCWSTR(class.as_ptr()),
            PCWSTR(title.as_ptr()),
            WS_POPUP,
            0, 0, 10, 10,
            None, None, Some(hinst.into()), None,
        ) else {
            return 1;
        };
        let button = wide("BUTTON");
        let mk = |text: &str, cid: usize| {
            let t = wide(text);
            CreateWindowExW(WINDOW_EX_STYLE(0), PCWSTR(button.as_ptr()), PCWSTR(t.as_ptr()),
                WS_CHILD | WS_VISIBLE | WS_TABSTOP | WINDOW_STYLE(BS_PUSHBUTTON as u32), 0, 0, 10, 10,
                Some(hwnd), Some(HMENU(cid as *mut _)), Some(hinst.into()), None).unwrap_or_default()
        };
        let (stop, yes, no) = (mk("Stop", ID_STOP), mk("Yes", ID_YES), mk("No", ID_NO));
        let _ = ShowWindow(yes, SW_HIDE);
        let _ = ShowWindow(no, SW_HIDE);
        PILL.with(|p| {
            let mut p = p.borrow_mut();
            p.hwnd = hwnd;
            p.stop = stop;
            p.yes = yes;
            p.no = no;
        });
        layout();
        let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        SetTimer(Some(hwnd), TIMER_PARENT, 1000, None);
        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    0
}

fn scale(hwnd: HWND) -> f64 {
    let dpi = unsafe { GetDpiForWindow(hwnd) };
    let dpi = if dpi == 0 { 96 } else { dpi };
    dpi as f64 / 96.0 * PILL.with(|p| p.borrow().text_scale)
}

fn font(px: i32, bold: bool) -> HFONT {
    let face = wide("Segoe UI");
    unsafe {
        CreateFontW(-px, 0, 0, 0, if bold { 600 } else { 400 }, 0, 0, 0, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
            CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY, (DEFAULT_PITCH.0 | FF_SWISS.0) as u32, PCWSTR(face.as_ptr()))
    }
}

/// The lines the pill shows, in order: (text, bold, colour override).
fn lines() -> Vec<(String, bool, Option<COLORREF>)> {
    PILL.with(|p| {
        let p = p.borrow();
        let mut v = vec![];
        let head = if !p.question.is_empty() { "Waiting for your OK".to_string() } else if p.state == "busy" && !p.title.is_empty() { p.title.clone() } else { p.status.clone() };
        v.push((clip(&head, 60), true, None));
        if p.state == "busy" || !p.question.is_empty() {
            for (s, how) in p.steps.iter() {
                let mark = match *how {
                    "done" => "\u{2713} ",
                    "fail" => "\u{2717} ",
                    _ => "\u{2192} ",
                };
                v.push((format!("{mark}{}", clip(s, 60)), false, if *how == "fail" { Some(rgb(255, 110, 110)) } else { None }));
            }
        }
        if !p.question.is_empty() {
            v.push((p.question.clone(), true, Some(rgb(255, 168, 51))));
        } else if !p.answer.is_empty() {
            v.push((clip(&p.answer, 400), false, None));
        }
        v
    })
}

/// Size and place the window and its buttons for what it shows now.
fn layout() {
    let (hwnd, stop, yes, no, asking, stops) = PILL.with(|p| {
        let p = p.borrow();
        let asking = !p.question.is_empty();
        (p.hwnd, p.stop, p.yes, p.no, asking, shows_stop(&p.state, &p.status, asking))
    });
    let s = scale(hwnd);
    let width = (420.0 * s) as i32;
    let pad = (14.0 * s) as i32;
    let button_h = (28.0 * s) as i32;
    let text_w = width - 2 * pad - (22.0 * s) as i32;
    let mut h = pad;
    unsafe {
        let dc = GetDC(Some(hwnd));
        for (text, bold, _) in lines() {
            let f = font((15.0 * s) as i32, bold);
            let old = SelectObject(dc, f.into());
            let mut r = RECT { left: 0, top: 0, right: text_w, bottom: 0 };
            let mut w: Vec<u16> = text.encode_utf16().collect();
            DrawTextW(dc, &mut w, &mut r, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
            h += r.bottom + (4.0 * s) as i32;
            SelectObject(dc, old);
            let _ = DeleteObject(f.into());
        }
        ReleaseDC(Some(hwnd), dc);
        if stops {
            // The row with the buttons, only when it has one.
            h += (6.0 * s) as i32;
            let bw = (80.0 * s) as i32;
            let gap = (8.0 * s) as i32;
            let _ = MoveWindow(stop, width - pad - bw, h, bw, button_h, true);
            if asking {
                let _ = MoveWindow(yes, pad, h, bw, button_h, true);
                let _ = MoveWindow(no, pad + bw + gap, h, bw, button_h, true);
            }
            h += button_h;
        }
        for (button, there) in [(stop, stops), (yes, asking), (no, asking)] {
            let _ = ShowWindow(button, if there { SW_SHOWNOACTIVATE } else { SW_HIDE });
        }
        h += pad;
        // The top middle of the main screen's work area.
        let mut work = RECT::default();
        let _ = SystemParametersInfoW(SPI_GETWORKAREA, 0, Some(&mut work as *mut _ as *mut _), SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS(0));
        let x = work.left + (work.right - work.left - width) / 2;
        let y = work.top + (12.0 * s) as i32;
        let _ = SetWindowPos(hwnd, Some(HWND_TOPMOST), x, y, width, h, SWP_NOACTIVATE);
        let r = (18.0 * s) as i32;
        let rgn = CreateRoundRectRgn(0, 0, width + 1, h + 1, r, r);
        SetWindowRgn(hwnd, Some(rgn), true);
        let _ = InvalidateRect(Some(hwnd), None, true);
    }
}

fn paint(hwnd: HWND) {
    let s = scale(hwnd);
    let light = PILL.with(|p| p.borrow().light);
    let shows = PILL.with(|p| {
        let p = p.borrow();
        dot(&p.state, &p.status, !p.question.is_empty())
    });
    unsafe {
        let mut ps = PAINTSTRUCT::default();
        let dc = BeginPaint(hwnd, &mut ps);
        let mut rc = RECT::default();
        let _ = GetClientRect(hwnd, &mut rc);
        let bg = if light { rgb(250, 250, 250) } else { rgb(30, 30, 32) };
        let fg = if light { rgb(20, 20, 20) } else { rgb(245, 245, 245) };
        let brush = CreateSolidBrush(bg);
        FillRect(dc, &rc, brush);
        let _ = DeleteObject(brush.into());
        let pad = (14.0 * s) as i32;
        // The state dot.
        let paint_dot = CreateSolidBrush(colour(shows));
        let old_brush = SelectObject(dc, paint_dot.into());
        let old_pen = SelectObject(dc, GetStockObject(NULL_PEN));
        let d = (12.0 * s) as i32;
        let _ = Ellipse(dc, pad, pad + (3.0 * s) as i32, pad + d, pad + (3.0 * s) as i32 + d);
        SelectObject(dc, old_pen);
        SelectObject(dc, old_brush);
        let _ = DeleteObject(paint_dot.into());
        SetBkMode(dc, TRANSPARENT);
        let left = pad + (22.0 * s) as i32;
        let mut y = pad;
        for (text, bold, c) in lines() {
            SetTextColor(dc, c.unwrap_or(fg));
            let f = font((15.0 * s) as i32, bold);
            let old = SelectObject(dc, f.into());
            let mut r = RECT { left, top: y, right: rc.right - pad, bottom: rc.bottom };
            let mut w: Vec<u16> = text.encode_utf16().collect();
            let mut m = r;
            DrawTextW(dc, &mut w, &mut m, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
            DrawTextW(dc, &mut w, &mut r, DT_WORDBREAK | DT_NOPREFIX);
            y += (m.bottom - m.top) + (4.0 * s) as i32;
            SelectObject(dc, old);
            let _ = DeleteObject(f.into());
        }
        let _ = EndPaint(hwnd, &ps);
    }
}

fn got(json: &str) {
    let Ok(Value::Object(m)) = serde_json::from_str::<Value>(json) else { return };
    if m.contains_key("quit") {
        std::process::exit(0);
    }
    if m.contains_key("announce") || m.contains_key("level") {
        return; // TODO (Windows): Narrator announcements and the level meter
    }
    let hwnd = PILL.with(|p| p.borrow().hwnd);
    if let Some(q) = m.get("confirm").and_then(|v| v.as_str()) {
        PILL.with(|p| {
            let mut p = p.borrow_mut();
            if q.is_empty() {
                p.question.clear();
                p.nonce.clear();
                if !p.saved_title.is_empty() {
                    p.title = std::mem::take(&mut p.saved_title);
                }
            } else {
                p.nonce = m.get("nonce").and_then(|v| v.as_str()).unwrap_or("").to_string();
                let hint = m.get("hint").and_then(|v| v.as_str()).unwrap_or("Say yes or no.");
                p.question = format!("{q}\n{hint}");
                p.saved_title = p.title.clone();
            }
        });
        layout();
        return;
    }
    PILL.with(|p| {
        let mut p = p.borrow_mut();
        if m.contains_key("reset") {
            p.steps.clear();
        }
        if let Some(t) = m.get("title").and_then(|v| v.as_str()) {
            p.title = t.to_string();
        }
        if let Some(w) = m.get("step").and_then(|v| v.as_str()) {
            for s in p.steps.iter_mut().filter(|s| s.1 == "now") {
                s.1 = "done";
            }
            p.steps.push((w.to_string(), "now"));
            if p.steps.len() > 7 {
                p.steps.remove(0);
            }
        }
        for (k, how) in [("stepdone", "done"), ("stepfail", "fail")] {
            if m.contains_key(k) {
                for s in p.steps.iter_mut().filter(|s| s.1 == "now") {
                    s.1 = how;
                }
            }
        }
        let status = m.get("status").and_then(|v| v.as_str());
        if let Some(st) = m.get("state").and_then(|v| v.as_str()) {
            let was = p.state.clone();
            if st == "ready" && p.state == "warn" {
                p.status = "Needs you".into();
            } else {
                p.state = st.to_string();
                if let Some(t) = status {
                    p.status = t.to_string();
                }
            }
            if st == "busy" {
                if let Some(t) = status.filter(|t| !t.is_empty()) {
                    p.title = t.to_string();
                }
            }
            if was == "busy" && p.state != "busy" {
                for s in p.steps.iter_mut().filter(|s| s.1 == "now") {
                    s.1 = "done";
                }
            }
        } else if let Some(t) = status {
            p.status = t.to_string();
        }
        if let Some(a) = m.get("answer").and_then(|v| v.as_str()) {
            p.answer = a.to_string();
            if !a.is_empty() {
                // It stays a while, longer for more words.
                let words = a.split_whitespace().count() as f64;
                let secs = (3.0 + words * 0.45).clamp(6.0, 25.0);
                unsafe {
                    SetTimer(Some(hwnd), TIMER_ANSWER, (secs * 1000.0) as u32, None);
                }
            }
        }
    });
    layout();
}

fn answer(yes: bool) {
    let nonce = PILL.with(|p| p.borrow().nonce.clone());
    if nonce.is_empty() {
        return;
    }
    SIG.with(|s| {
        if let Some(sig) = s.borrow().as_ref() {
            sig.answer(&nonce, yes);
        }
    });
}

unsafe extern "system" fn proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    match msg {
        WM_COPYDATA => {
            if let Some(j) = notify::win::received(lp) {
                got(&j);
                return LRESULT(1);
            }
            LRESULT(0)
        }
        WM_COMMAND => {
            match wp.0 & 0xFFFF {
                ID_STOP => SIG.with(|s| {
                    if let Some(sig) = s.borrow().as_ref() {
                        sig.press_stop("button");
                    }
                }),
                ID_YES => answer(true),
                ID_NO => answer(false),
                _ => {}
            }
            LRESULT(0)
        }
        WM_TIMER => {
            if wp.0 == TIMER_PARENT {
                if let Some(pp) = PILL.with(|p| p.borrow().parent) {
                    if !apps::alive(pp) {
                        std::process::exit(0);
                    }
                }
            } else if wp.0 == TIMER_ANSWER {
                let _ = KillTimer(Some(hwnd), TIMER_ANSWER);
                PILL.with(|p| p.borrow_mut().answer.clear());
                layout();
            }
            LRESULT(0)
        }
        WM_MOUSEACTIVATE => LRESULT(MA_NOACTIVATE as isize),
        WM_PAINT => {
            paint(hwnd);
            LRESULT(0)
        }
        WM_ERASEBKGND => LRESULT(1),
        WM_DPICHANGED => {
            layout();
            LRESULT(0)
        }
        WM_DESTROY => {
            PostQuitMessage(0);
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wp, lp),
    }
}
