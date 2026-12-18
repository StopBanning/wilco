//! The UI Automation backend: vd.swift's Accessibility code, for Windows.
//!
//! The walk follows vd.swift's `walk`: depth first in reading order, the window's own controls first and a web page
//! (a read-only Document) after them, at most 400 elements, skipping containers wholly outside the window. Each
//! container's children are fetched in one cross-process call (a cache request over the children).
//! A password field (IsPassword) is listed as "password field" and its value is never read.
#![allow(non_upper_case_globals)]

use super::apps;
use crate::gates::{Focused, Key};
use crate::session::{AppInfo, Backend, Item, Rect, Win};
use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};
use windows::core::{BSTR, PCWSTR};
use windows::Win32::Foundation::{HWND, RECT};
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED};
use windows::Win32::System::Variant::{VariantClear, VARIANT, VT_BOOL, VT_BSTR, VT_I4, VT_R8};
use windows::Win32::UI::Accessibility::*;
use windows::Win32::UI::WindowsAndMessaging::FindWindowExW;

/// A value read from a VARIANT, after the VARIANT is cleared.
enum Var {
    Str(String),
    Bool(bool),
    Int(i32),
    Num(f64),
    Nothing,
}

fn take(mut v: VARIANT) -> Var {
    unsafe {
        let inner = &v.Anonymous.Anonymous;
        let out = match inner.vt {
            VT_BSTR => Var::Str(inner.Anonymous.bstrVal.to_string()),
            VT_BOOL => Var::Bool(inner.Anonymous.boolVal.0 != 0),
            VT_I4 => Var::Int(inner.Anonymous.lVal),
            VT_R8 => Var::Num(inner.Anonymous.dblVal),
            _ => Var::Nothing,
        };
        let _ = VariantClear(&mut v);
        out
    }
}

fn cached(el: &IUIAutomationElement, p: UIA_PROPERTY_ID) -> Var {
    unsafe { el.GetCachedPropertyValue(p).map(take).unwrap_or(Var::Nothing) }
}

fn cached_bool(el: &IUIAutomationElement, p: UIA_PROPERTY_ID) -> bool {
    matches!(cached(el, p), Var::Bool(true))
}

fn bstr(r: windows::core::Result<BSTR>) -> String {
    r.map(|b| b.to_string()).unwrap_or_default()
}

/// Wraps a COM pointer to hand it to another thread. UI Automation runs in the multithreaded apartment here
/// (vd_main joins it before anything else), where an interface pointer may be used from any thread.
struct Mta<T>(T);
unsafe impl<T> Send for Mta<T> {}

const PROPS: &[UIA_PROPERTY_ID] = &[
    UIA_ControlTypePropertyId,
    UIA_NamePropertyId,
    UIA_BoundingRectanglePropertyId,
    UIA_IsPasswordPropertyId,
    UIA_IsOffscreenPropertyId,
    UIA_ClassNamePropertyId,
    UIA_AutomationIdPropertyId,
    UIA_HelpTextPropertyId,
    UIA_LocalizedControlTypePropertyId,
    UIA_AriaRolePropertyId,
    UIA_IsValuePatternAvailablePropertyId,
    UIA_ValueValuePropertyId,
    UIA_ValueIsReadOnlyPropertyId,
    UIA_IsTogglePatternAvailablePropertyId,
    UIA_ToggleToggleStatePropertyId,
    UIA_IsSelectionItemPatternAvailablePropertyId,
    UIA_SelectionItemIsSelectedPropertyId,
    UIA_IsRangeValuePatternAvailablePropertyId,
    UIA_RangeValueValuePropertyId,
    UIA_ProcessIdPropertyId,
];

/// Window controls that are the frame's, not the app's (vd.swift skips the close, minimise and zoom buttons).
const CAPTION_IDS: &[&str] = &["Minimize", "Maximize", "Restore", "Close", "SystemMenuBar", "TitleBar", "Minimize-Restore"];

pub struct Uia {
    auto: IUIAutomation,
    /// Each element with its children's properties.
    kids: IUIAutomationCacheRequest,
    /// One element's properties.
    one: IUIAutomationCacheRequest,
    handles: HashMap<u64, IUIAutomationElement>,
    next: u64,
}

impl Uia {
    pub fn new() -> windows::core::Result<Uia> {
        unsafe {
            let auto: IUIAutomation = CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER)?;
            let kids = auto.CreateCacheRequest()?;
            let one = auto.CreateCacheRequest()?;
            for p in PROPS {
                kids.AddProperty(*p)?;
                one.AddProperty(*p)?;
            }
            kids.SetTreeScope(TreeScope(TreeScope_Element.0 | TreeScope_Children.0))?;
            Ok(Uia { auto, kids, one, handles: HashMap::new(), next: 1 })
        }
    }

    fn keep(&mut self, el: IUIAutomationElement) -> u64 {
        let h = self.next;
        self.next += 1;
        self.handles.insert(h, el);
        h
    }

    fn el(&self, item: &Item) -> Option<IUIAutomationElement> {
        self.handles.get(&item.el).cloned()
    }

    /// vd.swift's short role names, from the control type. None: not something to list.
    fn role(el: &IUIAutomationElement) -> Option<&'static str> {
        let ct = unsafe { el.CachedControlType().ok()? };
        let editable = cached_bool(el, UIA_IsValuePatternAvailablePropertyId) && !cached_bool(el, UIA_ValueIsReadOnlyPropertyId);
        let class = bstr(unsafe { el.CachedClassName() });
        Some(match ct {
            UIA_ButtonControlTypeId if class == "ToggleSwitch" => "switch",
            UIA_ButtonControlTypeId => "button",
            UIA_EditControlTypeId => "field",
            UIA_ComboBoxControlTypeId if editable => "field",
            UIA_ComboBoxControlTypeId => "popup",
            UIA_DocumentControlTypeId if editable => "field",
            UIA_CheckBoxControlTypeId => "checkbox",
            UIA_RadioButtonControlTypeId => "radio",
            UIA_HyperlinkControlTypeId => "link",
            UIA_SplitButtonControlTypeId => "menu button",
            UIA_MenuItemControlTypeId => "menu item",
            UIA_TextControlTypeId => "text",
            UIA_SliderControlTypeId => "slider",
            UIA_TabItemControlTypeId => "tab",
            // Windows lists navigation and files as list and tree items (Settings' side bar, File Explorer).
            UIA_ListItemControlTypeId | UIA_TreeItemControlTypeId | UIA_DataItemControlTypeId => "item",
            _ => return None,
        })
    }

    fn is_caption(el: &IUIAutomationElement) -> bool {
        let ct = unsafe { el.CachedControlType().unwrap_or_default() };
        ct == UIA_TitleBarControlTypeId || CAPTION_IDS.contains(&bstr(unsafe { el.CachedAutomationId() }).as_str())
    }

    /// A web page: a Document nobody types into (Chromium, Edge, Firefox, Electron). Read after the window's controls.
    fn is_page(el: &IUIAutomationElement) -> bool {
        let ct = unsafe { el.CachedControlType().unwrap_or_default() };
        ct == UIA_DocumentControlTypeId && !(cached_bool(el, UIA_IsValuePatternAvailablePropertyId) && !cached_bool(el, UIA_ValueIsReadOnlyPropertyId))
    }

    fn screen_rect(el: &IUIAutomationElement) -> Option<Rect> {
        let r = unsafe { el.CachedBoundingRectangle().ok()? };
        Some(Rect { x: r.left as f64, y: r.top as f64, w: (r.right - r.left) as f64, h: (r.bottom - r.top) as f64 })
    }

    /// vd.swift's readItem.
    fn read_item(&mut self, el: &IUIAutomationElement, n: usize, win: &Win, scale: f64, reuse: Option<u64>) -> Option<Item> {
        let short = Self::role(el)?;
        let fr = Self::screen_rect(el)?;
        if fr.w <= 1.0 || fr.h <= 1.0 || !win.frame.intersects(&fr) || cached_bool(el, UIA_IsOffscreenPropertyId) {
            return None;
        }
        if Self::is_caption(el) {
            return None;
        }
        let secure = unsafe { el.CachedIsPassword().map(|b| b.as_bool()).unwrap_or(false) };
        let mut label = bstr(unsafe { el.CachedName() });
        // A password field's value is never read.
        let mut value: Option<String> = None;
        if !secure {
            value = match short {
                "checkbox" | "switch" if cached_bool(el, UIA_IsTogglePatternAvailablePropertyId) => match cached(el, UIA_ToggleToggleStatePropertyId) {
                    Var::Int(s) => Some(if s == 1 { "1" } else { "0" }.to_string()),
                    _ => None,
                },
                "radio" | "tab" | "item" if cached_bool(el, UIA_IsSelectionItemPatternAvailablePropertyId) => {
                    Some(if cached_bool(el, UIA_SelectionItemIsSelectedPropertyId) { "1" } else { "0" }.to_string())
                }
                "slider" if cached_bool(el, UIA_IsRangeValuePatternAvailablePropertyId) => match cached(el, UIA_RangeValueValuePropertyId) {
                    Var::Num(x) => Some(if x.fract() == 0.0 { format!("{}", x as i64) } else { format!("{x}") }),
                    _ => None,
                },
                _ if cached_bool(el, UIA_IsValuePatternAvailablePropertyId) => match cached(el, UIA_ValueValuePropertyId) {
                    Var::Str(s) => Some(s),
                    _ => None,
                },
                _ => None,
            };
        }
        if short == "text" && (label.is_empty() || Some(&label) == value.as_ref()) {
            label = value.take().unwrap_or(label);
        }
        if label.is_empty() {
            label = bstr(unsafe { el.CachedHelpText() });
        }
        if short == "text" && label.is_empty() {
            return None;
        }
        let r = Rect { x: (fr.x - win.frame.x) * scale, y: (fr.y - win.frame.y) * scale, w: fr.w * scale, h: fr.h * scale };
        let handle = match reuse {
            Some(h) => {
                self.handles.insert(h, el.clone());
                h
            }
            None => self.keep(el.clone()),
        };
        Some(Item {
            n,
            el: handle,
            role: if secure { "password field".into() } else { short.into() },
            label: label.chars().take(160).collect(),
            value,
            rect: r,
            secure,
        })
    }

    fn children(&self, el: &IUIAutomationElement) -> Vec<IUIAutomationElement> {
        unsafe {
            let Ok(full) = el.BuildUpdatedCache(&self.kids) else { return vec![] };
            let Ok(arr) = full.GetCachedChildren() else { return vec![] };
            let n = arr.Length().unwrap_or(0);
            (0..n).filter_map(|i| arr.GetElement(i).ok()).collect()
        }
    }

    fn root(&self, pid: u32) -> Option<(HWND, IUIAutomationElement)> {
        let w = apps::main_window(pid)?;
        let el = unsafe { self.auto.ElementFromHandleBuildCache(w.hwnd, &self.one).ok()? };
        Some((w.hwnd, el))
    }

    /// Chromium and Electron put their page in a child window of this class.
    fn render_widget(top: HWND) -> Option<HWND> {
        let class: Vec<u16> = "Chrome_RenderWidgetHostHWND\0".encode_utf16().collect();
        let h = unsafe { FindWindowExW(Some(top), None, PCWSTR(class.as_ptr()), PCWSTR::null()).ok()? };
        (!h.is_invalid()).then_some(h)
    }

    fn scrollers(&self, pid: u32) -> Vec<(f64, IUIAutomationElement)> {
        let Some((_, root)) = self.root(pid) else { return vec![] };
        unsafe {
            let mut v = VARIANT::default();
            (*v.Anonymous.Anonymous).vt = VT_BOOL;
            (*v.Anonymous.Anonymous).Anonymous.boolVal = windows::Win32::Foundation::VARIANT_TRUE;
            let Ok(cond) = self.auto.CreatePropertyCondition(UIA_ScrollVerticallyScrollablePropertyId, &v) else { return vec![] };
            let Ok(arr) = root.FindAllBuildCache(TreeScope_Subtree, &cond, &self.one) else { return vec![] };
            let n = arr.Length().unwrap_or(0);
            (0..n)
                .filter_map(|i| arr.GetElement(i).ok())
                .filter_map(|e| Self::screen_rect(&e).map(|r| (r.w * r.h, e)))
                .collect()
        }
    }
}

/// Runs a UI Automation call that may block (a Win32 button that opens a modal dialog does not return from Invoke
/// until the dialog closes). After `ms` the press counts as made: the app took it and is busy.
fn with_timeout<F: FnOnce() -> windows::core::Result<()> + Send + 'static>(ms: u64, f: F) -> Result<(), String> {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        }
        let _ = tx.send(f().map_err(|e| e.message().to_string()));
    });
    match rx.recv_timeout(Duration::from_millis(ms)) {
        Ok(r) => r,
        Err(_) => Ok(()),
    }
}

impl Backend for Uia {
    fn running(&mut self, name: &str) -> Option<AppInfo> {
        apps::running(name).map(|w| AppInfo { pid: w.pid, name: w.name })
    }

    fn alive(&mut self, pid: u32) -> bool {
        apps::alive(pid)
    }

    fn identity(&mut self, pid: u32) -> (String, String) {
        match apps::main_window(pid) {
            Some(w) => (w.exe, w.class),
            None => (apps::exe_of(pid), String::new()),
        }
    }

    fn installed(&mut self, name: &str) -> bool {
        apps::resolve(name).is_some()
    }

    fn launch(&mut self, name: &str) -> bool {
        apps::launch(name)
    }

    /// Chromium builds its page's description the first time a screen reader asks: ask, then wait up to 2 s for it.
    fn prepare(&mut self, pid: u32) {
        let Some(w) = apps::main_window(pid) else { return };
        let Some(page) = Self::render_widget(w.hwnd) else { return };
        let t0 = Instant::now();
        while t0.elapsed() < Duration::from_secs(2) {
            let ok = unsafe { self.auto.ElementFromHandleBuildCache(page, &self.one) }.map(|el| !self.children(&el).is_empty()).unwrap_or(false);
            if ok {
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
    }

    fn window(&mut self, pid: u32) -> Option<Win> {
        let w = apps::main_window(pid)?;
        let r = apps::frame(w.hwnd)?;
        Some(Win { frame: Rect { x: r.left as f64, y: r.top as f64, w: (r.right - r.left) as f64, h: (r.bottom - r.top) as f64 }, title: w.title })
    }

    fn walk(&mut self, pid: u32, win: &Win, scale: f64, limit: usize) -> (Vec<Item>, bool) {
        let Some((_, root)) = self.root(pid) else { return (vec![], false) };
        let mut out: Vec<Item> = vec![];
        let mut seen = 0usize;
        let mut cut = false;
        let mut pages: Vec<(IUIAutomationElement, usize)> = vec![];
        // An explicit stack in reading order instead of recursion (UI Automation trees can be deep).
        for page_pass in [false, true] {
            let mut stack: Vec<(IUIAutomationElement, usize)> = if page_pass { pages.drain(..).rev().collect() } else { vec![(root.clone(), 0)] };
            while let Some((el, depth)) = stack.pop() {
                if depth > 40 || seen > 6000 || out.len() >= limit {
                    cut = cut || depth <= 40;
                    if out.len() >= limit || seen > 6000 {
                        break;
                    }
                    continue;
                }
                if !page_pass && depth > 0 && Self::is_page(&el) {
                    pages.push((el, depth));
                    continue;
                }
                seen += 1;
                let n = out.len() + 1;
                if let Some(it) = self.read_item(&el, n, win, scale, None) {
                    out.push(it);
                }
                if Self::is_caption(&el) {
                    continue;
                }
                if depth > 1 && Self::role(&el).is_none() {
                    if let Some(fr) = Self::screen_rect(&el) {
                        if fr.w > 1.0 && fr.h > 1.0 && !win.frame.intersects(&fr) {
                            continue;
                        }
                    }
                }
                let kids = self.children(&el);
                for k in kids.into_iter().rev() {
                    stack.push((k, depth + 1));
                }
            }
        }
        (out, cut)
    }

    fn reread(&mut self, item: &Item, win: &Win, scale: f64) -> Option<Item> {
        let el = self.el(item)?;
        let fresh = unsafe { el.BuildUpdatedCache(&self.one).ok()? };
        self.read_item(&fresh, item.n, win, scale, Some(item.el))
    }

    fn picture(&mut self, pid: u32, win: &Win, w: u32, h: u32) -> Option<Vec<u8>> {
        let aw = apps::main_window(pid)?;
        let f = win.frame;
        let r = RECT { left: f.x as i32, top: f.y as i32, right: (f.x + f.w) as i32, bottom: (f.y + f.h) as i32 };
        super::picture::window_jpeg(aw.hwnd, r, w, h)
    }

    fn press(&mut self, item: &Item) -> Result<(), String> {
        let el = self.el(item).ok_or("gone")?;
        let menu = matches!(item.role.as_str(), "menu item" | "popup" | "menu button");
        unsafe {
            if let Ok(p) = el.GetCurrentPatternAs::<IUIAutomationInvokePattern>(UIA_InvokePatternId) {
                let p = Mta(p);
                return with_timeout(if menu { 350 } else { 3000 }, move || {
                    let p = p;
                    p.0.Invoke()
                });
            }
            if let Ok(p) = el.GetCurrentPatternAs::<IUIAutomationTogglePattern>(UIA_TogglePatternId) {
                return p.Toggle().map_err(|e| e.message().to_string());
            }
            if let Ok(p) = el.GetCurrentPatternAs::<IUIAutomationSelectionItemPattern>(UIA_SelectionItemPatternId) {
                return p.Select().map_err(|e| e.message().to_string());
            }
            if let Ok(p) = el.GetCurrentPatternAs::<IUIAutomationExpandCollapsePattern>(UIA_ExpandCollapsePatternId) {
                let collapsed = p.CurrentExpandCollapseState().map(|s| s == ExpandCollapseState_Collapsed).unwrap_or(true);
                let r = if collapsed { p.Expand() } else { p.Collapse() };
                return r.map_err(|e| e.message().to_string());
            }
            if let Ok(p) = el.GetCurrentPatternAs::<IUIAutomationLegacyIAccessiblePattern>(UIA_LegacyIAccessiblePatternId) {
                let p = Mta(p);
                return with_timeout(if menu { 350 } else { 3000 }, move || {
                    let p = p;
                    p.0.DoDefaultAction()
                });
            }
        }
        Err("no way to press it".into())
    }

    fn focus(&mut self, item: &Item) -> bool {
        self.el(item).map(|e| unsafe { e.SetFocus().is_ok() }).unwrap_or(false)
    }

    fn set_value(&mut self, item: &Item, text: &str) -> bool {
        if item.secure {
            return false;
        }
        let Some(el) = self.el(item) else { return false };
        unsafe {
            if el.CurrentIsPassword().map(|b| b.as_bool()).unwrap_or(true) {
                return false;
            }
            let Ok(p) = el.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId) else { return false };
            p.SetValue(&BSTR::from(text)).is_ok()
        }
    }

    fn value(&mut self, item: &Item) -> Option<String> {
        if item.secure {
            return None;
        }
        let el = self.el(item)?;
        unsafe {
            if el.CurrentIsPassword().map(|b| b.as_bool()).unwrap_or(true) {
                return None;
            }
            let p = el.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId).ok()?;
            p.CurrentValue().ok().map(|b| b.to_string())
        }
    }

    /// The focused element when it is this app's; None when it is another app's or cannot be read.
    fn focused(&mut self, pid: u32) -> Option<Focused> {
        let el = unsafe { self.auto.GetFocusedElementBuildCache(&self.one).ok()? };
        let owner = match cached(&el, UIA_ProcessIdPropertyId) {
            Var::Int(p) => p as u32,
            // Unreadable: None, which fails closed (Return asks first, typing key by key is refused).
            _ => return None,
        };
        if owner != pid {
            return None;
        }
        let ct = unsafe { el.CachedControlType().unwrap_or_default() };
        let editable = cached_bool(&el, UIA_IsValuePatternAvailablePropertyId) && !cached_bool(&el, UIA_ValueIsReadOnlyPropertyId);
        let text_box = ct == UIA_EditControlTypeId || (ct == UIA_DocumentControlTypeId && editable) || (ct == UIA_ComboBoxControlTypeId && editable);
        let aria = bstr(unsafe { el.CachedAriaRole() }).to_lowercase();
        let kind = bstr(unsafe { el.CachedLocalizedControlType() }).to_lowercase();
        let password = unsafe { el.CachedIsPassword().map(|b| b.as_bool()).unwrap_or(true) };
        Some(Focused {
            label: bstr(unsafe { el.CachedName() }),
            text_box,
            search_kind: aria == "searchbox" || kind.contains("search"),
            password,
        })
    }

    fn front(&mut self, pid: u32) -> bool {
        apps::front(pid)
    }

    fn send_key(&mut self, key: Key) {
        apps::send_key(key)
    }

    fn type_text(&mut self, text: &str) {
        apps::type_text(text)
    }

    fn scroll(&mut self, pid: u32, up: bool) -> Option<f64> {
        let mut list = self.scrollers(pid);
        list.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap_or(std::cmp::Ordering::Equal));
        let (_, el) = list.into_iter().next()?;
        unsafe {
            let p = el.GetCurrentPatternAs::<IUIAutomationScrollPattern>(UIA_ScrollPatternId).ok()?;
            let amount = if up { ScrollAmount_LargeDecrement } else { ScrollAmount_LargeIncrement };
            p.Scroll(ScrollAmount_NoAmount, amount).ok()?;
            std::thread::sleep(Duration::from_millis(120));
            p.CurrentVerticalScrollPercent().ok().filter(|x| *x >= 0.0)
        }
    }

    fn point_owner(&mut self, x: f64, y: f64) -> Option<u32> {
        apps::point_owner(x, y)
    }

    fn mouse_click(&mut self, x: f64, y: f64) {
        apps::mouse_click(x, y)
    }

    fn screen_center(&mut self, item: &Item) -> Option<[f64; 2]> {
        let el = self.el(item)?;
        let r = unsafe { el.CurrentBoundingRectangle().ok()? };
        Some([(r.left + r.right) as f64 / 2.0, (r.top + r.bottom) as f64 / 2.0])
    }

    fn keep_only(&mut self, handles: &HashSet<u64>) {
        self.handles.retain(|h, _| handles.contains(h));
    }
}
