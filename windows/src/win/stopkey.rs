//! vd stopkey [--key esc]: "on" and "off" come in on stdin, "pressed" goes out on stdout, as on the Mac (vd.swift).
//! It ends when its listener does. When the key is whose is in ../stopkey.rs; here it is asked of Windows and given back.

use super::apps::wide;
use crate::gates::{parse_key, Key};
use crate::stopkey::StopKey;
use std::cell::RefCell;
use std::io::{BufRead, Write};
use std::time::Instant;
use windows::core::PCWSTR;
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::*;

const CLASS: &str = "WilcoStopKey";
const HOTKEY: i32 = 1;
const TIMER: usize = 1;
/// From this program's own reading of stdin: 1 is "on".
const WM_WANT: u32 = WM_APP + 1;
/// From the screen tool, right before it presses a key itself: which one.
const WM_OWN: u32 = WM_APP + 2;

struct Held {
    key: Key,
    rule: StopKey,
    /// Windows has given it to this program.
    held: bool,
    /// Windows refused, and that was said.
    refused: bool,
}

thread_local! {
    static HELD: RefCell<Option<Held>> = const { RefCell::new(None) };
}

fn say(line: &str) {
    let mut out = std::io::stdout();
    let _ = writeln!(out, "{line}");
    let _ = out.flush();
}

fn modifiers(k: Key) -> HOT_KEY_MODIFIERS {
    let mut m = HOT_KEY_MODIFIERS(0);
    for (on, flag) in [(k.ctrl, MOD_CONTROL), (k.shift, MOD_SHIFT), (k.alt, MOD_ALT)] {
        if on {
            m |= flag;
        }
    }
    m
}

/// A key in one number, for WM_OWN.
fn number(k: Key) -> usize {
    k.vk as usize | (modifiers(k).0 as usize) << 16
}

pub fn run(name: &str) -> i32 {
    let key = match parse_key(name) {
        Ok((_, key)) => key,
        Err(why) => {
            eprintln!("{why}");
            return 2;
        }
    };
    HELD.with(|h| *h.borrow_mut() = Some(Held { key, rule: StopKey::default(), held: false, refused: false }));
    unsafe {
        let hinst = GetModuleHandleW(None).unwrap_or_default();
        let class = wide(CLASS);
        let wc = WNDCLASSW { lpfnWndProc: Some(proc), hInstance: hinst.into(), lpszClassName: PCWSTR(class.as_ptr()), ..Default::default() };
        RegisterClassW(&wc);
        // A window that only takes messages: never on the screen, never in front.
        let Ok(hwnd) = CreateWindowExW(WINDOW_EX_STYLE(0), PCWSTR(class.as_ptr()), PCWSTR::null(), WINDOW_STYLE(0), 0, 0, 0, 0,
                                       Some(HWND_MESSAGE), None, Some(hinst.into()), None) else {
            return 1;
        };
        let to = hwnd.0 as isize;
        std::thread::spawn(move || {
            for line in std::io::stdin().lock().lines() {
                let Ok(line) = line else { break };
                let _ = PostMessageW(Some(HWND(to as *mut _)), WM_WANT, WPARAM((line.trim() == "on") as usize), LPARAM(0));
            }
            std::process::exit(0); // the listener has ended; Windows gives the key back by itself
        });
        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    0
}

unsafe extern "system" fn proc(hwnd: HWND, msg: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    let now = Instant::now();
    HELD.with(|h| {
        let mut h = h.borrow_mut();
        let Some(h) = h.as_mut() else { return DefWindowProcW(hwnd, msg, w, l) };
        match msg {
            WM_WANT => h.rule.want(w.0 == 1),
            WM_OWN if w.0 == number(h.key) => h.rule.own_press(now),
            WM_HOTKEY => {
                h.rule.pressed(now);
                say("pressed");
            }
            // This one key only, and only after it went down.
            WM_TIMER => h.rule.looked(GetAsyncKeyState(h.key.vk as i32) < 0),
            _ => return DefWindowProcW(hwnd, msg, w, l),
        }
        settle(hwnd, h, now);
        LRESULT(1)
    })
}

/// Asks Windows for the key or gives it back, as the rule says now.
fn settle(hwnd: HWND, h: &mut Held, now: Instant) {
    let ours = h.rule.ours(now);
    unsafe {
        if ours && !h.held {
            match RegisterHotKey(Some(hwnd), HOTKEY, modifiers(h.key) | MOD_NOREPEAT, h.key.vk as u32) {
                Ok(()) => (h.held, h.refused) = (true, false),
                Err(e) if !h.refused => {
                    h.refused = true;
                    say(&format!("Windows did not give it the key: {e}")); // another program has it
                }
                Err(_) => {}
            }
        } else if !ours && h.held {
            let _ = UnregisterHotKey(Some(hwnd), HOTKEY);
            h.held = false;
        }
        if h.rule.waits(now) {
            SetTimer(Some(hwnd), TIMER, 30, None);
        } else if ours && !h.held {
            SetTimer(Some(hwnd), TIMER, 1000, None); // the other program may give it back
        } else {
            let _ = KillTimer(Some(hwnd), TIMER);
        }
    }
}

/// Said before Wilco presses a key itself. When it is the stop key, the program that holds it lets go of it first, so that
/// the press reaches the app and does not stop Wilco.
pub fn own_press(k: Key) {
    let class = wide(CLASS);
    let mut last: Option<HWND> = None;
    unsafe {
        while let Ok(w) = FindWindowExW(Some(HWND_MESSAGE), last, PCWSTR(class.as_ptr()), PCWSTR::null()) {
            let mut done = 0usize;
            SendMessageTimeoutW(w, WM_OWN, WPARAM(number(k)), LPARAM(0), SMTO_ABORTIFHUNG | SMTO_BLOCK, 200, Some(&mut done));
            last = Some(w);
        }
    }
}
