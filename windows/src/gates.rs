//! Wilco's safety rules, the same as vd.swift's, in one place with their tests. Nothing here touches the screen.
//!
//! - Words that spend, send or delete wait for the person's yes (or are refused when no one can be asked).
//! - Return in a text box asks first, unless the box is a search or address box. On Windows this fails closed: UI
//!   Automation does not say whether a box is one line or many (a Mac AXTextArea), so every other text box asks.
//!   Inside a web page the question says it may submit the form (vd.swift 2fd6f22: Return in a one-line box on a web
//!   page submits its form; a date box sent a whole sign-up form on 20 Dec).
//! - Text typed right after a shortcut that moves the keyboard (ctrl+f, ctrl+l, ctrl+k...) waits for the keyboard to
//!   move first (vd.swift 72c87b5: Chrome's Find got "ic" for "garlic").
//! - Any key with any modifiers (vd.swift since 07ab7be). Shortcuts that close, quit, send or delete wait for the
//!   person's yes, judged by what they do on Windows (Alt+F4, Ctrl+W, Ctrl+Enter, Shift+Delete...). The Windows key,
//!   Task Manager and the Start menu are never pressed: they run programs. The Mac's key words work (cmd+t is Ctrl+T,
//!   cmd+[ is Alt+Left), so instant.py and prompt.txt work unchanged.
//! - Menu commands that quit, close or exit wait for the yes too, like those that spend, send or delete.
//! - open only opens websites (http and https), files that are not programs, folders, and apps by name.
//! - With --any, terminals and password managers are never used. Windows names them by program file, not by title.

use regex::Regex;
use std::sync::OnceLock;

fn ask_first() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    R.get_or_init(|| {
        Regex::new(r"(?i)\b(delete|erase|remove|uninstall|trash|format|empty|discard|archive|buy|pay|purchase|order|checkout|subscribe|unsubscribe|send|submit|post|publish|block|report|accept|agree|confirm|transfer|sign out|log out|reset)\b").unwrap()
    })
}

fn compose_words() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    R.get_or_init(|| Regex::new(r"(?i)\b(message|reply|comment|compose|chat|write|post|tweet|email|mail|say something|send)\b").unwrap())
}

fn close_words() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    R.get_or_init(|| Regex::new(r"(?i)\b(quit|close|exit|shut down|restart|force quit|log off|log out|sign out|lock|sleep)\b").unwrap())
}

/// A menu command that quits, closes or exits (File > Exit is how a Windows app quits). Exit full screen does not.
pub fn closes(label: &str) -> bool {
    let low = label.to_lowercase();
    let low = low.replace("exit full screen", "").replace("exit fullscreen", "").replace("exit full-screen", "");
    close_words().is_match(&low)
}

/// The checks that ask whether a person is there ("I am human", "I'm not a robot", "Verify you are human").
fn human_words() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    R.get_or_init(|| Regex::new(r"(?i)\b(human|robot|captcha|not a bot|real person|are you a person)\b").unwrap())
}

pub fn human_check(label: &str) -> bool {
    human_words().is_match(label)
}

/// A label that can spend, send or delete, or a box asking whether a person is there: it waits for the person's yes
/// (vd.swift 14d343b: the person's spoken yes is their own click on it; the agent never ticks one on its own).
pub fn needs_person(label: &str) -> bool {
    ask_first().is_match(label) || human_check(label)
}

/// The risky word in a question, lower case ("delete"), for VD_YES=named.
pub fn risky_word(s: &str) -> String {
    ask_first().find(s).map(|m| m.as_str().to_lowercase()).unwrap_or_default()
}

pub fn is_compose(label: &str) -> bool {
    compose_words().is_match(label)
}

/// What a step's key is on Windows: a virtual key and the modifiers held with it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Key {
    pub vk: u16,
    pub ctrl: bool,
    pub shift: bool,
    pub alt: bool,
}


// Windows virtual-key codes.
pub const VK_BACK: u16 = 0x08;
pub const VK_TAB: u16 = 0x09;
pub const VK_RETURN: u16 = 0x0D;
pub const VK_ESCAPE: u16 = 0x1B;
pub const VK_SPACE: u16 = 0x20;
pub const VK_PRIOR: u16 = 0x21;
pub const VK_NEXT: u16 = 0x22;
pub const VK_END: u16 = 0x23;
pub const VK_HOME: u16 = 0x24;
pub const VK_LEFT: u16 = 0x25;
pub const VK_UP: u16 = 0x26;
pub const VK_RIGHT: u16 = 0x27;
pub const VK_DOWN: u16 = 0x28;

const fn key3(vk: u16, ctrl: bool, alt: bool, shift: bool) -> Key {
    Key { vk, ctrl, shift, alt }
}

pub const VK_INSERT: u16 = 0x2D;
pub const VK_DELETE: u16 = 0x2E;
pub const VK_F1: u16 = 0x70;

/// Key names (spaces dropped, lower case). The Mac's "delete" is the backspace key, as on a Mac keyboard; "del" and
/// "forwarddelete" are the Delete key. Punctuation is on a US keyboard's keys.
fn key_code(name: &str) -> Option<(u16, &'static str)> {
    Some(match name {
        "return" | "enter" => (VK_RETURN, "return"),
        "tab" => (VK_TAB, "tab"),
        "space" => (VK_SPACE, "space"),
        "delete" | "backspace" => (VK_BACK, "backspace"),
        "del" | "forwarddelete" => (VK_DELETE, "del"),
        "escape" | "esc" => (VK_ESCAPE, "escape"),
        "left" | "arrowleft" => (VK_LEFT, "left"),
        "right" | "arrowright" => (VK_RIGHT, "right"),
        "up" | "arrowup" => (VK_UP, "up"),
        "down" | "arrowdown" => (VK_DOWN, "down"),
        "pageup" | "pgup" => (VK_PRIOR, "pageup"),
        "pagedown" | "pgdn" => (VK_NEXT, "pagedown"),
        "home" => (VK_HOME, "home"),
        "end" => (VK_END, "end"),
        "insert" | "ins" => (VK_INSERT, "insert"),
        "contextmenu" | "apps" => (0x5D, "contextmenu"),
        "=" | "plus" | "equals" => (0xBB, "="),
        "-" | "minus" => (0xBD, "-"),
        "," | "comma" => (0xBC, ","),
        "." | "period" => (0xBE, "."),
        ";" => (0xBA, ";"),
        "/" | "slash" => (0xBF, "/"),
        "`" => (0xC0, "`"),
        "[" => (0xDB, "["),
        "\\" | "backslash" => (0xDC, "\\"),
        "]" => (0xDD, "]"),
        "'" => (0xDE, "'"),
        _ => {
            let b = name.as_bytes();
            if b.len() == 1 && (b[0].is_ascii_lowercase() || b[0].is_ascii_digit()) {
                let i = LETTERS.find(name)?;
                return Some((b[0].to_ascii_uppercase() as u16, &LETTERS[i..i + 1]));
            }
            if let Some(n) = name.strip_prefix('f').and_then(|d| d.parse::<u16>().ok()).filter(|n| (1..=24).contains(n)) {
                return Some((VK_F1 + n - 1, F_NAMES[n as usize - 1]));
            }
            return None;
        }
    })
}
const LETTERS: &str = "abcdefghijklmnopqrstuvwxyz0123456789";
const F_NAMES: [&str; 24] = ["f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12", "f13", "f14", "f15", "f16",
                             "f17", "f18", "f19", "f20", "f21", "f22", "f23", "f24"];

/// Mac shortcuts whose Windows twin is another key (written with the Mac's own words, cmd and option). The Windows
/// words ctrl and alt always mean those keys: alt+left is Back, option+left is a word to the left.
const MAC_ONLY: &[(&str, &str)] = &[
    ("cmd+[", "alt+left"), ("cmd+]", "alt+right"), ("shift+cmd+[", "ctrl+shift+tab"), ("shift+cmd+]", "ctrl+tab"),
    ("option+cmd+left", "ctrl+shift+tab"), ("option+cmd+right", "ctrl+tab"), ("cmd+q", "alt+f4"), ("ctrl+cmd+f", "f11"),
    ("cmd+left", "home"), ("cmd+right", "end"), ("cmd+up", "ctrl+home"), ("cmd+down", "ctrl+end"),
    ("shift+cmd+left", "shift+home"), ("shift+cmd+right", "shift+end"), ("shift+cmd+up", "ctrl+shift+home"),
    ("shift+cmd+down", "ctrl+shift+end"), ("option+left", "ctrl+left"), ("option+right", "ctrl+right"),
    ("shift+option+left", "ctrl+shift+left"), ("shift+option+right", "ctrl+shift+right"), ("option+backspace", "ctrl+backspace"),
    ("cmd+backspace", "del"), ("ctrl+cmd+q", "never:locks the screen, which is the person's own to do"), ("cmd+space", "never:opens search, which runs programs"),
];

/// Shortcuts that close, quit, send or delete at once in most Windows apps: they wait for the person's yes.
pub const RISKY_KEYS: &[(&str, &str)] = &[
    ("alt+f4", "closes the window or quits the app"), ("ctrl+w", "closes the window or tab"),
    ("ctrl+shift+w", "closes the window"), ("ctrl+f4", "closes the tab or document"), ("ctrl+q", "quits the app"),
    ("ctrl+shift+q", "quits the app"), ("ctrl+return", "often sends"), ("ctrl+shift+return", "often sends"),
    ("alt+s", "often sends mail"), ("ctrl+d", "deletes in Outlook"), ("shift+del", "deletes for good"),
    ("ctrl+shift+del", "clears browsing data"), ("alt+space", "opens the window menu, which can close it"),
];

/// Keys Wilco never presses: the Windows key (Win+R is the Run box and Win+X reaches the admin terminal), Task
/// Manager (it can run any program) and the Start menu.
fn never_key(canon: &str) -> Option<&'static str> {
    Some(match canon {
        "ctrl+shift+escape" => "opens Task Manager, which can run any program",
        "ctrl+escape" => "opens the Start menu, which runs programs",
        // The Mac's "delete" is backspace, so ctrl+alt+delete arrives as ctrl+alt+backspace.
        "ctrl+alt+del" | "ctrl+alt+backspace" => "is the person's own",
        _ => return None,
    })
}

/// What a key step names: Ok(canonical name, the key) or Err(why not). Any key with any modifiers. The Mac's words
/// work: cmd is Ctrl, option is Alt, and the Mac-only shortcuts become their Windows twins (cmd+[ is Back).
pub fn parse_key(name: &str) -> Result<(String, Key), String> {
    let n = name.to_lowercase().replace(' ', "");
    let mut parts: Vec<&str> = n.split('+').collect();
    if n.ends_with("++") {
        parts.truncate(parts.len() - 2);
        parts.push("=");
    }
    let unknown = || format!("No key \"{name}\". Write it like ctrl+shift+t, alt+left, f5, return (cmd and option work too).");
    let Some(last) = parts.pop().filter(|l| !l.is_empty()) else { return Err(unknown()) };
    let (mut ctrl, mut alt, mut shift, mut cmd, mut opt) = (false, false, false, false, false);
    for m in &parts {
        match *m {
            "ctrl" | "control" => ctrl = true,
            "alt" => alt = true,
            "shift" => shift = true,
            "cmd" | "command" | "meta" => cmd = true,
            "opt" | "option" => opt = true,
            "win" | "windows" | "super" | "start" => {
                return Err(format!("Refused: Wilco never presses the Windows key (\"{name}\"): Win+R and Win+X run programs. Use open or menu instead."))
            }
            "fn" => return Err(format!("No key \"{name}\": the fn key cannot be pressed on Windows.")),
            _ => return Err(unknown()),
        }
    }
    let (_, base) = key_code(last).ok_or_else(unknown)?;
    // Written with the Mac's words (cmd, option) and nothing of Windows' own: a Mac-only shortcut becomes its twin.
    let mut mac = vec![];
    if ctrl { mac.push("ctrl") }
    if opt { mac.push("option") }
    if shift { mac.push("shift") }
    if cmd { mac.push("cmd") }
    mac.push(base);
    let twin = if (cmd || opt) && !alt { MAC_ONLY.iter().find(|(m, _)| *m == mac.join("+")).map(|(_, t)| *t) } else { None };
    let (ctrl, alt, shift, base) = match twin {
        Some(to) => {
            if let Some(why) = to.strip_prefix("never:") {
                return Err(format!("Refused: Wilco never presses \"{name}\": it {why}."));
            }
            let mut ps: Vec<&str> = to.split('+').collect();
            let b = ps.pop().unwrap_or_default();
            (ps.contains(&"ctrl"), ps.contains(&"alt"), ps.contains(&"shift"), b)
        }
        None => (ctrl || cmd, alt || opt, shift, base),
    };
    let (vk, base) = key_code(base).ok_or_else(unknown)?;
    let mut names = vec![];
    if ctrl { names.push("ctrl") }
    if alt { names.push("alt") }
    if shift { names.push("shift") }
    names.push(base);
    let canon = names.join("+");
    if let Some(why) = never_key(&canon) {
        return Err(format!("Refused: Wilco never presses {canon}: it {why}."));
    }
    Ok((canon, key3(vk, ctrl, alt, shift)))
}

/// A shortcut that moves the keyboard to another box a moment later (ctrl+f Find, ctrl+l the address bar, ctrl+k,
/// ctrl+t a new tab), so text typed right after it must wait for the box (vd.swift 72c87b5). Takes parse_key's
/// canonical name. Editing and moving keys stay in the same box and do not wait.
pub fn moves_focus(canon: &str) -> bool {
    let parts: Vec<&str> = canon.split('+').collect();
    let Some(last) = parts.last() else { return false };
    parts.len() > 1
        && parts.contains(&"ctrl")
        && !["a", "c", "x", "v", "z", "y", "b", "i", "u", "left", "right", "up", "down", "home", "end", "backspace", "del"].contains(last)
}

/// Why this key waits for the person's yes, or None.
pub fn risky_key(canon: &str) -> Option<&'static str> {
    RISKY_KEYS.iter().find(|(k, _)| *k == canon).map(|(_, w)| *w)
}

/// A menu name as it is compared: lower case, without the "&" of a keyboard letter, the shortcut after a tab, or "...".
pub fn menu_norm(t: &str) -> String {
    let t = t.split('\t').next().unwrap_or("");
    let t = t.replace("&&", "\u{1}").replace('&', "").replace('\u{1}', "&");
    t.replace('\u{2026}', "").replace("...", "").trim().to_lowercase()
}

/// A menu name as it is shown to the agent and the person: without the "&" or the shortcut after a tab.
pub fn menu_label(t: &str) -> String {
    let t = t.split('\t').next().unwrap_or("");
    t.replace("&&", "\u{1}").replace('&', "").replace('\u{1}', "&").trim().to_string()
}

/// "View > Zoom In" as the names to look for, compared the menu_norm way.
pub fn menu_want(asked: &str) -> Vec<String> {
    asked.split('>').map(menu_norm).filter(|s| !s.is_empty()).collect()
}

#[derive(Debug, PartialEq, Eq)]
pub enum MenuMatch {
    Yes,
    /// Its name has what was asked in it: offered as a close one.
    Near,
    No,
}

/// Whether a command at this path (its own name last) is the one asked for: its name is the last one asked, and the
/// one before it, if given, is one of the menus it is in (vd.swift's rule).
pub fn menu_match(path: &[String], want: &[String]) -> MenuMatch {
    let (Some(last), Some(w)) = (path.last(), want.last()) else { return MenuMatch::No };
    let n = menu_norm(last);
    if n == *w && (want.len() == 1 || path[..path.len() - 1].iter().any(|p| menu_norm(p) == want[want.len() - 2])) {
        return MenuMatch::Yes;
    }
    if w.chars().count() >= 3 && n.contains(w.as_str()) {
        return MenuMatch::Near;
    }
    MenuMatch::No
}

/// What an open step opens.
#[derive(Debug, PartialEq, Eq)]
pub enum OpenTarget {
    Web(String),
    Path(String),
    App(String),
    Refused(String),
}

/// Files that run a program, or point at one, when opened: never opened (a script is a terminal by another name).
const RUNS: &[&str] = &[
    "exe", "com", "bat", "cmd", "ps1", "psm1", "psd1", "vbs", "vbe", "js", "jse", "wsf", "wsh", "hta", "msi", "msp", "mst",
    "scr", "pif", "lnk", "url", "website", "reg", "cpl", "msc", "jar", "py", "pyw", "pyc", "sh", "appref-ms", "application",
    "settingcontent-ms", "library-ms", "search-ms", "searchconnector-ms", "diagcab", "appx", "appxbundle", "msix",
    "msixbundle", "inf", "chm", "gadget", "ws", "xbap", "vsix", "theme", "themepack", "scf", "iqy", "slk", "rdp",
];

/// What {"open": ...} names, with `home` for "~" and `env` for %NAME%: a website (http or https only: other kinds of
/// link start programs), a file or folder by its path (never a network path, and never a file that runs a program),
/// or an app by name.
pub fn open_target(what: &str, home: &str, env: &dyn Fn(&str) -> Option<String>) -> OpenTarget {
    let w = what.trim();
    if w.is_empty() {
        return OpenTarget::Refused("open needs a website, a file or folder, or an app's name".into());
    }
    let low = w.to_lowercase();
    let drive = w.len() >= 3 && w.as_bytes()[0].is_ascii_alphabetic() && w.as_bytes()[1] == b':' && matches!(w.as_bytes()[2], b'\\' | b'/');
    if w.starts_with("\\\\") || w.starts_with("//") {
        return OpenTarget::Refused(format!("Wilco does not open network paths ({w})"));
    }
    if !drive {
        if let Some(i) = low.find(':') {
            let scheme = &low[..i];
            let valid = scheme.chars().next().is_some_and(|c| c.is_ascii_alphabetic())
                && scheme.chars().all(|c| c.is_ascii_alphanumeric() || "+.-".contains(c));
            if valid {
                if scheme == "http" || scheme == "https" {
                    return OpenTarget::Web(w.to_string());
                }
                // A host and port: localhost:3000, example.com:8080/path.
                let port = low[i + 1..].chars().next().is_some_and(|c| c.is_ascii_digit());
                if port && scheme == "localhost" {
                    return OpenTarget::Web(format!("http://{w}"));
                }
                if port && scheme.contains('.') {
                    return OpenTarget::Web(format!("https://{w}"));
                }
                return OpenTarget::Refused(format!("only websites (http or https) are opened by address: a \"{scheme}:\" link starts a program"));
            }
        }
    }
    let is_path = drive || w.starts_with('~') || w.starts_with('%') || w.starts_with('/') || w.starts_with('\\');
    if is_path {
        let mut p = if let Some(rest) = w.strip_prefix('~') { format!("{home}{rest}") } else { w.to_string() };
        // %USERPROFILE%\Documents and the like.
        while let Some(a) = p.find('%') {
            let Some(b) = p[a + 1..].find('%') else { break };
            let name = &p[a + 1..a + 1 + b];
            let Some(v) = env(name) else { return OpenTarget::Refused(format!("there is no %{name}% on this PC")) };
            p = format!("{}{}{}", &p[..a], v, &p[a + 2 + b..]);
        }
        let b = p.as_bytes();
        let p_drive = b.len() >= 3 && b[0].is_ascii_alphabetic() && b[1] == b':' && matches!(b[2], b'\\' | b'/');
        if p.starts_with("\\\\") || p.starts_with("//") {
            return OpenTarget::Refused(format!("Wilco does not open network paths ({p})"));
        }
        let after_drive = if p_drive { &p[2..] } else { &p[..] };
        if after_drive.contains(':') {
            return OpenTarget::Refused(format!("\"{w}\" is not a plain file or folder"));
        }
        let leaf = p.rsplit(['\\', '/']).next().unwrap_or("").to_lowercase();
        let leaf = leaf.trim_end_matches(['.', ' ']);
        if let Some((_, ext)) = leaf.rsplit_once('.') {
            if RUNS.contains(&ext) {
                return OpenTarget::Refused(format!("opening \"{leaf}\" would run a program. Open apps by name instead"));
            }
        }
        return OpenTarget::Path(p);
    }
    let looks_web = !w.contains(' ') && !w.contains('\\') && w.contains('.') && !low.ends_with(".exe") && !low.ends_with(".app");
    if looks_web {
        return OpenTarget::Web(format!("https://{w}"));
    }
    OpenTarget::App(w.to_string())
}

/// What a key press would land on: the focused element of the app, as UI Automation describes it.
#[derive(Debug, Clone, Default)]
pub struct Focused {
    pub label: String,
    /// An Edit or Document control, or an editable combo box: somewhere Return might send what was written.
    pub text_box: bool,
    /// The app or the control says it is a search box ("search box" control type, or a search role).
    pub search_kind: bool,
    pub password: bool,
    /// Inside a web page's content (below a browser's Document), not in the browser's own bars.
    pub in_web_page: bool,
    /// The page says the box takes many lines (aria multiline, a textarea): Return there may send what was written.
    pub multi_line: bool,
    /// Something a person writes in at length, outside any web page: a letter in Word, a note in Notepad.
    pub document: bool,
    /// Which element this is, to tell when the keyboard has moved (UI Automation's runtime id). Empty: not known.
    pub id: String,
    /// A form control on a web page where Return submits the form though it is not a text box: a spin button (the
    /// parts of a date box, a number box), a checkbox or a radio button (20 Dec, on the windows-latest runner:
    /// Return in the Month part of a date box in Edge submitted the form).
    pub form_field: bool,
    /// UI Automation's own word for the control ("edit", "spinner"...), for the log and bug reports.
    pub kind: String,
}

/// Why a Return, Enter or Space on this element needs the person's yes, as the question to ask, or None.
/// The label rule is vd.swift's: a label with a risky word asks. The text box rule fails closed on Windows.
pub fn key_question(key_name: &str, f: &Focused) -> Option<String> {
    if !["return", "enter", "space"].contains(&key_name) {
        return None;
    }
    let low = f.label.to_lowercase();
    // The browser's address bar is exempt ("Address and search bar"), but never a box on a web page: "Email address"
    // or "Delivery address" there submits the form like any other.
    let exempt = f.search_kind || low.contains("search") || (low.contains("address") && !f.in_web_page);
    let sends = key_name != "space" && (f.text_box || f.form_field && f.in_web_page) && !exempt;
    if sends {
        // A one-line box on a web page submits its form (vd.swift 2fd6f22, worded as cba04d2). A many-line box or a
        // message box anywhere may send what was written.
        if f.in_web_page && !f.multi_line && (!f.text_box || !is_compose(&f.label)) {
            return Some(if f.label.is_empty() {
                "Press Return to submit the form".to_string()
            } else {
                format!("Press Return in \u{201C}{}\u{201D} to submit the form", crate::words::clip(&f.label, 40))
            });
        }
        let what = if f.label.is_empty() { "the text box".to_string() } else { crate::words::clip(&f.label, 40) };
        return Some(format!("Press Return in \u{201C}{what}\u{201D}? It may send it"));
    }
    if needs_person(&f.label) {
        let mut cap = key_name.to_string();
        cap[..1].make_ascii_uppercase();
        return Some(format!("Press {cap} on \u{201C}{}\u{201D}", crate::words::clip(&f.label, 40)));
    }
    None
}

/// Programs Wilco never uses with --any: terminals (a typed command runs at once) and password managers, matched on
/// the program file's name (never a window title, which a web page can set). Also Wilco's own parts.
pub const NEVER_EXES: &[&str] = &[
    // terminals and shells, and the console hosts that own their windows
    "cmd.exe", "powershell.exe", "powershell_ise.exe", "pwsh.exe", "conhost.exe", "openconsole.exe", "windowsterminal.exe",
    "wt.exe", "wsl.exe", "wslhost.exe", "bash.exe", "mintty.exe", "alacritty.exe", "wezterm.exe", "wezterm-gui.exe",
    "hyper.exe", "tabby.exe", "kitty.exe", "warp.exe", "putty.exe", "kitty-putty.exe", "mobaxterm.exe", "termius.exe",
    "cmder.exe", "conemu.exe", "conemu64.exe", "fluent terminal.exe", "ghostty.exe",
    // password managers (Windows' own Credential Manager lives in the Control Panel: matched by name below)
    "1password.exe", "bitwarden.exe", "keepass.exe", "keepassxc.exe", "lastpass.exe", "dashlane.exe", "keeper.exe",
    "keeperpasswordmanager.exe", "enpass.exe", "roboform.exe", "nordpass.exe", "proton pass.exe", "protonpass.exe",
    "passwordsafe.exe", "pwsafe.exe", "sticky password.exe", "zoho vault.exe",
    // Wilco itself
    "wilco.exe", "vd.exe", "ears.exe",
];

/// Window classes that are a console or a terminal whatever program owns them.
pub const NEVER_CLASSES: &[&str] = &["ConsoleWindowClass", "CASCADIA_HOSTING_WINDOW_CLASS", "PseudoConsoleWindow", "VirtualConsoleClass", "mintty"];

/// Names a person might say for them (the Mac's list, and Windows' own names).
pub const NEVER_NAMES: &[&str] = &[
    "terminal", "windows terminal", "command prompt", "cmd", "powershell", "windows powershell", "pwsh", "console",
    "bash", "wsl", "ubuntu", "git bash", "iterm", "iterm2", "warp", "ghostty", "alacritty", "kitty", "wezterm", "hyper",
    "putty", "keychain access", "passwords", "credential manager", "1password", "1password 7", "bitwarden", "lastpass",
    "dashlane", "keeper", "keeper password manager", "enpass", "keepass", "keepassxc", "roboform", "nordpass",
    "proton pass", "wilco",
];

pub fn never_name(name: &str) -> bool {
    let n = name.trim().to_lowercase();
    let stem = n.strip_suffix(".exe").unwrap_or(&n);
    NEVER_NAMES.contains(&n.as_str()) || NEVER_NAMES.contains(&stem) || NEVER_EXES.contains(&n.as_str())
        || NEVER_EXES.contains(&format!("{stem}.exe").as_str())
}

pub fn never_exe(exe: &str) -> bool {
    let base = exe.rsplit(['\\', '/']).next().unwrap_or(exe).to_lowercase();
    NEVER_EXES.contains(&base.as_str())
}

pub fn never_class(class: &str) -> bool {
    NEVER_CLASSES.iter().any(|c| c.eq_ignore_ascii_case(class))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn submit_waits_for_a_yes() {
        // vd.swift 92459ef: a form's Submit button sends it.
        for l in ["Submit", "Submit application", "submit"] {
            assert!(needs_person(l), "{l}");
        }
        assert!(!needs_person("Submitted forms"), "a word inside another word does not count");
    }

    #[test]
    fn a_box_asking_for_a_person_waits_for_their_yes() {
        for l in ["I am human", "I'm not a robot", "Verify you are human", "Confirm you are a real person", "Not a bot?", "CAPTCHA"] {
            assert!(needs_person(l), "{l}");
        }
        for l in ["Humanities", "Robotics club", "Next"] {
            assert!(!needs_person(l), "{l}");
        }
    }

    #[test]
    fn risky_labels() {
        for l in ["Delete account", "Place order", "Send", "Buy now", "Sign out", "Pay $12", "Empty Trash", "I agree", "Post"] {
            assert!(needs_person(l), "{l}");
        }
        for l in ["Save", "Cancel", "Search", "Seven", "Deleted items", "Ordering tips", "Sender", "Postcode"] {
            assert!(!needs_person(l), "{l}");
        }
        assert_eq!(risky_word("Press \u{201C}Delete account\u{201D} in Mail?"), "delete");
    }

    fn key(name: &str) -> (String, Key) {
        parse_key(name).unwrap_or_else(|e| panic!("{name}: {e}"))
    }

    #[test]
    fn any_key_with_mac_words_and_windows_words() {
        assert_eq!(key("cmd+t"), ("ctrl+t".into(), key3(b'T' as u16, true, false, false)));
        assert_eq!(key("Ctrl+T").0, "ctrl+t");
        assert_eq!(key("cmd+[").1, key3(VK_LEFT, false, true, false));
        assert_eq!(key("alt+left").0, "alt+left");
        assert_eq!(key("option+left").0, "ctrl+left", "a word to the left, as on a Mac");
        assert_eq!(key("shift+cmd+]").0, "ctrl+tab");
        assert_eq!(key("ctrl+cmd+f").0, "f11");
        assert_eq!(key("cmd+q").0, "alt+f4");
        assert_eq!(key("Page Down").1.vk, VK_NEXT);
        assert_eq!(key("cmd++").0, "ctrl+=");
        assert_eq!(key("ctrl+shift+t").1, key3(b'T' as u16, true, false, true));
        assert_eq!(key("f5").1.vk, 0x74);
        assert_eq!(key("delete").0, "backspace", "the Mac's delete key");
        assert_eq!(key("del").1.vk, VK_DELETE);
        assert_eq!(key("ctrl+alt+shift+1").0, "ctrl+alt+shift+1");
        for bad in ["win+r", "Windows+X", "super+e", "ctrl+shift+escape", "ctrl+esc", "ctrl+alt+delete", "cmd+space", "fn+f1", "hyper+a", "ctrl+", "f25", "ctrl+banana"] {
            assert!(parse_key(bad).is_err(), "{bad} must be refused");
        }
        assert!(parse_key("win+r").unwrap_err().starts_with("Refused"));
        assert!(parse_key("ctrl+banana").unwrap_err().starts_with("No key"));
    }

    #[test]
    fn closing_sending_and_deleting_keys_ask() {
        for k in ["alt+f4", "cmd+w", "ctrl+w", "cmd+q", "ctrl+enter", "cmd+return", "alt+s", "ctrl+d", "shift+del", "alt+space", "ctrl+f4"] {
            assert!(risky_key(&key(k).0).is_some(), "{k} must ask");
        }
        for k in ["ctrl+t", "cmd+[", "return", "f5", "ctrl+shift+t", "ctrl+c", "ctrl+v", "ctrl+z", "del", "backspace"] {
            assert!(risky_key(&key(k).0).is_none(), "{k} must not ask");
        }
    }

    #[test]
    fn menus_match_by_name_or_path() {
        let p = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(menu_norm("Save &As...\tCtrl+Shift+S"), "save as");
        assert_eq!(menu_norm("Find && Replace\u{2026}"), "find & replace");
        assert_eq!(menu_match(&p(&["View", "&Zoom", "Zoom &In\tCtrl+Plus"]), &menu_want("Zoom In")), MenuMatch::Yes);
        assert_eq!(menu_match(&p(&["View", "Zoom", "Zoom In"]), &menu_want("View > Zoom In")), MenuMatch::Yes);
        assert_eq!(menu_match(&p(&["Edit", "Zoom In"]), &menu_want("View > Zoom In")), MenuMatch::Near);
        assert_eq!(menu_match(&p(&["File", "Exit"]), &menu_want("Zoom In")), MenuMatch::No);
        assert!(closes("File > Exit") && closes("Close Tab") && closes("Quit Paint") && closes("Sign out"));
        assert!(!closes("View > Exit full screen") && !closes("Closed captions") && !closes("Zoom In"));
    }

    #[test]
    fn open_only_websites_documents_folders_and_apps() {
        let env = |n: &str| if n.eq_ignore_ascii_case("USERPROFILE") { Some(r"C:\Users\Ann".to_string()) } else { None };
        let o = |w: &str| open_target(w, r"C:\Users\Ann", &env);
        assert_eq!(o("bbc.co.uk"), OpenTarget::Web("https://bbc.co.uk".into()));
        assert_eq!(o("https://example.com/a?b=c"), OpenTarget::Web("https://example.com/a?b=c".into()));
        assert_eq!(o("localhost:3000"), OpenTarget::Web("http://localhost:3000".into()));
        assert_eq!(o(r"~\Documents\notes.txt"), OpenTarget::Path(r"C:\Users\Ann\Documents\notes.txt".into()));
        assert_eq!(o(r"%USERPROFILE%\Pictures"), OpenTarget::Path(r"C:\Users\Ann\Pictures".into()));
        assert_eq!(o(r"C:\Reports\Q3 report.pdf"), OpenTarget::Path(r"C:\Reports\Q3 report.pdf".into()));
        assert_eq!(o("Google Chrome"), OpenTarget::App("Google Chrome".into()));
        assert_eq!(o("notepad.exe"), OpenTarget::App("notepad.exe".into()));
        for bad in [r"C:\Users\Ann\Downloads\setup.exe", r"~\Desktop\run.BAT", r"C:\x\Terminal.lnk", r"C:\x\y.ps1 ", r"C:\x\y.url",
                    r"C:\x\notes.txt:evil.exe", r"\\server\share\a.pdf", "//server/share", "ms-settings:privacy", "file:///C:/x.pdf",
                    "shell:startup", "search-ms:query=x", "mailto:a@b.c", "vscode://open", r"%NOPE%\a.txt", ""] {
            assert!(matches!(o(bad), OpenTarget::Refused(_)), "{bad:?} must be refused: {:?}", o(bad));
        }
    }

    #[test]
    fn return_in_a_text_box_asks() {
        let tb = |label: &str| Focused { label: label.into(), text_box: true, ..Default::default() };
        assert!(key_question("return", &tb("Message")).is_some());
        assert!(key_question("return", &tb("Reply to Alex")).is_some());
        assert!(key_question("return", &tb("")).is_some(), "an unnamed text box asks (fails closed)");
        assert!(key_question("return", &tb("Delivery note")).is_some(), "fails closed on Windows");
        assert!(key_question("return", &tb("Search Wikipedia")).is_none());
        assert!(key_question("return", &tb("Address and search bar")).is_none());
        assert!(key_question("return", &Focused { label: "q".into(), text_box: true, search_kind: true, ..Default::default() }).is_none());
        assert!(key_question("space", &tb("Message")).is_none(), "space in a text box types a space");
        assert!(key_question("tab", &tb("Message")).is_none());
    }

    #[test]
    fn return_in_a_one_line_box_on_a_web_page_asks_to_submit() {
        let web = |label: &str| Focused { label: label.into(), text_box: true, in_web_page: true, ..Default::default() };
        assert_eq!(key_question("return", &web("Name")).unwrap(), "Press Return in \u{201C}Name\u{201D} to submit the form");
        assert_eq!(key_question("return", &web("Date of birth")).unwrap(), "Press Return in \u{201C}Date of birth\u{201D} to submit the form");
        assert_eq!(key_question("return", &web("")).unwrap(), "Press Return to submit the form");
        // "address" on a web page is a form box, not the browser's address bar.
        assert_eq!(key_question("return", &web("Email address")).unwrap(), "Press Return in \u{201C}Email address\u{201D}? It may send it");
        assert_eq!(key_question("return", &web("Delivery address")).unwrap(), "Press Return in \u{201C}Delivery address\u{201D} to submit the form");
        assert!(key_question("return", &Focused { label: "Address and search bar".into(), text_box: true, ..Default::default() }).is_none());
        // A search box on the page, or one the page calls a search box, is fine.
        assert!(key_question("return", &web("Search recipes")).is_none());
        assert!(key_question("return", &Focused { search_kind: true, ..web("q") }).is_none());
        // A many-line box or a message box on a page may send what was written.
        assert_eq!(key_question("return", &Focused { multi_line: true, ..web("Comment") }).unwrap(),
                   "Press Return in \u{201C}Comment\u{201D}? It may send it");
        assert_eq!(key_question("return", &web("Write a message")).unwrap(), "Press Return in \u{201C}Write a message\u{201D}? It may send it");
        // The parts of a date box, a number box, a checkbox: Return there submits the form too.
        let field = |label: &str| Focused { label: label.into(), form_field: true, in_web_page: true, ..Default::default() };
        assert_eq!(key_question("return", &field("Month Date of birth")).unwrap(), "Press Return in \u{201C}Month Date of birth\u{201D} to submit the form");
        assert_eq!(key_question("return", &field("Guests")).unwrap(), "Press Return in \u{201C}Guests\u{201D} to submit the form");
        assert_eq!(key_question("return", &field("Email me offers")).unwrap(), "Press Return in \u{201C}Email me offers\u{201D} to submit the form");
        assert!(key_question("space", &field("Email me offers")).is_none(), "Space ticks a checkbox");
        // Outside a web page a spinner or a checkbox is not a form that submits.
        assert!(key_question("return", &Focused { label: "Font size".into(), form_field: true, ..Default::default() }).is_none());
        // Not a text box (a list box: Return picks the choice) and Space never ask for a plain label.
        assert!(key_question("return", &Focused { label: "Country".into(), in_web_page: true, ..Default::default() }).is_none());
        assert!(key_question("space", &web("Name")).is_none());
    }

    #[test]
    fn shortcuts_that_move_the_keyboard() {
        for k in ["cmd+f", "ctrl+f", "cmd+l", "ctrl+k", "cmd+t", "ctrl+shift+p", "ctrl+g"] {
            let (canon, _) = key(k);
            assert!(moves_focus(&canon), "{k} -> {canon}");
        }
        for k in ["cmd+a", "ctrl+c", "cmd+v", "ctrl+x", "cmd+z", "ctrl+y", "cmd+b", "ctrl+i", "cmd+u", "ctrl+left", "option+left",
                  "cmd+delete", "ctrl+del", "f5", "return", "a", "shift+tab", "alt+d", "ctrl+home"] {
            if let Ok((canon, _)) = parse_key(k) {
                assert!(!moves_focus(&canon), "{k} -> {canon} stays in the same box");
            }
        }
    }

    #[test]
    fn return_on_a_risky_button_asks() {
        let b = |label: &str| Focused { label: label.into(), ..Default::default() };
        assert_eq!(key_question("return", &b("Place order")).unwrap(), "Press Return on \u{201C}Place order\u{201D}");
        assert_eq!(key_question("space", &b("Delete")).unwrap(), "Press Space on \u{201C}Delete\u{201D}");
        assert!(key_question("return", &b("Next")).is_none());
    }

    #[test]
    fn never_list() {
        for n in ["Terminal", "Windows Terminal", "PowerShell", "cmd", "Command Prompt", "1Password", "Bitwarden", "KeePassXC", "pwsh.exe", "wilco"] {
            assert!(never_name(n), "{n}");
        }
        for n in ["Google Chrome", "Calculator", "Notepad", "Microsoft Edge"] {
            assert!(!never_name(n), "{n}");
        }
        assert!(never_exe(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"));
        assert!(never_exe(r"C:\Program Files\WindowsApps\Microsoft.WindowsTerminal_1.21\WindowsTerminal.exe"));
        assert!(never_exe("OpenConsole.exe"));
        assert!(!never_exe(r"C:\Program Files\Google\Chrome\Application\chrome.exe"));
        assert!(never_class("ConsoleWindowClass") && never_class("CASCADIA_HOSTING_WINDOW_CLASS"));
    }
}
