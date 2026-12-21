//! Telling the pill (and the tray app) what is going on. On the Mac this is a distributed notification named
//! "vd.overlay.<id>" carrying a JSON string. On Windows every window titled "vd.overlay.<id>" gets the same JSON as a
//! WM_COPYDATA message (UTF-8, dwData = COPYDATA_TAG); the pill and the tray each make one such window. Sending never
//! waits more than 200 ms on a window that has stopped answering.

pub const COPYDATA_TAG: usize = 0x5743_4F31; // "WCO1"

pub fn window_title(id: &str) -> String {
    format!("vd.overlay.{id}")
}

/// Sends `json` to every listener for `id`. Nothing happens when `id` is empty.
pub fn send(id: &str, json: &str) {
    if id.is_empty() {
        return;
    }
    #[cfg(windows)]
    win::send(&window_title(id), json);
    #[cfg(test)]
    tests::SENT.with(|s| s.borrow_mut().push(json.to_string()));
    #[cfg(not(any(windows, test)))]
    let _ = json;
}

pub fn send_value(id: &str, v: &serde_json::Value) {
    send(id, &v.to_string());
}

#[cfg(windows)]
pub mod win {
    use windows::core::PCWSTR;
    use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
    use windows::Win32::System::DataExchange::COPYDATASTRUCT;
    use windows::Win32::UI::WindowsAndMessaging::*;

    fn wide(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    /// Every top-level and message-only window with this exact title.
    pub fn listeners(title: &str) -> Vec<HWND> {
        let t = wide(title);
        let mut out = vec![];
        unsafe {
            for parent in [None, Some(HWND_MESSAGE)] {
                let mut after: Option<HWND> = None;
                loop {
                    match FindWindowExW(parent, after, PCWSTR::null(), PCWSTR(t.as_ptr())) {
                        Ok(h) if !h.is_invalid() => {
                            out.push(h);
                            after = Some(h);
                        }
                        _ => break,
                    }
                }
            }
        }
        out
    }

    pub fn send(title: &str, json: &str) {
        let bytes = json.as_bytes();
        let cds = COPYDATASTRUCT { dwData: super::COPYDATA_TAG, cbData: bytes.len() as u32, lpData: bytes.as_ptr() as *mut _ };
        for h in listeners(title) {
            unsafe {
                let mut result = 0usize;
                let _ = SendMessageTimeoutW(h, WM_COPYDATA, WPARAM(0), LPARAM(&cds as *const _ as isize),
                                            SMTO_ABORTIFHUNG | SMTO_BLOCK, 200, Some(&mut result));
            }
        }
    }

    /// The JSON a WM_COPYDATA from `send` carries, or None for any other message.
    pub unsafe fn received(lparam: LPARAM) -> Option<String> {
        let cds = &*(lparam.0 as *const COPYDATASTRUCT);
        if cds.dwData != super::COPYDATA_TAG || cds.lpData.is_null() {
            return None;
        }
        let b = std::slice::from_raw_parts(cds.lpData as *const u8, cds.cbData as usize);
        String::from_utf8(b.to_vec()).ok()
    }
}

#[cfg(test)]
pub mod tests {
    use std::cell::RefCell;
    thread_local! { pub static SENT: RefCell<Vec<String>> = RefCell::new(vec![]); }
    pub fn take() -> Vec<String> {
        SENT.with(|s| std::mem::take(&mut *s.borrow_mut()))
    }
}
