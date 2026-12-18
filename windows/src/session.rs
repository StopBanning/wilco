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
use std::time::{Duration, Instant};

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
    /// Brings the app's window to the front if it is not, and says whether it is in front now.
    fn front(&mut self, pid: u32) -> bool;
    fn send_key(&mut self, key: Key);
    fn type_text(&mut self, text: &str);
    /// Scrolls the biggest scrolling area by its own scroll bar; the new position (0..100), or None with no bar.
    fn scroll(&mut self, pid: u32, up: bool) -> Option<f64>;
    /// The process whose window is at this screen point.
    fn point_owner(&mut self, x: f64, y: f64) -> Option<u32>;
    fn mouse_click(&mut self, x: f64, y: f64);
    /// The middle of the element on the screen, for the pill's pointer.
    fn screen_center(&mut self, item: &Item) -> Option<[f64; 2]>;
    /// Handles no longer needed can be let go.
    fn keep_only(&mut self, handles: &HashSet<u64>);
}

pub const WALK_LIMIT: usize = 400;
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
            b, shared, current: 0, items: vec![], live: vec![], scale: 1.0, win: Win::default(), any_app, sig, log_path,
            prepared: HashSet::new(),
            step_pause: Duration::from_millis(ms("VD_STEP_MS", 12.0) as u64),
            fixed_settle: Duration::from_millis(ms("VD_SETTLE_MS", 0.0) as u64),
            raw_click: std::env::var("VD_RAW_CLICK").is_ok(),
        }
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
        self.b.focus(&item);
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
            let pid = self.pid();
            if !self.b.front(pid) {
                self.log("type", json!({"element": n, "label": item.label, "ok": false, "how": "keys", "refused": "not in front"}));
                return (format!("the field \"{}\" did not take the text, and typing it key by key needs {} in front, which it is not. Nothing was typed", item.label, self.app_name()), false);
            }
            self.b.focus(&item);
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
            self.b.type_text(text);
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
        let Some((k, key)) = gates::key(name) else {
            self.log("key", json!({"key": name, "refused": "not offered"}));
            return (format!("Refused: the key \"{name}\" is not offered. Offered: {}.", gates::offered_keys()), false);
        };
        let pid = self.pid();
        // Windows sends keys to the window in front, whatever it is: never press one unless it is this app's.
        if !self.b.front(pid) {
            self.log("key", json!({"key": k, "refused": "not in front"}));
            return (format!("Not done: {} is not the window in front, and a key goes to the window in front. Nothing was pressed. Tell the person.", self.app_name()), false);
        }
        if ["return", "enter", "space"].contains(&k.as_str()) {
            // Read what the key lands on: unreadable focus asks too (fails closed).
            let f = self.b.focused(pid);
            let (q, label) = match &f {
                Some(f) => (gates::key_question(&k, f), f.label.clone()),
                None => (Some(format!("Press {}", if k == "space" { "Space" } else { "Return" })), String::new()),
            };
            if let Some(q) = q {
                if let Some(why) = self.ask_or_refuse(&q, None, &label) {
                    self.log("key", json!({"key": name, "refused": label}));
                    return (why, false);
                }
                // The yes took time: the person may have moved on. The key still goes only to this app.
                if !self.b.front(pid) {
                    return (format!("Not done: {} is no longer the window in front. Nothing was pressed.", self.app_name()), false);
                }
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
            self.log("scroll", json!({"dir": dir, "how": "bar", "to": p / 100.0}));
            return (format!("scrolled {dir} (now {}% of the way down)", p.round() as i64), true);
        }
        let r = self.key(if up { "pageup" } else { "pagedown" });
        self.log("scroll", json!({"dir": dir, "how": "page key"}));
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
                    let ok = self.b.focus(&hit);
                    self.log("click", json!({"x": x, "y": y, "label": hit.label, "how": "focus", "ok": ok}));
                    return (format!("put the cursor in \"{}\"", hit.label), true);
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
        for (i, st) in steps.iter().take(60).enumerate() {
            if self.sig.stopped() {
                lines.push(format!("{}. Not done: the person said stop. Do nothing more; reply with just: Stopped.", i + 1));
                good = false;
                break;
            }
            let mut pause = self.step_pause;
            let r: (String, bool) = if let Some(p) = st.get("press") {
                self.press(p)
            } else if let Some(t) = st.get("type") {
                let text = st.get("text").and_then(Value::as_str).unwrap_or("").to_string();
                self.type_into(t, &text)
            } else if let Some(k) = st.get("key").and_then(Value::as_str) {
                pause = pause.max(Duration::from_millis(40));
                is_async = true;
                self.key(k)
            } else if let Some(Value::Array(c)) = st.get("click") {
                match (c.len(), num(c.first()), num(c.get(1))) {
                    (2, Some(x), Some(y)) => {
                        pause = pause.max(Duration::from_millis(40));
                        is_async = true;
                        self.click(x, y)
                    }
                    _ => (format!("step {} is not one of press, type, key, click, scroll, wait", i + 1), false),
                }
            } else if let Some(d) = st.get("scroll").and_then(Value::as_str) {
                pause = pause.max(Duration::from_millis(60));
                is_async = true;
                self.scroll(d)
            } else if let Some(w) = num(st.get("wait")) {
                std::thread::sleep(Duration::from_millis(w.clamp(0.0, 3000.0) as u64));
                pause = Duration::ZERO;
                ("waited".into(), true)
            } else {
                (format!("step {} is not one of press, type, key, click, scroll, wait", i + 1), false)
            };
            lines.push(format!("{}. {}", i + 1, r.0));
            if !r.1 {
                good = false;
                lines.push("Stopped here; the steps after this one were NOT done.".into());
                break;
            }
            std::thread::sleep(pause);
        }
        self.settle(is_async);
        (lines.join("\n"), good)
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
    }

    pub fn el(role: &'static str, label: &str, x: f64, y: f64) -> El {
        El { role, label: label.into(), value: if role == "field" { Some(String::new()) } else { None },
             rect: Rect { x, y, w: 80.0, h: 30.0 }, secure: false, takes_value: true }
    }

    impl Fake {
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
            self.focus = Some(Focused { label: item.label.clone(), text_box: item.role == "field", search_kind: false, password: item.secure });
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
            if self.in_front { self.focus.clone() } else { None }
        }
        fn front(&mut self, _pid: u32) -> bool {
            self.in_front
        }
        fn send_key(&mut self, key: Key) {
            self.done.push(format!("key {:?}", key.vk));
        }
        fn type_text(&mut self, text: &str) {
            self.done.push(format!("typed {text}"));
        }
        fn scroll(&mut self, _pid: u32, up: bool) -> Option<f64> {
            Some(if up { 0.0 } else { 25.0 })
        }
        fn point_owner(&mut self, _x: f64, _y: f64) -> Option<u32> {
            Some(1)
        }
        fn mouse_click(&mut self, x: f64, y: f64) {
            self.done.push(format!("mouse {x} {y}"));
        }
        fn screen_center(&mut self, item: &Item) -> Option<[f64; 2]> {
            let (x, y) = item.rect.mid();
            Some([x, y])
        }
        fn keep_only(&mut self, _h: &HashSet<u64>) {}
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
        assert!(!ok && r.contains("1. key cmd+t") && r.contains("Refused: the key \"cmd+w\" is not offered"), "{r}");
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
