//! Wilco's safety rules, the same as vd.swift's, in one place with their tests. Nothing here touches the screen.
//!
//! - Words that spend, send or delete wait for the person's yes (or are refused when no one can be asked).
//! - Return in a text box asks first, unless the box is a search or address box. On Windows this fails closed: UI
//!   Automation does not say whether a box is one line or many (a Mac AXTextArea), so every other text box asks.
//! - Only a few shortcuts are offered, nothing that closes, quits or sends. The key names are the Mac's (cmd+t), so
//!   instant.py and prompt.txt work unchanged; here cmd means Ctrl, and cmd+[ / cmd+] are Alt+Left / Alt+Right.
//! - With --any, terminals and password managers are never used. Windows names them by program file, not by title.

use regex::Regex;
use std::sync::OnceLock;

fn ask_first() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    R.get_or_init(|| {
        Regex::new(r"(?i)\b(delete|erase|remove|uninstall|trash|format|empty|discard|archive|buy|pay|purchase|order|checkout|subscribe|unsubscribe|send|post|publish|block|report|accept|agree|confirm|transfer|sign out|log out|reset)\b").unwrap()
    })
}

fn compose_words() -> &'static Regex {
    static R: OnceLock<Regex> = OnceLock::new();
    R.get_or_init(|| Regex::new(r"(?i)\b(message|reply|comment|compose|chat|write|post|tweet|email|mail|say something|send)\b").unwrap())
}

/// A label that can spend, send or delete.
pub fn needs_person(label: &str) -> bool {
    ask_first().is_match(label)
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

const fn k(vk: u16) -> Key {
    Key { vk, ctrl: false, shift: false, alt: false }
}
const fn ctrl(vk: u16) -> Key {
    Key { vk, ctrl: true, shift: false, alt: false }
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

/// The plain keys offered (the Mac's "delete" is the backspace key, as on a Mac keyboard).
pub const PLAIN: &[(&str, Key)] = &[
    ("return", k(VK_RETURN)), ("enter", k(VK_RETURN)), ("tab", k(VK_TAB)), ("space", k(VK_SPACE)),
    ("delete", k(VK_BACK)), ("backspace", k(VK_BACK)), ("escape", k(VK_ESCAPE)), ("esc", k(VK_ESCAPE)),
    ("left", k(VK_LEFT)), ("right", k(VK_RIGHT)), ("down", k(VK_DOWN)), ("up", k(VK_UP)),
    ("pageup", k(VK_PRIOR)), ("pagedown", k(VK_NEXT)), ("home", k(VK_HOME)), ("end", k(VK_END)),
];

/// The only shortcuts: address bar, new tab, find, select all, reload, back and forward, and switching tabs.
pub const COMBOS: &[(&str, Key)] = &[
    ("cmd+l", ctrl(b'L' as u16)), ("cmd+t", ctrl(b'T' as u16)), ("cmd+f", ctrl(b'F' as u16)), ("cmd+a", ctrl(b'A' as u16)),
    ("cmd+r", ctrl(b'R' as u16)),
    ("cmd+[", Key { vk: VK_LEFT, ctrl: false, shift: false, alt: true }),
    ("cmd+]", Key { vk: VK_RIGHT, ctrl: false, shift: false, alt: true }),
    ("cmd+1", ctrl(b'1' as u16)), ("cmd+2", ctrl(b'2' as u16)), ("cmd+3", ctrl(b'3' as u16)), ("cmd+4", ctrl(b'4' as u16)),
    ("cmd+5", ctrl(b'5' as u16)), ("cmd+6", ctrl(b'6' as u16)), ("cmd+7", ctrl(b'7' as u16)), ("cmd+8", ctrl(b'8' as u16)),
    ("cmd+9", ctrl(b'9' as u16)),
    ("ctrl+tab", ctrl(VK_TAB)), ("ctrl+shift+tab", Key { vk: VK_TAB, ctrl: true, shift: true, alt: false }),
];

/// The same shortcuts by their Windows names, for an agent that writes them that way. Never more than COMBOS.
const WINDOWS_NAMES: &[(&str, &str)] = &[
    ("ctrl+l", "cmd+l"), ("ctrl+t", "cmd+t"), ("ctrl+f", "cmd+f"), ("ctrl+a", "cmd+a"), ("ctrl+r", "cmd+r"),
    ("alt+left", "cmd+["), ("alt+right", "cmd+]"), ("ctrl+1", "cmd+1"), ("ctrl+2", "cmd+2"), ("ctrl+3", "cmd+3"),
    ("ctrl+4", "cmd+4"), ("ctrl+5", "cmd+5"), ("ctrl+6", "cmd+6"), ("ctrl+7", "cmd+7"), ("ctrl+8", "cmd+8"), ("ctrl+9", "cmd+9"),
];

/// The key a step names, by the Mac's name (spaces dropped, any case), or None when it is not offered.
/// Returns the canonical name too (the one logged and reported).
pub fn key(name: &str) -> Option<(String, Key)> {
    let mut n = name.to_lowercase().replace(' ', "");
    if let Some((_, mac)) = WINDOWS_NAMES.iter().find(|(w, _)| *w == n) {
        n = mac.to_string();
    }
    PLAIN.iter().chain(COMBOS.iter()).find(|(k, _)| *k == n).map(|(k, v)| (k.to_string(), *v))
}

pub fn offered_keys() -> String {
    let mut all: Vec<&str> = PLAIN.iter().chain(COMBOS.iter()).map(|(k, _)| *k).collect();
    all.sort();
    all.join(", ")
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
}

/// Why a Return, Enter or Space on this element needs the person's yes, as the question to ask, or None.
/// The label rule is vd.swift's: a label with a risky word asks. The text box rule fails closed on Windows.
pub fn key_question(key_name: &str, f: &Focused) -> Option<String> {
    if !["return", "enter", "space"].contains(&key_name) {
        return None;
    }
    let low = f.label.to_lowercase();
    let exempt = f.search_kind || low.contains("search") || low.contains("address");
    let sends = key_name != "space" && f.text_box && !exempt;
    if sends {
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
    fn risky_labels() {
        for l in ["Delete account", "Place order", "Send", "Buy now", "Sign out", "Pay $12", "Empty Trash", "I agree", "Post"] {
            assert!(needs_person(l), "{l}");
        }
        for l in ["Save", "Cancel", "Search", "Seven", "Deleted items", "Ordering tips", "Sender", "Postcode"] {
            assert!(!needs_person(l), "{l}");
        }
        assert_eq!(risky_word("Press \u{201C}Delete account\u{201D} in Mail?"), "delete");
    }

    #[test]
    fn keys_offered_and_refused() {
        assert_eq!(key("cmd+t").unwrap().1, ctrl(b'T' as u16));
        assert_eq!(key("Ctrl+T").unwrap().0, "cmd+t");
        assert_eq!(key("cmd+[").unwrap().1, Key { vk: VK_LEFT, ctrl: false, shift: false, alt: true });
        assert_eq!(key("Page Down").unwrap().1.vk, VK_NEXT);
        for bad in ["cmd+w", "cmd+q", "ctrl+w", "alt+f4", "cmd+n", "ctrl+enter", "cmd+return", "ctrl+shift+delete", "win+r", "f5"] {
            assert!(key(bad).is_none(), "{bad} must not be offered");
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
        assert!(key_question("return", &Focused { label: "q".into(), text_box: true, search_kind: true, password: false }).is_none());
        assert!(key_question("space", &tb("Message")).is_none(), "space in a text box types a space");
        assert!(key_question("tab", &tb("Message")).is_none());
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
