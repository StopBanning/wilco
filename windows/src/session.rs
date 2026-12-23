//! One session = the apps the person shared. This is vd.swift's Session, rule for rule, written against a `Backend`
//! (UI Automation on Windows, a fake in the tests) so every gate is tested on any machine:
//! - only shared apps (or with --any, any app except terminals and password managers);
//! - a window shared by process is never swapped for another of the same name;
//! - spend, send and delete words wait for the person's yes; password fields are never read or typed into;
//! - Return in a text box asks first; an id from an old list is refused if its element changed;
//! - keys and raw clicks go only to the shared app's own window (on Windows they go to whatever is in front, so the
//!   app must be in front, or the step is refused).

use crate::gates::{self, Focused, Key};
use crate::signals::{Answer, Signals};
use crate::words::clip;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant, SystemTime};

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

impl Rect {
    pub fn mid(&self) -> (f64, f64) {
        (self.x + self.w / 2.0, self.y + self.h / 2.0)
    }
    pub fn contains(&self, px: f64, py: f64) -> bool {
        px >= self.x && px <= self.x + self.w && py >= self.y && py <= self.y + self.h
    }
    pub fn intersects(&self, o: &Rect) -> bool {
        self.x < o.x + o.w && o.x < self.x + self.w && self.y < o.y + o.h && o.y < self.y + self.h
    }
    pub fn holds(&self, o: &Rect) -> bool {
        o.x >= self.x && o.y >= self.y && o.x + o.w <= self.x + self.w && o.y + o.h <= self.y + self.h
    }
    pub fn inset(&self, d: f64) -> Rect {
        Rect { x: self.x + d, y: self.y + d, w: self.w - 2.0 * d, h: self.h - 2.0 * d }
    }
}

#[derive(Clone, Debug)]
pub struct Item {
    pub n: usize,
    /// The backend's handle for the element.
    pub el: u64,
    pub role: String,
    pub label: String,
    pub value: Option<String>,
    /// In picture pixels, the window's top-left = (0, 0).
    pub rect: Rect,
    pub secure: bool,
}

impl Item {
    pub fn sig(&self) -> String {
        format!("{}|{}|{},{},{},{}", self.role, self.label, self.rect.x as i64, self.rect.y as i64, self.rect.w as i64, self.rect.h as i64)
    }
    /// Ids are shown only where a label cannot name the element by itself (two "Save" buttons, an unlabelled field).
    pub fn line(&self, show_id: bool) -> String {
        let mut s = format!("{} \"{}\"", self.role, self.label);
        if show_id {
            s += &format!(" [id e{}]", self.n);
        }
        if let Some(v) = &self.value {
            if !v.is_empty() || self.role == "field" {
                s += &format!(" value \"{}\"", v.chars().take(120).collect::<String>());
            }
        }
        let (mx, my) = self.rect.mid();
        s + &format!(" at ({}, {})", mx as i64, my as i64)
    }
}

/// The window being used. `frame` is in screen pixels.
#[derive(Clone, Debug, Default)]
pub struct Win {
    pub frame: Rect,
    pub title: String,
}

#[derive(Clone, Debug)]
pub struct AppInfo {
    pub pid: u32,
    pub name: String,
}

/// What a screen backend does. Element handles (`Item::el`) mean something only to the backend that made them.
pub trait Backend {
    /// A running app with a window, by name: its exact name or program name first, else the only app whose name
    /// holds the word ("Chrome" for "Google Chrome").
    fn running(&mut self, name: &str) -> Option<AppInfo>;
    fn alive(&mut self, pid: u32) -> bool;
    /// The program file and the window class of the app's main window (for the never-list).
    fn identity(&mut self, pid: u32) -> (String, String);
    /// An app by that name can be opened (for --any, before opening it).
    fn installed(&mut self, name: &str) -> bool;
    /// Opens it, behind the person's window where the app allows.
    fn launch(&mut self, name: &str) -> bool;
    /// First contact: some apps (Chromium, Electron) build their description only once asked.
    fn prepare(&mut self, pid: u32);
    fn window(&mut self, pid: u32) -> Option<Win>;
    /// The window's elements in reading order (the window's own controls, then the page), at most `limit`; and
    /// whether the list was cut short.
    fn walk(&mut self, pid: u32, win: &Win, scale: f64, limit: usize) -> (Vec<Item>, bool);
    /// The same element read again now (None when it is gone).
    fn reread(&mut self, item: &Item, win: &Win, scale: f64) -> Option<Item>;
    /// A JPEG of that one window at w x h. Nothing else on the screen.
    fn picture(&mut self, pid: u32, win: &Win, w: u32, h: u32) -> Option<Vec<u8>>;
    fn press(&mut self, item: &Item) -> Result<(), String>;
    fn focus(&mut self, item: &Item) -> bool;
    fn set_value(&mut self, item: &Item, text: &str) -> bool;
    /// Its value now; None when the element has no value to read.
    fn value(&mut self, item: &Item) -> Option<String>;
    /// The focused element, if it belongs to this app.
    fn focused(&mut self, pid: u32) -> Option<Focused>;
    /// Whether what has the keyboard is this element, or a part of it (a combo box's own editor).
    fn has_keyboard(&mut self, item: &Item) -> bool;
    /// Whether this element is a document itself, or part of one, as `Focused::document` has it.
    fn is_document(&mut self, item: &Item) -> bool;
    /// Brings the app's window to the front if it is not, and says whether it is in front now.
    fn front(&mut self, pid: u32) -> bool;
    fn send_key(&mut self, key: Key);
    /// Types it letter by letter until `stop` says so; how many letters it typed.
    fn type_text(&mut self, text: &str, stop: &dyn Fn() -> bool) -> usize;
    /// Scrolls the biggest scrolling area by its own scroll bar; the new position (0..100), or None with no bar.
    fn scroll(&mut self, pid: u32, up: bool) -> Option<f64>;
    /// The process whose window is at this screen point.
    fn point_owner(&mut self, x: f64, y: f64) -> Option<u32>;
    fn mouse_click(&mut self, x: f64, y: f64);
    /// The middle of the element on the screen, for the pill's pointer.
    fn screen_center(&mut self, item: &Item) -> Option<[f64; 2]>;
    /// Handles no longer needed can be let go.
    fn keep_only(&mut self, handles: &HashSet<u64>);

    // ---- full use of the PC (vd.swift 07ab7be): menus, windows, the mouse, opening things, the volume. The gates
    // stay in the session; these only do what they are told.

    /// Looks for a command in the app's menus, an open right-click or popup menu first, then the menu bar, offering
    /// each command to `found.offer`. It may open menus to read them; close_menus shuts them again.
    fn menu_find(&mut self, _pid: u32, _want: &[String]) -> MenuFound {
        MenuFound::default()
    }
    fn menu_choose(&mut self, _pid: u32, _cmd: &MenuCmd) -> bool {
        false
    }
    fn close_menus(&mut self, _pid: u32) {}
    /// The commands of the app's open right-click or popup menu, if one is open.
    fn open_menu(&mut self, _pid: u32) -> Option<Vec<String>> {
        None
    }
    /// The displays' work areas (without the taskbar), in screen pixels.
    fn displays(&mut self) -> Vec<Rect> {
        vec![]
    }
    /// Moves and sizes the app's window to this visible frame (a maximized window is restored first).
    fn set_frame(&mut self, _pid: u32, _r: Rect) -> bool {
        false
    }
    fn maximize(&mut self, _pid: u32) -> bool {
        false
    }
    fn minimize(&mut self, _pid: u32) -> bool {
        false
    }
    fn is_maximized(&mut self, _pid: u32) -> bool {
        false
    }
    /// Whether the window covers its whole display, with no frame: full screen.
    fn is_full_screen(&mut self, _pid: u32) -> Option<bool> {
        None
    }
    /// A real mouse click at a screen point: the right button, or the left `clicks` times.
    fn mouse(&mut self, _x: f64, _y: f64, _right: bool, _clicks: u32) {}
    /// A real mouse drag between two screen points.
    fn drag(&mut self, _from: (f64, f64), _to: (f64, f64)) {}
    /// Opens a website, file or folder in the app the system uses for it.
    fn shell_open(&mut self, _what: &str) -> bool {
        false
    }
    /// Changes the sound volume; the level afterwards (0..100).
    fn volume(&mut self, _v: Vol) -> Option<u32> {
        None
    }
}

/// A command in the app's menus: its path from the top ("View", "Zoom", "Zoom In"), whether it is greyed out now,
/// and the backend's own handle to it.
#[derive(Clone, Debug)]
pub struct MenuCmd {
    pub path: Vec<String>,
    pub greyed: bool,
    pub h: u64,
}

#[derive(Default, Debug)]
pub struct MenuFound {
    pub hit: Option<MenuCmd>,
    /// Commands whose names hold what was asked: offered as close ones.
    pub near: Vec<String>,
    /// The app has a menu bar or an open menu at all.
    pub has_menus: bool,
}

impl MenuFound {
    /// Looks at one command (its path, own name last); true when it is the one asked for and the search can stop.
    pub fn offer(&mut self, path: &[String], greyed: bool, h: u64, want: &[String]) -> bool {
        self.has_menus = true;
        let shown = || path.iter().map(|p| gates::menu_label(p)).collect::<Vec<_>>();
        match gates::menu_match(path, want) {
            gates::MenuMatch::Yes => {
                if self.hit.is_none() {
                    self.hit = Some(MenuCmd { path: shown(), greyed, h });
                }
                true
            }
            gates::MenuMatch::Near => {
                if self.near.len() < 6 {
                    self.near.push(shown().join(" > "));
                }
                false
            }
            gates::MenuMatch::No => false,
        }
    }
}

/// Text typed key by key with a control character in it (a line break presses Return, a tab moves the focus, maybe
/// into a password field): refused, with what to do instead.
pub fn typed_keys_refusal(text: &str) -> Option<String> {
    text.chars().any(char::is_control).then(|| {
        "the text has a line break, tab or other control key in it, and typed key by key that would press it: type each piece, with {\"key\": \"return\"} or {\"key\": \"tab\"} between them".to_string()
    })
}

/// How a window step moves the window.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Place {
    Left,
    Right,
    Fill,
    Center,
    NextDisplay,
    FullScreen,
    ExitFullScreen,
    Minimize,
}

impl Place {
    /// vd.swift's words, in its order (so "full screen" is not "fill" and "exit full screen" is not "full screen").
    pub fn parse(how: &str) -> Option<Place> {
        let h = how.to_lowercase();
        Some(if h.contains("full screen") || h.contains("fullscreen") || h.contains("exit full") {
            if h.contains("exit") || h.contains("leave") { Place::ExitFullScreen } else { Place::FullScreen }
        } else if h.contains("minim") {
            Place::Minimize
        } else if ["next", "other", "display", "monitor", "screen"].iter().any(|w| h.contains(w)) {
            Place::NextDisplay
        } else if h.contains("left") {
            Place::Left
        } else if h.contains("right") {
            Place::Right
        } else if ["fill", "full", "max", "big"].iter().any(|w| h.contains(w)) {
            Place::Fill
        } else if h.contains("cent") {
            Place::Center
        } else {
            return None;
        })
    }
}

/// Where a window goes: half of its display, the middle of it, or onto the next display at the same place.
pub fn placement(frame: Rect, areas: &[Rect], how: Place) -> Result<Rect, String> {
    if areas.is_empty() {
        return Err("no display found".into());
    }
    let (mx, my) = frame.mid();
    let here = areas.iter().position(|a| a.contains(mx, my)).unwrap_or(0);
    let a = areas[here];
    Ok(match how {
        Place::Left => Rect { x: a.x, y: a.y, w: (a.w / 2.0).floor(), h: a.h },
        Place::Right => Rect { x: a.x + (a.w / 2.0).floor(), y: a.y, w: a.w - (a.w / 2.0).floor(), h: a.h },
        Place::Fill => a,
        Place::Center => Rect { x: a.x + (a.w - frame.w) / 2.0, y: a.y + (a.h - frame.h) / 2.0, ..frame },
        Place::NextDisplay => {
            if areas.len() < 2 {
                return Err("there is only one display".into());
            }
            let to = areas[(here + 1) % areas.len()];
            let fx = (frame.x - a.x) / a.w.max(1.0);
            let fy = (frame.y - a.y) / a.h.max(1.0);
            let (w, h) = (frame.w.min(to.w), frame.h.min(to.h));
            Rect { x: (to.x + fx * to.w).min(to.x + to.w - w).max(to.x), y: (to.y + fy * to.h).min(to.y + to.h - h).max(to.y), w, h }
        }
        _ => return Err("not a place".into()),
    })
}

/// A volume step: up, down, mute, unmute, or a level 0..100.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Vol {
    Up,
    Down,
    Mute,
    Unmute,
    Set(u32),
}

impl Vol {
    pub fn parse(v: &str) -> Option<Vol> {
        let l = v.trim().to_lowercase();
        Some(match l.as_str() {
            "up" | "louder" => Vol::Up,
            "down" | "quieter" | "softer" => Vol::Down,
            "mute" | "off" => Vol::Mute,
            "unmute" | "on" => Vol::Unmute,
            _ => {
                let digits: String = l.chars().filter(|c| c.is_ascii_digit()).collect();
                Vol::Set(digits.parse::<u32>().ok()?.min(100))
            }
        })
    }
}

pub const WALK_LIMIT: usize = 400;
const BROWSERS: &[&str] = &["chrome", "msedge", "firefox", "brave", "opera", "vivaldi", "arc", "zen", "librewolf", "waterfox", "thorium"];
/// Programs whose F11 is full screen.
const F11_APPS: &[&str] = &["chrome", "msedge", "firefox", "brave", "opera", "vivaldi", "arc", "zen", "librewolf", "waterfox", "thorium", "explorer", "vlc"];
pub const STEP_KINDS: &str = "press, type, text, key, click, double_click, right_click, scroll, menu, window, drag, open, volume, wait";
/// The picture must reach the model at the size the elements were measured in. Vision models shrink anything over
/// about 1.15 megapixels or 1568 pixels on its long side, which would shift every click point: stay under both.
pub fn picture_scale(w: f64, h: f64) -> f64 {
    let max_side = 1568.0;
    let max_pixels = 1_100_000.0;
    1f64.min(max_side / w.max(h).max(1.0)).min((max_pixels / (w * h).max(1.0)).sqrt())
}

#[derive(Clone, Debug)]
pub struct Shared {
    pub name: String,
    pub pid: Option<u32>,
    pub by_pid: bool,
}

pub struct Session<B: Backend> {
    pub b: B,
    pub shared: Vec<Shared>,
    pub current: usize,
    pub items: Vec<Item>,
    pub live: Vec<Item>,
    pub scale: f64,
    pub win: Win,
    pub any_app: bool,
    pub sig: Signals,
    /// When what is being done now was asked for: a stop after that ends it, also in the middle of a step.
    pub began: SystemTime,
    pub log_path: Option<String>,
    prepared: HashSet<u32>,
    pub step_pause: Duration,
    pub fixed_settle: Duration,
    pub raw_click: bool,
}

pub fn refused_never(real: &str) -> String {
    format!("Refused: Wilco never uses {real} (terminals and password managers are the person's alone). Tell the person.")
}

impl<B: Backend> Session<B> {
    pub fn new(b: B, shared: Vec<Shared>, any_app: bool, sig: Signals, log_path: Option<String>) -> Session<B> {
        let ms = |k: &str, d: f64| std::env::var(k).ok().and_then(|s| s.parse::<f64>().ok()).unwrap_or(d);
        Session {
            b, shared, current: 0, items: vec![], live: vec![], scale: 1.0, win: Win::default(), any_app, sig, began: SystemTime::now(), log_path,
            prepared: HashSet::new(),
            step_pause: Duration::from_millis(ms("VD_STEP_MS", 12.0) as u64),
            fixed_settle: Duration::from_millis(ms("VD_SETTLE_MS", 0.0) as u64),
            raw_click: std::env::var("VD_RAW_CLICK").is_ok(),
        }
    }

    /// Types where the keyboard is. None when all of it was typed; else what to tell the agent: the person said stop.
    fn type_keys(&mut self, text: &str) -> Option<String> {
        let (sig, began, all) = (self.sig.clone(), self.began, text.chars().count());
        let n = self.b.type_text(text, &move || sig.stopped_since(began));
        if n >= all {
            return None;
        }
        self.log("type", json!({"chars": n, "of": all, "stopped": true}));
        Some(format!("typed {n} of {all} characters, then the person said stop. Do nothing more; reply with just: Stopped."))
    }

    pub fn pid(&self) -> u32 {
        self.shared.get(self.current).and_then(|s| s.pid).unwrap_or(0)
    }
    pub fn app_name(&self) -> String {
        self.shared.get(self.current).map(|s| s.name.clone()).unwrap_or_else(|| "no app yet".into())
    }

    pub fn log(&self, tool: &str, mut d: Value) {
        let Some(path) = &self.log_path else { return };
        d["tool"] = json!(tool);
        d["app"] = json!(self.app_name());
        // Times and numbers. What is on the screen stays out of it (titles, labels, names, addresses): only how long it was.
        // VD_LOG_WORDS=1 keeps it, for looking into a problem.
        if std::env::var("VD_LOG_WORDS").map_or(true, |v| v != "1") {
            for (k, v) in d.as_object_mut().into_iter().flatten() {
                if !["tool", "how", "dir", "role", "answer"].contains(&k.as_str()) {
                    if let Some(n) = v.as_str().map(|s| s.chars().count()) { *v = json!(n); }
                }
            }
        }
        d["pid"] = json!(self.pid());
        d["ms"] = json!(std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|t| t.as_millis() as u64).unwrap_or(0));
        use std::io::Write;
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
            let _ = writeln!(f, "{d}");
        }
    }

    fn tidy_handles(&mut self) {
        let keep: HashSet<u64> = self.items.iter().chain(self.live.iter()).map(|i| i.el).collect();
        self.b.keep_only(&keep);
    }

    /// With --any: is this app one Wilco never uses? By its name, its program file and its window's class.
    fn never(&mut self, asked: &str, real: &str, pid: Option<u32>) -> bool {
        if gates::never_name(asked) || gates::never_name(real) {
            return true;
        }
        if let Some(p) = pid {
            let (exe, class) = self.b.identity(p);
            return gates::never_exe(&exe) || gates::never_class(&class);
        }
        false
    }

    /// Switch to another app the person shared, opening it if it is not running. Never an app outside the list.
    pub fn use_app(&mut self, name: &str) -> Option<String> {
        let lname = name.to_lowercase();
        if self.any_app && !self.shared.iter().any(|s| s.name.to_lowercase() == lname) {
            let found = self.b.running(name);
            let real = found.as_ref().map(|f| f.name.clone()).unwrap_or_else(|| name.to_string());
            if self.never(name, &real, found.as_ref().map(|f| f.pid)) {
                self.log("use_app", json!({"asked": name, "refused": "never"}));
                return Some(refused_never(&real));
            }
            if found.is_none() && !self.b.installed(name) {
                return Some(format!("There is no app called \"{name}\" on this PC. Use its exact name."));
            }
            self.shared.push(Shared { name: real, pid: found.map(|f| f.pid), by_pid: false });
        }
        let Some(i) = self.shared.iter().position(|s| s.name.to_lowercase() == lname) else {
            self.log("use_app", json!({"asked": name, "refused": "not shared"}));
            let names: Vec<String> = self.shared.iter().map(|s| s.name.clone()).collect();
            return Some(format!("Refused: the person has not shared \"{name}\" with you. Shared apps: {}. Tell the person; only they can share another app.", names.join(", ")));
        };
        if self.shared[i].by_pid {
            let alive = self.shared[i].pid.map(|p| self.b.alive(p)).unwrap_or(false);
            if !alive {
                self.log("use_app", json!({"asked": name, "refused": "shared window closed"}));
                return Some(format!("The {} window the person shared has closed. Tell the person; only they can share it again.", self.shared[i].name));
            }
        } else if self.shared[i].pid.map(|p| !self.b.alive(p)).unwrap_or(true) {
            let n = self.shared[i].name.clone();
            self.shared[i].pid = self.b.running(&n).map(|f| f.pid);
            if self.shared[i].pid.is_none() {
                self.b.launch(&n);
                for _ in 0..40 {
                    std::thread::sleep(Duration::from_millis(200));
                    self.shared[i].pid = self.b.running(&n).map(|f| f.pid);
                    if self.shared[i].pid.is_some() {
                        break;
                    }
                }
                std::thread::sleep(Duration::from_millis(800));
            }
        }
        let Some(pid) = self.shared[i].pid else { return Some(format!("Could not open \"{name}\".")) };
        // An app opened by name with --any is checked again now that its program is known.
        if self.any_app && self.never(name, &self.shared[i].name.clone(), Some(pid)) {
            let real = self.shared[i].name.clone();
            self.shared.remove(i);
            self.current = self.current.min(self.shared.len().saturating_sub(1));
            self.log("use_app", json!({"asked": name, "refused": "never"}));
            return Some(refused_never(&real));
        }
        self.current = i;
        self.items.clear();
        self.live.clear();
        self.log("use_app", json!({"asked": name}));
        None
    }

    fn window_now(&mut self) -> Option<Win> {
        let pid = self.pid();
        if pid == 0 {
            return None;
        }
        let w = self.b.window(pid)?;
        self.scale = picture_scale(w.frame.w, w.frame.h);
        self.win = w.clone();
        Some(w)
    }

    /// (text, jpeg). The picture is that one window; nothing else on the screen is captured.
    pub fn look(&mut self) -> Option<(String, Option<Vec<u8>>)> {
        if self.shared.is_empty() {
            return Some(("No app chosen yet: give look or do an app's name (any app on this PC).".into(), None));
        }
        if self.shared[self.current].pid.is_none() {
            let n = self.app_name();
            self.shared[self.current].pid = self.b.running(&n).map(|f| f.pid);
        }
        let pid = self.pid();
        if pid == 0 {
            return None;
        }
        if self.prepared.insert(pid) {
            self.b.prepare(pid);
        }
        let w = self.window_now()?;
        let t0 = Instant::now();
        let (items, cut) = self.b.walk(pid, &w, self.scale, WALK_LIMIT);
        self.items = items;
        self.live = self.items.clone();
        let t1 = Instant::now();
        let (pw, ph) = ((w.frame.w * self.scale).round() as u32, (w.frame.h * self.scale).round() as u32);
        let jpeg = self.b.picture(pid, &w, pw, ph);
        let t2 = Instant::now();
        let mut text = format!("App: {}. Window: \"{}\". Picture: {pw} x {ph} pixels.\n", self.app_name(), w.title);
        if self.any_app {
            text += "You may use any app on this PC except terminals and password managers: give do (or look) its name to switch.\n";
        } else if self.shared.len() > 1 {
            let list: Vec<String> = self.shared.iter().enumerate()
                .map(|(i, s)| if i == self.current { format!("{} (this one)", s.name) } else { s.name.clone() }).collect();
            text += &format!("Shared apps: {}. To act in another, give do its name (do with app and steps).\n", list.join(", "));
        }
        let mut count: HashMap<String, usize> = HashMap::new();
        for it in self.items.iter().filter(|i| i.role != "text") {
            *count.entry(it.label.to_lowercase()).or_default() += 1;
        }
        text += "Elements (kind, label, centre point in picture pixels). Name one by its label; an [id] is given only where labels repeat:\n";
        // A web page says most things twice: a link or button, then the same words as plain text inside it.
        let controls: Vec<&Item> = self.items.iter().filter(|i| i.role != "text" && !i.label.is_empty()).collect();
        let mut said: HashSet<String> = HashSet::new();
        let mut lines = vec![];
        for it in &self.items {
            if it.role == "text" {
                let (mx, my) = it.rect.mid();
                let key = format!("{}|{}|{}", it.label.to_lowercase(), (mx / 4.0) as i64, (my / 4.0) as i64);
                if !said.insert(key) {
                    continue;
                }
                let words = it.label.to_lowercase();
                if controls.iter().any(|c| c.rect.inset(-2.0).contains(mx, my) && c.label.to_lowercase().contains(&words)) {
                    continue;
                }
                lines.push(it.line(false));
            } else {
                let show = it.label.is_empty() || count.get(&it.label.to_lowercase()).copied().unwrap_or(0) > 1;
                lines.push(it.line(show));
            }
        }
        text += &lines.join("\n");
        if self.items.len() >= WALK_LIMIT || cut {
            text += "\n(The list stops here; scroll to see more of the page.)";
        }
        self.log("look", json!({"elements": self.items.len(), "picture_bytes": jpeg.as_ref().map(|j| j.len()).unwrap_or(0),
            "window": w.title, "walk_ms": (t1 - t0).as_millis() as u64, "capture_ms": (t2 - t1).as_millis() as u64}));
        self.tidy_handles();
        Some((text, jpeg))
    }

    /// Read the window again, without a picture.
    pub fn reread(&mut self) {
        let pid = self.pid();
        match self.window_now() {
            Some(w) => {
                self.live = self.b.walk(pid, &w, self.scale, WALK_LIMIT).0;
                self.tidy_handles();
            }
            None => self.live.clear(),
        }
    }

    fn gate(&mut self, it: &Item) -> Option<String> {
        if !gates::needs_person(&it.label) {
            return None;
        }
        let verb = if it.role == "field" { "Type into" } else { "Press" };
        let at = self.b.screen_center(it);
        self.ask_or_refuse(&format!("{verb} \u{201C}{}\u{201D}", clip(&it.label, 40)), at, &it.label)
    }

    /// A step that can spend, send or delete: None when the person said yes to this one step, else why it was not
    /// done. The yes comes from the person (said out loud, heard by hear.py, or clicked on the pill), never the agent.
    pub fn ask_or_refuse(&mut self, what: &str, at: Option<[f64; 2]>, label: &str) -> Option<String> {
        if !self.sig.confirm_on {
            return Some(format!("Refused: \"{label}\" can spend, send or delete, so it needs the person's own OK. It was not pressed. Tell the person what you wanted to press and stop."));
        }
        let a = self.sig.ask(&format!("{what} in {}?", self.app_name()), at);
        self.log("confirm", json!({"label": label, "answer": a.as_str()}));
        match a {
            Answer::Yes => None,
            Answer::No => Some(format!("The person said no, so \"{label}\" was not pressed. Don't try another way now; say so in a few words. If they ask for it again later, try again: they will be asked again.")),
            Answer::Timeout => Some(format!("The person did not answer, so \"{label}\" was not pressed. Don't try another way now; say so in a few words. If they ask for it again later, try again: they will be asked again.")),
            Answer::Stopped => Some("Not done: the person said stop. Do nothing more; reply with just: Stopped.".into()),
            // vd.swift d98a04b: a new request said while the question waited is not a no.
            Answer::MovedOn => Some(format!("The person went on to a new request without answering, so \"{label}\" was not pressed. They did not say no: don't tell them they did. Their new request comes next; do it. If it needs this step, press it again and they will be asked again.")),
        }
    }

    fn same(now: &Item, was: &Item) -> bool {
        now.role == was.role && now.label == was.label
    }

    /// The element a step names, as it is NOW, or why it may not be used. A label is looked up on the live window
    /// (read again if the label is not there, or the element is gone). "e14" is an id from the list the agent was
    /// last shown, refused if that element has changed since.
    pub fn find(&mut self, v: &Value) -> Result<Item, String> {
        let mut raw = match v {
            Value::String(s) => s.trim().to_string(),
            Value::Number(n) => format!("e{}", n.as_i64().unwrap_or(-1)),
            _ => String::new(),
        };
        if raw.is_empty() {
            return Err("that step names no element".into());
        }
        // An agent may copy the list's own line: "Save [id e11]" or "Save [e11]". Take the id, and refuse if the
        // label written beside it is not that element's label.
        let re = regex::Regex::new(r"\s*\[(id )?e\d+\]$").unwrap();
        if let Some(m) = re.find(&raw) {
            let said = raw[..m.start()].trim_matches(|c| c == '"' || c == ' ').to_string();
            let id = format!("e{}", m.as_str().chars().filter(|c| c.is_ascii_digit()).collect::<String>());
            if !said.is_empty() {
                if let Ok(n) = id[1..].parse::<usize>() {
                    if let Some(it) = self.items.iter().find(|i| i.n == n) {
                        if it.label.to_lowercase() != said.to_lowercase() {
                            return Err(format!("{id} is \"{}\", not \"{said}\". Nothing was pressed; name it by its label or by its id alone.", it.label));
                        }
                    }
                }
            }
            raw = id;
        }
        let low = raw.to_lowercase();
        for attempt in 0..2 {
            if self.live.is_empty() || attempt == 1 {
                self.reread();
            }
            let hits: Vec<Item> = self.live.iter().filter(|i| i.role != "text" && i.label.to_lowercase() == low).cloned().collect();
            if hits.len() > 1 {
                self.items = self.live.clone();
                let ids: Vec<String> = hits.iter().map(|h| format!("e{}", h.n)).collect();
                return Err(format!("{} elements are labelled \"{raw}\": {}. Use the id of the one you mean (the picture and centre points tell them apart).", hits.len(), ids.join(", ")));
            }
            if let Some(hit) = hits.first() {
                let w = self.win.clone();
                let Some(now) = self.b.reread(hit, &w, self.scale) else { continue };
                if !Self::same(&now, hit) {
                    continue;
                }
                if let Some(why) = self.gate(&now) {
                    return Err(why);
                }
                return Ok(now);
            }
        }
        let digits = if low.starts_with('e') || low.starts_with('#') { &raw[1..] } else { &raw[..] };
        let Ok(n) = digits.parse::<usize>() else { return Err(format!("nothing in the window is labelled \"{raw}\"")) };
        let Some(saved) = self.items.iter().find(|i| i.n == n).cloned() else {
            return Err(format!("There is no element e{n} in the list you were last shown."));
        };
        let w = self.win.clone();
        match self.b.reread(&saved, &w, self.scale) {
            Some(now) if Self::same(&now, &saved) => {
                if let Some(why) = self.gate(&now) {
                    return Err(why);
                }
                Ok(now)
            }
            _ => Err(format!("Element e{n} changed since you last saw the window. It was not used.")),
        }
    }

    pub fn press(&mut self, v: &Value) -> (String, bool) {
        let item = match self.find(v) {
            Ok(i) => i,
            Err(why) => {
                self.log("press", json!({"asked": v.to_string(), "refused": why}));
                return (why, false);
            }
        };
        if let Some(c) = self.b.screen_center(&item) {
            self.sig.tell(json!({"point": c, "press": true}));
        }
        let r = self.b.press(&item);
        let opens_menu = item.role == "popup" || item.role == "menu button";
        if opens_menu {
            std::thread::sleep(Duration::from_millis(150));
            self.live.clear();
        }
        if item.role == "menu item" {
            std::thread::sleep(Duration::from_millis(280)); // the menu takes a moment to close and apply the choice
            self.live.clear();
        }
        let ok = r.is_ok();
        self.log("press", json!({"element": item.n, "label": item.label, "role": item.role, "ok": ok}));
        if ok {
            (format!("pressed \"{}\"", item.label), true)
        } else {
            (format!("the app did not accept a press on \"{}\"", item.label), false)
        }
    }

    /// What has the keyboard now, before a box is asked to take it. Not read in a browser: its pages and its own bars
    /// take the keyboard when asked.
    fn had_keyboard(&mut self) -> Option<Focused> {
        let pid = self.pid();
        if BROWSERS.contains(&self.exe_stem(pid).as_str()) { None } else { self.b.focused(pid) }
    }

    /// The other text that has the keyboard instead of this box: a letter or a note (vd.swift's documentHasKeyboard)
    /// or, when keys are to be typed, any text box that had it all along. If it went to another box because this one
    /// was asked (a search box may open a larger one), that is where the text belongs. None when it is in the box or
    /// cannot be read, as when the app is not in front.
    fn keyboard_elsewhere(&mut self, item: &Item, was: Option<&Focused>, keys: bool) -> Option<&'static str> {
        let f = self.had_keyboard()?;
        let letter = f.document && !self.b.is_document(item);
        let stayed = !f.id.is_empty() && was.is_some_and(|w| w.id == f.id);
        let same_name = !f.document && !f.label.is_empty() && f.label == item.label;
        let other = keys && stayed && (f.document || f.text_box) && !same_name;
        if !(letter || other) || self.b.has_keyboard(item) {
            return None;
        }
        Some(if f.document { "the document" } else { "another box" })
    }

    /// Puts the keyboard in a box and makes sure of it (vd.swift's giveKeyboard, 21 Dec 2026). On the Mac, TextEdit's
    /// font size box took text but not the keyboard, which stayed in the letter: the Return that came next replaced
    /// the whole selected letter with an empty line. What SetFocus answers is not proof, so the focus is read again.
    /// A box that did not take it is clicked, as a person would. The error is where the keyboard still is: nothing
    /// may be typed.
    fn give_keyboard(&mut self, item: &Item, was: Option<&Focused>, keys: bool) -> Result<(), &'static str> {
        self.b.focus(item);
        if self.keyboard_elsewhere(item, was, keys).is_none() {
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(60)); // some apps move the focus a moment later
        let Some(mut place) = self.keyboard_elsewhere(item, was, keys) else { return Ok(()) };
        // On its text, not on the arrow or the little buttons at its end.
        let (f, r, pid) = (self.win.frame, item.rect, self.pid());
        let (x, y) = (f.x + (r.x + (r.w / 3.0).min(12.0)) / self.scale, f.y + r.mid().1 / self.scale);
        if !self.b.front(pid) || self.b.point_owner(x, y) != Some(pid) {
            return Err(place);
        }
        self.b.mouse_click(x, y);
        for _ in 0..10 {
            std::thread::sleep(Duration::from_millis(30));
            match self.keyboard_elsewhere(item, was, keys) {
                Some(p) => place = p,
                None => return Ok(()),
            }
        }
        Err(place)
    }

    fn kept_out(&mut self, item: &Item, place: &str) -> (String, bool) {
        self.log("type", json!({"element": item.n, "label": item.label, "ok": false, "refused": format!("the keyboard stayed in {place}")}));
        (format!("\"{}\" did not take the keyboard, which is still in {place}, so nothing was typed. Use a menu command instead", item.label), false)
    }

    pub fn type_into(&mut self, v: &Value, text: &str) -> (String, bool) {
        let item = match self.find(v) {
            Ok(i) => i,
            Err(why) => {
                self.log("type", json!({"asked": v.to_string(), "refused": why}));
                return (why, false);
            }
        };
        let n = item.n;
        if item.secure {
            self.log("type", json!({"element": n, "refused": "password field"}));
            return (format!("Refused: \"{}\" is a password field. The person types passwords themselves.", item.label), false);
        }
        if let Some(c) = self.b.screen_center(&item) {
            self.sig.tell(json!({"point": c, "press": false, "typing": text}));
        }
        if item.role != "field" {
            return (format!("\"{}\" is a {}, not a text field", item.label, item.role), false);
        }
        let was = self.had_keyboard();
        if let Err(place) = self.give_keyboard(&item, was.as_ref(), false) {
            return self.kept_out(&item, place);
        }
        let mut ok = self.b.set_value(&item, text);
        let mut how = "set";
        let mut landed = false;
        for _ in 0..6 {
            // a web page takes a moment to show a value it accepted
            std::thread::sleep(Duration::from_millis(60));
            landed = self.b.value(&item).as_deref() == Some(text);
            if landed {
                break;
            }
        }
        if !ok || !landed {
            // The field did not take it: select what is there and type it key by key. Keys go to the window in front,
            // so only into this app, and only when what has the focus is not a password field.
            if let Some(why) = typed_keys_refusal(text) {
                self.log("type", json!({"element": n, "label": item.label, "ok": false, "how": "keys", "refused": "control character"}));
                return (format!("the field \"{}\" did not take the text, and {why}. Nothing was typed", item.label), false);
            }
            let pid = self.pid();
            if !self.b.front(pid) {
                self.log("type", json!({"element": n, "label": item.label, "ok": false, "how": "keys", "refused": "not in front"}));
                return (format!("the field \"{}\" did not take the text, and typing it key by key needs {} in front, which it is not. Nothing was typed", item.label, self.app_name()), false);
            }
            // ctrl+A and the text would replace whatever other text still has the keyboard.
            if let Err(place) = self.give_keyboard(&item, was.as_ref(), true) {
                return self.kept_out(&item, place);
            }
            match self.b.focused(pid) {
                Some(f) if !f.password => {}
                Some(_) => {
                    self.log("type", json!({"element": n, "refused": "password field has focus"}));
                    return ("Refused: a password field has the focus. The person types passwords themselves.".into(), false);
                }
                None => {
                    self.log("type", json!({"element": n, "label": item.label, "ok": false, "how": "keys", "refused": "focus elsewhere"}));
                    return (format!("the field \"{}\" did not take the text, and the focus is not in {}. Nothing was typed", item.label, self.app_name()), false);
                }
            }
            self.b.send_key(Key { vk: b'A' as u16, ctrl: true, shift: false, alt: false });
            std::thread::sleep(Duration::from_millis(60));
            // Once more, now that everything is selected: some boxes hand the keyboard back a moment later.
            if let Some(place) = self.keyboard_elsewhere(&item, was.as_ref(), true) {
                return self.kept_out(&item, place);
            }
            if let Some(cut) = self.type_keys(text) {
                return (cut, false);
            }
            how = "keys";
            let mut now = String::new();
            let mut says = true;
            for _ in 0..8 {
                std::thread::sleep(Duration::from_millis(60));
                match self.b.value(&item) {
                    Some(v) => now = v,
                    None => says = false,
                }
                if now == text {
                    break;
                }
            }
            ok = now == text || now.ends_with(text) || !says; // some fields never say
            if !ok {
                self.log("type", json!({"element": n, "label": item.label, "chars": text.chars().count(), "ok": false, "how": how}));
                return (format!("typed {} characters into \"{}\", but the field now shows \"{}\": check it", text.chars().count(), item.label, clip(&now, 60)), false);
            }
        }
        self.log("type", json!({"element": n, "label": item.label, "chars": text.chars().count(), "ok": ok, "how": how}));
        (format!("typed {} characters into \"{}\"", text.chars().count(), item.label), ok)
    }

    pub fn key(&mut self, name: &str) -> (String, bool) {
        // Any key with any modifiers (vd.swift 07ab7be). Those that close, quit, send or delete at once wait for the
        // person's yes, like a press of such a button; the Windows key, Task Manager and the Start menu never.
        let (k, key) = match gates::parse_key(name) {
            Ok(x) => x,
            Err(why) => {
                self.log("key", json!({"key": name, "refused": if why.starts_with("Refused") { "never" } else { "unknown" }}));
                return (why, false);
            }
        };
        let pid = self.pid();
        // Windows sends keys to the window in front, whatever it is: never press one unless it is this app's.
        if !self.b.front(pid) {
            self.log("key", json!({"key": k, "refused": "not in front"}));
            return (format!("Not done: {} is not the window in front, and a key goes to the window in front. Nothing was pressed. Tell the person.", self.app_name()), false);
        }
        let mut ask: Option<(String, String)> = gates::risky_key(&k).map(|risk| (format!("Press {k} ({risk})"), format!("{k} {risk}")));
        if ask.is_none() && k == "del" {
            // The Delete key deletes the selected file in File Explorer, or the selected mail: it asks unless a text
            // box has the focus (unreadable focus asks too).
            match self.b.focused(pid) {
                Some(f) if f.text_box && !f.password => {}
                _ => ask = Some(("Press Delete (it can delete what is selected)".into(), "Delete".into())),
            }
        }
        if ask.is_none() && (k == "return" || k == "space") {
            // Read what the key lands on: unreadable focus asks too (fails closed).
            ask = match self.b.focused(pid) {
                Some(f) => gates::key_question(&k, &f).map(|q| (q, f.label.clone())),
                None => Some((format!("Press {}", if k == "space" { "Space" } else { "Return" }), String::new())),
            };
        }
        if let Some((q, label)) = ask {
            if let Some(why) = self.ask_or_refuse(&q, None, &label) {
                self.log("key", json!({"key": k, "refused": label}));
                return (why, false);
            }
            // The yes took time: the person may have moved on. The key still goes only to this app.
            if !self.b.front(pid) {
                return (format!("Not done: {} is no longer the window in front. Nothing was pressed.", self.app_name()), false);
            }
        }
        self.b.send_key(key);
        self.log("key", json!({"key": k}));
        (format!("key {k}"), true)
    }

    /// Scrolls the biggest scrolling area of the window by its own scroll bar; a page without one gets Page Down/Up.
    pub fn scroll(&mut self, dir: &str) -> (String, bool) {
        if self.win.frame.w <= 0.0 {
            self.reread();
        }
        if self.win.frame.w <= 0.0 || self.window_now().is_none() {
            return ("look first".into(), false);
        }
        let up = dir.eq_ignore_ascii_case("up");
        if let Some(p) = self.b.scroll(self.pid(), up) {
            self.log("scroll", json!({"dir": if up { "up" } else { "down" }, "how": "bar", "to": p / 100.0}));
            return (format!("scrolled {dir} (now {}% of the way down)", p.round() as i64), true);
        }
        let r = self.key(if up { "pageup" } else { "pagedown" });
        self.log("scroll", json!({"dir": if up { "up" } else { "down" }, "how": "page key"}));
        if r.1 {
            (format!("scrolled {dir} one page"), true)
        } else {
            r
        }
    }

    /// A click lands on the listed element under that point when there is one (pressed the reliable way, and held to
    /// the same rules as a press); only a point with nothing listed under it gets a real mouse click.
    pub fn click(&mut self, x: f64, y: f64) -> (String, bool) {
        if self.live.is_empty() {
            self.reread();
        }
        if self.win.frame.w <= 0.0 {
            return ("the app has no window open".into(), false);
        }
        let f = self.win.frame;
        let (sx, sy) = (f.x + x / self.scale, f.y + y / self.scale);
        if !f.contains(sx, sy) {
            return ("that point is outside the app's window; nothing was clicked".into(), false);
        }
        let under = self.live.iter().filter(|i| i.role != "text" && i.rect.contains(x, y))
            .min_by(|a, b| (a.rect.w * a.rect.h).partial_cmp(&(b.rect.w * b.rect.h)).unwrap()).cloned();
        if let Some(hit) = under {
            if hit.secure {
                self.log("click", json!({"x": x, "y": y, "refused": hit.label}));
                return (format!("Refused: that point is on \"{}\", a password field. The person types passwords themselves.", hit.label), false);
            }
            if gates::needs_person(&hit.label) {
                let at = self.b.screen_center(&hit);
                if let Some(why) = self.ask_or_refuse(&format!("Press \u{201C}{}\u{201D}", clip(&hit.label, 40)), at, &hit.label) {
                    self.log("click", json!({"x": x, "y": y, "refused": hit.label}));
                    return (why, false);
                }
            }
            if !self.raw_click {
                if hit.role == "field" {
                    let was = self.had_keyboard();
                    let got = self.give_keyboard(&hit, was.as_ref(), true);
                    self.log("click", json!({"x": x, "y": y, "label": hit.label, "how": "focus", "ok": got.is_ok()}));
                    return match got {
                        Ok(()) => (format!("put the cursor in \"{}\"", hit.label), true),
                        Err(place) => (format!("\"{}\" did not take the keyboard, which is still in {place}", hit.label), false),
                    };
                }
                if self.b.press(&hit).is_ok() {
                    self.log("click", json!({"x": x, "y": y, "label": hit.label, "how": "press", "ok": true}));
                    return (format!("clicked \"{}\"", hit.label), true);
                }
            }
        }
        // A real mouse click goes to whatever window is at that point: only when it is this app's, and in front.
        let pid = self.pid();
        if !self.b.front(pid) || self.b.point_owner(sx, sy) != Some(pid) {
            self.log("click", json!({"x": x, "y": y, "refused": "not this app's window at that point"}));
            return (format!("Not done: at that point another window covers {}, or it is not in front. Nothing was clicked.", self.app_name()), false);
        }
        self.b.mouse_click(sx, sy);
        self.log("click", json!({"x": x, "y": y, "how": "mouse"}));
        (format!("sent a mouse click to the point ({}, {}), where nothing is listed; check the window below", x as i64, y as i64), true)
    }

    // ---- full use of the PC (vd.swift 07ab7be, Colin 18 Dec: "the people that need it the most will need that"):
    // the app's own menus, moving and sizing windows, the mouse, opening things, the volume. The same rules hold:
    // spend, send, delete, quit and close wait for the person's yes; password fields are never touched; a real
    // mouse event goes only onto this app's own window, in front.

    /// {"menu": "Zoom In"} or {"menu": "View > Zoom In"}: any command in the app's menus, or in its open right-click
    /// menu. Modern apps (Chrome, Office's ribbon) have no menu bar: their "More" button opens one that this finds.
    pub fn menu(&mut self, asked: &str) -> (String, bool) {
        let want = gates::menu_want(asked);
        if want.is_empty() {
            return ("menu needs a command's name or path, like \"View > Zoom In\"".into(), false);
        }
        let pid = self.pid();
        let found = self.b.menu_find(pid, &want);
        let Some(cmd) = found.hit else {
            self.b.close_menus(pid);
            self.log("menu", json!({"asked": asked, "found": false}));
            let app = self.app_name();
            if !found.has_menus {
                return (format!("{app} has no menu bar and no open menu. Try its shortcut (key), or press its menu button (often \"More options\" or \"Settings and more\") and then use menu"), false);
            }
            let near = if found.near.is_empty() { String::new() } else { format!(". Close ones: {}", found.near.join("; ")) };
            return (format!("no menu command \"{asked}\" in {app}{near}"), false);
        };
        let label = cmd.path.join(" > ");
        if gates::needs_person(&label) || gates::closes(&label) {
            if let Some(why) = self.ask_or_refuse(&format!("Choose \u{201C}{}\u{201D}", clip(&label, 50)), None, &label) {
                self.b.close_menus(pid);
                self.log("menu", json!({"label": label, "refused": true}));
                return (why, false);
            }
        }
        let ok = self.b.menu_choose(pid, &cmd);
        if !ok {
            self.b.close_menus(pid);
        }
        self.log("menu", json!({"label": label, "ok": ok, "greyed": cmd.greyed}));
        self.live.clear();
        if ok {
            (format!("chose {label}"), true)
        } else {
            (format!("could not choose {label}{}", if cmd.greyed { ": it is greyed out right now" } else { "" }), false)
        }
    }

    /// {"window": "left" | "right" | "fill" | "center" | "next display" | "full screen" | "exit full screen" |
    /// "minimize"}: moves the app's window. Fill is Windows' maximize; full screen is the app's own (F11).
    pub fn window(&mut self, how: &str) -> (String, bool) {
        let Some(place) = Place::parse(how) else {
            return ("window takes left, right, fill, center, next display, full screen, exit full screen or minimize".into(), false);
        };
        let pid = self.pid();
        let Some(w) = self.window_now() else { return (format!("{} has no window open", self.app_name()), false) };
        self.live.clear();
        let r = match place {
            Place::FullScreen | Place::ExitFullScreen => {
                let on = place == Place::FullScreen;
                if self.b.is_full_screen(pid) == Some(on) {
                    return (format!("the window is {} full screen already", if on { "in" } else { "out of" }), true);
                }
                // There is no full screen for every app on Windows. F11 is browsers', File Explorer's and VLC's;
                // elsewhere it does something else (a chart sheet in Excel, the next field in Word). It goes through
                // the key step, so only to this app, in front.
                if !F11_APPS.contains(&self.exe_stem(pid).as_str()) {
                    return (format!("{} has no full screen that Wilco knows of; try window fill (it fills the screen) or its View menu", self.app_name()), false);
                }
                let (r, ok) = self.key("f11");
                if !ok {
                    return (r, false);
                }
                std::thread::sleep(Duration::from_millis(300));
                return match self.b.is_full_screen(pid) {
                    Some(now) if now == on => (format!("{} full screen", if on { "made the window" } else { "left" }), true),
                    Some(_) => (format!("pressed F11, but {} did not {} full screen: it may not have one", self.app_name(), if on { "go" } else { "leave" }), false),
                    None => ("pressed F11 (full screen in most apps); look to check".into(), true),
                };
            }
            Place::Minimize => {
                let ok = self.b.minimize(pid);
                (if ok { "minimized the window".into() } else { format!("could not minimize {}", self.app_name()) }, ok)
            }
            Place::Fill => {
                let ok = self.b.maximize(pid);
                (if ok { "the window fills the screen".into() } else { format!("{} did not let its window fill the screen", self.app_name()) }, ok)
            }
            _ => {
                let areas = self.b.displays();
                let to = match placement(w.frame, &areas, place) {
                    Ok(r) => r,
                    Err(why) => return (why, false),
                };
                let was_max = place == Place::NextDisplay && self.b.is_maximized(pid);
                let mut ok = self.b.set_frame(pid, to);
                if ok && was_max {
                    ok = self.b.maximize(pid);
                }
                let h = how.to_lowercase();
                (if ok { format!("moved the window ({h})") } else { format!("{} did not let its window move (an app run as administrator cannot be moved)", self.app_name()) }, ok)
            }
        };
        self.log("window", json!({"how": format!("{place:?}"), "ok": r.1})); // never what else the AI wrote there
        r
    }

    /// Where a right-click, double-click or drag goes: [x, y] in picture pixels, or a label or id from the list.
    /// The screen point and what is there, or why not. A password field is never the spot.
    fn point_of(&mut self, v: &Value) -> Result<(f64, f64, String), String> {
        if self.live.is_empty() {
            self.reread();
        }
        if self.win.frame.w <= 0.0 {
            return Err("the app has no window open".into());
        }
        let num = |v: Option<&Value>| -> Option<f64> {
            match v? {
                Value::Number(n) => n.as_f64(),
                Value::String(s) => s.trim().parse().ok(),
                _ => None,
            }
        };
        if let Value::Array(a) = v {
            let (Some(x), Some(y), 2) = (num(a.first()), num(a.get(1)), a.len()) else { return Err("a point is [x, y] in picture pixels".into()) };
            let f = self.win.frame;
            let (sx, sy) = (f.x + x / self.scale, f.y + y / self.scale);
            if !f.contains(sx, sy) {
                return Err("that point is outside the app's window".into());
            }
            let hit = self.live.iter().filter(|i| i.rect.contains(x, y))
                .min_by(|a, b| (a.rect.w * a.rect.h).partial_cmp(&(b.rect.w * b.rect.h)).unwrap()).cloned();
            if hit.as_ref().is_some_and(|h| h.secure) {
                return Err("Refused: that point is on a password field.".into());
            }
            return Ok((sx, sy, hit.map(|h| h.label).filter(|l| !l.is_empty()).unwrap_or_else(|| format!("({}, {})", x as i64, y as i64))));
        }
        let item = self.find(v)?;
        if item.secure {
            return Err(format!("Refused: \"{}\" is a password field.", item.label));
        }
        let Some([x, y]) = self.b.screen_center(&item) else { return Err(format!("\"{}\" is not on the screen", item.label)) };
        Ok((x, y, item.label))
    }

    /// A real mouse event lands on whatever window is on top at that point: the app is brought to the front and the
    /// point checked to be its own window first.
    fn front_at(&mut self, points: &[(f64, f64)]) -> bool {
        let pid = self.pid();
        self.b.front(pid) && points.iter().all(|&(x, y)| self.b.point_owner(x, y) == Some(pid))
    }

    /// {"right_click": "Clip 1" | [x, y]}: opens the right-click menu and lists its commands; choose one with menu.
    pub fn right_click(&mut self, v: &Value) -> (String, bool) {
        let (x, y, label) = match self.point_of(v) {
            Ok(p) => p,
            Err(why) => return (why, false),
        };
        if !self.front_at(&[(x, y)]) {
            self.log("right_click", json!({"on": label, "refused": "not this app's window at that point"}));
            return (format!("Not done: another window covers {} at that spot, or it is not in front. Nothing was clicked.", self.app_name()), false);
        }
        self.b.mouse(x, y, true, 1);
        std::thread::sleep(Duration::from_millis(300));
        self.live.clear();
        let pid = self.pid();
        self.log("right_click", json!({"on": label}));
        match self.b.open_menu(pid) {
            Some(items) if !items.is_empty() => (format!("right-clicked {label}; its menu has: {}. Choose one with a menu step, or key escape to close it.", items.into_iter().take(40).collect::<Vec<_>>().join(" | ")), true),
            _ => (format!("right-clicked {label} (no menu showed; look to see what happened)"), true),
        }
    }

    /// {"double_click": "report.pdf" | [x, y]}: opens a file, selects a word, edits a clip.
    pub fn double_click(&mut self, v: &Value) -> (String, bool) {
        let (x, y, label) = match self.point_of(v) {
            Ok(p) => p,
            Err(why) => return (why, false),
        };
        if gates::needs_person(&label) {
            if let Some(why) = self.ask_or_refuse(&format!("Double-click \u{201C}{}\u{201D}", clip(&label, 40)), Some([x, y]), &label) {
                return (why, false);
            }
        }
        if !self.front_at(&[(x, y)]) {
            self.log("double_click", json!({"on": label, "refused": "not this app's window at that point"}));
            return (format!("Not done: another window covers {} at that spot, or it is not in front. Nothing was clicked.", self.app_name()), false);
        }
        self.b.mouse(x, y, false, 2);
        self.log("double_click", json!({"on": label}));
        self.live.clear();
        (format!("double-clicked {label}"), true)
    }

    /// {"drag": [x1, y1, x2, y2]} in picture pixels: a real mouse drag inside the window, for what has no menu command
    /// (a file, a slider, a selection). Both ends must be this app's own window; dropping on Delete or Send asks.
    pub fn drag(&mut self, x1: f64, y1: f64, x2: f64, y2: f64) -> (String, bool) {
        let mut ends = vec![];
        for (pt, name) in [((x1, y1), "start"), ((x2, y2), "drop")] {
            match self.point_of(&json!([pt.0, pt.1])) {
                Ok(p) => ends.push(p),
                Err(why) if why.starts_with("Refused") => return (format!("Refused: the {name} point is on a password field."), false),
                Err(_) => return ("a drag must start and end inside the window; nothing was dragged".into(), false),
            }
        }
        let drop = ends[1].2.clone();
        if gates::needs_person(&drop) {
            if let Some(why) = self.ask_or_refuse(&format!("Drop onto \u{201C}{}\u{201D}", clip(&drop, 40)), Some([ends[1].0, ends[1].1]), &drop) {
                return (why, false);
            }
        }
        if !self.front_at(&[(ends[0].0, ends[0].1), (ends[1].0, ends[1].1)]) {
            self.log("drag", json!({"from": [x1, y1], "to": [x2, y2], "refused": "not this app's window"}));
            return (format!("Not done: another window covers {} at one end of the drag, or it is not in front. Nothing was dragged.", self.app_name()), false);
        }
        self.b.drag((ends[0].0, ends[0].1), (ends[1].0, ends[1].1));
        self.log("drag", json!({"from": [x1, y1], "to": [x2, y2]}));
        self.live.clear();
        (format!("dragged from ({}, {}) to ({}, {})", x1 as i64, y1 as i64, x2 as i64, y2 as i64), true)
    }

    /// {"text": "00:15:15:00"} with no field: typed key by key wherever the keyboard is (a timecode box, a value just
    /// clicked, a dialog), only in this app, in front, and never into a password field or one that cannot be read.
    pub fn type_here(&mut self, text: &str, focus_wait_ms: Option<u64>) -> (String, bool) {
        if let Some(why) = typed_keys_refusal(text) {
            return (why, false);
        }
        let pid = self.pid();
        if !self.b.front(pid) {
            return (format!("Not done: {} is not the window in front, and typing goes to the window in front. Nothing was typed.", self.app_name()), false);
        }
        match self.b.focused(pid) {
            Some(f) if !f.password => {}
            Some(_) => {
                self.log("type", json!({"where": "focused", "refused": "password"}));
                return ("Refused: the box with the keyboard is a password field. The person types passwords themselves.".into(), false);
            }
            None => {
                self.log("type", json!({"where": "focused", "refused": "focus unreadable"}));
                return (format!("Not done: what has the keyboard in {} cannot be read, so nothing was typed. Click or press the box first, or use type with its label.", self.app_name()), false);
            }
        }
        if let Some(cut) = self.type_keys(text) {
            return (cut, false);
        }
        let mut info = json!({"where": "focused", "chars": text.chars().count()});
        if let Some(w) = focus_wait_ms {
            info["focus_wait_ms"] = json!(w);
        }
        self.log("type", info);
        (format!("typed {} characters where the keyboard is", text.chars().count()), true)
    }

    /// {"open": "bbc.co.uk" | "~\\Documents\\notes.txt" | "Google Chrome"}: a website (in the browser in use when it is
    /// one, else the usual browser), a file or folder (in its usual app), or an app. Nothing that runs a program.
    pub fn open(&mut self, what: &str) -> (String, bool) {
        let home = std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME")).unwrap_or_default();
        let env = |n: &str| std::env::var(n).ok();
        let r = match gates::open_target(what, &home, &env) {
            gates::OpenTarget::Refused(why) => (format!("Refused: {why}."), false),
            gates::OpenTarget::App(name) => match self.use_app(&name) {
                Some(why) => (why, false),
                None => (format!("opened {}", self.app_name()), true),
            },
            gates::OpenTarget::Path(p) => {
                if !std::path::Path::new(&p).exists() {
                    (format!("no file or folder at {p}"), false)
                } else if self.b.shell_open(&p) {
                    (format!("opened {p}"), true)
                } else {
                    (format!("could not open {p}"), false)
                }
            }
            gates::OpenTarget::Web(url) => self.open_web(&url),
        };
        self.log("open", json!({"what": what, "ok": r.1}));
        self.live.clear();
        r
    }

    /// The app's program file without its folder or ".exe", lower case ("chrome").
    fn exe_stem(&mut self, pid: u32) -> String {
        let exe = if pid > 0 { self.b.identity(pid).0 } else { String::new() };
        let stem = exe.rsplit(['\\', '/']).next().unwrap_or("").to_lowercase();
        stem.trim_end_matches(".exe").to_string()
    }

    fn open_web(&mut self, url: &str) -> (String, bool) {
        let pid = self.pid();
        if !self.shared.is_empty() && BROWSERS.contains(&self.exe_stem(pid).as_str()) {
            // In the browser window in use, by its own keys: the system's way would hand it to whichever window the
            // browser picks. Every key goes through the key step's rules (this app, in front).
            let (r, ok) = self.key("ctrl+t");
            if !ok {
                return (r, false);
            }
            std::thread::sleep(Duration::from_millis(350));
            match self.b.focused(pid) {
                Some(f) if f.text_box && !f.password => {}
                _ => return ("opened a new tab, but could not reach its address bar".into(), false),
            }
            if let Some(cut) = self.type_keys(url) {
                return (cut, false);
            }
            std::thread::sleep(Duration::from_millis(60));
            let (r, ok) = self.key("return");
            return if ok { (format!("opened {url} in a new tab"), true) } else { (r, false) };
        }
        if self.b.shell_open(url) {
            (format!("opened {url} in the usual browser"), true)
        } else {
            (format!("could not open {url}"), false)
        }
    }

    /// {"volume": "up" | "down" | "mute" | "unmute" | 0-100}
    pub fn volume(&mut self, v: &str) -> (String, bool) {
        let Some(vol) = Vol::parse(v) else { return ("volume takes up, down, mute, unmute or a number 0-100".into(), false) };
        let now = self.b.volume(vol);
        self.log("volume", json!({"to": v, "ok": now.is_some()}));
        match now {
            Some(n) => (format!("volume {} (now {n}%)", v.to_lowercase()), true),
            None => ("could not change the volume".into(), false),
        }
    }

    /// Steps run strictly in the order given, one after another, and stop at the first one that fails.
    /// {"press": ["1", "2", "Multiply"]} is the same as three press steps.
    pub fn run(&mut self, given: &[Value]) -> (String, bool) {
        let mut steps: Vec<Value> = vec![];
        for st in given {
            match st.get("press") {
                Some(Value::Array(many)) => steps.extend(many.iter().map(|p| json!({"press": p}))),
                _ => steps.push(st.clone()),
            }
        }
        let mut lines = vec![];
        let mut good = true;
        let mut is_async = false; // key presses and clicks are delivered after we return; pressing a button is not
        let num = |v: Option<&Value>| -> Option<f64> {
            match v? {
                Value::Number(n) => n.as_f64(),
                Value::String(s) => s.trim().parse().ok(),
                _ => None,
            }
        };
        self.live.clear(); // time has passed since the agent last saw the window: read it afresh
        // A shortcut that opens a box (ctrl+f, ctrl+l, ctrl+k...) moves the keyboard a moment later. Text typed before
        // the box has it loses its first letters (vd.swift 72c87b5, 19 Dec: Chrome's Find got "ic" for "garlic"). So
        // text right after such a key waits until the keyboard has moved, at most 600 ms. A wait step keeps it armed.
        let mut focus_before: Option<String> = None;
        let mut await_focus = false;
        for (i, st) in steps.iter().take(60).enumerate() {
            if self.sig.stopped_since(self.began) {
                lines.push(format!("{}. Not done: the person said stop. Do nothing more; reply with just: Stopped.", i + 1));
                good = false;
                break;
            }
            let mut pause = self.step_pause;
            let mut armed = false;
            let r: (String, bool) = if let Some(p) = st.get("press") {
                self.press(p)
            } else if let Some(t) = st.get("type") {
                let text = st.get("text").and_then(Value::as_str).unwrap_or("").to_string();
                self.type_into(t, &text)
            } else if let Some(t) = st.get("text").and_then(Value::as_str) {
                pause = pause.max(Duration::from_millis(40));
                is_async = true;
                let waited = if await_focus { Some(self.wait_for_focus_move(focus_before.as_deref())) } else { None };
                self.type_here(t, waited)
            } else if let Some(v) = st.get("right_click") {
                self.right_click(v)
            } else if let Some(v) = st.get("double_click") {
                pause = pause.max(Duration::from_millis(150));
                is_async = true;
                self.double_click(v)
            } else if let Some(k) = st.get("key").and_then(Value::as_str) {
                pause = pause.max(Duration::from_millis(40));
                is_async = true;
                let moves = gates::parse_key(k).map(|(canon, _)| gates::moves_focus(&canon)).unwrap_or(false);
                let pid = self.pid();
                // Windows reads the focus of the window in front only: bring the app forward first, so "before" is
                // this app's own box (key() refuses anyway when it will not come forward).
                let before = if moves && self.b.front(pid) { self.b.focused(pid).map(|f| f.id) } else { None };
                let r = self.key(k);
                if r.1 && moves {
                    focus_before = before;
                    armed = true;
                }
                r
            } else if let Some(Value::Array(c)) = st.get("click") {
                match (c.len(), num(c.first()), num(c.get(1))) {
                    (2, Some(x), Some(y)) => {
                        pause = pause.max(Duration::from_millis(40));
                        is_async = true;
                        self.click(x, y)
                    }
                    _ => (format!("step {} is not one of {STEP_KINDS}", i + 1), false),
                }
            } else if let Some(d) = st.get("scroll").and_then(Value::as_str) {
                pause = pause.max(Duration::from_millis(60));
                is_async = true;
                self.scroll(d)
            } else if let Some(o) = st.get("open").and_then(Value::as_str) {
                pause = pause.max(Duration::from_millis(400));
                is_async = true;
                self.open(o)
            } else if let Some(v) = st.get("volume") {
                self.volume(&match v {
                    Value::String(s) => s.clone(),
                    other => other.to_string(),
                })
            } else if let Some(m) = st.get("menu").and_then(Value::as_str) {
                pause = pause.max(Duration::from_millis(150));
                self.menu(m)
            } else if let Some(w) = st.get("window").and_then(Value::as_str) {
                pause = pause.max(Duration::from_millis(150));
                self.window(w)
            } else if let Some(Value::Array(d)) = st.get("drag") {
                match (d.len(), num(d.first()), num(d.get(1)), num(d.get(2)), num(d.get(3))) {
                    (4, Some(x1), Some(y1), Some(x2), Some(y2)) => {
                        pause = pause.max(Duration::from_millis(150));
                        is_async = true;
                        self.drag(x1, y1, x2, y2)
                    }
                    _ => ("drag is [x1, y1, x2, y2] in picture pixels".into(), false),
                }
            } else if let Some(w) = num(st.get("wait")) {
                let until = Instant::now() + Duration::from_millis(w.clamp(0.0, 3000.0) as u64);
                while Instant::now() < until && !self.sig.stopped_since(self.began) {
                    std::thread::sleep((until - Instant::now()).min(Duration::from_millis(50)));
                }
                pause = Duration::ZERO;
                ("waited".into(), true)
            } else {
                (format!("step {} is not one of {STEP_KINDS}", i + 1), false)
            };
            lines.push(format!("{}. {}", i + 1, r.0));
            if !r.1 {
                good = false;
                lines.push("Stopped here; the steps after this one were NOT done.".into());
                break;
            }
            if st.get("wait").is_none() {
                await_focus = armed;
            }
            std::thread::sleep(pause);
        }
        self.settle(is_async);
        (lines.join("\n"), good)
    }

    /// After a shortcut that moves the keyboard: wait until this app's focused element is not the one it was before
    /// the key (any readable focus, when that one could not be read), then 30 ms more; at most 600 ms. Returns the
    /// milliseconds waited, for the log.
    fn wait_for_focus_move(&mut self, before: Option<&str>) -> u64 {
        let start = Instant::now();
        let pid = self.pid();
        for _ in 0..40 {
            if let Some(now) = self.b.focused(pid) {
                if before.is_none() || before != Some(now.id.as_str()) {
                    std::thread::sleep(Duration::from_millis(30));
                    return start.elapsed().as_millis() as u64;
                }
            }
            std::thread::sleep(Duration::from_millis(15));
        }
        start.elapsed().as_millis() as u64
    }

    /// Wait until the window reads the same twice in a row (at most about half a second).
    fn settle(&mut self, is_async: bool) {
        if !self.fixed_settle.is_zero() {
            std::thread::sleep(self.fixed_settle);
            return;
        }
        if is_async {
            std::thread::sleep(Duration::from_millis(90));
        }
        let sig = |s: &mut Self| {
            s.reread();
            s.live.iter().map(|i| format!("{}|{}", i.sig(), i.value.clone().unwrap_or_default())).collect::<Vec<_>>().join("\n")
        };
        let mut last = sig(self);
        for _ in 0..8 {
            std::thread::sleep(Duration::from_millis(45));
            let now = sig(self);
            if now == last {
                return;
            }
            last = now;
        }
    }
}

#[cfg(test)]
pub mod fake {
    //! A pretend app for the tests: a window of elements, and a record of everything done to it.
    use super::*;

    #[derive(Clone, Debug)]
    pub struct El {
        pub role: &'static str,
        pub label: String,
        pub value: Option<String>,
        pub rect: Rect,
        pub secure: bool,
        pub takes_value: bool,
        /// How it answers when it is asked to take the keyboard.
        pub takes_focus: Takes,
        /// Something a person writes in at length (a letter).
        pub document: bool,
    }

    #[derive(Clone, Copy, Debug, PartialEq)]
    pub enum Takes {
        Asked,
        /// Only when it is clicked.
        Clicked,
        Never,
        /// It opens this other box, which gets the keyboard.
        Opens(usize),
        /// It takes it, and gives it back to this one at the next key.
        GivesBack(usize),
    }

    #[derive(Default)]
    pub struct Fake {
        pub apps: Vec<(u32, String, String, String)>, // pid, name, exe, class
        pub installed: Vec<String>,
        pub els: Vec<El>,
        pub done: Vec<String>,
        pub in_front: bool,
        pub focus: Option<Focused>,
        pub launched: Vec<String>,
        pub dead: Vec<u32>,
        /// The app's menus: each command's path and whether it is greyed out.
        pub menus: Vec<(Vec<String>, bool)>,
        /// An open right-click menu's commands.
        pub popup: Option<Vec<String>>,
        /// Other apps' windows on top, as (screen rect, pid).
        pub others: Vec<(Rect, u32)>,
        pub full: Option<bool>,
        pub maxed: bool,
        /// Where the keyboard goes after the next key (a shortcut that opens a box), as (the focus, after how many
        /// focused() reads it shows there).
        pub focus_after_key: Option<(Focused, u32)>,
        pending_focus: Option<(Focused, u32)>,
        /// The person says stop after this many letters of the next text; `on_stop` is what hear.py does then.
        pub stop_after: Option<usize>,
        pub on_stop: Option<Box<dyn FnOnce()>>,
    }

    pub fn el(role: &'static str, label: &str, x: f64, y: f64) -> El {
        El { role, label: label.into(), value: if role == "field" { Some(String::new()) } else { None },
             rect: Rect { x, y, w: 80.0, h: 30.0 }, secure: false, takes_value: true, takes_focus: Takes::Asked, document: false }
    }

    impl Fake {
        /// The keyboard goes to this element.
        pub fn give(&mut self, i: usize) {
            let e = &self.els[i];
            self.focus = Some(Focused { label: e.label.clone(), text_box: e.role == "field", password: e.secure, document: e.document, id: format!("el{i}"), ..Default::default() });
        }
        fn item(&self, i: usize) -> Item {
            let e = &self.els[i];
            Item { n: i + 1, el: i as u64, role: if e.secure { "password field".into() } else { e.role.into() }, label: e.label.clone(), value: if e.secure { None } else { e.value.clone() }, rect: e.rect, secure: e.secure }
        }
    }

    impl Backend for Fake {
        fn running(&mut self, name: &str) -> Option<AppInfo> {
            let n = name.to_lowercase();
            self.apps.iter().filter(|a| !self.dead.contains(&a.0))
                .find(|a| a.1.to_lowercase() == n || a.2.to_lowercase().trim_end_matches(".exe") == n)
                .map(|a| AppInfo { pid: a.0, name: a.1.clone() })
        }
        fn alive(&mut self, pid: u32) -> bool {
            self.apps.iter().any(|a| a.0 == pid) && !self.dead.contains(&pid)
        }
        fn identity(&mut self, pid: u32) -> (String, String) {
            self.apps.iter().find(|a| a.0 == pid).map(|a| (a.2.clone(), a.3.clone())).unwrap_or_default()
        }
        fn installed(&mut self, name: &str) -> bool {
            self.installed.iter().any(|i| i.eq_ignore_ascii_case(name))
        }
        fn launch(&mut self, name: &str) -> bool {
            self.launched.push(name.into());
            false
        }
        fn prepare(&mut self, _pid: u32) {}
        fn window(&mut self, _pid: u32) -> Option<Win> {
            Some(Win { frame: Rect { x: 100.0, y: 100.0, w: 800.0, h: 600.0 }, title: "Test".into() })
        }
        fn walk(&mut self, _pid: u32, _w: &Win, _s: f64, _l: usize) -> (Vec<Item>, bool) {
            ((0..self.els.len()).map(|i| self.item(i)).collect(), false)
        }
        fn reread(&mut self, item: &Item, _w: &Win, _s: f64) -> Option<Item> {
            self.els.get(item.el as usize).map(|_| self.item(item.el as usize))
        }
        fn picture(&mut self, _pid: u32, _w: &Win, _x: u32, _y: u32) -> Option<Vec<u8>> {
            Some(vec![0xFF, 0xD8])
        }
        fn press(&mut self, item: &Item) -> Result<(), String> {
            self.done.push(format!("press {}", item.label));
            Ok(())
        }
        fn focus(&mut self, item: &Item) -> bool {
            // Like Windows, it says yes whether or not the keyboard moved.
            match self.els[item.el as usize].takes_focus {
                Takes::Asked | Takes::GivesBack(_) => self.give(item.el as usize),
                Takes::Opens(other) => self.give(other),
                Takes::Clicked | Takes::Never => {}
            }
            true
        }
        fn set_value(&mut self, item: &Item, text: &str) -> bool {
            let e = &mut self.els[item.el as usize];
            if e.takes_value {
                e.value = Some(text.into());
                self.done.push(format!("set {} = {text}", item.label));
            }
            e.takes_value
        }
        fn value(&mut self, item: &Item) -> Option<String> {
            self.els[item.el as usize].value.clone()
        }
        fn focused(&mut self, _pid: u32) -> Option<Focused> {
            if let Some((f, n)) = self.pending_focus.take() {
                if n == 0 { self.focus = Some(f) } else { self.pending_focus = Some((f, n - 1)) }
            }
            if self.in_front { self.focus.clone() } else { None }
        }
        fn has_keyboard(&mut self, item: &Item) -> bool {
            self.focus.as_ref().is_some_and(|f| f.id == format!("el{}", item.el))
        }
        fn is_document(&mut self, item: &Item) -> bool {
            self.els[item.el as usize].document
        }
        fn front(&mut self, _pid: u32) -> bool {
            self.in_front
        }
        fn send_key(&mut self, key: Key) {
            self.pending_focus = self.focus_after_key.take();
            self.done.push(format!("key {:?}", key.vk));
            let at = self.focus.as_ref().and_then(|f| f.id.strip_prefix("el")?.parse::<usize>().ok());
            if let Some(Takes::GivesBack(other)) = at.and_then(|i| self.els.get(i)).map(|e| e.takes_focus) {
                self.give(other);
            }
        }
        fn type_text(&mut self, text: &str, stop: &dyn Fn() -> bool) -> usize {
            if let Some(n) = self.stop_after.take() {
                (self.on_stop.take().unwrap())(); // the person says stop after that many letters
                assert!(stop());
                self.done.push(format!("typed {}", text.chars().take(n).collect::<String>()));
                return n;
            }
            self.done.push(format!("typed {text}"));
            // Everything was selected first (ctrl+A), so the text takes the place of what was there.
            let at = self.focus.as_ref().and_then(|f| f.id.strip_prefix("el")?.parse::<usize>().ok());
            if let Some(e) = at.and_then(|i| self.els.get_mut(i)) {
                e.value = Some(text.into());
            }
            text.chars().count()
        }
        fn scroll(&mut self, _pid: u32, up: bool) -> Option<f64> {
            Some(if up { 0.0 } else { 25.0 })
        }
        fn point_owner(&mut self, x: f64, y: f64) -> Option<u32> {
            Some(self.others.iter().find(|(r, _)| r.contains(x, y)).map(|o| o.1).unwrap_or(1))
        }
        fn mouse_click(&mut self, x: f64, y: f64) {
            self.done.push(format!("mouse {x} {y}"));
            // The test window is at (100, 100), at full size.
            if let Some(i) = self.els.iter().position(|e| e.rect.contains(x - 100.0, y - 100.0) && e.takes_focus != Takes::Never) {
                self.give(i);
            }
        }
        fn screen_center(&mut self, item: &Item) -> Option<[f64; 2]> {
            let (x, y) = item.rect.mid();
            Some([x, y])
        }
        fn keep_only(&mut self, _h: &HashSet<u64>) {}
        fn menu_find(&mut self, _pid: u32, want: &[String]) -> MenuFound {
            let mut f = MenuFound::default();
            let popup: Vec<(Vec<String>, bool)> = self.popup.iter().flatten().map(|t| (vec!["right-click menu".to_string(), t.clone()], false)).collect();
            for (i, (path, greyed)) in popup.iter().chain(self.menus.iter()).enumerate() {
                if f.offer(path, *greyed, i as u64, want) {
                    break;
                }
            }
            f
        }
        fn menu_choose(&mut self, _pid: u32, cmd: &MenuCmd) -> bool {
            if cmd.greyed {
                return false;
            }
            self.done.push(format!("menu {}", cmd.path.join(" > ")));
            true
        }
        fn close_menus(&mut self, _pid: u32) {
            self.popup = None;
        }
        fn open_menu(&mut self, _pid: u32) -> Option<Vec<String>> {
            self.popup.clone()
        }
        fn displays(&mut self) -> Vec<Rect> {
            vec![Rect { x: 0.0, y: 0.0, w: 1920.0, h: 1040.0 }, Rect { x: 1920.0, y: 0.0, w: 1280.0, h: 984.0 }]
        }
        fn set_frame(&mut self, _pid: u32, r: Rect) -> bool {
            self.done.push(format!("frame {} {} {} {}", r.x, r.y, r.w, r.h));
            true
        }
        fn maximize(&mut self, _pid: u32) -> bool {
            self.done.push("maximize".into());
            true
        }
        fn minimize(&mut self, _pid: u32) -> bool {
            self.done.push("minimize".into());
            true
        }
        fn is_maximized(&mut self, _pid: u32) -> bool {
            self.maxed
        }
        fn is_full_screen(&mut self, _pid: u32) -> Option<bool> {
            self.full
        }
        fn mouse(&mut self, x: f64, y: f64, right: bool, clicks: u32) {
            self.done.push(format!("{} {x} {y}", if right { "right".to_string() } else { format!("left x{clicks}") }));
            if right && self.popup.is_none() {
                self.popup = Some(vec!["Copy".into(), "Delete".into(), "Rename".into()]);
            }
        }
        fn drag(&mut self, from: (f64, f64), to: (f64, f64)) {
            self.done.push(format!("drag {} {} {} {}", from.0, from.1, to.0, to.1));
        }
        fn shell_open(&mut self, what: &str) -> bool {
            self.done.push(format!("open {what}"));
            true
        }
        fn volume(&mut self, v: Vol) -> Option<u32> {
            self.done.push(format!("volume {v:?}"));
            Some(40)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::fake::*;
    use super::*;
    use crate::signals::{answer_next, temp};

    fn session(tag: &str, overlay: &str) -> Session<Fake> {
        let mut f = Fake::default();
        f.apps = vec![(1, "Test".into(), "test.exe".into(), "TestWindow".into()),
                      (2, "Windows Terminal".into(), "WindowsTerminal.exe".into(), "CASCADIA_HOSTING_WINDOW_CLASS".into()),
                      (3, "Sneaky".into(), "cmd.exe".into(), "ConsoleWindowClass".into()),
                      (4, "Notepad".into(), "notepad.exe".into(), "Notepad".into())];
        f.els = vec![el("button", "Save", 600.0, 100.0), el("button", "Save", 600.0, 300.0), el("field", "Delivery note", 100.0, 300.0),
                     el("button", "Delete account", 30.0, 500.0), el("button", "Continue", 600.0, 500.0), el("field", "Password", 100.0, 200.0),
                     el("field", "Message", 100.0, 400.0)];
        f.els[5].secure = true;
        f.in_front = true;
        let sig = Signals::new(overlay, &temp(tag), None, 2.0, false);
        let mut s = Session::new(f, vec![Shared { name: "Test".into(), pid: Some(1), by_pid: true }], false, sig, None);
        s.step_pause = Duration::ZERO;
        s.fixed_settle = Duration::from_millis(1);
        s
    }

    /// A letter with a font size box above it, and the keyboard in the letter.
    fn letter(tag: &str, takes_focus: Takes, takes_value: bool) -> Session<Fake> {
        let mut s = session(tag, "");
        s.b.els = vec![el("field", "Letter", 100.0, 300.0), el("field", "Font size", 100.0, 100.0)];
        s.b.els[0].value = Some("Dear Sam".into());
        s.b.els[0].document = true;
        s.b.els[1].value = Some("12".into());
        s.b.els[1].takes_focus = takes_focus;
        s.b.els[1].takes_value = takes_value;
        s.b.give(0);
        s.look().unwrap();
        s
    }
    fn values(s: &Session<Fake>) -> (&str, &str) {
        (s.b.els[0].value.as_deref().unwrap(), s.b.els[1].value.as_deref().unwrap())
    }

    #[test]
    fn a_box_that_leaves_the_keyboard_in_the_letter_is_clicked_first() {
        // The Mac's TextEdit, 21 Dec 2026: "make it bigger" replaced the whole letter with an empty line.
        for (tag, takes_value) in [("clicked-set", true), ("clicked-keys", false)] {
            let mut s = letter(tag, Takes::Clicked, takes_value);
            let (r, ok) = s.run(&[json!({"type": "Font size", "text": "24"})]);
            assert!(ok && r.contains("typed 2 characters into \"Font size\""), "{r}");
            assert_eq!(values(&s), ("Dear Sam", "24"));
            assert_eq!(s.b.done[0], "mouse 212 215", "clicked on its text, near the left");
            assert_eq!(s.b.focus.as_ref().unwrap().label, "Font size", "so a Return that follows goes to the box");
        }
    }

    #[test]
    fn a_box_that_never_takes_the_keyboard_gets_nothing_typed() {
        for (tag, takes_value) in [("never-set", true), ("never-keys", false)] {
            let mut s = letter(tag, Takes::Never, takes_value);
            let (r, ok) = s.run(&[json!({"type": "Font size", "text": "24"}), json!({"key": "return"})]);
            assert!(!ok && r.contains("\"Font size\" did not take the keyboard, which is still in the document, so nothing was typed") && r.contains("NOT done"), "{r}");
            assert_eq!(values(&s), ("Dear Sam", "12"));
            assert_eq!(s.b.done, ["mouse 212 215"], "one click, and no key at all");
        }
    }

    #[test]
    fn a_box_covered_by_another_window_is_not_clicked() {
        let mut s = letter("covered", Takes::Clicked, true);
        s.b.others = vec![(Rect { x: 200.0, y: 200.0, w: 50.0, h: 50.0 }, 9)];
        let (r, ok) = s.run(&[json!({"type": "Font size", "text": "24"})]);
        assert!(!ok && r.contains("nothing was typed"), "{r}");
        assert!(s.b.done.is_empty(), "{:?}", s.b.done);
    }

    #[test]
    fn a_click_on_a_box_says_when_the_letter_kept_the_keyboard() {
        let mut s = letter("click-box", Takes::Clicked, true);
        let (r, ok) = s.run(&[json!({"click": [140, 115]})]);
        assert!(ok && r.contains("put the cursor in \"Font size\""), "{r}");
        assert_eq!(s.b.focus.as_ref().unwrap().label, "Font size");
        let mut s = letter("click-box-never", Takes::Never, true);
        let (r, ok) = s.run(&[json!({"click": [140, 115]}), json!({"text": "24"})]);
        assert!(!ok && r.contains("did not take the keyboard, which is still in the document") && r.contains("NOT done"), "{r}");
        assert_eq!(values(&s), ("Dear Sam", "12"));
    }

    /// Two boxes of one line, and the keyboard in the first.
    fn name_and_city(tag: &str, takes_focus: Takes, takes_value: bool) -> Session<Fake> {
        let mut s = session(tag, "");
        s.b.els = vec![el("field", "Name", 100.0, 100.0), el("field", "City", 100.0, 200.0)];
        s.b.els[0].value = Some("Ann".into());
        s.b.els[1].value = Some("Rome".into());
        s.b.els[1].takes_focus = takes_focus;
        s.b.els[1].takes_value = takes_value;
        s.b.give(0);
        s.look().unwrap();
        s
    }

    #[test]
    fn keys_never_go_to_another_box_that_kept_the_keyboard() {
        let city = json!({"type": "City", "text": "Paris"});
        let mut s = name_and_city("city-clicked", Takes::Clicked, false);
        let (r, ok) = s.run(&[city.clone()]);
        assert!(ok, "{r}");
        assert_eq!(values(&s), ("Ann", "Paris"));
        let mut s = name_and_city("city-never", Takes::Never, false);
        let (r, ok) = s.run(&[city.clone()]);
        assert!(!ok && r.contains("\"City\" did not take the keyboard, which is still in another box, so nothing was typed"), "{r}");
        assert_eq!(values(&s), ("Ann", "Rome"));
        // A box that takes the text itself needs no keyboard, so nothing is clicked for it.
        let mut s = name_and_city("city-set", Takes::Never, true);
        let (r, ok) = s.run(&[city]);
        assert!(ok, "{r}");
        assert_eq!((values(&s), s.b.done.as_slice()), (("Ann", "Paris"), ["set City = Paris".to_string()].as_slice()));
        // A click that did not move the cursor is not called one.
        let mut s = name_and_city("city-click", Takes::Never, false);
        let (r, ok) = s.run(&[json!({"click": [140, 215]}), json!({"text": "Paris"})]);
        assert!(!ok && r.contains("did not take the keyboard, which is still in another box") && r.contains("NOT done"), "{r}");
        assert_eq!(values(&s), ("Ann", "Rome"));
    }

    #[test]
    fn a_box_that_gives_the_keyboard_back_a_moment_later_gets_nothing_typed() {
        let mut s = letter("gives-back", Takes::GivesBack(0), false);
        let (r, ok) = s.run(&[json!({"type": "Font size", "text": "24"})]);
        assert!(!ok && r.contains("nothing was typed"), "{r}");
        assert_eq!(values(&s), ("Dear Sam", "12"));
        let mut s = name_and_city("gives-back-box", Takes::GivesBack(0), false);
        let (r, ok) = s.run(&[json!({"type": "City", "text": "Paris"})]);
        assert!(!ok && r.contains("nothing was typed"), "{r}");
        assert_eq!(values(&s), ("Ann", "Rome"));
    }

    #[test]
    fn a_box_whose_editor_has_its_name_is_typed_into() {
        // A combo box may keep its editor in a window of its own, with the same name, and only the editor takes keys.
        let mut s = name_and_city("editor", Takes::Never, false);
        s.b.focus = Some(Focused { label: "City".into(), text_box: true, id: "its editor".into(), ..Default::default() });
        s.run(&[json!({"type": "City", "text": "Paris"})]);
        assert!(s.b.done.contains(&"typed Paris".to_string()), "{:?}", s.b.done);
        assert!(!s.b.done.iter().any(|d| d.starts_with("mouse")), "{:?}", s.b.done);
    }

    #[test]
    fn a_box_that_opens_a_larger_one_still_gets_its_text() {
        // As a search box may: asked for the keyboard, it opens a panel with a box of its own.
        let mut s = name_and_city("opens", Takes::Opens(2), false);
        s.b.els.push(el("field", "Search everywhere", 100.0, 300.0));
        s.run(&[json!({"type": "City", "text": "Paris"})]);
        assert_eq!(values(&s), ("Ann", "Rome"));
        assert_eq!(s.b.els[2].value.as_deref(), Some("Paris"));
        assert!(!s.b.done.iter().any(|d| d.starts_with("mouse")), "{:?}", s.b.done);
    }

    #[test]
    fn typing_into_the_letter_itself_and_ordinary_boxes_is_as_before() {
        let mut s = letter("itself", Takes::Asked, true);
        let (r, ok) = s.run(&[json!({"type": "Font size", "text": "24"}), json!({"type": "Letter", "text": "Dear Ann"})]);
        assert!(ok, "{r}");
        assert_eq!(values(&s), ("Dear Ann", "24"));
        assert!(!s.b.done.iter().any(|d| d.starts_with("mouse")), "{:?}", s.b.done);
        // Not in front, what has the keyboard cannot be read: a value is still set, as it always was.
        let mut s = letter("behind", Takes::Never, true);
        s.b.in_front = false;
        let (r, ok) = s.run(&[json!({"type": "Font size", "text": "24"})]);
        assert!(ok, "{r}");
        assert_eq!(values(&s), ("Dear Sam", "24"));
        // In a browser the page and the bars take the keyboard when asked: no clicking there.
        let mut s = letter("browser", Takes::Never, true);
        s.b.apps[0].2 = "msedge.exe".into();
        let (r, ok) = s.run(&[json!({"type": "Font size", "text": "24"})]);
        assert!(ok, "{r}");
        assert!(!s.b.done.iter().any(|d| d.starts_with("mouse")), "{:?}", s.b.done);
    }

    #[test]
    fn two_labels_ask_for_an_id() {
        let mut s = session("ids", "");
        s.look().unwrap();
        let (r, ok) = s.run(&[json!({"press": "Save"})]);
        assert!(!ok && r.contains("2 elements are labelled \"Save\": e1, e2"), "{r}");
        let (r, ok) = s.run(&[json!({"press": "e2"})]);
        assert!(ok && r.contains("pressed \"Save\""), "{r}");
        let (r, ok) = s.run(&[json!({"press": "Continue [id e1]"})]);
        assert!(!ok && r.contains("e1 is \"Save\", not \"Continue\""), "{r}");
    }

    #[test]
    fn the_list_shows_ids_only_where_labels_repeat() {
        let mut s = session("list", "");
        let (text, jpeg) = s.look().unwrap();
        assert!(text.contains("button \"Save\" [id e1]") && text.contains("button \"Continue\" at"), "{text}");
        assert!(text.contains("password field \"Password\" at"), "{text}");
        assert!(jpeg.is_some());
    }

    #[test]
    fn delete_is_refused_with_no_one_to_ask() {
        let mut s = session("refuse", "");
        let (r, ok) = s.run(&[json!({"press": "Delete account"}), json!({"press": "Continue"})]);
        assert!(!ok && r.contains("Refused: \"Delete account\" can spend, send or delete"), "{r}");
        assert!(r.contains("NOT done"));
        assert!(s.b.done.is_empty(), "{:?}", s.b.done);
    }

    #[test]
    fn delete_waits_for_the_persons_yes() {
        let mut s = session("yes", "ov1");
        let h = answer_next(&s.sig, true);
        let (r, ok) = s.run(&[json!({"press": "Delete account"})]);
        assert_eq!(h.join().unwrap(), "Press \u{201C}Delete account\u{201D} in Test?");
        assert!(ok, "{r}");
        assert_eq!(s.b.done, vec!["press Delete account"]);
        let h = answer_next(&s.sig, false);
        let (r, ok) = s.run(&[json!({"press": "Delete account"})]);
        h.join().unwrap();
        assert!(!ok && r.contains("The person said no"), "{r}");
        assert_eq!(s.b.done.len(), 1);
    }

    #[test]
    fn stop_ends_the_steps() {
        let mut s = session("stop", "ov2");
        s.sig.press_stop("test");
        let (r, ok) = s.run(&[json!({"press": "Continue"})]);
        assert!(!ok && r.contains("the person said stop"), "{r}");
        assert!(s.b.done.is_empty());
        s.sig.clear_stop();
    }

    /// "Stop" as hear.py writes it, and right after it the next request, which takes the stop file away.
    fn said_stop(sig: &Signals) {
        std::fs::write(sig.mark.as_ref().unwrap(), "voice").unwrap();
        sig.press_stop("voice");
        sig.clear_stop();
    }

    #[test]
    fn stop_ends_typing_in_the_middle_also_when_a_new_request_came() {
        let mut s = session("stop-typing", "ov3");
        s.b.focus = Some(Focused { id: "el6".into(), text_box: true, ..Focused::default() });
        std::thread::sleep(Duration::from_millis(30));
        let sig = s.sig.clone();
        s.b.stop_after = Some(5);
        s.b.on_stop = Some(Box::new(move || said_stop(&sig)));
        let (r, ok) = s.run(&[json!({"text": "Dear Margaret"}), json!({"press": "Continue"})]);
        assert!(!ok && r.contains("typed 5 of 13 characters, then the person said stop"), "{r}");
        assert_eq!(s.b.done, vec!["typed Dear "]);
    }

    #[test]
    fn stop_ends_a_wait_and_the_steps_after_it() {
        let mut s = session("stop-wait", "ov4");
        std::thread::sleep(Duration::from_millis(30));
        let sig = s.sig.clone();
        let h = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(200));
            said_stop(&sig);
        });
        let t = Instant::now();
        let (r, ok) = s.run(&[json!({"wait": 3000}), json!({"press": "Continue"})]);
        h.join().unwrap();
        assert!(!ok && r.contains("2. Not done: the person said stop"), "{r}");
        assert!(t.elapsed() < Duration::from_millis(1500) && s.b.done.is_empty());
        s.began = SystemTime::now() + Duration::from_millis(1); // the next request is not stopped by it
        let (r, ok) = s.run(&[json!({"wait": 20}), json!({"press": "Continue"})]);
        assert!(ok, "{r}");
    }

    #[test]
    fn passwords_are_never_typed_or_clicked() {
        let mut s = session("pw", "");
        s.look().unwrap();
        let (r, ok) = s.run(&[json!({"type": "Password", "text": "hunter2"})]);
        assert!(!ok && r.contains("is a password field"), "{r}");
        let (r, ok) = s.click(140.0, 215.0);
        assert!(!ok && r.contains("a password field"), "{r}");
        assert!(s.b.done.is_empty());
    }

    #[test]
    fn typing_falls_back_to_keys_only_in_front_and_not_into_a_password() {
        let mut s = session("keys", "");
        s.b.els[2].takes_value = false;
        s.b.in_front = false;
        let (r, ok) = s.run(&[json!({"type": "Delivery note", "text": "by the door"})]);
        assert!(!ok && r.contains("needs Test in front"), "{r}");
        assert!(s.b.done.is_empty());
        s.b.in_front = true;
        let (r, _) = s.run(&[json!({"type": "Delivery note", "text": "by the door"})]);
        assert!(s.b.done.iter().any(|d| d == "typed by the door"), "{r} {:?}", s.b.done);
    }

    #[test]
    fn keys_only_to_this_app_in_front() {
        let mut s = session("front", "");
        s.b.in_front = false;
        let (r, ok) = s.run(&[json!({"key": "cmd+t"})]);
        assert!(!ok && r.contains("not the window in front"), "{r}");
        s.b.in_front = true;
        let (r, ok) = s.run(&[json!({"key": "cmd+t"}), json!({"key": "cmd+w"})]);
        assert!(!ok && r.contains("1. key ctrl+t") && r.contains("Refused: \"ctrl+w closes the window or tab\""), "{r}");
        assert_eq!(s.b.done.len(), 1, "{:?}", s.b.done);
    }

    #[test]
    fn any_key_but_closing_ones_wait_for_a_yes() {
        let mut s = session("anykey", "ov4");
        let (r, ok) = s.run(&[json!({"key": "ctrl+shift+t"}), json!({"key": "f5"}), json!({"key": "option+left"})]);
        assert!(ok, "{r}");
        let h = answer_next(&s.sig, true);
        let (r, ok) = s.run(&[json!({"key": "alt+f4"})]);
        assert_eq!(h.join().unwrap(), "Press alt+f4 (closes the window or quits the app) in Test?");
        assert!(ok, "{r}");
        let (r, ok) = s.run(&[json!({"key": "win+r"})]);
        assert!(!ok && r.contains("never presses the Windows key"), "{r}");
        assert_eq!(s.b.done.len(), 4, "{:?}", s.b.done);
    }

    #[test]
    fn the_delete_key_asks_outside_a_text_box() {
        let mut s = session("del", "");
        s.b.focus = Some(Focused { label: "report.pdf".into(), ..Default::default() });
        let (r, ok) = s.run(&[json!({"key": "del"})]);
        assert!(!ok && r.contains("Refused"), "{r}");
        s.b.focus = Some(Focused { label: "Notes".into(), text_box: true, ..Default::default() });
        let (r, ok) = s.run(&[json!({"key": "del"})]);
        assert!(ok, "{r}");
    }

    #[test]
    fn return_in_a_message_box_asks() {
        let mut s = session("ret", "");
        s.b.focus = Some(Focused { label: "Message".into(), text_box: true, ..Default::default() });
        let (r, ok) = s.run(&[json!({"key": "return"})]);
        assert!(!ok && r.contains("Refused: \"Message\""), "{r}");
        assert!(s.b.done.is_empty());
        s.b.focus = Some(Focused { label: "Address and search bar".into(), text_box: true, ..Default::default() });
        let (_, ok) = s.run(&[json!({"key": "return"})]);
        assert!(ok);
        // Focus that cannot be read asks too.
        s.b.focus = None;
        let (r, ok) = s.run(&[json!({"key": "return"})]);
        assert!(!ok && r.contains("Refused"), "{r}");
    }

    #[test]
    fn return_in_a_message_box_with_a_yes() {
        let mut s = session("retyes", "ov3");
        s.b.focus = Some(Focused { label: "Message".into(), text_box: true, ..Default::default() });
        let h = answer_next(&s.sig, true);
        let (r, ok) = s.run(&[json!({"key": "return"})]);
        assert_eq!(h.join().unwrap(), "Press Return in \u{201C}Message\u{201D}? It may send it in Test?");
        assert!(ok, "{r}");
    }

    #[test]
    fn text_after_a_shortcut_waits_for_the_box_it_opened() {
        let find = Focused { label: "Find on page".into(), text_box: true, id: "find".into(), ..Default::default() };
        // The keyboard moves to Find two reads after ctrl+f: the text waits for it, not the whole 600 ms.
        let mut s = session("fw1", "");
        s.b.focus = Some(Focused { label: "page".into(), id: "page".into(), ..Default::default() });
        s.b.focus_after_key = Some((find.clone(), 2));
        let t = Instant::now();
        let (r, ok) = s.run(&[json!({"key": "cmd+f"}), json!({"text": "garlic"})]);
        assert!(ok, "{r}");
        assert_eq!(s.b.focus.as_ref().unwrap().id, "find", "the text was typed after the keyboard moved");
        assert!(t.elapsed() < Duration::from_millis(450), "{:?}", t.elapsed());
        assert_eq!(s.b.done.last().unwrap(), "typed garlic");
        // A wait step in between keeps it armed.
        let mut s = session("fw2", "");
        s.b.focus = Some(Focused { label: "page".into(), id: "page".into(), ..Default::default() });
        s.b.focus_after_key = Some((find.clone(), 3));
        let (r, ok) = s.run(&[json!({"key": "ctrl+l"}), json!({"wait": 0}), json!({"text": "bbc.co.uk"})]);
        assert!(ok, "{r}");
        assert_eq!(s.b.focus.as_ref().unwrap().id, "find");
        // The keyboard never moves: it gives up after about 600 ms and types anyway, as on the Mac.
        let mut s = session("fw3", "");
        s.b.focus = Some(Focused { label: "page".into(), id: "page".into(), ..Default::default() });
        let t = Instant::now();
        let (r, ok) = s.run(&[json!({"key": "ctrl+k"}), json!({"text": "x"})]);
        assert!(ok, "{r}");
        assert!(t.elapsed() >= Duration::from_millis(590), "{:?}", t.elapsed());
        // Editing keys stay in the same box and do not wait.
        let mut s = session("fw4", "");
        s.b.focus = Some(Focused { label: "Notes".into(), text_box: true, id: "notes".into(), ..Default::default() });
        let t = Instant::now();
        let (r, ok) = s.run(&[json!({"key": "cmd+a"}), json!({"text": "new"}), json!({"key": "ctrl+v"}), json!({"text": "more"})]);
        assert!(ok, "{r}");
        assert!(t.elapsed() < Duration::from_millis(450), "{:?}", t.elapsed());
        // The wait is for the text step right after the key only.
        let mut s = session("fw5", "");
        s.b.focus = Some(Focused { label: "Notes".into(), text_box: true, id: "notes".into(), ..Default::default() });
        let t = Instant::now();
        let (r, ok) = s.run(&[json!({"key": "ctrl+f"}), json!({"key": "tab"}), json!({"text": "x"})]);
        assert!(ok, "{r}");
        assert!(t.elapsed() < Duration::from_millis(450), "{:?}", t.elapsed());
    }

    #[test]
    fn return_in_a_web_form_box_is_refused_with_no_one_to_ask() {
        let mut s = session("webret", "");
        s.b.focus = Some(Focused { label: "Name".into(), text_box: true, in_web_page: true, ..Default::default() });
        let (r, ok) = s.run(&[json!({"key": "return"})]);
        assert!(!ok && r.contains("Refused: \"Name\""), "{r}");
        assert!(s.b.done.is_empty(), "{:?}", s.b.done);
        // With a person to ask, the question reads as one sentence (vd.swift cba04d2).
        let mut s = session("webretyes", "ov5");
        s.b.focus = Some(Focused { label: "Name".into(), text_box: true, in_web_page: true, ..Default::default() });
        let h = answer_next(&s.sig, false);
        let (r, ok) = s.run(&[json!({"key": "return"})]);
        assert_eq!(h.join().unwrap(), "Press Return in \u{201C}Name\u{201D} to submit the form in Test?");
        assert!(!ok && r.contains("The person said no"), "{r}");
        assert!(s.b.done.is_empty(), "{:?}", s.b.done);
    }

    #[test]
    fn only_shared_apps() {
        let mut s = session("shared", "");
        let why = s.use_app("Notepad").unwrap();
        assert!(why.starts_with("Refused: the person has not shared \"Notepad\""), "{why}");
    }

    #[test]
    fn a_shared_window_is_never_swapped() {
        let mut s = session("swap", "");
        s.b.dead.push(1);
        s.b.apps.push((9, "Test".into(), "test.exe".into(), "TestWindow".into())); // another of the same name
        let why = s.use_app("Test").unwrap();
        assert!(why.contains("window the person shared has closed"), "{why}");
        assert!(s.b.launched.is_empty());
    }

    #[test]
    fn any_app_but_never_a_terminal() {
        let mut s = session("any", "");
        s.any_app = true;
        assert!(s.use_app("Notepad").is_none());
        assert_eq!(s.app_name(), "Notepad");
        for bad in ["Windows Terminal", "PowerShell", "cmd", "Sneaky", "1Password"] {
            let why = s.use_app(bad).unwrap();
            assert!(why.starts_with("Refused: Wilco never uses"), "{bad}: {why}");
        }
        assert_eq!(s.app_name(), "Notepad");
        let why = s.use_app("Nonsense App").unwrap();
        assert!(why.contains("There is no app called"), "{why}");
    }

    #[test]
    fn a_changed_element_is_not_used() {
        let mut s = session("changed", "");
        s.look().unwrap();
        s.b.els[4].label = "Place order".into();
        let (r, ok) = s.run(&[json!({"press": "e5"})]);
        assert!(!ok && r.contains("Element e5 changed"), "{r}");
        assert!(s.b.done.is_empty());
    }

    #[test]
    fn menus_by_name_and_path_and_closing_ones_ask() {
        let mut s = session("menu", "");
        let p = |v: &[&str]| v.iter().map(|x| x.to_string()).collect::<Vec<_>>();
        s.b.menus = vec![(p(&["&File", "E&xit"]), false), (p(&["&View", "&Zoom", "Zoom &In\tCtrl+Plus"]), false),
                         (p(&["&Edit", "Zoom In"]), false), (p(&["&Edit", "Paste"]), true)];
        let (r, ok) = s.run(&[json!({"menu": "View > Zoom In"})]);
        assert!(ok && r.contains("chose View > Zoom > Zoom In"), "{r}");
        let (r, ok) = s.run(&[json!({"menu": "Exit"})]);
        assert!(!ok && r.contains("Refused: \"File > Exit\""), "{r}");
        let (r, ok) = s.run(&[json!({"menu": "Paste"})]);
        assert!(!ok && r.contains("greyed out"), "{r}");
        let (r, ok) = s.run(&[json!({"menu": "Zoom"})]);
        assert!(!ok && r.contains("Close ones: View > Zoom > Zoom In"), "{r}");
        s.b.menus.clear();
        let (r, ok) = s.run(&[json!({"menu": "Bold"})]);
        assert!(!ok && r.contains("has no menu bar"), "{r}");
        assert_eq!(s.b.done, vec!["menu View > Zoom > Zoom In"]);
    }

    #[test]
    fn right_click_lists_its_menu_then_menu_chooses() {
        let mut s = session("rclick", "");
        s.look().unwrap();
        let (r, ok) = s.run(&[json!({"right_click": "Continue"})]);
        assert!(ok && r.contains("its menu has: Copy | Delete | Rename"), "{r}");
        let (r, ok) = s.run(&[json!({"menu": "Rename"})]);
        assert!(ok && r.contains("chose right-click menu > Rename"), "{r}");
        s.b.popup = Some(vec!["Delete".into()]);
        let (r, ok) = s.run(&[json!({"menu": "Delete"})]);
        assert!(!ok && r.contains("Refused"), "{r}");
        let (r, ok) = s.run(&[json!({"right_click": "Password"})]);
        assert!(!ok && r.contains("password field"), "{r}");
    }

    #[test]
    fn double_click_and_drag_stay_on_this_apps_window() {
        let mut s = session("dbl", "");
        s.look().unwrap();
        let (r, ok) = s.run(&[json!({"double_click": [400, 50]})]);
        assert!(ok && r.contains("double-clicked (400, 50)"), "{r}");
        let (r, ok) = s.run(&[json!({"double_click": "Delete account"})]);
        assert!(!ok && r.contains("Refused"), "{r}");
        let (r, ok) = s.run(&[json!({"drag": [400, 50, 420, 60]})]);
        assert!(ok && r.contains("dragged"), "{r}");
        // Another app's window over the drop point: nothing is dragged.
        s.b.others = vec![(Rect { x: 500.0, y: 140.0, w: 50.0, h: 50.0 }, 2)];
        let (r, ok) = s.run(&[json!({"drag": [400, 50, 420, 60]})]);
        assert!(!ok && r.contains("Nothing was dragged"), "{r}");
        let (r, ok) = s.run(&[json!({"drag": [400, 50, 120, 210]})]);
        assert!(!ok && r.contains("password field"), "{r}");
        let (r, ok) = s.run(&[json!({"drag": [400, 50, 5000, 60]})]);
        assert!(!ok && r.contains("inside the window"), "{r}");
        assert_eq!(s.b.done.iter().filter(|d| d.starts_with("drag") || d.starts_with("left")).count(), 2, "{:?}", s.b.done);
    }

    #[test]
    fn text_goes_only_where_the_keyboard_is_and_never_into_a_password() {
        let mut s = session("text", "");
        s.b.focus = Some(Focused { label: "Timecode".into(), text_box: true, ..Default::default() });
        let (r, ok) = s.run(&[json!({"text": "00:15:15:00"})]);
        assert!(ok, "{r}");
        s.b.focus = Some(Focused { label: "Password".into(), password: true, ..Default::default() });
        let (r, ok) = s.run(&[json!({"text": "hunter2"})]);
        assert!(!ok && r.contains("password field"), "{r}");
        s.b.focus = None;
        let (r, ok) = s.run(&[json!({"text": "x"})]);
        assert!(!ok && r.contains("cannot be read"), "{r}");
        s.b.focus = Some(Focused { label: "Message".into(), text_box: true, ..Default::default() });
        let (r, ok) = s.run(&[json!({"text": "hi\nthere"})]);
        assert!(!ok && r.contains("line break"), "{r}");
        let (r, ok) = s.run(&[json!({"text": "user\thunter2"})]);
        assert!(!ok && r.contains("tab"), "{r}");
        assert_eq!(s.b.done, vec!["typed 00:15:15:00"]);
    }

    #[test]
    fn windows_move_on_their_display() {
        let mut s = session("win", "");
        let (r, ok) = s.run(&[json!({"window": "left"}), json!({"window": "fill"}), json!({"window": "minimize"})]);
        assert!(ok, "{r}");
        assert_eq!(s.b.done, vec!["frame 0 0 960 1040", "maximize", "minimize"]);
        s.b.done.clear();
        s.b.maxed = true;
        let (r, ok) = s.run(&[json!({"window": "next display"})]);
        assert!(ok, "{r}");
        assert!(s.b.done[0].starts_with("frame 19") && s.b.done[1] == "maximize", "{:?}", s.b.done);
        s.b.full = Some(false);
        let (r, ok) = s.run(&[json!({"window": "full screen"})]);
        assert!(!ok && r.contains("no full screen that Wilco knows of"), "{r}");
        s.b.apps[0].2 = r"C:\Program Files\Mozilla Firefox\firefox.exe".into();
        s.b.done.clear();
        let (r, _) = s.run(&[json!({"window": "full screen"})]);
        assert!(s.b.done.first().is_some_and(|d| d.contains("122")), "{r} {:?}", s.b.done);
        s.b.full = Some(true);
        let (r, ok) = s.run(&[json!({"window": "full screen"})]);
        assert!(ok && r.contains("already"), "{r}");
        let (r, ok) = s.run(&[json!({"window": "sideways"})]);
        assert!(!ok && r.contains("window takes"), "{r}");
    }

    #[test]
    fn placement_on_two_displays() {
        let areas = [Rect { x: 0.0, y: 0.0, w: 1920.0, h: 1040.0 }, Rect { x: 1920.0, y: 0.0, w: 1280.0, h: 984.0 }];
        let f = Rect { x: 960.0, y: 520.0, w: 1200.0, h: 500.0 };
        assert_eq!(placement(f, &areas, Place::Right).unwrap(), Rect { x: 960.0, y: 0.0, w: 960.0, h: 1040.0 });
        assert_eq!(placement(f, &areas, Place::Center).unwrap(), Rect { x: 360.0, y: 270.0, w: 1200.0, h: 500.0 });
        let n = placement(f, &areas, Place::NextDisplay).unwrap();
        assert!(n.x >= 1920.0 && n.x + n.w <= 3200.0 && n.y + n.h <= 984.0 && n.w == 1200.0, "{n:?}");
        assert!(placement(f, &areas[..1], Place::NextDisplay).is_err());
        assert_eq!(Place::parse("exit full screen"), Some(Place::ExitFullScreen));
        assert_eq!(Place::parse("Full Screen"), Some(Place::FullScreen));
        assert_eq!(Place::parse("other monitor"), Some(Place::NextDisplay));
        assert_eq!(Place::parse("maximise"), Some(Place::Fill));
        assert_eq!(Vol::parse("55%"), Some(Vol::Set(55)));
        assert_eq!(Vol::parse("150"), Some(Vol::Set(100)));
        assert_eq!(Vol::parse("loud-ish"), None);
    }

    #[test]
    fn open_websites_files_and_apps_but_never_programs() {
        let mut s = session("open", "");
        let (r, ok) = s.run(&[json!({"open": "bbc.co.uk"})]);
        assert!(ok && r.contains("opened https://bbc.co.uk in the usual browser"), "{r}");
        let (r, ok) = s.run(&[json!({"open": r"C:\Users\x\Downloads\setup.exe"})]);
        assert!(!ok && r.contains("would run a program"), "{r}");
        let (r, ok) = s.run(&[json!({"open": "ms-settings:privacy"})]);
        assert!(!ok && r.contains("starts a program"), "{r}");
        let (r, ok) = s.run(&[json!({"open": "Windows Terminal"})]);
        assert!(!ok && r.contains("Refused"), "{r}");
        let here = std::env::current_dir().unwrap().join("Cargo.toml");
        let (r, ok) = s.run(&[json!({"open": here.to_string_lossy()})]);
        assert!(ok, "{r}");
        let (r, ok) = s.run(&[json!({"volume": "up"}), json!({"volume": 30})]);
        assert!(ok && r.contains("now 40%"), "{r}");
        assert_eq!(s.b.done.len(), 4, "{:?}", s.b.done);
    }

    #[test]
    fn a_browser_opens_a_website_in_a_new_tab_of_its_own_window() {
        let mut s = session("web", "");
        s.b.apps[0].2 = r"C:\Program Files\Google\Chrome\Application\chrome.exe".into();
        s.b.focus = Some(Focused { label: "Address and search bar".into(), text_box: true, ..Default::default() });
        let (r, ok) = s.run(&[json!({"open": "bbc.co.uk"})]);
        assert!(ok && r.contains("in a new tab"), "{r}");
        assert_eq!(s.b.done.len(), 3, "{:?}", s.b.done);
        assert!(s.b.done[1] == "typed https://bbc.co.uk", "{:?}", s.b.done);
    }

    #[test]
    fn a_raw_click_only_on_this_apps_window() {
        let mut s = session("click", "");
        s.look().unwrap();
        let (r, ok) = s.click(400.0, 50.0);
        assert!(ok && r.contains("sent a mouse click"), "{r}");
        s.b.in_front = false;
        let (r, ok) = s.click(400.0, 50.0);
        assert!(!ok && r.contains("Nothing was clicked"), "{r}");
        let (r, ok) = s.click(5000.0, 50.0);
        assert!(!ok && r.contains("outside the app's window"), "{r}");
    }

    #[test]
    fn a_click_on_a_risky_button_asks() {
        let mut s = session("riskyclick", "");
        s.look().unwrap();
        let (r, ok) = s.click(70.0, 515.0);
        assert!(!ok && r.contains("Refused: \"Delete account\""), "{r}");
    }
}
