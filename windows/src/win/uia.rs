//! The UI Automation backend: vd.swift's Accessibility code, for Windows.
//!
//! The walk follows vd.swift's `walk`: depth first in reading order, the window's own controls first and a web page
//! (a read-only Document) after them, at most 400 elements, skipping containers wholly outside the window. Each
//! container's children are fetched in one cross-process call (a cache request over the children).
//! A password field (IsPassword) is listed as "password field" and its value is never read.
#![allow(non_upper_case_globals)]

use super::apps;
use crate::gates::{Focused, Key};
use crate::gates::menu_norm;
use crate::session::{AppInfo, Backend, Item, MenuCmd, MenuFound, Rect, Vol, Win};
use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};
use windows::core::{BSTR, PCWSTR, PWSTR};
use windows::Win32::Foundation::{HWND, LPARAM, RECT, WPARAM};
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED};
use windows::Win32::System::Variant::{VariantClear, VARIANT, VT_BOOL, VT_BSTR, VT_I4, VT_R8};
use windows::Win32::UI::Accessibility::*;
use windows::Win32::UI::HiDpi::GetDpiForWindow;
use windows::Win32::UI::Input::KeyboardAndMouse::IsWindowEnabled;
use windows::Win32::UI::WindowsAndMessaging::{
    FindWindowExW, GetForegroundWindow, GetMenu, GetMenuItemCount, GetMenuItemInfoW, GetWindowLongW, PostMessageW,
    SendMessageTimeoutW, ES_MULTILINE, GWL_STYLE, HMENU, MENUITEMINFOW, MFS_DISABLED, MFT_OWNERDRAW, MFT_SEPARATOR,
    MIIM_FTYPE, MIIM_ID, MIIM_STATE, MIIM_STRING, MIIM_SUBMENU, SMTO_ABORTIFHUNG, WM_CANCELMODE, WM_COMMAND,
    WM_INITMENUPOPUP,
};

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

/// The element's UI Automation runtime id as text ("42.1234.4.17"), to tell one element from another; empty when it
/// cannot be read.
fn runtime_id(el: &IUIAutomationElement) -> String {
    unsafe {
        let Ok(sa) = el.GetRuntimeId() else { return String::new() };
        if sa.is_null() {
            return String::new();
        }
        let a = &*sa;
        let n = if a.cDims == 1 { a.rgsabound[0].cElements as usize } else { 0 };
        let ids = if n > 0 && !a.pvData.is_null() { std::slice::from_raw_parts(a.pvData as *const i32, n).to_vec() } else { vec![] };
        let _ = windows::Win32::System::Ole::SafeArrayDestroy(sa);
        ids.iter().map(|i| i.to_string()).collect::<Vec<_>>().join(".")
    }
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

/// UI Automation's names for what draws web pages: Chromium (Edge, Chrome, Electron apps), Firefox and the old Internet
/// Explorer.
const WEB: &[&str] = &["Chrome", "Gecko", "InternetExplorer"];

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
    /// Where each command the last menu_find offered lives.
    menu_refs: HashMap<u64, MenuRef>,
    /// Menus menu_find opened to read them (an app-drawn menu bar's), to shut again.
    expanded: Vec<IUIAutomationElement>,
}

/// A menu command found by menu_find.
enum MenuRef {
    /// In a classic Win32 menu bar: chosen by sending its command to the window, so nothing opens on the screen.
    /// `menu` is the menu it is in, `pos` its place there, `index` that menu's place in the one above it.
    Win32 { hwnd: HWND, menu: HMENU, pos: u32, id: u32, index: u32 },
    Uia(IUIAutomationElement),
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
            // The focused element's ARIA properties (multiline=true on a web page's many-line box).
            one.AddProperty(UIA_AriaPropertiesPropertyId)?;
            kids.SetTreeScope(TreeScope(TreeScope_Element.0 | TreeScope_Children.0))?;
            Ok(Uia { auto, kids, one, handles: HashMap::new(), next: 1, menu_refs: HashMap::new(), expanded: vec![] })
        }
    }

    /// True when the element sits inside a web page's content (below a browser's Document element), not in the
    /// browser's own bars (Find, the address bar). vd.swift's insideWebPage, which looks for an AXWebArea above it.
    fn inside_web_page(&self, el: &IUIAutomationElement, pid: u32) -> bool {
        let Ok(walker) = (unsafe { self.auto.ControlViewWalker() }) else { return false };
        let mut cur = el.clone();
        for _ in 0..40 {
            let Ok(parent) = (unsafe { walker.GetParentElementBuildCache(&cur, &self.one) }) else { return false };
            match cached(&parent, UIA_ProcessIdPropertyId) {
                Var::Int(p) if p as u32 == pid => {}
                _ => return false, // the desktop, or another program's element: no web page above it
            }
            if unsafe { parent.CachedControlType().unwrap_or_default() } == UIA_DocumentControlTypeId {
                return true;
            }
            cur = parent;
        }
        false
    }

    /// Something a person writes in at length: a Document, what lies inside one (Word's pages may be boxes inside its
    /// document), or an Edit of many lines. A web page is a Document too, told by what draws it.
    fn writing(el: &IUIAutomationElement, ct: UIA_CONTROLTYPE_ID, in_document: bool) -> bool {
        (ct == UIA_DocumentControlTypeId || in_document || (ct == UIA_EditControlTypeId && Self::many_lines(el)))
            && !WEB.contains(&bstr(unsafe { el.CurrentFrameworkId() }).as_str())
    }

    /// Whether an Edit holds many lines. Many apps' letters are Edits, not Documents: a Windows Forms letter is one
    /// (seen on a real desktop, 21 Dec 2026). A box that is a window of its own says so in its style. Others (WPF, Qt)
    /// are told by their height: three lines of ordinary text or more.
    fn many_lines(el: &IUIAutomationElement) -> bool {
        unsafe {
            let own = el.CurrentNativeWindowHandle().unwrap_or_default();
            if !own.is_invalid() && GetWindowLongW(own, GWL_STYLE) & ES_MULTILINE != 0 {
                return true;
            }
            let dpi = match GetDpiForWindow(GetForegroundWindow()) {
                0 => 96, // no window in front
                d => d,
            };
            el.CurrentBoundingRectangle().is_ok_and(|r| (r.bottom - r.top) as f64 >= 60.0 * dpi as f64 / 96.0)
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

// ---- menus (vd.swift 07ab7be): an open right-click or popup menu, a classic menu bar, an app-drawn menu bar.
impl Uia {
    fn int_cond(&self, prop: UIA_PROPERTY_ID, value: i32) -> Option<IUIAutomationCondition> {
        unsafe {
            let mut v = VARIANT::default();
            (*v.Anonymous.Anonymous).vt = VT_I4;
            (*v.Anonymous.Anonymous).Anonymous.lVal = value;
            self.auto.CreatePropertyCondition(prop, &v).ok()
        }
    }

    fn keep_menu(&mut self, r: MenuRef) -> u64 {
        let h = self.next;
        self.next += 1;
        self.menu_refs.insert(h, r);
        h
    }

    fn name(el: &IUIAutomationElement) -> String {
        bstr(unsafe { el.CachedName() })
    }

    fn enabled(el: &IUIAutomationElement) -> bool {
        unsafe { el.CurrentIsEnabled().map(|b| b.as_bool()).unwrap_or(true) }
    }

    /// The app's open menus: a right-click menu, a popup from a menu button, the menu a menu bar opened. Win32 and
    /// Chromium menus are windows of their own; XAML ones are popups, also their own windows. In the app's main
    /// window only its direct children are searched (a web page's whole tree would be slow).
    fn open_menus(&self, pid: u32) -> Vec<IUIAutomationElement> {
        let (Some(by_pid), Some(menu)) = (self.int_cond(UIA_ProcessIdPropertyId, pid as i32), self.int_cond(UIA_ControlTypePropertyId, UIA_MenuControlTypeId.0)) else { return vec![] };
        let main = apps::main_window(pid).map(|w| w.hwnd);
        let mut out = vec![];
        unsafe {
            let Ok(root) = self.auto.GetRootElement() else { return vec![] };
            let Ok(tops) = root.FindAllBuildCache(TreeScope_Children, &by_pid, &self.one) else { return vec![] };
            for i in 0..tops.Length().unwrap_or(0) {
                let Ok(top) = tops.GetElement(i) else { continue };
                let is_main = top.CurrentNativeWindowHandle().ok().is_some_and(|h| Some(HWND(h.0 as _)) == main);
                let scope = if is_main { TreeScope(TreeScope_Element.0 | TreeScope_Children.0) } else { TreeScope_Subtree };
                let Ok(found) = top.FindAllBuildCache(scope, &menu, &self.one) else { continue };
                for j in 0..found.Length().unwrap_or(0) {
                    if let Ok(m) = found.GetElement(j) {
                        out.push(m);
                    }
                }
            }
        }
        out
    }

    /// A menu's commands, shown ones only.
    fn menu_items(&self, menu: &IUIAutomationElement) -> Vec<IUIAutomationElement> {
        let Some(cond) = self.int_cond(UIA_ControlTypePropertyId, UIA_MenuItemControlTypeId.0) else { return vec![] };
        unsafe {
            let Ok(arr) = menu.FindAllBuildCache(TreeScope_Descendants, &cond, &self.one) else { return vec![] };
            (0..arr.Length().unwrap_or(0))
                .filter_map(|i| arr.GetElement(i).ok())
                .filter(|e| !cached_bool(e, UIA_IsOffscreenPropertyId) && !Self::name(e).trim().is_empty())
                .collect()
        }
    }

    /// A classic menu bar (GetMenu), read item by item without opening it. Commands only, not the menus that hold
    /// them; separators and pictures are skipped. True when the command asked for is found.
    #[allow(clippy::too_many_arguments)]
    fn win32_menu(&mut self, hwnd: HWND, menu: HMENU, index: u32, path: &mut Vec<String>, depth: usize, want: &[String], found: &mut MenuFound) -> bool {
        if depth > 5 {
            return false;
        }
        let n = unsafe { GetMenuItemCount(Some(menu)) };
        for pos in 0..n.max(0) as u32 {
            let mut buf = [0u16; 260];
            let mut mi = MENUITEMINFOW {
                cbSize: std::mem::size_of::<MENUITEMINFOW>() as u32,
                fMask: MIIM_STRING | MIIM_ID | MIIM_SUBMENU | MIIM_STATE | MIIM_FTYPE,
                dwTypeData: PWSTR(buf.as_mut_ptr()),
                cch: buf.len() as u32 - 1,
                ..Default::default()
            };
            if unsafe { GetMenuItemInfoW(menu, pos, true, &mut mi) }.is_err() {
                continue;
            }
            if mi.fType.0 & (MFT_SEPARATOR.0 | MFT_OWNERDRAW.0) != 0 || mi.cch == 0 {
                continue;
            }
            let name = String::from_utf16_lossy(&buf[..(mi.cch as usize).min(buf.len())]);
            path.push(name);
            let stop = if !mi.hSubMenu.0.is_null() {
                self.win32_menu(hwnd, mi.hSubMenu, pos, path, depth + 1, want, found)
            } else {
                let greyed = mi.fState.0 & MFS_DISABLED.0 != 0;
                let h = self.keep_menu(MenuRef::Win32 { hwnd, menu, pos, id: mi.wID, index });
                found.offer(path, greyed, h, want)
            };
            path.pop();
            if stop {
                return true;
            }
        }
        false
    }

    /// A menu bar the app draws itself (XAML, as in the new Notepad), found within a few levels of its window (not in
    /// a web page), never the window's own system menu.
    fn uia_menu_bar(&self, pid: u32) -> Option<IUIAutomationElement> {
        let (_, root) = self.root(pid)?;
        let mut queue = std::collections::VecDeque::from([(root, 0usize)]);
        let mut seen = 0;
        while let Some((el, depth)) = queue.pop_front() {
            seen += 1;
            if seen > 1500 {
                break;
            }
            let ct = unsafe { el.CachedControlType().unwrap_or_default() };
            let id = bstr(unsafe { el.CachedAutomationId() });
            if ct == UIA_MenuBarControlTypeId && id != "SystemMenuBar" && !Self::is_caption(&el) {
                return Some(el);
            }
            if depth < 6 && !Self::is_page(&el) && !Self::is_caption(&el) {
                for k in self.children(&el) {
                    queue.push_back((k, depth + 1));
                }
            }
        }
        None
    }

    fn expand(el: &IUIAutomationElement) -> bool {
        let Ok(p) = (unsafe { el.GetCurrentPatternAs::<IUIAutomationExpandCollapsePattern>(UIA_ExpandCollapsePatternId) }) else { return false };
        let p = Mta(p);
        let r = with_timeout(600, move || {
            let p = p;
            unsafe { p.0.Expand() }
        });
        std::thread::sleep(Duration::from_millis(250));
        r.is_ok()
    }

    fn collapse(el: &IUIAutomationElement) {
        if let Ok(p) = unsafe { el.GetCurrentPatternAs::<IUIAutomationExpandCollapsePattern>(UIA_ExpandCollapsePatternId) } {
            let _ = unsafe { p.Collapse() };
        }
    }

    /// Opens each menu of an app-drawn menu bar in turn (only the one named first, when a path is given), reads it,
    /// and one level of submenu named in the path; shuts what it opened unless the command is found there.
    fn search_uia_bar(&mut self, pid: u32, bar: &IUIAutomationElement, want: &[String], found: &mut MenuFound) {
        found.has_menus = true;
        let item_type = |e: &IUIAutomationElement| unsafe { e.CachedControlType().unwrap_or_default() } == UIA_MenuItemControlTypeId;
        let tops: Vec<IUIAutomationElement> = self.children(bar).into_iter().filter(item_type).collect();
        let named: Vec<IUIAutomationElement> = tops.iter().filter(|t| want.len() >= 2 && menu_norm(&Self::name(t)) == want[0]).cloned().collect();
        let tops = if named.is_empty() { tops } else { named };
        let t0 = Instant::now();
        for top in tops {
            if t0.elapsed() > Duration::from_secs(4) {
                break;
            }
            let top_name = Self::name(&top);
            if !Self::expand(&top) {
                // A command on the bar itself.
                let h = self.keep_menu(MenuRef::Uia(top.clone()));
                if found.offer(&[top_name], !Self::enabled(&top), h, want) {
                    return;
                }
                continue;
            }
            self.expanded.push(top.clone());
            let first = self.open_menus(pid);
            for m in &first {
                for it in self.menu_items(m) {
                    let name = Self::name(&it);
                    let h = self.keep_menu(MenuRef::Uia(it.clone()));
                    if found.offer(&[top_name.clone(), name.clone()], !Self::enabled(&it), h, want) {
                        return;
                    }
                    // A submenu named in the path ("Font" in "Format > Font > Bold"): open it and read it too.
                    if want.len() >= 2 && menu_norm(&name) == want[want.len() - 2] && Self::expand(&it) {
                        self.expanded.push(it.clone());
                        for sub in self.open_menus(pid) {
                            if first.iter().any(|f| unsafe { self.auto.CompareElements(f, &sub).map(|b| b.as_bool()).unwrap_or(false) }) {
                                continue;
                            }
                            for s2 in self.menu_items(&sub) {
                                let h = self.keep_menu(MenuRef::Uia(s2.clone()));
                                if found.offer(&[top_name.clone(), name.clone(), Self::name(&s2)], !Self::enabled(&s2), h, want) {
                                    return;
                                }
                            }
                        }
                    }
                }
            }
            for e in self.expanded.drain(..).rev() {
                Self::collapse(&e);
            }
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
        let in_web_page = self.inside_web_page(&el, pid);
        // Where Return submits a web form though it is no text box (HTML's implicit submission): spin buttons (the
        // parts of a date or time box, a number box), checkboxes and radio buttons, and anything else editable.
        let form_field = in_web_page
            && ([UIA_SpinnerControlTypeId, UIA_CheckBoxControlTypeId, UIA_RadioButtonControlTypeId].contains(&ct) || editable);
        let aria_props = match cached(&el, UIA_AriaPropertiesPropertyId) {
            Var::Str(s) => s.to_lowercase(),
            _ => String::new(),
        };
        Some(Focused {
            label: bstr(unsafe { el.CachedName() }),
            text_box,
            search_kind: aria == "searchbox" || kind.contains("search"),
            password,
            in_web_page,
            form_field,
            kind,
            multi_line: aria_props.split(';').any(|p| p.trim() == "multiline=true"),
            document: Self::writing(&el, ct, in_web_page),
            id: runtime_id(&el),
        })
    }

    fn has_keyboard(&mut self, item: &Item) -> bool {
        let Some(el) = self.el(item) else { return false };
        unsafe {
            let Ok(f) = self.auto.GetFocusedElementBuildCache(&self.one) else { return false };
            let id = runtime_id(&f);
            if !id.is_empty() && id == runtime_id(&el) {
                return true;
            }
            // A part of the box: a combo box puts the keyboard in an editor of its own, which lies inside it.
            let (Some(part), Ok(b)) = (Self::screen_rect(&f), el.CurrentBoundingRectangle()) else { return false };
            let whole = Rect { x: b.left as f64, y: b.top as f64, w: (b.right - b.left) as f64, h: (b.bottom - b.top) as f64 };
            whole.w > 1.0 && whole.inset(-4.0).holds(&part)
        }
    }

    fn is_document(&mut self, item: &Item) -> bool {
        let Some(el) = self.el(item) else { return false };
        let Ok(el) = (unsafe { el.BuildUpdatedCache(&self.one) }) else { return false };
        let Var::Int(pid) = cached(&el, UIA_ProcessIdPropertyId) else { return false };
        let ct = unsafe { el.CachedControlType().unwrap_or_default() };
        Self::writing(&el, ct, self.inside_web_page(&el, pid as u32))
    }

    fn front(&mut self, pid: u32) -> bool {
        apps::front(pid)
    }

    fn send_key(&mut self, key: Key) {
        apps::send_key(key)
    }

    fn type_text(&mut self, text: &str, stop: &dyn Fn() -> bool) -> usize {
        apps::type_text(text, stop)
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

    fn menu_find(&mut self, pid: u32, want: &[String]) -> MenuFound {
        self.menu_refs.clear();
        let mut found = MenuFound::default();
        // An open menu first: a right-click menu, or the one a "More" button opened.
        for m in self.open_menus(pid) {
            for it in self.menu_items(&m) {
                let name = Self::name(&it);
                let h = self.keep_menu(MenuRef::Uia(it.clone()));
                if found.offer(&["open menu".to_string(), name], !Self::enabled(&it), h, want) {
                    return found;
                }
            }
        }
        // A classic menu bar, read without opening it. One whose commands cannot be read (drawn by the app) is
        // searched the UI Automation way below.
        if let Some(w) = apps::main_window(pid) {
            let bar = unsafe { GetMenu(w.hwnd) };
            if !bar.0.is_null() {
                let mut path = vec![];
                self.win32_menu(w.hwnd, bar, 0, &mut path, 0, want, &mut found);
                if found.has_menus {
                    return found;
                }
            }
        }
        // A menu bar the app draws itself.
        if let Some(bar) = self.uia_menu_bar(pid) {
            self.search_uia_bar(pid, &bar, want, &mut found);
        }
        found
    }

    fn menu_choose(&mut self, _pid: u32, cmd: &MenuCmd) -> bool {
        match self.menu_refs.get(&cmd.h) {
            Some(MenuRef::Win32 { hwnd, menu, pos, id, index }) => {
                let (hwnd, menu, pos, id, index) = (*hwnd, *menu, *pos, *id, *index);
                unsafe {
                    // A window with a dialog open over it takes no menu commands from the person: none from Wilco.
                    if !IsWindowEnabled(hwnd).as_bool() {
                        return false;
                    }
                    // Apps work out which commands are on only as a menu opens (Paste with nothing copied, Undo with
                    // nothing to undo): tell it the menu is opening, then read the command again. Greyed out: not chosen.
                    let _ = SendMessageTimeoutW(hwnd, WM_INITMENUPOPUP, WPARAM(menu.0 as usize), LPARAM(index as isize), SMTO_ABORTIFHUNG, 300, None);
                    let mut mi = MENUITEMINFOW { cbSize: std::mem::size_of::<MENUITEMINFOW>() as u32, fMask: MIIM_STATE, ..Default::default() };
                    if GetMenuItemInfoW(menu, pos, true, &mut mi).is_err() || mi.fState.0 & MFS_DISABLED.0 != 0 {
                        return false;
                    }
                    PostMessageW(Some(hwnd), WM_COMMAND, WPARAM((id & 0xFFFF) as usize), LPARAM(0)).is_ok()
                }
            }
            Some(MenuRef::Uia(el)) => {
                let el = el.clone();
                if !Self::enabled(&el) {
                    return false;
                }
                let item = Item { n: 0, el: 0, role: "menu item".into(), label: String::new(), value: None, rect: Rect::default(), secure: false };
                let h = self.keep(el);
                let ok = self.press(&Item { el: h, ..item }).is_ok();
                self.handles.remove(&h);
                if ok {
                    self.expanded.clear(); // a chosen command shuts its menus
                }
                ok
            }
            None => false,
        }
    }

    fn close_menus(&mut self, pid: u32) {
        for e in self.expanded.drain(..).rev() {
            Self::collapse(&e);
        }
        // A right-click menu ends when its window is told to cancel; one that stays open gets Escape, only when this
        // app is in front.
        if let Some(w) = apps::main_window(pid) {
            unsafe {
                let _ = PostMessageW(Some(w.hwnd), WM_CANCELMODE, WPARAM(0), LPARAM(0));
            }
        }
        std::thread::sleep(Duration::from_millis(80));
        if !self.open_menus(pid).is_empty() && apps::foreground_pid() == Some(pid) {
            apps::send_key(Key { vk: crate::gates::VK_ESCAPE, ctrl: false, shift: false, alt: false });
        }
    }

    fn open_menu(&mut self, pid: u32) -> Option<Vec<String>> {
        let names: Vec<String> = self.open_menus(pid).iter().flat_map(|m| self.menu_items(m)).map(|e| crate::gates::menu_label(&Self::name(&e))).collect();
        (!names.is_empty()).then_some(names)
    }

    fn displays(&mut self) -> Vec<Rect> {
        apps::displays().into_iter().map(|r| Rect { x: r.left as f64, y: r.top as f64, w: (r.right - r.left) as f64, h: (r.bottom - r.top) as f64 }).collect()
    }

    fn set_frame(&mut self, pid: u32, r: Rect) -> bool {
        let r = RECT { left: r.x.round() as i32, top: r.y.round() as i32, right: (r.x + r.w).round() as i32, bottom: (r.y + r.h).round() as i32 };
        apps::set_frame(pid, r)
    }

    fn maximize(&mut self, pid: u32) -> bool {
        apps::show(pid, true)
    }

    fn minimize(&mut self, pid: u32) -> bool {
        apps::show(pid, false)
    }

    fn is_maximized(&mut self, pid: u32) -> bool {
        apps::is_maximized(pid)
    }

    fn is_full_screen(&mut self, pid: u32) -> Option<bool> {
        apps::is_full_screen(pid)
    }

    fn mouse(&mut self, x: f64, y: f64, right: bool, clicks: u32) {
        apps::mouse(x, y, right, clicks)
    }

    fn drag(&mut self, from: (f64, f64), to: (f64, f64)) {
        apps::drag(from, to)
    }

    fn shell_open(&mut self, what: &str) -> bool {
        apps::shell_open(what)
    }

    fn volume(&mut self, v: Vol) -> Option<u32> {
        super::volume::change(v)
    }
}
