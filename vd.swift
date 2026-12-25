// vd: the "eyes and hands" of a voice drive, as one small Mac helper.
//   vd apps                          list running apps (pid, bundle id, name)
//   (--app "Name" works wherever --pid does)
//   vd look --pid P [--out f.jpg]    print one app's window as a numbered element list (and save its picture)
//   vd mcp  --app A [--app B] [--pid P=Name] [--log f.jsonl]
//                                    serve look / do / use_app over MCP (stdio), scoped to the apps the person shared
//   vd fixture --state f.json        a throwaway test window with two Save buttons; writes what was pressed
//   vd overlay --id X                the pill at the top of the screen and the written answer (no speech)
//   vd show --id X --status "..."    tell that pill what to show (see "show" below)
//   vd stopkey --key esc             the key that stops it: "on" and "off" come in, "pressed" goes out
//   vd hands --any                   plain commands without an AI: a line of steps comes in, what became of them goes out
//   vd voice                         macOS's own voice, loaded already: {"say": "..."} comes in, it says that and ends
// Part of Wilco (MIT licence). Some ideas from freefall (MIT); no code copied.
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
func opt(_ name: String) -> String? {
    if let i = args.firstIndex(of: name), i + 1 < args.count { return args[i + 1] }
    return nil
}

// ---------------------------------------------------------------- accessibility
func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
}
func str(_ el: AXUIElement, _ name: String) -> String? { attr(el, name) as? String }
func axFrame(_ el: AXUIElement) -> CGRect? {
    guard let p = attr(el, kAXPositionAttribute), let s = attr(el, kAXSizeAttribute) else { return nil }
    var pt = CGPoint.zero, sz = CGSize.zero
    guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
    return CGRect(origin: pt, size: sz)
}
/// Several attributes of one element in a single question to its app, instead of one question each: every question is a trip to the other
/// program and back, and a full page has thousands. nil for one it doesn't have. If the app can't answer them together, they are asked one by one.
/// VD_ONE_BY_ONE=1 always asks one by one (to compare the two).
let oneByOne = ProcessInfo.processInfo.environment["VD_ONE_BY_ONE"] == "1"
func attrs(_ el: AXUIElement, _ names: [String]) -> [AnyObject?] {
    var got: CFArray?
    guard !oneByOne, AXUIElementCopyMultipleAttributeValues(el, names as CFArray, AXCopyMultipleAttributeOptions(), &got) == .success,
          let all = got as [AnyObject]?, all.count == names.count else { return names.map { attr(el, $0) } }
    return all.map { v in      // what is missing comes as an error in its place, or as null
        if v is NSNull { return nil }
        if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
        return v
    }
}
/// What the walk needs to know of every element, whether it ends up in the list or not.
struct Basics {
    let role: String, sub: String, frame: CGRect?, kids: [AXUIElement]
    init(_ el: AXUIElement, kids k: Bool = true) {
        let a = attrs(el, [kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute] + (k ? [kAXChildrenAttribute] : []))
        role = a[0] as? String ?? ""; sub = a[1] as? String ?? ""; kids = k ? a[4] as? [AXUIElement] ?? [] : []
        var pt = CGPoint.zero, sz = CGSize.zero
        if let p = a[2], let s = a[3], CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
           AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) { frame = CGRect(origin: pt, size: sz) } else { frame = nil }
    }
}

struct Item {
    let n: Int
    let el: AXUIElement
    let role: String
    let label: String
    let value: String?
    let rect: CGRect  // picture pixels, window's top-left = (0, 0)
    let secure: Bool
    var onPage = false      // it stands in a web page, not in the browser's own bars
    var sig: String { "\(role)|\(label)|\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))" }
    /// Ids are shown only where a label cannot name the element by itself (two "Save" buttons, an unlabelled field).
    /// most: how many letters of a name there is room for; what is cut short ends in "\u{2026}", and a button then has its id.
    func line(showId: Bool, most: Int = .max, at: Bool = true) -> String {
        let cut = label.count > most
        var s = "\(role) \"\(cut ? label.prefix(most) + "\u{2026}" : label[...])\""
        if showId || (cut && role != "text") { s += " [id e\(n)]" }
        if let v = value, !v.isEmpty || role == "field" { s += " value \"\(v.prefix(role == "field" ? 120 : min(120, most)))\"" }
        return at ? s + " at (\(Int(rect.midX)), \(Int(rect.midY)))" : s
    }
    /// The name as an agent gives it: whole, or as it was shown, cut short (some write "..." for the "\u{2026}", or leave it out).
    /// Never by a shorter beginning: "Print\u{2026}" is a name of its own, not "Print preview".
    func isCalled(_ said: String, cut: Bool) -> Bool {
        if label.lowercased() == said.lowercased() { return true }
        let bare = { (s: String) in s.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "\u{2026}. ")) }
        return cut && label.count > shortName && !bare(said).isEmpty && bare(said) == bare(String(label.prefix(shortName)))
    }
}
/// How many letters of a button's name are kept when there is little room.
let shortName = 50
/// How many bytes of an answer the program that asks can take, when it says so. Google's gives Gemini 10,240 of them, the beginning and the end
/// (measured 23 Dec 2026): what stood in the middle, buttons and all, was gone without a word. So the list is shortened here, where it is known what matters.
let maxBytes = ProcessInfo.processInfo.environment["VD_MAX_BYTES"].flatMap { Int($0) }
/// The list in so many bytes. First to go is the end of long texts and where they stand, then where the buttons stand (they are pressed by name), then the end of
/// long names if the buttons alone would nearly fill it, then whole texts from the bottom up, and buttons only when there is nothing else left.
/// A short text keeps its place longest: on many pages it is something to click, and its place is the only way to.
func fitted(_ shown: [Item], id: (Item) -> Bool, room: Int, picture: Bool) -> String {
    typealias Line = (item: Item, words: String)
    let long = 60
    func lines(text: Int = .max, name: Int = .max, nameAt: Bool = true, longAt: Bool = false, textAt: Bool = true) -> [Line] {
        shown.map { i in (i, i.role == "text" ? i.line(showId: false, most: text, at: textAt && (longAt || i.label.count <= long)) : i.line(showId: id(i), most: name, at: nameAt || id(i))) }
    }
    func over(_ l: [Line]) -> Int { l.reduce(0) { $0 + $1.words.utf8.count + 1 } - room }
    var l = lines(longAt: true), short = false
    guard over(l) > 0 else { return l.map(\.words).joined(separator: "\n") }
    let note = 230
    func still() -> Bool { over(l) + note > 0 }
    func leaveOut(_ which: (Item) -> Bool) -> Int {
        var much = over(l) + note, keep: [Line] = []
        for x in l.reversed() { if much > 0, which(x.item) { much -= x.words.utf8.count + 1 } else { keep.append(x) } }
        let gone = l.count - keep.count; l = keep.reversed(); return gone
    }
    l = lines()
    if still() { l = lines(text: long) }
    if still() { l = lines(text: long, nameAt: false) }
    if still(), over(l.filter { $0.item.role != "text" }) > -room / 4 { short = true; l = lines(text: long, name: shortName, nameAt: false) }
    if still() { l = lines(text: long, name: short ? shortName : .max, nameAt: false, textAt: false) }
    let texts = still() ? leaveOut { $0.role == "text" } : 0, rest = still() ? leaveOut { _ in true } : 0
    let gone = [texts > 0 ? "\(texts) texts" : nil, rest > 0 ? "\(rest) buttons or links" : nil].compactMap { $0 }.joined(separator: " and ")
    return l.map(\.words).joined(separator: "\n") + "\n(Shortened to fit" + (gone.isEmpty ? "." : ": \(gone) from further down are missing here; \(picture ? "the picture shows them, and " : "")after scrolling they are listed.")
        + (short ? " A name that ends in \u{2026} goes by its id." : "") + ")"
}

let roleMap: [String: String] = [
    "AXButton": "button", "AXTextField": "field", "AXTextArea": "field", "AXSearchField": "field", "AXComboBox": "field",
    "AXSecureTextField": "password field", "AXCheckBox": "checkbox", "AXRadioButton": "radio", "AXPopUpButton": "popup",
    "AXLink": "link", "AXMenuButton": "menu button", "AXStaticText": "text", "AXSlider": "slider", "AXTab": "tab",
    "AXMenuItem": "menu item", "AXDisclosureTriangle": "disclosure", "AXSwitch": "switch",
    "AXTimeField": "time field",
]
/// A name as it sounds: without capitals, signs and spaces. "Sign in", "Sign-In" and "sign in." are said alike.
func asSaid(_ s: String) -> String {
    let t = s.lowercased().replacingOccurrences(of: "&", with: "and").folding(options: .diacriticInsensitive, locale: nil).filter { $0.isLetter || $0.isNumber }
    return t == "okay" ? "ok" : t
}
let chromeSubroles: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"]

/// A file or folder in the Finder, or in a panel for opening and saving. Its name stands in a "text field" nobody can type in, and among icons it is what the picture is called. Until 25 Dec 2026 the first
/// was a box without a name and the second wasn't listed, so no file there could be chosen by its name.
func canOpen(_ el: AXUIElement) -> Bool {
    var names: CFArray?
    AXUIElementCopyActionNames(el, &names)
    return (names as? [String] ?? []).contains("AXOpen")
}
func readItem(_ el: AXUIElement, _ b: Basics, n: Int, win: CGRect, scale: CGFloat) -> Item? {
    let role = b.role, sub = b.sub
    guard var short = roleMap[role] ?? (role == "AXImage" ? "file" : nil), let fr = b.frame, fr.width > 1, fr.height > 1, win.intersects(fr) else { return nil }
    if chromeSubroles.contains(sub) { return nil }
    let secure = role == "AXSecureTextField" || sub == "AXSecureTextField"
    let words = attrs(el, [kAXTitleAttribute, kAXDescriptionAttribute] + (secure ? [] : [kAXValueAttribute]))  // a password field's value is never asked for
    var label = words[0] as? String ?? ""
    if label.isEmpty { label = words[1] as? String ?? "" }
    var value: String?
    if !secure, let v = words[2] {
        if let s = v as? String { value = s } else if let num = v as? NSNumber { value = num.stringValue }
    }
    if role == "AXImage", (words[0] as? String ?? "").isEmpty || !canOpen(el) { return nil }
    if role == "AXTextField", label.isEmpty, let v = value, !v.isEmpty {
        if canOpen(el) { short = "file" } else {      // a row of some other list: its name, and no box either. (A cell of a table that takes text is one.)
            func never(_ k: String) -> Bool { var can = DarwinBoolean(true); return AXUIElementIsAttributeSettable(el, k as CFString, &can) == .success && !can.boolValue }
            if never(kAXFocusedAttribute), never(kAXValueAttribute), let up = attr(el, kAXParentAttribute), ["AXCell", "AXRow", "AXList"].contains(str(up as! AXUIElement, kAXRoleAttribute) ?? "") { short = "text" }
        }
    }
    if short == "text" || short == "file" { if label.isEmpty || label == value { label = value ?? label; value = nil } }
    if role == "AXTimeField" {  // its own value is empty: say what its parts show ("07 30 PM"), or nothing yet
        var parts: [String] = []
        func go(_ e: AXUIElement, _ d: Int) {
            for k in attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] where d < 6 {
                if str(k, kAXRoleAttribute) == "AXIncrementor" { parts.append(str(k, "AXValueDescription") ?? "") } else { go(k, d + 1) }
            }
        }
        go(el, 0)
        let shown = parts.filter { !$0.isEmpty && !$0.hasPrefix("-") }
        value = shown.count == parts.count && !parts.isEmpty ? shown.joined(separator: " ") : ""
    }
    if label.isEmpty, let ph = str(el, kAXPlaceholderValueAttribute) { label = ph }
    if label.isEmpty, let h = str(el, kAXHelpAttribute) { label = h }
    if short == "text" && label.isEmpty { return nil }
    let r = CGRect(x: (fr.minX - win.minX) * scale, y: (fr.minY - win.minY) * scale, width: fr.width * scale, height: fr.height * scale)
    // Browser tabs are radio buttons with a tab subrole: name them as tabs (no yes is ever needed to switch to one).
    let kind = secure ? "password field" : (role == "AXRadioButton" && sub == "AXTabButton") ? "tab" : short
    // Chrome adds its memory figure to a tab's name ("Google - Memory usage - 62.7 MB"), and the number moves from one
    // read to the next, so the name would never match twice. A tab is named by its page alone (seen 19 Dec).
    if kind == "tab" { label = label.replacingOccurrences(of: #"\s+-\s+Memory usage\s+-\s+[\d.,]+\s*[KMGT]?B"#, with: "", options: .regularExpression) }
    return Item(n: n, el: el, role: kind, label: String(label.prefix(160)), value: value, rect: r, secure: secure)
}

let walkLimit = 400
/// What a page shows right now, asked of the browser in one go; nil if it can't say (then the page is gone through). Chrome and the apps built on it say of everything out of sight
/// that it is a strip of a point or two at the edge, so no container ever counted as outside the window. 25 Dec 2026, in Chrome 159: on a long article 6000 things were
/// read for the 129 in view (187 ms, now 28), the end of such a page was never reached, and a list that scrolls in itself (mail, a chat) filled the list with rows nobody sees.
/// VD_WHOLE_PAGE=1 goes through the page as before (to compare the two).
let wholePage = ProcessInfo.processInfo.environment["VD_WHOLE_PAGE"] == "1"
func inView(_ page: AXUIElement, _ win: CGRect) -> [AXUIElement]? {
    // The first is Chrome's own, the second Safari's (its engine, macOS 27.2: a very long page 97 ms, now 27; rows behind the bars and in the scrolled part of a list no longer come up). Firefox: not tried.
    guard !wholePage, attr(page, "ChromeAXNodeId") != nil || attr(page, "AXCaretBrowsingEnabled") != nil else { return nil }
    // A mail program may show a letter at its full height in a scroll area of the Mac's (25 Dec 2026, in a window of my own): the page knows nothing of that, all of it counts as being in view, and the
    // end of a long one was cut off. There every place is the real one, so going through it leaves out what is outside the window, as before.
    if let up = attr(page, kAXParentAttribute), let f = axFrame(up as! AXUIElement), f.height > win.height * 1.2 { return nil }
    var v: CFTypeRef?
    let ask: [String: Any] = ["AXSearchKey": "AXAnyTypeSearchKey", "AXDirection": "AXDirectionNext", "AXResultsLimit": 5000, "AXVisibleOnly": true]
    guard AXUIElementCopyParameterizedAttributeValue(page, "AXUIElementsForSearchPredicate" as CFString, ask as CFDictionary, &v) == .success,
          let all = v as? [AXUIElement], !all.isEmpty, all.count < 5000 else { return nil }      // 5000: there may be more, and the end is what would be missing
    return all
}
/// What to go through inside something that scrolls. A Mac app's list (mail, files, songs) has one child for every row, seen or not, and after them its columns and header; it can say which rows show.
/// 25 Dec 2026, in a window of my own: with 20 000 rows the walk stopped at its 6000 things and what comes after the list was missing: the buttons under it, the toolbar, the open letter. All rows take
/// 19 to 105 ms to fetch, these few 0.2 ms.
func shownKids(_ el: AXUIElement, _ role: String) -> [AXUIElement] {
    var n: CFIndex = 0
    guard ["AXTable", "AXOutline", "AXList"].contains(role), AXUIElementGetAttributeValueCount(el, kAXChildrenAttribute as CFString, &n) == .success, n > 60,
          let rows = attr(el, role == "AXList" ? "AXVisibleChildren" : "AXVisibleRows") as? [AXUIElement], !rows.isEmpty else { return attr(el, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
    if role == "AXList" { return rows }
    func some(_ from: CFIndex) -> [AXUIElement] { var v: CFArray?; return AXUIElementCopyAttributeValues(el, kAXChildrenAttribute as CFString, from, 24, &v) == .success ? v as? [AXUIElement] ?? [] : [] }
    func other(_ k: AXUIElement) -> Bool { str(k, kAXRoleAttribute) != "AXRow" }
    return some(0).prefix(while: other) + rows + some(n - 24).reversed().prefix(while: other).reversed()
}
/// The window's elements, in reading order: first the window's own controls (a browser's toolbar and tab strip),
/// then the page. A long web page used to use up the budget before the tab strip was reached (18 Dec: on Wikipedia
/// the browser's tabs were missing, so "go to the Demo Shop tab" failed after 28 s). Containers wholly outside the
/// window are skipped: what they hold cannot be seen or pressed.
var lastWalkCut = false
func walk(_ root: AXUIElement, win: CGRect, scale: CGFloat) -> [Item] {
    var out: [Item] = []
    var seen = 0
    var pages: [(AXUIElement, Int)] = []
    lastWalkCut = false
    func go(_ el: AXUIElement, _ depth: Int, page: Bool, scrolls: Bool = false) {
        if depth > 40 || seen > 6000 || out.count >= walkLimit { lastWalkCut = lastWalkCut || depth <= 40; return }
        let b = Basics(el, kids: !scrolls)
        if !page && b.role == "AXWebArea" { pages.append((el, depth)); return }
        seen += 1
        if var it = readItem(el, b, n: out.count + 1, win: win, scale: scale) { it.onPage = page; out.append(it) }
        if depth > 1, roleMap[b.role] == nil, let fr = b.frame, fr.width > 1, fr.height > 1, !win.intersects(fr) { return }
        for k in scrolls ? shownKids(el, b.role) : b.kids { go(k, depth + 1, page: page, scrolls: !page && ["AXScrollArea", "AXList"].contains(b.role)) }      // the Finder's icons are a list in a list
    }
    go(root, 0, page: false)
    for (el, depth) in pages {
        guard let all = inView(el, win) else { go(el, depth, page: true); continue }
        for k in all {
            if out.count >= walkLimit { lastWalkCut = true; break }
            if var it = readItem(k, Basics(k, kids: false), n: out.count + 1, win: win, scale: scale) { it.onPage = true; out.append(it) }
        }
    }
    return out
}

struct Target { let ax: AXUIElement; let id: CGWindowID; let frame: CGRect; let title: String }

func targetWindow(pid: pid_t) -> Target? {
    let app = AXUIElementCreateApplication(pid)
    var win: AXUIElement?
    for k in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] where win == nil {
        if let w = attr(app, k) { win = (w as! AXUIElement) }
    }
    if win == nil, let ws = attr(app, kAXWindowsAttribute) as? [AXUIElement] { win = ws.first }
    guard let w = win, let fr = axFrame(w) else { return nil }
    // On-screen windows first; a window on another desktop (Space) is not "on screen" but can still be read,
    // pictured and pressed, so fall back to every window and take the one whose frame matches.
    var best: (CGWindowID, CGFloat)?
    for (options, limit) in [(CGWindowListOption([.optionOnScreenOnly, .excludeDesktopElements]), CGFloat.infinity), (CGWindowListOption([.optionAll]), CGFloat(8))] where best == nil {
        let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        for info in list {
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                let b = info[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
                let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value
            else { continue }
            let d = abs(r.minX - fr.minX) + abs(r.minY - fr.minY) + abs(r.width - fr.width) + abs(r.height - fr.height)
            if d <= limit, best == nil || d < best!.1 { best = (id, d) }
        }
    }
    guard let b = best else { return nil }
    return Target(ax: w, id: b.0, frame: fr, title: str(w, kAXTitleAttribute) ?? "")
}

// ---------------------------------------------------------------- picture of ONE window
// The picture must reach the model at the size we measured the elements in. Vision models shrink anything over
// about 1.15 megapixels or 1568 pixels on its long side, which would shift every click point, so stay under both.
let maxSide: CGFloat = 1568
let maxPixels: CGFloat = 1_100_000
func pictureScale(_ size: CGSize) -> CGFloat {
    min(1, maxSide / max(size.width, size.height), (maxPixels / max(1, size.width * size.height)).squareRoot())
}
let jpegQuality = ProcessInfo.processInfo.environment["VD_JPEG_Q"].flatMap { Double($0) } ?? 0.85

/// Each picture is deleted as soon as it was read. One stays only when this program was ended in that moment (log out).
func clearLeftPictures() {
    let dir = NSTemporaryDirectory()
    for f in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where f.hasPrefix("vd-") && f.hasSuffix(".png") {
        if let owner = pid_t(f.split(separator: "-")[1]), kill(owner, 0) != 0, errno == ESRCH { try? FileManager.default.removeItem(atPath: dir + f) }
    }
}

/// The window's picture straight from macOS (ScreenCaptureKit): no other program is started and nothing is written to the
/// disk. nil if that doesn't work or takes over a second: then `screencapture` does it, as before. VD_OLD_PICTURE=1 always takes that way (to compare the two).
let oldPicture = ProcessInfo.processInfo.environment["VD_OLD_PICTURE"] == "1"
var pictureMisses = 0      // after three in a row this way isn't tried any more
final class KeptWindow: @unchecked Sendable { let lock = NSLock(); var w: SCWindow? }
let keptWindow = KeptWindow()      // the window of the last picture: asking macOS for all of them takes 28 of the 76 ms (25 Dec 2026), and it stays good while the window is where it was
func directPicture(windowID: CGWindowID, at place: CGRect) -> CGImage? {
    guard !oldPicture, pictureMisses < 3 else { return nil }
    final class Box: @unchecked Sendable { let lock = NSLock(); var img: CGImage? }
    let box = Box(), done = DispatchSemaphore(value: 0)
    Task.detached {
        defer { done.signal() }
        let kept = keptWindow.lock.withLock { keptWindow.w }.flatMap { $0.windowID == windowID && $0.frame == place ? $0 : nil }
        for known in kept == nil ? [nil] : [kept, nil] {
            var w = known
            if w == nil { w = (try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false))?.windows.first { $0.windowID == windowID } }
            guard let w else { return }
            let f = SCContentFilter(desktopIndependentWindow: w), q = SCStreamConfiguration()
            // Every pixel the window has; jpeg() makes it smaller. Asked for in the small size, macOS makes small letters blurry (24 Dec 2026).
            q.width = max(1, Int(f.contentRect.width * CGFloat(f.pointPixelScale))); q.height = max(1, Int(f.contentRect.height * CGFloat(f.pointPixelScale)))
            q.showsCursor = false; q.ignoreShadowsSingleWindow = true; q.captureResolution = .best
            guard let img = try? await SCScreenshotManager.captureImage(contentFilter: f, configuration: q) else { continue }
            box.lock.withLock { box.img = img }
            keptWindow.lock.withLock { keptWindow.w = w }
            return
        }
    }
    let img = done.wait(timeout: .now() + 1) == .success ? box.lock.withLock { box.img } : nil
    pictureMisses = img == nil ? pictureMisses + 1 : 0
    return img
}
/// The same picture by macOS's own small program, for when that didn't work.
func screencapture(windowID: CGWindowID, size: CGSize) -> Data? {
    let tmp = NSTemporaryDirectory() + "vd-\(getpid())-\(windowID).png"
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-x", "-o", "-l", "\(windowID)", tmp]
    do { try p.run() } catch { return nil }
    p.waitUntilExit()
    defer { try? FileManager.default.removeItem(atPath: tmp) }
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: tmp) as CFURL, nil),
        let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
    else { return nil }
    return jpeg(img, size: size)
}
/// A window's picture, taken on the side. `directPicture` ends after a second at the latest; what is left to do then is done here, by the one who asks.
final class Picture: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0), windowID: CGWindowID, size: CGSize
    private var data: Data?
    init(windowID: CGWindowID, at place: CGRect, size: CGSize) {
        self.windowID = windowID; self.size = size
        _ = CGMainDisplayID()      // ScreenCaptureKit ends the whole program when it is asked on the side before the window system was ever used (25 Dec 2026)
        DispatchQueue.global(qos: .userInteractive).async { self.data = directPicture(windowID: windowID, at: place).flatMap { jpeg($0, size: size) }; self.done.signal() }
    }
    func get() -> Data? { done.wait(); return data ?? screencapture(windowID: windowID, size: size) }
}
func jpeg(_ img: CGImage, size: CGSize) -> Data? {
    let w = Int(size.width.rounded()), h = Int(size.height.rounded())
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    ctx.interpolationQuality = .high
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    guard let out = ctx.makeImage() else { return nil }
    let data = NSMutableData()
    guard let dst = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dst, out, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
    return CGImageDestinationFinalize(dst) ? (data as Data) : nil
}

// ---------------------------------------------------------------- one session = the apps the person shared
// Words that spend, send or delete: they wait for the person's yes (or are refused when no one can be asked).
let askFirst = try! NSRegularExpression(
    pattern: "\\b(delete|erase|remove|uninstall|trash|empty|discard|archive|buy|pay|purchase|order|subscribe|unsubscribe|send|submit|post|publish|block|report|accept|agree|confirm|transfer|sign out|log out|reset)\\b",
    options: [.caseInsensitive])
let composeWords = try! NSRegularExpression(pattern: "\\b(message|reply|comment|compose|chat|write|post|tweet|email|mail|say something|send)\\b", options: [.caseInsensitive])
let closeWords = try! NSRegularExpression(pattern: "\\b(quit|close|shut down|restart|force quit|log out|lock screen|sleep)\\b", options: [.caseInsensitive])
/// Words of the checks that ask whether a person is there ("I am human", "I'm not a robot", "Verify you are human").
let humanCheckWords = try! NSRegularExpression(pattern: #"\b(human|robot|captcha|not a bot|real person|are you a person)\b"#, options: [.caseInsensitive])
func humanCheck(_ s: String) -> Bool { humanCheckWords.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
/// Steps on these wait for the person's yes: spend, send, delete, and a box asking whether a person is there (their
/// spoken yes is their own click on it).
func needsPerson(_ label: String) -> Bool {
    askFirst.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil || humanCheck(label)
}

let keyCodes: [String: CGKeyCode] = [
    "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
    "left": 123, "right": 124, "down": 125, "up": 126, "pageup": 116, "pagedown": 121, "home": 115, "end": 119,
]
// The only shortcuts offered: address bar, new tab, find, select all, reload, back and forward, and switching tabs.
// Nothing that closes, quits or sends.
let comboCodes: [String: CGKeyCode] = ["cmd+l": 37, "cmd+t": 17, "cmd+f": 3, "cmd+a": 0, "cmd+r": 15, "cmd+[": 33, "cmd+]": 30,
                                       "cmd+1": 18, "cmd+2": 19, "cmd+3": 20, "cmd+4": 21, "cmd+5": 23, "cmd+6": 22,
                                       "cmd+7": 26, "cmd+8": 28, "cmd+9": 25]
let ctrlCodes: [String: (CGKeyCode, CGEventFlags)] = ["ctrl+tab": (48, .maskControl), "ctrl+shift+tab": (48, [.maskControl, .maskShift])]
let letterCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
    "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27,
    "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41,
    "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103,
    "f12": 111, "f13": 105, "f14": 107, "f15": 113, "f16": 106, "f17": 64, "f18": 79, "f19": 80, "forwarddelete": 117, "pgup": 116, "pgdn": 121, "arrowleft": 123, "arrowright": 124, "arrowdown": 125, "arrowup": 126,
]
/// "ctrl+cmd+f" -> (key code, modifier flags, the name written the one way: ctrl+option+shift+cmd+key).
func parseKey(_ k: String) -> (CGKeyCode, CGEventFlags, String)? {
    var parts = k.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
    if k.hasSuffix("++") { parts = Array(parts.dropLast(2)) + ["="] }        // cmd++ is zoom in: the = key
    if let named = ["plus": "=", "equals": "=", "minus": "-"][parts.last ?? ""] { parts[parts.count - 1] = named }
    guard let last = parts.last, !last.isEmpty else { return nil }
    var flags: CGEventFlags = []
    for m in parts.dropLast() {
        switch m {
        case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
        case "ctrl", "control": flags.insert(.maskControl)
        case "opt", "option", "alt": flags.insert(.maskAlternate)
        case "shift": flags.insert(.maskShift)
        case "fn": flags.insert(.maskSecondaryFn)
        default: return nil
        }
    }
    guard let code = keyCodes[last] ?? letterCodes[last] else { return nil }
    let keyName = keyCodes[last] != nil ? (keyCodes.first { $0.value == code && ["return", "tab", "space", "delete", "escape", "left", "right", "down", "up", "pageup", "pagedown", "home", "end"].contains($0.key) }?.key ?? last) : last
    var names: [String] = []
    if flags.contains(.maskControl) { names.append("ctrl") }
    if flags.contains(.maskAlternate) { names.append("option") }
    if flags.contains(.maskShift) { names.append("shift") }
    if flags.contains(.maskCommand) { names.append("cmd") }
    if flags.contains(.maskSecondaryFn) { names.append("fn") }
    return (code, flags, (names + [keyName]).joined(separator: "+"))
}
/// Browsers, by the name macOS gives them.
let browserNames: Set<String> = ["google chrome", "safari", "arc", "firefox", "microsoft edge", "brave browser", "opera", "vivaldi", "orion", "zen"]
/// Apps where Return in the message box sends the message.
let chatApps: Set<String> = ["messages", "mail", "slack", "discord", "whatsapp", "telegram", "signal", "microsoft teams", "zoom.us",
                             "zoom", "skype", "messenger", "outlook", "microsoft outlook", "spark", "airmail", "superhuman", "element", "beeper"]
/// Shortcuts that quit, close, send or delete at once, in most Mac apps: they wait for the person's yes.
let riskyKeys: [String: String] = [
    "cmd+q": "quits the app", "cmd+w": "closes the window or tab", "shift+cmd+w": "closes the window",
    "option+cmd+w": "closes every window", "option+cmd+escape": "force quit", "cmd+delete": "moves to the Trash",
    "shift+cmd+delete": "empties the Trash", "option+shift+cmd+delete": "empties the Trash", "ctrl+cmd+q": "locks the screen",
    "shift+cmd+q": "logs out", "option+shift+cmd+q": "logs out", "cmd+return": "often sends", "shift+cmd+d": "often sends mail",
    "cmd+d": "can choose Don't Save", "ctrl+option+cmd+delete": "deletes", "option+cmd+delete": "deletes at once",
]

/// The app in front. Asked of Accessibility, not NSWorkspace: a command-line run has no run loop, so NSWorkspace never sees
/// the change (18 Dec: TextEdit came to the front but the wait ran out, and the keys went too soon).
func frontPid() -> pid_t? {
    guard let f = attr(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute) else { return nil }
    var p: pid_t = 0
    return AXUIElementGetPid(f as! AXUIElement, &p) == .success ? p : nil
}
struct Shared { var name: String; var pid: pid_t?; var byPid = false; var place: String? = nil }      // place: only when macOS doesn't find it by its name
/// --any (18 Dec, Colin: "most people let their agents use all apps"): any app on this Mac, opened by name, except the
/// ones where one misheard word costs too much: terminals (a typed command runs at once) and password managers.
let anyApp = CommandLine.arguments.contains("--any")
let neverApps: Set<String> = ["terminal", "iterm", "iterm2", "warp", "ghostty", "alacritty", "kitty", "wezterm", "hyper",
                              "keychain access", "passwords", "1password", "1password 7", "bitwarden", "lastpass", "dashlane",
                              "keeper password manager", "enpass", "wilco"]
func neverApp(_ name: String) -> Bool { neverApps.contains(name.lowercased()) }   // byPid: that one process, never another of the same name
// Pauses, in microseconds. VD_STEP_MS and VD_SETTLE_MS are for measuring; VD_SETTLE_MS=0 means "watch the window".
let stepPause = UInt32(ProcessInfo.processInfo.environment["VD_STEP_MS"].flatMap { Double($0) } ?? 12) * 1000
let quietFor = 0.06      // seconds without a notice that count as "it has finished"
let useNotices = ProcessInfo.processInfo.environment["VD_NO_NOTICES"] != "1"
let fixedSettle = UInt32(ProcessInfo.processInfo.environment["VD_SETTLE_MS"].flatMap { Double($0) } ?? 0) * 1000

/// What an app says by itself when something in it changes ("this value changed", "a window opened"). One app at a time, on the thread that made it.
/// Not every app says anything, so silence alone proves nothing: settle() then reads the window twice, as before (24 Dec 2026).
final class ChangeNotices {
    let pid: pid_t
    private(set) var count = 0
    private(set) var last = Date.distantPast
    private var observer: AXObserver?
    static let names: [String] = [kAXValueChangedNotification, kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification, kAXCreatedNotification, kAXUIElementDestroyedNotification,
                                  kAXLayoutChangedNotification, kAXSelectedChildrenChangedNotification, kAXSelectedRowsChangedNotification, kAXRowCountChangedNotification, kAXTitleChangedNotification,
                                  kAXWindowCreatedNotification, kAXSheetCreatedNotification, "AXLoadComplete", "AXLayoutComplete", "AXLiveRegionChanged"] as [String]
    init?(pid: pid_t) {
        self.pid = pid
        var o: AXObserver?
        let heard: AXObserverCallback = { _, _, _, me in
            guard let me = me else { return }
            let n = Unmanaged<ChangeNotices>.fromOpaque(me).takeUnretainedValue()
            n.count += 1; n.last = Date()
        }
        guard AXObserverCreate(pid, heard, &o) == .success, let made = o else { return nil }
        let app = AXUIElementCreateApplication(pid), me = Unmanaged.passUnretained(self).toOpaque()
        let taken = Self.names.filter { AXObserverAddNotification(made, app, $0 as CFString, me) == .success }
        guard !taken.isEmpty else { return nil }
        observer = made
        CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(made), .defaultMode)
    }
    deinit { if let o = observer { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(o), .defaultMode) } }
    /// Lets notices come in for this long.
    func listen(_ seconds: Double) { CFRunLoopRunInMode(.defaultMode, seconds, false) }
    /// From here on, only what comes after counts.
    func startOver() { listen(0.001); count = 0; last = .distantPast }
}

/// What the browser shows: its page's own element, its address, whether it says that it has loaded, and what its window is called.
struct Page { let el: AXUIElement; let at: String; let loaded: Bool; let title: String }
/// A page may be on its way: an address was opened, a link pressed. `from`, `page`, `title`: what was there before. `sure`: something was asked
/// for that does bring another page; after Return in a search box or a button it may also stay the same one.
struct Due {
    let from: String, page: AXUIElement?, title: String, window: AXUIElement?, sure: Bool
    let since = Date()
    var blankToo = false
    var had: Set<String>?       // what stood on the page before
    var mayStay = false         // it may open something right there, and then no other page is waited for
    var form = false            // it sends off what was just filled in, or is called "Search": that mostly does bring a page
    var typed = false           // something was typed just before: suggestions and the like may still be coming up by themselves
    /// How long it is waited for: a new tab is empty until then; a link may have been a download; a button may do nothing to be seen.
    var most: Double { sure ? (mayStay ? 2.5 : 5) : form ? 2 : 0.8 }
    /// From when on something new on the same page counts as what the press did. Whoever pressed a link to somewhere else waits for that.
    var stayFrom: Double { sure ? 1.2 : typed ? 1 : 0.1 }
}
let bringsPage = try! NSRegularExpression(pattern: #"^\W*(search|go|find|look ?up|submit|next|previous|prev|continue|sign in|log ?in|apply|show|view|see|load|filter|results|\d+)\b"#, options: [.caseInsensitive])
/// Without its numbers: a clock, a counter and "(3) Inbox" change by themselves.
func noNumbers(_ s: String) -> String { s.contains(where: \.isNumber) ? s.replacingOccurrences(of: #"\d+"#, with: "#", options: .regularExpression) : s }
/// "Loading\u{2026}", "Signing in...": what was asked for is still on its way. `word`: as words() has it. A button may well be called "Print\u{2026}".
func notYet(_ word: String) -> Bool {
    let s = Session.said(word)
    return s.count <= 60 && (s.range(of: #"^\W*(loading|please wait|one moment|just a moment|working on it|processing|(searching|signing in|logging in|sending|submitting|saving|checking|connecting|redirecting)\b.{0,30}(\.\.\.|\x{2026})?$)"#, options: [.regularExpression, .caseInsensitive]) != nil
        || (word.hasPrefix("text|") && s.count <= 40 && (s.hasSuffix("...") || s.hasSuffix("\u{2026}"))))
}

final class Session {
    var notices: ChangeNotices?
    var due: Due?
    var before: [Item] = [], titleBefore = ""      // the window as it was before the first step of the last run
    var liveTitle = ""                             // what the window was called when it was last read
    var wantsWords = false                         // the agent gave its closing words along (runMCP)
    var byMouse = false                // the last press was a click on words
    var floating = ""        // whose window lay over the place of the last click, one that floats above all normal ones
    var typedHere = false              // the last run put text in a box
    var typedAt = Date.distantPast     // and when
    var arrived: Bool?                 // the last run asked for another page: did it come?
    var newView = false                // and it was the same one with another address and something else on it
    var whenThere: (() -> Void)?       // to be told as soon as the new page has its name (runMCP)
    var lastDone = Date.distantPast    // when a step was last done
    /// The listener's own hands (runHands): they never ask the person anything. What needs a yes is not done, and the AI takes it.
    var quick = false
    var tapped: String?        // the name of what tap() pressed
    var did = 0                // how many steps of the last run were done
    var liveAt = Date.distantPast
    var shared: [Shared]
    var current = 0
    var items: [Item] = []  // the list the agent was last shown: ids mean these
    var title = ""          // and the title of that window
    var asked = false       // the last run wanted the person's yes for something
    var live: [Item] = []   // the window as last read: labels are found here, so a do needs no look before it
    var liveOf: AXUIElement?, liveFrame = CGRect.zero      // the window it was read from, and where that was
    var scale: CGFloat = 1
    var frame = CGRect.zero
    var axOn: Set<pid_t> = []
    let logPath: String?
    init(shared: [Shared], logPath: String?) { self.shared = shared; self.logPath = logPath }
    var pid: pid_t { shared.isEmpty ? -1 : shared[current].pid ?? -1 }
    var appName: String { shared.isEmpty ? "no app yet" : shared[current].name }

    /// Times and numbers. What is on the screen stays out of it (titles, labels, names, addresses): only how long it was.
    /// VD_LOG_WORDS=1 keeps it, for looking into a problem.
    static let logWords = ProcessInfo.processInfo.environment["VD_LOG_WORDS"] == "1"
    static let ownWords: Set<String> = ["tool", "how", "dir", "role", "answer"]
    func log(_ tool: String, _ detail: [String: Any]) {
        guard let path = logPath else { return }
        var d = detail
        d["tool"] = tool
        d["app"] = appName
        if !Session.logWords { d = Dictionary(uniqueKeysWithValues: d.map { k, v in (k, Session.ownWords.contains(k) ? v : (v as? String)?.count ?? v) }) }
        d["pid"] = Int(pid)
        d["ms"] = Int(Date().timeIntervalSince1970 * 1000)
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        guard let line = try? JSONSerialization.data(withJSONObject: d), let fh = FileHandle(forWritingAtPath: path) else { return }
        _ = try? fh.seekToEnd(); try? fh.write(contentsOf: line + Data("\n".utf8)); try? fh.close()      // a full disk ended the whole tool here
    }
    static let appFolders = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]
    /// What people see an app called: VoiceMemos.app is "Voice Memos", Pages Creator Studio.app is "Pages".
    static func shownName(_ path: String) -> String { let s = FileManager.default.displayName(atPath: path); return s.hasSuffix(".app") ? String(s.dropLast(4)) : s }
    static func installed() -> [(name: String, path: String)] {
        appFolders.flatMap { d in ((try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []).filter { $0.hasSuffix(".app") }.map { (shownName(d + "/" + $0), d + "/" + $0) } }
    }
    static func running(_ name: String) -> NSRunningApplication? {
        let n = name.lowercased()
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        if let exact = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName?.lowercased() == n || $0.bundleIdentifier?.lowercased() == n }) { return exact }
        // By its name on the disk: "VoiceMemos" runs as "Voice Memos" (25 Dec 2026: nine seconds were spent waiting for an app that was open).
        if let file = apps.first(where: { $0.bundleURL?.deletingPathExtension().lastPathComponent.lowercased() == n }) { return file }
        // "Chrome" for "Google Chrome": only when exactly one app's name holds it as a whole word
        let hits = apps.filter { ($0.localizedName ?? "").lowercased().split(separator: " ").map(String.init).contains(n) }
        return hits.count == 1 ? hits[0] : nil
    }
    /// Chrome and Electron apps only describe their pages once an assistive client has asked, and they need a
    /// moment to build the description. First contact with such an app: ask, read once, wait, then carry on.
    func wake(_ p: pid_t) {
        guard !axOn.contains(p) else { return }
        axOn.insert(p)
        let run = NSRunningApplication(processIdentifier: p)
        let id = run?.bundleIdentifier?.lowercased() ?? ""
        let electron = run?.bundleURL.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path) } ?? false
        let chromium = ["com.google.chrome", "org.chromium", "com.microsoft.edgemac", "com.brave.browser", "company.thebrowser", "com.vivaldi", "com.operasoftware"].contains { id.hasPrefix($0) }
        guard electron || chromium else { return }
        let app = AXUIElementCreateApplication(p)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        // The page's description arrives over the next moments. Carry on as soon as the window holds a web page
        // with something in it: at once when the app was already awake, up to 3 s when it builds it from nothing.
        // 19 Dec: "a web area with children" came before the page's own items (a fresh Chrome's first look listed
        // only the toolbar, and "Place order" was "nothing in the window"; 2 s later it was all there). So the web
        // area must hold a few things, or its page must be small and still alike after a moment.
        func pageItems() -> Int {
            guard let t = targetWindow(pid: p) else { return 0 }
            var seen = 0
            func count(_ el: AXUIElement, _ depth: Int) -> Int {
                if depth > 60 || seen > 400 { return 0 }
                seen += 1
                return 1 + (attr(el, kAXChildrenAttribute) as? [AXUIElement] ?? []).reduce(0) { $0 + count($1, depth + 1) }
            }
            var found = 0
            func go(_ el: AXUIElement, _ depth: Int) {
                if depth > 40 || found > 0 { return }
                if str(el, kAXRoleAttribute) == "AXWebArea" { found = count(el, 0); return }
                for k in attr(el, kAXChildrenAttribute) as? [AXUIElement] ?? [] { go(k, depth + 1) }
            }
            go(t.ax, 0)
            return found
        }
        var last = -1, same = 0
        for _ in 0..<30 {
            let n = pageItems()
            if n >= 12 { break }                          // a page with a few things in it
            same = (n == last && n > 1) ? same + 1 : 0    // a small page (about:blank, an empty form) that stays small
            if same >= 5 { break }
            last = n
            usleep(100_000)
        }
    }
    /// Switch to another app the person shared, opening it if it is not running. Never an app outside the list.
    func useApp(_ name: String) -> String? {
        func known(_ n: String) -> Int? { shared.firstIndex { $0.name.lowercased() == n.lowercased() } }
        func never(_ n: String) -> String {
            log("use_app", ["asked": name, "refused": "never"])
            return "Refused: Wilco never uses \(n) (terminals and password managers are the person's alone). Tell the person."
        }
        var at = known(name)
        if at == nil {
            let found = Session.running(name)
            var real = found?.localizedName ?? name, place: String?
            at = known(real)      // "Chrome" is Google Chrome, which is there already
            if anyApp, at == nil {
                if neverApp(real) || neverApp(name) { return never(real) }
                if found == nil {   // not running: is there an app by that name to open?
                    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-Ra", name]
                    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
                    try? p.run(); p.waitUntilExit()
                    if p.terminationStatus != 0 {      // macOS knows it only by the name of its file
                        guard let it = Session.installed().first(where: { asSaid($0.name) == asSaid(name) }) else { return "There is no app called \"\(name)\" on this Mac. Use its exact name." }
                        if neverApp(it.name) { return never(it.name) }
                        real = it.name; place = it.path; at = known(real)
                    }
                }
                if at == nil { shared.append(Shared(name: real, pid: found?.processIdentifier, place: place)); at = shared.count - 1 }
            }
        }
        guard let i = at else {
            log("use_app", ["asked": name, "refused": "not shared"])
            return "Refused: the person has not shared \"\(name)\" with you. Shared apps: \(shared.map(\.name).joined(separator: ", ")). Tell the person; only they can share another app."
        }
        if shared[i].byPid, shared[i].pid.map({ NSRunningApplication(processIdentifier: $0) == nil }) ?? true {
            log("use_app", ["asked": name, "refused": "shared window closed"])
            return "The \(shared[i].name) window the person shared has closed. Tell the person; only they can share it again."
        }
        if shared[i].pid == nil || NSRunningApplication(processIdentifier: shared[i].pid!) == nil {
            shared[i].pid = Session.running(shared[i].name)?.processIdentifier
            if shared[i].pid == nil {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                p.arguments = ["-g", "-a", shared[i].place ?? shared[i].name]  // -g: opened behind, never takes the person's focus
                try? p.run(); p.waitUntilExit()
                for _ in 0..<160 where shared[i].pid == nil && !stopped(since: began) { usleep(50_000); shared[i].pid = Session.running(shared[i].name)?.processIdentifier }
                for _ in 0..<16 where !stopped(since: began) && shared[i].pid.flatMap({ targetWindow(pid: $0) }) == nil { usleep(50_000) }      // its window: at most the 0.8 s it always got
                if !stopped(since: began) { usleep(150_000) }
            }
        }
        guard shared[i].pid != nil else { return "Could not open \"\(name)\"." }
        if anyApp, !shared[i].byPid, let n = NSRunningApplication(processIdentifier: shared[i].pid!)?.localizedName, !n.isEmpty {
            if neverApp(n) { shared[i].pid = nil; return never(n) }
            shared[i].name = n      // the name it is shown by from now on
        }
        current = i
        items = []
        live = []
        // Switching to an app brings it to the front, the way it would for the person (20 Dec: "open Spotify" read the
        // window but left it behind the others, and Colin had to click it himself, which is the thing Wilco is for).
        let front = keyboardHere() || reopenInFront(shared[i].place ?? NSRunningApplication(processIdentifier: shared[i].pid!)?.bundleURL?.path ?? shared[i].name)
        log("use_app", ["asked": name, "front": front])
        return nil
    }
    /// For an app whose window did not come forward (no window open, or it sits on another Space): ask macOS to open
    /// it in front, which brings up a window the way clicking its Dock icon does.
    func reopenInFront(_ name: String) -> Bool {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-a", name]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
        return keyboardHere()
    }
    /// (text, jpeg). The picture is that one window; nothing else on the screen is captured.
    func look(besides: Int = 0) -> (String, Data?)? {      // besides: bytes of the answer that are taken already
        if shared.isEmpty { return ("No app chosen yet: give look or do an app's name (any app on this Mac).", nil) }
        if shared[current].pid == nil { shared[current].pid = Session.running(appName)?.processIdentifier }
        guard pid > 0 else { return nil }
        wake(pid)
        guard let t = targetWindow(pid: pid) else { return nil }
        scale = pictureScale(t.frame.size)
        frame = t.frame
        let t0 = Date()
        let size = CGSize(width: t.frame.width * scale, height: t.frame.height * scale)
        let picture = Picture(windowID: t.id, at: t.frame, size: size)      // taken while the list is read
        // settle() read this window a moment ago, and it was at rest then.
        if live.isEmpty || t0.timeIntervalSince(liveAt) > 0.1 || liveOf.map({ !CFEqual($0, t.ax) }) ?? true || liveFrame != t.frame { live = walk(t.ax, win: t.frame, scale: scale) }
        items = live
        title = t.title
        let t1 = Date()
        let jpeg = picture.get()
        let t2 = Date()
        var text = "App: \(appName). Window: \"\(t.title)\". Picture: \(Int(size.width)) x \(Int(size.height)) pixels.\n"
        if anyApp { text += "You may use any app on this Mac except terminals and password managers: give do (or look) its name to switch.\n" }
        else if shared.count > 1 { text += "Shared apps: " + shared.enumerated().map { $1.name + ($0 == current ? " (this one)" : "") }.joined(separator: ", ") + ". To act in another, give do its name (do with app and steps).\n" }
        let onScreen = Set(items.map { $0.label.lowercased() })
        let beyond = headings(most: 30).map(\.name).filter { !onScreen.contains($0.lowercased()) }
        if beyond.count > 1 { text += "Headings elsewhere on this page (scroll takes such words): " + String(beyond.map { clip($0, 50) }.joined(separator: "; ").prefix(500)) + "\n" }
        var count: [String: Int] = [:]
        for it in items where it.role != "text" { count[it.label.lowercased(), default: 0] += 1 }
        text += "Elements (kind, label, centre point in picture pixels). Name one by its label; an [id] is given only where labels repeat:\n"
        // A web page says most things twice: a link or button, then the same words as plain text inside it. Say it once.
        let controls = items.filter { $0.role != "text" && !$0.label.isEmpty }
        var said: Set<String> = []
        let shown = items.filter { it in
            guard it.role == "text" else { return true }
            let key = it.label.lowercased() + "|\(Int(it.rect.midX / 4))|\(Int(it.rect.midY / 4))"
            if !said.insert(key).inserted { return false }
            let c = CGPoint(x: it.rect.midX, y: it.rect.midY)
            let words = it.label.lowercased()
            return !controls.contains { $0.rect.insetBy(dx: -2, dy: -2).contains(c) && $0.label.lowercased().contains(words) }
        }
        let id = { (i: Item) -> Bool in i.role != "text" && (i.label.isEmpty || count[i.label.lowercased(), default: 0] > 1) }
        if let most = maxBytes { text += fitted(shown, id: id, room: max(2000, most - besides - text.utf8.count - 80), picture: jpeg != nil) }
        else { text += shown.map { $0.line(showId: id($0)) }.joined(separator: "\n") }
        if items.count >= walkLimit || lastWalkCut { text += "\n(The list stops here; scroll to see more of the page.)" }
        log("look", ["elements": items.count, "picture_bytes": jpeg?.count ?? 0, "window": t.title,
                     "walk_ms": Int(t1.timeIntervalSince(t0) * 1000), "capture_ms": Int(t2.timeIntervalSince(t1) * 1000)])
        return (text, jpeg)
    }
    /// Read the window again, without a picture.
    func reread() {
        guard let t = targetWindow(pid: pid) else { live = []; return }
        frame = t.frame
        scale = pictureScale(t.frame.size)
        live = walk(t.ax, win: t.frame, scale: scale)
        liveAt = Date(); liveOf = t.ax; liveFrame = t.frame; liveTitle = t.title
    }
    func gate(_ it: Item) -> String? {
        // A tab only shows a page: its name can hold any word ("httpbin.org/forms/post", "The Washington Post").
        // And words in a search box only look for something ("Search all orders", "Search the archive").
        // And a file can be called anything ("Order form.pdf"): choosing it does nothing yet.
        guard it.role != "tab", it.role != "file", needsPerson(it.label), !(it.role == "field" && forSearching(it.el)) else { return nil }
        return askOrRefuse((it.role == "field" ? "Type into" : "Press") + " \u{201C}\(clip(it.label, 40))\u{201D}", at: screenCenter(it.el), label: it.label)
    }
    /// A step that can spend, send or delete: nil when the person said yes to this one step, else why it was not done.
    /// The yes comes from the person (said out loud, heard by hear.py, or clicked on the overlay), never from the agent.
    func askOrRefuse(_ what: String, at: [Double]?, label: String) -> String? {
        if quick { return "that needs the person's yes, which is asked for elsewhere" }
        asked = true
        guard confirmOn else {
            return "Refused: \"\(label)\" can spend, send or delete, so it needs the person's own OK. It was not pressed. Tell the person what you wanted to press and stop."
        }
        let a = askPerson(what + " in \(appName)?", at: at)
        log("confirm", ["label": label, "answer": a.rawValue])
        switch a {
        case .yes: return nil
        case .no: return "The person said no, so \"\(label)\" was not pressed. Don't try another way now; say so in a few words. If they ask for it again later, try again: they will be asked again."
        // 19 Dec: a new request said while the question waited closed it as a no, and the agent then told the person
        // "you said no" again and again (a cookie box with only Agree, on a recipe site). They hadn't: they moved on.
        case .movedOn: return "The person went on to a new request without answering, so \"\(label)\" was not pressed. They did not say no: don't tell them they did. Their new request comes next; do it. If it needs this step, press it again and they will be asked again."
        case .timeout: return "The person did not answer, so \"\(label)\" was not pressed. Don't try another way now; say so in a few words. If they ask for it again later, try again: they will be asked again."
        case .stopped: return "Not done: the person said stop. Do nothing more; reply with just: Stopped."
        }
    }
    /// Two things agents name in their own words (27 of the 71 "nothing is labelled" refusals recorded 17 to 20 Dec):
    /// the browser's address bar, which Chrome lists as "Address and search bar", and a Mac app's one box without a
    /// name, which is TextEdit's document. Never a plain "Address": that could be where the person lives.
    func byPlainName(_ raw: String) -> Item? {
        let low = raw.lowercased().replacingOccurrences(of: #"^the "#, with: "", options: .regularExpression)
        let fields = live.filter { $0.role == "field" }
        if ["address bar", "address and search bar", "url bar", "location bar", "omnibox"].contains(low), browserNames.contains(appName.lowercased()) {
            return fields.first { !insideWebPage($0.el) && ($0.label.lowercased().contains("address") || $0.label.lowercased() == "smart search field") }
        }
        let unnamed = fields.filter { $0.label.isEmpty }
        guard unnamed.count == 1, !browserNames.contains(appName.lowercased()) else { return nil }
        let own = ["document", "the document", "text", "field", "text field", "text area", "body", "page"]
        return own.contains(low) || low == targetWindow(pid: pid)?.title.lowercased() ? unnamed[0] : nil
    }
    /// The element a step names, as it is NOW, or why it may not be used.
    /// A label is looked up on the live window (read again if the label is not there, or the element is gone).
    /// "e14" is an id from the list the agent was last shown, refused if that element has changed since.
    /// `words`: for something that is clicked. Then words that are only text will do too, when nothing else is called so. `place`: it is clicked with
    /// the mouse, so the words themselves are given back, not the button they stand in.
    func find(_ v: Any?, typing: Bool = false, words: Bool = false, place: Bool = false) -> (Item?, String?) {
        shows = nil
        var raw = (v as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        if let n = v as? NSNumber { raw = "e\(n.intValue)" }
        guard !raw.isEmpty else { return (nil, "that step names no element") }
        // An agent may copy the list's own line: "Save [id e11]" or "Save [e11]". Take the id, and refuse if the
        // label written beside it is not that element's label. (Seen live with Codex, 16 Dec 2026.)
        if let m = raw.range(of: #"\s*\[(id )?e\d+\]$"#, options: .regularExpression) {
            let said = String(raw[..<m.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            let id = "e" + raw[m].filter(\.isNumber)
            if !said.isEmpty, let n = Int(id.dropFirst()), let it = items.first(where: { $0.n == n }), !it.isCalled(said, cut: maxBytes != nil) {
                return (nil, "\(id) is \"\(it.label)\", not \"\(said)\". Nothing was pressed; name it by its label or by its id alone.")
            }
            raw = id
        }
        // Or the line's kind and label: tab "Corner Slice: order" (seen 18 Dec: the press failed, so it clicked).
        if let m = raw.range(of: #"^[a-z ]+ "(.+)"$"#, options: .regularExpression), m.lowerBound == raw.startIndex,
           let q = raw.firstIndex(of: "\""), Set(roleMap.values).union(["tab", "password field", "file"]).contains(String(raw[..<q]).trimmingCharacters(in: .whitespaces)) {
            raw = String(raw[raw.index(after: q)..<raw.index(before: raw.endIndex)])
        }
        let digits = raw.lowercased().hasPrefix("e") || raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
        let number = Int(raw) != nil        // "14": a day of a calendar that is only text comes before the id e14
        var attempt = 0, brought = false, last = 2, since: Date?
        while attempt < last {
            defer { attempt += 1 }
            if live.isEmpty || attempt >= 1 { reread() }
            var hits = live.filter { $0.role != "text" && $0.label.lowercased() == raw.lowercased() }
            // Text goes into the box, not the button beside it with the same name ("font size", "Search").
            let boxes = hits.filter { $0.role == "field" || $0.role == "time field" }
            if typing && boxes.count == 1 { hits = boxes }
            if hits.isEmpty, attempt >= 1, let known = byPlainName(raw) { hits = [known] }     // only after a fresh look
            if hits.isEmpty, maxBytes != nil { hits = live.filter { $0.role != "text" && $0.isCalled(raw, cut: true) } }     // a name it was shown cut short
            if hits.count > 1 {
                items = live
                return (nil, "\(hits.count) elements are labelled \"\(raw)\": \(hits.map { "e\($0.n)" }.joined(separator: ", ")). Use the id of the one you mean (the picture and centre points tell them apart).")
            }
            if let hit = hits.first {
                guard let now = readItem(hit.el, Basics(hit.el), n: hit.n, win: frame, scale: scale), now.role == hit.role, now.label == hit.label else { continue }
                if let why = gate(now) { return (nil, why) }
                return (now, nil)
            }
            guard attempt == last - 1, number || Int(digits) == nil, !stopped(since: began) else { continue }
            // Only words are called so. Many websites make their menus and choices like that, and a Mac app's list has its rows as text.
            let plain = words && raw.count <= 80 ? live.filter { $0.role == "text" && $0.label.lowercased() == raw.lowercased() } : []
            if number, plain.isEmpty { break }
            if plain.isEmpty { since = nil } else if since == nil { since = Date() }
            let takes = plain.filter { controlOf($0.el) != nil || pressOf($0.el) != nil }
            if takes.count == 1 { return clickOn(takes[0], place: place) }
            // It isn't in the window. Further up or down the page?
            // A heading says what a part of the page is about: "Contact" up here, and the link "Contact" down there is what they mean.
            let inView = plain.contains { !isTitle($0.el) } || (typing && live.contains { $0.role == "text" && asSaid($0.label) == asSaid(raw) })      // the box beside "Email" has no name: not another one far away
            if !brought, !number, !inView {
                let away = further(raw, typing: typing)
                if let el = away.first, bringIntoView(el) {
                    brought = true; usleep(40_000); reread()
                    log("further", ["found": away.count])
                    if away.count > 1 {
                        items = live
                        return (nil, "\(away.count) things further on the page are called \"\(raw)\". It was scrolled to the first one: name the one you mean by its id.")
                    }
                    last += 5; continue      // some pages glide there
                }
            }
            if brought { usleep(60_000); continue }
            // Nothing says that they take a click, and no button with that name has come up beside them: clicked all the same.
            if let s = since, Date().timeIntervalSince(s) > 0.25 || Date().timeIntervalSince(lastDone) > 1 {
                if plain.count == 1 { return clickOn(plain[0], place: place) }
                items = live
                return (nil, "\(plain.count) places in the window say \"\(raw)\": \(plain.map { "e\($0.n)" }.joined(separator: ", ")). Use the id of the one you mean (the picture and centre points tell them apart).")
            }
            // Just after a step something may still be coming up, and asking the AI again takes longer than that.
            if Date().timeIntervalSince(lastDone) < 1 || (pageNow().map { !$0.loaded } ?? false && Date().timeIntervalSince(began) < 3) {
                if let n = notices, n.pid == pid { n.listen(0.08) } else { usleep(80_000) }
                last += 1
            }
        }
        guard let n = Int(digits) else { return (nil, "nothing in the window is labelled \"\(raw)\"") }
        guard let saved = items.first(where: { $0.n == n }) else { return (nil, "There is no element e\(n) in the list you were last shown.") }
        guard let now = readItem(saved.el, Basics(saved.el), n: n, win: frame, scale: scale), now.role == saved.role, now.label == saved.label else {
            return (nil, "Element e\(n) changed since you last saw the window. It was not used.")
        }
        if now.role == "text", words { return clickOn(now, place: place) }
        if let why = gate(now) { return (nil, why) }
        return (now, nil)
    }
    /// The button or link these words stand in. It can be called something else than what it shows: a page's button says "Continue" and is named
    /// "Submit order" for people who can't see it, and that name is the one in the list.
    func controlOf(_ words: AXUIElement) -> AXUIElement? {
        let pressed: Set<String> = ["button", "link", "checkbox", "radio", "popup", "menu button", "tab", "menu item", "disclosure", "switch"]
        var el = words
        for _ in 0..<8 {
            guard let up = attr(el, kAXParentAttribute) else { return nil }
            el = up as! AXUIElement
            let role = str(el, kAXRoleAttribute) ?? ""
            if let kind = roleMap[role] { return pressed.contains(kind) ? el : nil }
            if role == "AXWebArea" || role == "AXWindow" { return nil }
        }
        return nil
    }
    var shows: String?      // find() gave back the button around the words that were asked for: these are the words
    func isTitle(_ words: AXUIElement) -> Bool {
        var el = words
        for _ in 0..<3 {
            guard let up = attr(el, kAXParentAttribute) else { return false }
            el = up as! AXUIElement
            if str(el, kAXRoleAttribute) == "AXHeading" { return true }
        }
        return false
    }
    /// Words that are to be clicked: what takes the click, once the person's yes is there if it needs one.
    func clickOn(_ it: Item, place: Bool) -> (Item?, String?) {
        guard let c = controlOf(it.el), let now = readItem(c, Basics(c), n: it.n, win: frame, scale: scale) else { return gateWords(it).map { (nil, $0) } ?? (it, nil) }
        if let why = gate(now.role == "tab" || needsPerson(now.label) || !needsPerson(it.label) ? now : it) { return (nil, why) }
        if now.secure { return (now, nil) }
        if !place { shows = it.label }
        return (place ? it : now, nil)
    }
    /// What takes the click on these words, when the page says that something does: they, or a box close around them, have a press of their own. (A page
    /// can also listen on the whole of itself: then everything on it would seem to.)
    func pressOf(_ words: AXUIElement) -> AXUIElement? {
        guard let own = axFrame(words) else { return nil }
        var el = words
        for _ in 0..<4 {
            var names: CFArray?
            AXUIElementCopyActionNames(el, &names)
            if (names as? [String] ?? []).contains(kAXPressAction) { return el }
            guard let up = attr(el, kAXParentAttribute) else { return nil }
            el = up as! AXUIElement
            guard str(el, kAXRoleAttribute) == "AXGroup", let f = axFrame(el), f.height <= max(60, own.height * 3) else { return nil }
        }
        return nil
    }
    /// For words that are clicked: what else stands in the box that takes the click counts, too ("Total $40" in the one that says "Place order").
    /// Only what reads like a button's name does, not a sentence ("Order within 2 hours for delivery on Monday"), and not a button of its own in there.
    func gateWords(_ it: Item) -> String? {
        var risky: String?, left = 60
        func go(_ el: AXUIElement, _ depth: Int) {
            left -= 1
            guard left > 0, depth < 8, risky == nil else { return }
            let v = attrs(el, [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXChildrenAttribute, kAXRoleAttribute])
            if depth > 0, let kind = roleMap[v[4] as? String ?? ""], !["text", "image"].contains(kind) { return }
            for case let s as String in v[0..<3] where s.split(separator: " ").count <= 4 && needsPerson(s) { risky = s; return }
            for k in v[3] as? [AXUIElement] ?? [] { go(k, depth + 1) }
        }
        if let box = pressOf(it.el), !CFEqual(box, it.el) { go(box, 0) }
        guard let r = risky, r != it.label else { return gate(it) }
        return askOrRefuse("Press \u{201C}\(clip(r, 40))\u{201D}", at: screenCenter(it.el), label: r)
    }
    /// Would a real click at this point meet these words, or something that lies on top of them on the same page (a cookie bar, a dialog)? If the app
    /// can't say, it counts as yes. Chrome answers from memory at first and looks only then, so its first answer doesn't count.
    func onTop(_ words: AXUIElement, _ at: CGPoint) -> Bool {
        let app = AXUIElementCreateApplication(pid), most = max(60, (axFrame(words)?.height ?? 0) * 3)
        func inside(_ a: AXUIElement, _ b: AXUIElement, _ levels: Int) -> Bool {      // a is b, or somewhere in it
            var el = a
            for _ in 0...levels {
                if CFEqual(el, b) { return true }
                guard let up = attr(el, kAXParentAttribute) else { return false }
                el = up as! AXUIElement
            }
            return false
        }
        var asked = 0
        for n in 0..<4 {
            if n > 0 { usleep(40_000) }
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(at.x), Float(at.y), &hit) == .success, let h = hit, n > 0 else { continue }
            asked += 1
            if inside(h, words, 3) || (inside(words, h, 4) && (axFrame(h)?.height ?? .infinity) <= most) { return true }
        }
        return asked == 0
    }
    func press(_ v: Any?) -> (String, Bool) {
        let (it, why) = find(v, words: true)
        byMouse = false
        guard let item = it else { log("press", ["asked": "\(v ?? "")", "refused": why ?? ""]); return (why!, false) }
        if item.role == "text" {
            guard let c = screenCenter(item.el) else { return ("\"\(item.label)\" is gone from the window", false) }
            if browserNames.contains(appName.lowercased()) { expect(sure: false, mayStay: true, form: typedHere) }
            tellOverlay(["point": c, "press": true])
            if let own = pressOf(item.el), AXUIElementPerformAction(own, kAXPressAction as CFString) == .success {
                log("press", ["element": item.n, "label": item.label, "role": "text", "ok": true, "how": "its box"])
            } else {      // the way a person does it: a real click on the words
                let at = CGPoint(x: c[0], y: c[1])
                guard frontAt(at) else { return (covered("\"\(item.label)\"") + "; nothing was clicked", false) }
                guard onTop(item.el, at) else { return ("something on the page is on top of \"\(item.label)\", so nothing was clicked: the picture shows what", false) }
                guard mouse(at, right: false, clicks: 1) else { return (covered("\"\(item.label)\"") + "; nothing was clicked", false) }
                byMouse = true
                log("press", ["element": item.n, "label": item.label, "role": "text", "ok": true, "how": "mouse"])
            }
            return ("clicked on the words \"\(item.label)\"", true)
        }
        if item.role == "field", !insideWebPage(item.el) { return putCursor(in: item) }   // a Mac app's box takes no press
        if item.role == "file" { return choose(item) }
        // A popup or menu button runs its menu inside the press, so the call would not come back until the menu
        // closes: give it a short limit and take "no answer" as "the menu is open".
        if let c = screenCenter(item.el) { tellOverlay(["point": c, "press": true]) }
        if humanCheck(item.label), let c = screenCenter(item.el) {   // the person said yes (find asked): their click
            let pt = CGPoint(x: c[0], y: c[1])
            guard frontAt(pt), mouse(pt, right: false, clicks: 1) else { return ("the box is covered by another window", false) }
            log("press", ["element": item.n, "label": item.label, "role": item.role, "ok": true, "how": "person's click"])
            return ("ticked \"\(item.label)\" with the person's yes", true)
        }
        let opensMenu = item.role == "popup" || item.role == "menu button"
        let app = AXUIElementCreateApplication(pid)
        if ["link", "button"].contains(item.role), browserNames.contains(appName.lowercased()) {
            let bar = item.role == "button" && ["back", "forward", "reload"].contains(item.label.lowercased()) && !insideWebPage(item.el)
            if bar, attr(item.el, kAXEnabledAttribute) as? Bool == false { log("press", ["element": item.n, "ok": false, "how": "grey"]); return ("\"\(item.label)\" can't be pressed: there is no page to go to", false) }
            let away = item.role == "link" && leadsAway(item.el)
            let sends = typedHere || bringsPage.firstMatch(in: item.label, range: NSRange(item.label.startIndex..., in: item.label)) != nil
            expect(sure: bar || away, mayStay: !bar, form: sends)      // a link that leads nowhere else is one more button (href="#")
        }
        if opensMenu { AXUIElementSetMessagingTimeout(app, 0.35) }
        let window = focusedWindow()
        let err = AXUIElementPerformAction(item.el, kAXPressAction as CFString)
        if opensMenu { AXUIElementSetMessagingTimeout(app, 0); usleep(150_000); live = [] }
        if item.role == "menu item" { usleep(280_000); live = [] }  // the menu takes a moment to close and apply the choice
        // "Could not complete": the app got the press and is busy with it (a question came up in the middle of it). Any other error may be one, or a panel that closed itself during the press on its
        // "Open": that one was done, too (25 Dec 2026, macOS 27.2.1). Until then the steps after it were left out, and the AI was told that nothing had been pressed.
        var ok = err == .success || err == .cannotComplete
        for _ in 0..<15 where !ok {
            var role: CFTypeRef?
            if AXUIElementCopyAttributeValue(item.el, kAXRoleAttribute as CFString, &role) == .invalidUIElement { ok = true }
            else if let now = focusedWindow(), let was = window, !CFEqual(now, was) { ok = true } else { usleep(20_000) }
        }
        log("press", ["element": item.n, "label": item.label, "role": item.role, "ok": ok, "answer": Int(err.rawValue)])
        let named = shows.map { "\"\(item.label)\", which says \"\($0)\"" } ?? "\"\(item.label)\""
        return (ok ? "pressed \(named)" : "the app did not accept a press on \(named)", ok)
    }
    /// What one click on a file does: it is chosen. Without the mouse where its list lets itself be told so, and never a click on one that is chosen already: that starts to rename it.
    func choose(_ item: Item) -> (String, Bool) {
        guard let c = screenCenter(item.el) else { return ("\"\(item.label)\" is gone from the window", false) }
        tellOverlay(["point": c, "press": true])
        // Seen in the real Finder (25 Dec 2026, macOS 27.2): among icons there is a list in a list, and only the outer one lets itself be told, with the row of the inner one; in columns
        // the list answers that it can't, and does it. So what counts is what is chosen afterwards.
        var at = item.el, row: AXUIElement?, how = "mouse"
        for _ in 0..<6 {
            guard let up = attr(at, kAXParentAttribute) else { break }
            let list = up as! AXUIElement, role = str(list, kAXRoleAttribute) ?? ""
            guard ["AXOutline", "AXTable", "AXList"].contains(role) else { if row != nil { break }; at = list; continue }
            let child = row ?? at, which = (role == "AXList" ? "AXSelectedChildren" : "AXSelectedRows") as CFString
            row = child; at = list
            var can = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(list, which, &can) == .success, can.boolValue else { continue }
            func chosen() -> Bool { let all = attr(list, which as String) as? [AXUIElement] ?? []; return all.count == 1 && CFEqual(all[0], child) }
            if chosen() { how = "was so" } else {
                AXUIElementSetAttributeValue(list, which, [child] as CFArray)
                for _ in 0..<15 where how == "mouse" { if chosen() { how = "its list" } else { usleep(20_000) } }
            }
            if how != "mouse" { AXUIElementSetAttributeValue(list, kAXFocusedAttribute as CFString, kCFBooleanTrue) }      // the next key is for it
            break
        }
        if how == "mouse" {
            let at = CGPoint(x: c[0], y: c[1])
            guard frontAt(at), mouse(at, right: false, clicks: 1) else { return (covered("\"\(item.label)\"") + "; nothing was clicked", false) }
            byMouse = true
        }
        log("press", ["element": item.n, "label": item.label, "role": "file", "ok": true, "how": how])
        return (how == "was so" ? "\"\(item.label)\" was chosen already" : "chose \"\(item.label)\"", true)
    }
    /// When what is being done now was asked for: a stop after that ends it, also in the middle of one (22 Dec: "stop" while it
    /// typed a page let it type all of it, eight seconds; and a new request took the stop file away, so the old steps went on).
    var began = Date()
    /// How many letters it typed: fewer than there are when the person said stop meanwhile.
    @discardableResult
    func typeKeys(_ text: String) -> Int {
        for (n, ch) in text.enumerated() {
            if n % 8 == 0 && stopped(since: began) { return n }
            var u = Array(String(ch).utf16)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: &u)
                e?.postToPid(pid)
            }
            usleep(4_000)
        }
        return text.count
    }
    func cutShort(_ n: Int, _ text: String) -> (String, Bool) {
        log("type", ["chars": n, "of": text.count, "stopped": true])
        return ("typed \(n) of \(text.count) characters, then the person said stop. Do nothing more; reply with just: Stopped.", false)
    }
    /// The keyboard is in a Mac app's document (a letter, an email being written) and not in this one-line box.
    /// Never so for a box in a web page or a browser's own bar: those take the keyboard when asked.
    func documentHasKeyboard(insteadOf box: AXUIElement) -> Bool {
        guard str(box, kAXRoleAttribute) != "AXTextArea", !browserNames.contains(appName.lowercased()), !insideWebPage(box),
              let f = attr(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute) else { return false }
        let el = f as! AXUIElement
        guard !CFEqual(el, box), ["AXTextArea", "AXWebArea"].contains(str(el, kAXRoleAttribute) ?? "") else { return false }
        if let a = axFrame(el), let b = axFrame(box), b.insetBy(dx: -4, dy: -4).contains(a) { return false }   // the box's own editor
        return true
    }
    enum Keyboard { case there, clicked, elsewhere }
    /// Put the keyboard in a box, and be sure of it. TextEdit's font size box takes text but not the keyboard, which
    /// stayed in the document: the Return that came next went there, with everything selected, so "make it bigger"
    /// replaced the person's whole text with an empty line (most uses of that box, 18 to 20 Dec; reproduced 21 Dec).
    /// Such a box is clicked, as a person would. `elsewhere`: it still would not take it, so nothing may be typed.
    func giveKeyboard(to el: AXUIElement) -> Keyboard {
        AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard documentHasKeyboard(insteadOf: el) else { return .there }
        usleep(60_000)
        guard documentHasKeyboard(insteadOf: el) else { return .there }
        guard let f = axFrame(el) else { return .elsewhere }
        let at = CGPoint(x: f.minX + min(f.width / 3, 12), y: f.midY)       // on its text, not the arrow at its end
        guard frontAt(at), mouse(at, right: false, clicks: 1) else { return .elsewhere }
        for _ in 0..<10 { usleep(30_000); if !documentHasKeyboard(insteadOf: el) { return .clicked } }
        return .elsewhere
    }
    func putCursor(in item: Item) -> (String, Bool) {
        let got = giveKeyboard(to: item.el)
        log("click", ["element": item.n, "label": item.label, "how": "focus", "ok": got != .elsewhere])
        return got == .elsewhere ? ("\"\(item.label)\" did not take the keyboard, which is still in the document", false) : ("put the cursor in \"\(item.label)\"", true)
    }
    func type(_ v: Any?, _ text: String) -> (String, Bool) {
        let (it, why) = find(v, typing: true)
        guard let item = it else { log("type", ["asked": "\(v ?? "")", "refused": why ?? ""]); return (why!, false) }
        let n = item.n
        if item.secure { log("type", ["element": n, "refused": "password field"]); return ("Refused: \"\(item.label)\" is a password field. The person types passwords themselves.", false) }
        if let c = screenCenter(item.el) { tellOverlay(["point": c, "press": false, "typing": text]) }
        if item.role == "time field" { return typeTime(item, text) }
        guard item.role == "field" else { return ("\"\(item.label)\" is a \(item.role), not a text field", false) }
        let keyboard = giveKeyboard(to: item.el)
        guard keyboard != .elsewhere else {
            log("type", ["element": n, "label": item.label, "chars": text.count, "ok": false, "how": "no keyboard"])
            return ("\"\(item.label)\" did not take the keyboard, so nothing was typed. Use a menu command instead", false)
        }
        let had = str(item.el, kAXRoleAttribute) == "AXTextArea" ? ((attr(item.el, kAXValueAttribute) as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) : ""
        // A box that had to be clicked gets its text as keys: it uses only what is typed into it.
        var ok = keyboard == .there && AXUIElementSetAttributeValue(item.el, kAXValueAttribute as CFString, text as CFString) == .success
        var how = "set"
        var landed = false
        for _ in 0..<6 where ok && !landed {  // a web page takes a moment to show a value it accepted
            usleep(60_000)
            landed = (attr(item.el, kAXValueAttribute) as? String) == text
        }
        if !ok || !landed {  // the field did not take it: select what is there and type it key by key
            _ = key("cmd+a"); usleep(60_000); keyboardHere(); how = "keys"
            let n = typeKeys(text)
            if n < text.count { return cutShort(n, text) }
            var now = ""
            for _ in 0..<8 { usleep(60_000); now = (attr(item.el, kAXValueAttribute) as? String) ?? ""; if now == text { break } }
            ok = now == text || now.hasSuffix(text) || attr(item.el, kAXValueAttribute) == nil   // some fields never say
            if !ok {
                log("type", ["element": n, "label": item.label, "chars": text.count, "ok": false, "how": how])
                return ("typed \(text.count) characters into \"\(item.label)\", but the field now shows \"\(clip(now, 60))\": check it", false)
            }
        }
        log("type", ["element": n, "label": item.label, "chars": text.count, "ok": ok, "how": how])
        // The list shows only the start of a long text, so an agent may not know what it typed over: say so.
        let over = had.isEmpty || text.contains(had) ? "" : " in place of the \(had.count) that were there" + (insideWebPage(item.el) ? "" : " (key cmd+z brings them back)")
        return ("typed \(text.count) characters into \"\(item.label)\"\(over)", ok)
    }
    /// The parts of a web page's time box (hours, minutes, AM/PM), in order.
    func timeParts(_ el: AXUIElement) -> [AXUIElement] {
        var out: [AXUIElement] = []
        func go(_ e: AXUIElement, _ d: Int) {
            if d > 6 { return }
            for k in attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                if str(k, kAXRoleAttribute) == "AXIncrementor" { out.append(k) } else { go(k, d + 1) }
            }
        }
        go(el, 0)
        return out
    }
    func partText(_ e: AXUIElement) -> String {
        if let s = str(e, "AXValueDescription"), !s.isEmpty { return s }
        if let v = attr(e, kAXValueAttribute) { return "\(v)" }
        return ""
    }
    /// A web page's time box (<input type=time>) has no text to set: Chrome shows it as hours, minutes and AM/PM
    /// parts that take keys. 19 Dec: it was missing from the list, so in the demo the agent clicked at it by position
    /// and typed four times (13 s) before 7:30 PM stuck. Now it is listed, and "7:30 PM", "19:30" or "730pm" is keyed
    /// into its first part as Chrome expects (07, 30, p), then read back.
    func typeTime(_ item: Item, _ text: String) -> (String, Bool) {
        let t = text.lowercased().replacingOccurrences(of: ".", with: "")
        guard let m = t.range(of: #"^\s*(\d{1,2})(?:[:\s]?(\d{2}))?\s*([ap])?m?\s*$"#, options: .regularExpression), m.lowerBound == t.startIndex,
              let re = try? NSRegularExpression(pattern: #"^\s*(\d{1,2})(?:[:\s]?(\d{2}))?\s*([ap])?m?\s*$"#),
              let g = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) else {
            log("type", ["element": item.n, "label": item.label, "refused": "not a time"])
            return ("\"\(item.label)\" is a time box: give a time like 7:30 PM or 19:30", false)
        }
        func grp(_ i: Int) -> String? { let r = g.range(at: i); return r.location == NSNotFound ? nil : (t as NSString).substring(with: r) }
        var h = Int(grp(1)!)!, mi = Int(grp(2) ?? "0")!
        var ap = grp(3)
        let parts = timeParts(item.el)
        let twelve = parts.count >= 3
        guard h < 24, mi < 60, !parts.isEmpty else {
            log("type", ["element": item.n, "label": item.label, "refused": parts.isEmpty ? "no parts" : "bad time"])
            return (parts.isEmpty ? "\"\(item.label)\" took no keys: try a click on it, then text alone" : "\(text) is not a time", false)
        }
        if twelve {
            if h > 12 { h -= 12; ap = "p" } else if h == 12 && ap == nil { ap = "p" } else if h == 0 { h = 12; ap = "a" }
        } else if let a = ap {
            if a == "p" && h < 12 { h += 12 } else if a == "a" && h == 12 { h = 0 }
            ap = nil
        }
        AXUIElementSetAttributeValue(parts[0], kAXFocusedAttribute as CFString, kCFBooleanTrue)
        usleep(80_000)
        keyboardHere()
        typeKeys(String(format: "%02d%02d", h, mi) + (twelve ? (ap ?? "") : ""))
        usleep(150_000)
        let now = parts.map(partText).joined(separator: " ")
        let want = [String(format: "%02d", h), String(format: "%02d", mi)]
        let ok = parts.count >= 2 && Int(partText(parts[0])) == h && Int(partText(parts[1])) == mi
        log("type", ["element": item.n, "label": item.label, "how": "time", "ok": ok, "shows": now])
        if !ok { return ("keyed \(want.joined(separator: ":")) into \"\(item.label)\", but it shows \(now): check it", false) }
        return ("\"\(item.label)\" now shows \(now)" + (twelve && ap == nil ? " (AM or PM was not said, so that part was left as it was)" : ""), true)
    }
    /// True when the element sits inside a web page's content, not in the browser's own bars (Find, address).
    func insideWebPage(_ el: AXUIElement) -> Bool {
        var cur: AXUIElement? = el
        for _ in 0..<40 {
            guard let c = cur, let p = attr(c, kAXParentAttribute) else { return false }
            let parent = p as! AXUIElement
            if str(parent, kAXRoleAttribute) == "AXWebArea" { return true }
            cur = parent
        }
        return false
    }
    /// True when the element's form holds only buttons that never commit anything, so Return there just runs the
    /// form's own harmless action (20 Dec: OpenStreetMap's directions form, "Close" and "Reverse Directions", made
    /// every model stop at "Press Return in From"). Anything unknown asks: no form found, a form with no buttons,
    /// any other button name, a form too big to read, or a Mac whose role names are in another language.
    func formOnlyHarmless(_ el: AXUIElement) -> Bool {
        let harmless: Set<String> = ["close", "reverse directions", "reverse", "swap", "search", "find",
                                     "clear", "cancel", "zoom in", "zoom out"]
        var cur: AXUIElement? = el
        var form: AXUIElement? = nil
        for _ in 0..<12 {
            guard let c = cur, let p = attr(c, kAXParentAttribute) else { return false }
            let parent = p as! AXUIElement
            if str(parent, kAXRoleAttribute) == "AXWebArea" { return false }
            if str(parent, kAXRoleDescriptionAttribute)?.lowercased() == "form" { form = parent; break }
            cur = parent
        }
        guard let form else { return false }
        var buttons: [String] = []
        var seen = 0
        func walk(_ e: AXUIElement, _ depth: Int) -> Bool {
            seen += 1
            if seen > 400 || depth > 20 { return false }
            let role = str(e, kAXRoleAttribute) ?? ""
            if role == "AXButton" || role == "AXLink" && str(e, kAXSubroleAttribute) == "AXButton" {
                let name = (str(e, kAXTitleAttribute) ?? "").isEmpty ? (str(e, kAXDescriptionAttribute) ?? "") : (str(e, kAXTitleAttribute) ?? "")
                buttons.append(name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines))
            }
            for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] where !walk(c, depth + 1) { return false }
            return true
        }
        guard walk(form, 0), !buttons.isEmpty else { return false }
        return buttons.allSatisfy { harmless.contains($0) }
    }
    func key(_ name: String) -> (String, Bool) {
        let k = name.lowercased().replacingOccurrences(of: " ", with: "")
        // Any key with any modifiers (18 Dec: full use of the Mac). The ones that quit, close, send or delete at once
        // wait for the person's yes, like a press of such a button.
        guard let (code, flags, canon) = parseKey(k) else {
            log("key", ["key": name, "refused": "unknown"])
            return ("No key \"\(name)\". Write it like cmd+shift+t, ctrl+cmd+f, option+left, f5, return.", false)
        }
        // Closing a browser tab the person asked to close needs no second yes: a tab comes back with shift+cmd+t.
        let tabClose = canon == "cmd+w" && browserNames.contains(appName.lowercased())
        if !tabClose, let risk = riskyKeys[canon], let why = askOrRefuse("Press \(canon) (\(risk))", at: nil, label: canon + " " + risk) {
            log("key", ["key": canon, "refused": "risky"]); return (why, false)
        }
        if ["cmd+o", "cmd+down"].contains(canon), let no = wontOpenChosen() { log("key", ["key": canon, "refused": "runs"]); return (no, false) }
        if ["return", "enter", "space"].contains(k), let f = attr(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute) {
            let el = f as! AXUIElement
            // The name the list would give it: an empty title falls through to the description (Chrome names
            // aria-label buttons there), so a focused "Place order" button can't be pressed with Return unasked.
            var label = ""
            for a in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute] where label.isEmpty {
                label = str(el, a) ?? ""
            }
            let role = str(el, kAXRoleAttribute) ?? ""
            let isField = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role)
            // Return in a message or comment box sends it. Search and address fields are fine, and so is a document
            // (TextEdit, Pages, Notes): there Return is a new line. A multi-line box counts as a message box only in
            // a browser (a web chat or comment box) or a chat or mail app.
            let app = appName.lowercased()
            let plainWords = !label.lowercased().contains("search") && !label.lowercased().contains("address")
            let sends = k != "space" && isField && plainWords
                && ((role == "AXTextArea" && (browserNames.contains(app) || chatApps.contains(app)))
                    || composeWords.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil)
            // Return in a one-line box on a web page submits its form (20 Dec: a date box sent a whole sign-up form).
            // A search box and a list box (Return picks the choice) are fine. "Address" is not exempt here: the
            // browser's address bar is never inside the page, while a "Delivery address" or "Email address" box is.
            let notSearch = !label.lowercased().contains("search")
            let submits = !sends && k != "space" && role == "AXTextField" && notSearch && browserNames.contains(app)
                && str(el, kAXSubroleAttribute) != "AXSearchField" && insideWebPage(el) && !formOnlyHarmless(el)
            if (needsPerson(label) && !(isField && forSearching(el))) || sends || submits,
               let why = askOrRefuse(sends ? "Press Return in \u{201C}\(clip(label.isEmpty ? "the text box" : label, 40))\u{201D}? It may send it"
                                     : submits ? (label.isEmpty ? "Press Return to submit the form" : "Press Return in \u{201C}\(clip(label, 40))\u{201D} to submit the form")
                                     : "Press \(name.capitalized) on \u{201C}\(clip(label, 40))\u{201D}",
                                     at: screenCenter(el), label: label) {
                log("key", ["key": name, "refused": label])
                return (why, false)
            }
        }
        keyboardHere()
        // Each of these asks for a page anew: also Return after cmd+t, or after a button that only opened the search box (25 Dec 2026).
        if browserNames.contains(appName.lowercased()) {
            if canon == "cmd+[" || canon == "cmd+]" {
                let way = canon == "cmd+[" ? "back" : "forward"
                if let b = barButton(way), attr(b, kAXEnabledAttribute) as? Bool == false { return ("there is no page to go \(way) to", false) }
                expect(sure: true)
            }
            else if canon == "cmd+r" { expect(sure: true) }
            else if canon == "cmd+t" { expect(sure: false, blankToo: true) }
            else if canon == "return" || canon == "enter", let f = attr(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute) {
                let el = f as! AXUIElement, kind = roleMap[str(el, kAXRoleAttribute) ?? ""] ?? "", name = nameOf(el).lowercased()
                if insideWebPage(el) { expect(sure: false, mayStay: ["field", "button", "link"].contains(kind), form: true) }
                else if kind == "field" {      // the browser's own: its address bar, or the box for finding words on the page, which brings none
                    if name.contains("address") || name == "smart search field" { if str(el, kAXValueAttribute)?.isEmpty == false { expect(sure: true) } }
                    else if name.range(of: #"^\W*(find|search in)\b"#, options: .regularExpression) != nil { due = nil }
                    else { expect(sure: false, mayStay: true, form: true) }
                }
            }
        }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.postToPid(pid)
        }
        log("key", ["key": canon])
        return ("key \(canon)", true)
    }
    /// "Click Save.", from the person's own mouth: the one thing in the window that is called so, however it is written. None, or
    /// two of them, or a text box: not for these hands. `on`: a box or a choice ends up ticked, or not ticked, whatever it was.
    func tap(_ names: [String], on: Bool?) -> (String, Bool) {
        let want = Set(names.map(asSaid)).subtracting([""])
        if live.isEmpty || on != nil { reread() }
        func said(_ i: Item) -> Bool { want.contains(asSaid(i.label)) || (i.role == "file" && want.contains(asSaid((i.label as NSString).deletingPathExtension))) }      // "Budget" for Budget.xlsx
        func called() -> [Item] { live.filter { $0.role != "text" && said($0) } }
        var hits = called()
        // Read a moment ago: is it still what it was? A "Next" may have become a "Submit" meanwhile.
        if hits.count != 1 || !(readItem(hits[0].el, Basics(hits[0].el), n: 0, win: frame, scale: scale).map(said) ?? false) { reread(); hits = called() }
        guard hits.count == 1, let it = hits.first, !it.secure, !["field", "time field"].contains(it.role) else { return ("\(hits.count) things to press are called that", false) }
        if let on = on {
            guard ["checkbox", "radio", "switch"].contains(it.role), on || it.role != "radio" else { return ("that is no box to tick", false) }
            if (it.value == "1") == on { tapped = it.label; return ("\"\(it.label)\" was so already", true) }
        }
        // One misheard word, and something is closed or gone that the AI would have thought about first.
        // "Exit full screen" is what they asked for: it is the film's own button, and only takes it back into its page.
        // The same for what costs money, ends something they pay for, writes over something or lets somebody in, as far as `askFirst` doesn't know it.
        if it.role != "file", it.label.range(of: #"^\W*(close|quit|exit(?!\W+full\W?screen)|leave|end|hang up|clear|turn off|disable|don.?t save)\b|^\W*book\W*$|\b(re-?start|re-?boot|shut\W?down|log\W?off|deactivate|cancel (?!and\b|or\b)\w+|replace|overwrite|format|donate|bid|book (now|it|this|a|your)|check\W?out(?! \w)|trial(?! \w)|withdraw|bin|approve|allow|authori[sz]e|grant|reply (to )?all|upgrade|renew)\b"#,
                          options: [.regularExpression, .caseInsensitive]) != nil { return ("\"\(it.label)\" is for the AI", false) }
        items = live
        let r = press(it.label == it.label.trimmingCharacters(in: .whitespaces) ? it.label : "e\(it.n)")
        guard r.1, let want = on else { if r.1 { tapped = it.label }; return r }
        for i in 0..<14 {      // is it ticked now? Some are drawn anew when they are pressed.
            usleep(30_000)
            if i % 4 == 3 { reread() }
            if let now = readItem(it.el, Basics(it.el), n: 0, win: frame, scale: scale) ?? called().first, (now.value == "1") == want { tapped = it.label; return r }
        }
        return ("\"\(it.label)\" was pressed and doesn't show it", false)
    }
    /// "Zoom in.": a map's own button when the window has one, else the page. 25 Dec: on a map the page got bigger, and the map stayed as it was.
    /// `page`: "Make the page bigger.", so never the map. `it`: "Make it bigger.", which may be about the words being written, or about a film. Both: "Make the font bigger.",
    /// so neither the map nor the film.
    func zoom(_ way: String, times: Int, page: Bool = false, it: Bool = false) -> (String, Bool) {
        let win = targetWindow(pid: pid)?.frame ?? frame      // as it is now: the first command after a start has read no window yet
        let seen = pageNow().flatMap { axFrame($0.el) }.map(win.intersection) ?? win
        func buttons(_ words: String, _ called: (String) -> Bool) -> [AXUIElement] {
            onPage(words).filter { el in ["AXButton", "AXLink"].contains(str(el, kAXRoleAttribute) ?? "") && called(nameOf(el)) && (axFrame(el).map(seen.intersects) ?? false) }
        }
        if it {
            if let f = attr(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute).map({ $0 as! AXUIElement }), takesText(f), insideWebPage(f), str(f, kAXValueAttribute)?.isEmpty == false { return ("they may mean what they are writing", false) }
            if !page, !buttons("full", { $0.range(of: #"^\W*((enter|exit|view|go) )?full\W?screen\b"#, options: [.regularExpression, .caseInsensitive]) != nil }).isEmpty { return ("they may mean the film", false) }
        }
        if !page {
            let own = buttons(way == "out" ? "Zoom out" : "Zoom in") { asSaid($0) == (way == "out" ? "zoomout" : "zoomin") }
            guard own.count < 2 else { return ("two things here have a button for that", false) }
            if let b = own.first { let ok = AXUIElementPerformAction(b, kAXPressAction as CFString) == .success; log("press", ["label": nameOf(b), "how": "zoom", "ok": ok]); return ok ? ("zoomed \(way)", true) : ("its button didn't take it", false) }
        }
        for _ in 0..<max(1, times) { let r = key(way == "out" ? "cmd+-" : "cmd+="); if !r.1 { return r } }
        return ("zoomed \(way)", true)
    }
    /// Can words be put in here?
    func takesText(_ el: AXUIElement) -> Bool {
        if attr(el, "AXEditableAncestor") != nil || attr(el, "AXHighestEditableAncestor") != nil { return true }
        guard ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(str(el, kAXRoleAttribute) ?? "") else { return false }
        var can = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &can) != .success || can.boolValue
    }
    /// "Paste.": into the box that has the keyboard. Where there is none a browser does nothing at all, and any other app says in its Edit menu whether
    /// it can (files in Finder, a cell of a table).
    func paste() -> (String, Bool) {
        guard NSPasteboard.general.types?.isEmpty == false else { return ("there is nothing to paste", false) }
        let f = attr(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute).map { $0 as! AXUIElement }
        if !(f.map(takesText) ?? false) {
            if browserNames.contains(appName.lowercased()) { return ("the keyboard is in no text box", false) }
            if let m = menuItem("Edit", ["paste"]), attr(m, kAXEnabledAttribute) as? Bool == false { return ("nothing here takes it now", false) }
        }
        return key("cmd+v")
    }
    /// "Reopen the tab.": when none was closed the key does nothing.
    func reopenTab() -> (String, Bool) {
        let was = pageNow(), w = focusedWindow(), r = key("cmd+shift+t")
        guard r.1 else { return r }
        for _ in 0..<30 {
            usleep(40_000)
            if let now = focusedWindow(), w.map({ !CFEqual($0, now) }) ?? true { return ("the tab is back", true) }
            if let p = pageNow(), was.map({ !CFEqual($0.el, p.el) }) ?? true { return ("the tab is back", true) }
        }
        return ("no tab came back", false)
    }
    func menuItem(_ menu: String, _ names: [String]) -> AXUIElement? {
        func inside(_ e: AXUIElement) -> [AXUIElement] { attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
        guard let bar = attr(AXUIElementCreateApplication(pid), kAXMenuBarAttribute), let one = inside(bar as! AXUIElement).first(where: { str($0, kAXTitleAttribute) == menu }) else { return nil }
        let all = inside(one).flatMap(inside)
        for n in names { if let it = all.first(where: { asSaid(str($0, kAXTitleAttribute) ?? "") == n }) { return it } }
        return nil
    }
    func copy() -> (String, Bool) {
        let before = NSPasteboard.general.changeCount
        let r = key("cmd+c")
        guard r.1 else { return r }
        for _ in 0..<25 { usleep(20_000); if NSPasteboard.general.changeCount != before { return ("copied", true) } }
        return ("nothing was selected to copy", false)
    }
    /// "Make a new document.", from the person's own mouth: the command called so in the app's File menu, where every app has it ("New", "New Note").
    func makeNew(_ kind: String) -> (String, Bool) {
        let called = ["document": ["new", "newdocument", "newblankdocument", "newfile", "newtextfile"], "note": ["newnote"], "message": ["newmessage", "newemail", "newmailmessage", "newmail"], "window": ["newwindow"], "folder": ["newfolder"]][kind] ?? []
        guard let item = menuItem("File", called), (attr(item, kAXChildrenAttribute) as? [AXUIElement] ?? []).isEmpty, attr(item, kAXEnabledAttribute) as? Bool ?? true else { return ("no such thing to make in \(appName)", false) }
        keyboardHere(); wake(pid)
        let ok = AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
        log("menu", ["label": "File > \(str(item, kAXTitleAttribute) ?? "")", "ok": ok])
        if ok { usleep(250_000); live = [] }
        return ok ? ("made a new \(kind)", true) : ("\(appName) didn't take it", false)
    }
    /// The app the person has in front of them, if it is one that may be used and has a window.
    func takeFront() -> Bool {
        guard let p = frontPid(), targetWindow(pid: p) != nil else { return false }
        func take(_ i: Int) -> Bool { if i != current { current = i; items = []; live = [] }; return true }
        if let i = shared.firstIndex(where: { $0.pid == p }) { return take(i) }
        guard let name = NSRunningApplication(processIdentifier: p)?.localizedName, !neverApp(name) else { return false }
        if let i = shared.firstIndex(where: { !$0.byPid && $0.name.lowercased() == name.lowercased() }) { shared[i].pid = p; items = []; live = []; return take(i) }
        guard anyApp else { return false }
        shared.append(Shared(name: name, pid: p))
        return take(shared.count - 1)
    }
    /// Scrolls the biggest scrolling area of the window by its own scroll bar; a page without one gets Page Down/Up.
    func scroll(_ dir: String) -> (String, Bool) {
        if frame.width <= 0 { reread() }
        guard frame.width > 0, let t = targetWindow(pid: pid) else { return ("look first", false) }
        let end = ["top": 0.0, "bottom": 1.0][dir.lowercased()]
        let up = dir.lowercased() == "up" || end == 0
        var best: (AXUIElement, CGFloat)?
        var seen = 0
        func go(_ el: AXUIElement, _ depth: Int) {
            if depth > 30 || seen > 4000 { return }
            seen += 1
            let role = str(el, kAXRoleAttribute) ?? ""
            if role == "AXScrollArea", let f = axFrame(el), attr(el, kAXVerticalScrollBarAttribute) != nil {
                if best == nil || f.width * f.height > best!.1 { best = (el, f.width * f.height) }
            }
            for k in shownKids(el, role) { go(k, depth + 1) }
        }
        go(t.ax, 0)
        if let area = best, let bar = attr(area.0, kAXVerticalScrollBarAttribute), let v = attr(bar as! AXUIElement, kAXValueAttribute) as? NSNumber {
            let next = end ?? min(1, max(0, v.doubleValue + (up ? -0.25 : 0.25)))
            if AXUIElementSetAttributeValue(bar as! AXUIElement, kAXValueAttribute as CFString, NSNumber(value: next)) == .success {
                log("scroll", ["dir": up ? "up" : "down", "how": "bar", "to": next])
                return ("scrolled \(dir) (now \(Int(next * 100))% of the way down)", true)
            }
        }
        if end != nil {        // the keys for it move the cursor instead where text is being written, and open a file in Finder
            guard browserNames.contains(appName.lowercased()) else { return ("nothing here has a scroll bar to go to the \(dir.lowercased()) with", false) }
            if let f = attr(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute), ["AXTextField", "AXTextArea", "AXComboBox"].contains(str(f as! AXUIElement, kAXRoleAttribute) ?? "") {
                return ("the keyboard is in a text box", false)
            }
            let marks = placesNow(), r = key(up ? "cmd+up" : "cmd+down"), inside = r.1 && !moved(marks) && scrollInside(up: up, end: true)
            log("scroll", ["dir": dir.lowercased(), "how": inside ? "inside" : "key"])
            return ("scrolled to the \(dir)", r.1)
        }
        let marks = placesNow(), r = key(up ? "pageup" : "pagedown"), inside = r.1 && !moved(marks) && scrollInside(up: up, end: false)
        log("scroll", ["dir": up ? "up" : "down", "how": inside ? "inside" : "page key"])
        return ("scrolled \(dir) one page", r.1)
    }
    /// Everything on the page in its order, which of it shows, and the largest part that shows in one piece.
    func mainPart() -> (all: [AXUIElement], shows: [Bool], part: Range<Int>)? {
        guard let p = pageNow(), let showing = inView(p.el, frame) else { return nil }
        struct Ref: Hashable { let el: AXUIElement; static func == (a: Ref, b: Ref) -> Bool { CFEqual(a.el, b.el) }; func hash(into h: inout Hasher) { h.combine(CFHash(el)) } }
        let all = onPage(nil, most: 5000), seen = Set(showing.map { Ref(el: $0) }), shows = all.map { seen.contains(Ref(el: $0)) }
        var best: (Range<Int>, CGFloat)?, i = 0
        while i < all.count {
            guard shows[i] else { i += 1; continue }
            var j = i, area: CGFloat = 0
            while j < all.count, shows[j] {
                let b = Basics(all[j], kids: false)
                if ["AXStaticText", "AXButton", "AXImage", "AXLink"].contains(b.role), let f = b.frame { area += f.width * f.height }
                j += 1
            }
            if best == nil || area > best!.1 { best = (i..<j, area) }
            i = j
        }
        return best.map { (all, shows, $0.0) }
    }
    /// Where some of the things on the page are that show (a dozen of them, from all over it).
    func placesNow() -> [(AXUIElement, CGRect)] {
        guard let p = pageNow(), let all = inView(p.el, frame), all.count > 1 else { return [] }
        return stride(from: 0, to: all.count, by: max(1, all.count / 12)).compactMap { i in axFrame(all[i]).map { (all[i], $0) } }
    }
    /// Has the page moved since? It begins to within 20 ms.
    func moved(_ marks: [(AXUIElement, CGRect)]) -> Bool {
        guard !marks.isEmpty else { return true }
        let until = Date().addingTimeInterval(0.15)
        repeat { usleep(8_000); if marks.contains(where: { m in axFrame(m.0).map { $0 != m.1 } ?? true }) { return true } } while Date() < until
        return false
    }
    /// The page's keys move the page. In many sites something in it scrolls instead (a mail list, a chat, the text of a dialog), and then nothing had happened at all. So: to what comes next in there.
    /// What shows stands together in the page's order; the largest such part is what they look at, and what comes right after it (or before it) is out of sight in the same list.
    func scrollInside(up: Bool, end: Bool) -> Bool {
        guard let (all, shows, part) = mainPart() else { return false }
        let to = up ? (end ? 0 : part.lowerBound - part.count) : (end ? all.count - 1 : part.upperBound + part.count - 1)
        var k = up ? part.lowerBound - 1 : part.upperBound
        guard all.indices.contains(k), !shows[k] else { return false }
        // Does that belong to what they look at? A menu beside the text that comes next to it in the page's order has a place of its own: at the end of a page it stays where it is.
        let leaf: (AXUIElement) -> CGRect? = { let b = Basics($0, kids: false); return ["AXStaticText", "AXButton", "AXImage", "AXLink"].contains(b.role) ? b.frame : nil }
        let next = (up ? Array(all[max(0, k - 40)...k]) : Array(all[k...min(all.count - 1, k + 40)])).compactMap(leaf).reduce(CGRect.null) { $0.union($1) }
        let there = all[part].compactMap(leaf), same = there.filter { $0.midX > next.minX && $0.midX < next.maxX }, box = same.reduce(CGRect.null) { $0.union($1) }
        func size(_ f: [CGRect]) -> CGFloat { f.reduce(0) { $0 + $1.width * $1.height } }
        guard size(same) > size(there) * 0.4 else { return false }
        // And it goes on below when they want to go down: a menu that waits above the window's edge ("Skip to the text") comes last in some pages, and would pull them back to the top.
        guard up ? next.minY <= box.minY + 4 : next.maxY >= box.maxY - 4 else { return false }
        // Only as far as what is out of sight goes on.
        while up ? k > max(0, to) : k < min(all.count - 1, to), !shows[k + (up ? -1 : 1)] { k += up ? -1 : 1 }
        return bringIntoView(all[k])
    }
    /// A click lands on the listed element under that point when there is one (pressed the reliable way, and held
    /// to the same rules as a press); only a point with nothing listed under it gets a real mouse click.
    func click(_ x: Double, _ y: Double) -> (String, Bool) {
        if live.isEmpty { reread() }
        guard frame.width > 0 else { return ("the app has no window open", false) }
        let pt = CGPoint(x: frame.minX + x / scale, y: frame.minY + y / scale)
        guard frame.contains(pt) else { return ("that point is outside the app's window; nothing was clicked", false) }
        let under = live.filter { $0.role != "text" && $0.rect.contains(CGPoint(x: x, y: y)) }
            .min { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }
        if let hit = under {
            if hit.secure {
                log("click", ["x": x, "y": y, "refused": hit.label])
                return ("Refused: that point is on \"\(hit.label)\", a password field. The person types passwords themselves.", false)
            }
            if hit.role != "tab", needsPerson(hit.label), let why = askOrRefuse("Press \u{201C}\(clip(hit.label, 40))\u{201D}", at: screenCenter(hit.el), label: hit.label) {
                log("click", ["x": x, "y": y, "refused": hit.label])
                return (why, false)
            }
            if ProcessInfo.processInfo.environment["VD_RAW_CLICK"] == nil {
                if hit.role == "field" { return putCursor(in: hit) }
                if AXUIElementPerformAction(hit.el, kAXPressAction as CFString) == .success {
                    log("click", ["x": x, "y": y, "label": hit.label, "how": "press", "ok": true])
                    return ("clicked \"\(hit.label)\"", true)
                }
            }
        }
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: .left)?.postToPid(pid)
            usleep(20_000)
        }
        log("click", ["x": x, "y": y, "how": "mouse"])
        return ("sent a mouse click to the point (\(Int(x)), \(Int(y))), where nothing is listed; an app in the background may ignore it, so check the window below", true)
    }
    /// Steps run strictly in the order given, one after another, and stop at the first one that fails.
    // ---- full use of the Mac (18 Dec, Colin: "we'd want them to have full functionality"): the app's own menus,
    // moving and sizing windows, and dragging. Each keeps the same rules: spend, send, delete, quit and close wait for
    // the person's yes; password fields are never touched.

    /// {"menu": "Move Tab to New Window"} or {"menu": "View > Zoom In"}: any command in the app's menu bar, pressed
    /// without opening the menu. Most things a person does with the mouse have a menu command.
    func postKey(_ code: CGKeyCode) { for d in [true, false] { CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: d)?.postToPid(pid) } }
    func menu(_ asked: String) -> (String, Bool) {
        keyboardHere()   // a background app's menus grey out: they act on the front window
        let app = AXUIElementCreateApplication(pid)
        guard let bar = attr(app, kAXMenuBarAttribute) else { return ("\(appName) has no menu bar", false) }
        let want = asked.split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        func title(_ e: AXUIElement) -> String { (str(e, kAXTitleAttribute) ?? "").replacingOccurrences(of: "\u{2026}", with: "...") }
        func norm(_ t: String) -> String { t.lowercased().replacingOccurrences(of: "...", with: "").trimmingCharacters(in: .whitespaces) }
        var found: [(AXUIElement, [String])] = []
        var topItem: [ObjectIdentifier: AXUIElement] = [:]
        var currentTop: AXUIElement?
        var near: [String] = []
        func walkMenu(_ e: AXUIElement, _ path: [String], _ depth: Int) {
            guard depth < 6, let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] else { return }
            for k in kids {
                if depth == 0 { currentTop = k }
                let t = title(k)
                let p = t.isEmpty ? path : path + [t]
                if !t.isEmpty, (str(k, kAXRoleAttribute) ?? "") == "AXMenuItem" {
                    let n = norm(t)
                    if n == norm(want.last!) && (want.count == 1 || p.dropLast().map(norm).contains(norm(want[want.count - 2]))) {
                        found.append((k, p)); if let c = currentTop { topItem[ObjectIdentifier(k)] = c }
                    }
                    else if want.last!.count >= 3, n.contains(norm(want.last!)) { near.append(p.joined(separator: " > ")) }
                }
                walkMenu(k, p, depth + 1)
            }
        }
        if let ctx = openContextMenu() { walkMenu(ctx, ["right-click menu"], 1) }
        if found.isEmpty { walkMenu(bar as! AXUIElement, [], 0) }
        guard let (item, path) = found.first else {
            log("menu", ["asked": asked, "found": false])
            return ("no menu command \"\(asked)\" in \(appName)" + (near.isEmpty ? "" : ". Close ones: " + near.prefix(6).joined(separator: "; ")), false)
        }
        let label = path.joined(separator: " > ")
        // An app in the background often has not refreshed which commands are on (Chrome does it as a menu opens), so a
        // greyed-out command is still tried; the window read afterwards shows whether it worked.
        let greyed = (attr(item, kAXEnabledAttribute) as? Bool) == false
        if needsPerson(label) || closeWords.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil,
           let why = askOrRefuse("Choose \u{201C}\(clip(label, 50))\u{201D}", at: nil, label: label) { log("menu", ["label": label, "refused": true]); return (why, false) }
        if norm(path.last ?? "").hasPrefix("open") || (str(item, "AXMenuItemCmdChar") == "O" && attr(item, "AXMenuItemCmdModifiers") as? Int == 0), let no = wontOpenChosen() { log("menu", ["label": label, "refused": "runs"]); return (no, false) }
        wake(pid)
        var ok = false
        if greyed, let top = topItem[ObjectIdentifier(item)] {
            // Open its menu so the app works out which commands are on, then choose the item from the open menu.
            _ = AXUIElementPerformAction(top, kAXPressAction as CFString)
            usleep(250_000)
            ok = (attr(item, kAXEnabledAttribute) as? Bool) != false && AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
            if !ok { _ = AXUIElementPerformAction(top, kAXCancelAction as CFString); postKey(53) }
        } else {
            ok = AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
        }
        log("menu", ["label": label, "ok": ok, "greyed": greyed])
        live = []
        return (ok ? "chose \(label)" : "could not choose \(label)" + (greyed ? ": it is greyed out right now" : ""), ok)
    }

    /// {"window": "left" | "right" | "fill" | "center" | "next display" | "minimize"}: moves the app's front window.
    func window(_ how: String) -> (String, Bool) {
        guard let t = targetWindow(pid: pid) else { return ("\(appName) has no window open", false) }
        let h = how.lowercased()
        // For the log: the one word it goes by, never what else the AI wrote there.
        let by = ["exit full", "full screen", "fullscreen", "minim", "next", "other", "display", "monitor", "screen", "left", "right", "fill", "full", "max", "big", "cent"].first { h.contains($0) } ?? "?"
        if h.contains("full screen") || h.contains("fullscreen") || h.contains("exit full") {
            let on = !h.contains("exit")
            let ok = AXUIElementSetAttributeValue(t.ax, "AXFullScreen" as CFString, on ? kCFBooleanTrue : kCFBooleanFalse) == .success
            log("window", ["how": by, "ok": ok]); live = []
            return (ok ? (on ? "made the window full screen" : "left full screen") : "\(appName) did not let its window go full screen", ok)
        }
        if h.contains("minim") {
            let ok = AXUIElementSetAttributeValue(t.ax, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
            log("window", ["how": by, "ok": ok]); return (ok ? "minimized the window" : "could not minimize it", ok)
        }
        // Screens in the accessibility system's coordinates (top-left origin, y down).
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let areas = NSScreen.screens.map { sc -> CGRect in let v = sc.visibleFrame; return CGRect(x: v.minX, y: primaryH - v.maxY, width: v.width, height: v.height) }
        guard !areas.isEmpty else { return ("no display found", false) }
        let mid = CGPoint(x: t.frame.midX, y: t.frame.midY)
        let here = areas.firstIndex { $0.contains(mid) } ?? 0
        var area = areas[here]
        var r = t.frame
        switch h {
        case let x where x.contains("next") || x.contains("other") || x.contains("display") || x.contains("monitor") || x.contains("screen"):
            guard areas.count > 1 else { return ("there is only one display", false) }
            let to = areas[(here + 1) % areas.count]
            let fx = (r.minX - area.minX) / max(area.width, 1), fy = (r.minY - area.minY) / max(area.height, 1)
            r.size = CGSize(width: min(r.width, to.width), height: min(r.height, to.height))
            r.origin = CGPoint(x: min(to.minX + fx * to.width, to.maxX - r.width), y: min(to.minY + fy * to.height, to.maxY - r.height))
            area = to
        case let x where x.contains("left"): r = CGRect(x: area.minX, y: area.minY, width: area.width / 2, height: area.height)
        case let x where x.contains("right"): r = CGRect(x: area.midX, y: area.minY, width: area.width / 2, height: area.height)
        case let x where x.contains("fill") || x.contains("full") || x.contains("max") || x.contains("big"): r = area
        case let x where x.contains("cent"): r.origin = CGPoint(x: area.midX - r.width / 2, y: area.midY - r.height / 2)
        default: return ("window takes left, right, fill, center, next display, full screen, exit full screen or minimize", false)
        }
        var pos = r.origin, size = r.size
        let ok1 = AXUIElementSetAttributeValue(t.ax, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &pos)!) == .success
        let ok2 = AXUIElementSetAttributeValue(t.ax, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!) == .success
        // A second position set: some apps clamp the size to the old screen until the window has moved.
        _ = AXUIElementSetAttributeValue(t.ax, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &pos)!)
        log("window", ["how": by, "ok": ok1 || ok2])
        live = []
        return (ok1 || ok2 ? "moved the window (\(h))" : "\(appName) did not let its window move", ok1 || ok2)
    }

    /// {"drag": [x1, y1, x2, y2]} in picture pixels: a real mouse drag inside the window (it moves the pointer).
    /// For what has no menu command: dragging a file, a slider, a selection. The drop point is held to the same rules
    /// as a press: dropping on Trash, Delete or Send waits for the person's yes.
    func drag(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) -> (String, Bool) {
        if live.isEmpty { reread() }
        guard frame.width > 0 else { return ("the app has no window open", false) }
        let a = CGPoint(x: frame.minX + x1 / scale, y: frame.minY + y1 / scale), b = CGPoint(x: frame.minX + x2 / scale, y: frame.minY + y2 / scale)
        guard frame.contains(a), frame.contains(b) else { return ("a drag must start and end inside the window; nothing was dragged", false) }
        for (pt, name) in [(CGPoint(x: x1, y: y1), "start"), (CGPoint(x: x2, y: y2), "drop")] {
            if let hit = live.filter({ $0.rect.contains(pt) }).min(by: { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }) {
                if hit.secure { return ("Refused: the \(name) point is on a password field.", false) }
                if name == "drop", needsPerson(hit.label), let why = askOrRefuse("Drop onto \u{201C}\(clip(hit.label, 40))\u{201D}", at: screenCenter(hit.el), label: hit.label) { return (why, false) }
            }
        }
        guard questionAnswered() else { return ("nothing was dragged: the person said stop. Do nothing more; reply with just: Stopped.", false) }
        wake(pid)
        guard frontAt(a), !floatsOver(b) else { return (covered("that spot") + "; nothing was dragged", false) }
        let src = CGEventSource(stateID: .hidSystemState)
        func post(_ t: CGEventType, _ p: CGPoint) { CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap) }
        post(.mouseMoved, a); usleep(40_000)
        guard !floatsOver(a) else { return (covered("that spot") + "; nothing was dragged", false) }
        post(.leftMouseDown, a); usleep(120_000)
        for i in 1...12 { let f = CGFloat(i) / 12; post(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)); usleep(25_000) }
        usleep(120_000); post(.leftMouseUp, b)
        log("drag", ["from": [x1, y1], "to": [x2, y2]])
        live = []
        return ("dragged from (\(Int(x1)), \(Int(y1))) to (\(Int(x2)), \(Int(y2)))", true)
    }

    /// {"open": "https://bbc.co.uk" | "~/Documents/notes.txt" | "Safari"}: a website (in the app in use when it is a
    /// browser, else the default one), a file or folder (in its usual app), or an app. Terminals and password managers stay closed.
    /// Zoom's app is called "zoom.us": is there one of this name that Wilco may use? (With https:// in front it is the website.)
    func isApp(_ name: String) -> Bool {
        let n = name.lowercased()
        guard anyApp else { return shared.contains { $0.name.lowercased() == n } }
        return NSWorkspace.shared.runningApplications.contains { $0.activationPolicy == .regular && $0.localizedName?.lowercased() == n } || Session.installed().contains { $0.name.lowercased() == n }
    }
    /// `asSaid`: a website from their own mouth ("Go to example.org."): never an app called so, and it goes in without https://, so that the browser finds the few that have none.
    func open(_ what: String, asSaid: Bool = false) -> (String, Bool) {
        var w = what.trimmingCharacters(in: .whitespaces)
        var args: [String] = []
        let looksWeb = w.hasPrefix("http") || (!w.contains(" ") && !w.hasPrefix("/") && !w.hasPrefix("~") && w.contains(".") && !w.lowercased().hasSuffix(".app") && (asSaid || w.contains("/") || !isApp(w)))
        if looksWeb {
            if !w.hasPrefix("http") { w = "https://" + w }
            // In another app (TextEdit, say) with a browser among the chosen apps: the website goes to that browser,
            // not to the Mac's default one, which may be a browser (or a window) the person never chose.
            if !shared.isEmpty, !browserNames.contains(appName.lowercased()),
               let b = shared.first(where: { browserNames.contains($0.name.lowercased()) }) {
                if let why = useApp(b.name) { return (why, false) }
            }
            if !shared.isEmpty, browserNames.contains(appName.lowercased()), pid > 0 {
                // In the browser window in use, by its own keys: `open -a` would hand it to whichever copy of the
                // browser macOS picks, which may be another window or profile than the one shared.
                let app = AXUIElementCreateApplication(pid), boxBefore = attr(app, kAXFocusedUIElementAttribute), was = pageNow()
                func title() -> String? { focusedWindow().flatMap { str($0, kAXTitleAttribute) } }
                let titled = title()
                _ = key("cmd+t")
                // The new tab's address bar: not a box on a page, and not the bar of the tab that was there. With a busy browser it takes a while: until 25 Dec 2026 the address
                // then went into whatever had the keyboard, and that was the letter they were writing.
                func newTab() -> Bool { was.map { w in pageNow().map { !CFEqual($0.el, w.el) } ?? true } ?? (title() != titled) }
                func bar() -> AXUIElement? {
                    guard let f = attr(app, kAXFocusedUIElementAttribute) else { return nil }
                    let el = f as! AXUIElement
                    return ["AXTextField", "AXComboBox", "AXSearchField"].contains(str(el, kAXRoleAttribute) ?? "") && !insideWebPage(el) ? el : nil
                }
                var f: AXUIElement?, pressed = false
                let asked = Date()
                while f == nil, Date().timeIntervalSince(asked) < 2.5, !stopped(since: began) {
                    usleep(20_000)
                    let late = Date().timeIntervalSince(asked) > 0.5
                    if let b = bar(), pressed || ((str(b, kAXValueAttribute) ?? "").isEmpty && (boxBefore.map { !CFEqual($0, b) } ?? true || newTab() || (late && was == nil))) { f = b }
                    else if late, !pressed, newTab() { _ = key("cmd+l"); pressed = true }      // theirs opens with a page, and the keyboard is in there
                }
                guard let f = f else { live = []; did += 1; return ("could not reach the address bar: no new tab has come", false) }      // it may still come: whoever goes on has to look first
                // What the new tab shows now is the page before: some have one of their own there, which is not the one that was asked for.
                expect(sure: true)
                let ok = AXUIElementSetAttributeValue(f, kAXValueAttribute as CFString, (asSaid ? what : w) as CFTypeRef) == .success
                usleep(60_000); _ = key("return")
                if !ok { due = nil }
                log("open", ["what": w, "how": "address bar", "ok": ok]); live = []
                return ok ? ("opened \(w) in a new tab", true) : ("could not type the address", false)
            }
            args = [w]
        } else if w.hasPrefix("/") || w.hasPrefix("~") {
            w = ((w as NSString).expandingTildeInPath as NSString).resolvingSymlinksInPath
            guard FileManager.default.fileExists(atPath: w) else { return ("no file or folder at \(w)", false) }
            if let no = wontOpen(w) { return (no, false) }
            if let name = Session.appName(at: w) { return open(name) }
            args = [w]
        } else {
            if neverApp(w) { return ("Refused: Wilco never opens \(w) (terminals and password managers are the person's alone).", false) }
            if !anyApp && !shared.contains(where: { $0.name.lowercased() == w.lowercased() }) { return ("Refused: \(w) is not one of the apps the person chose.", false) }
            if let why = useApp(w) { return (why, false) }
            return ("opened \(appName)", true)
        }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = args
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit() } catch { return ("could not open \(what)", false) }
        log("open", ["what": what, "ok": p.terminationStatus == 0])
        live = []
        return p.terminationStatus == 0 ? ("opened \(w)", true) : ("could not open \(what)", false)
    }
    /// Where a stand-in leads: a link, or a file the Finder made with "Make Alias".
    static func real(_ path: String) -> String {
        let p = URL(fileURLWithPath: (path as NSString).resolvingSymlinksInPath)
        return (try? URL(resolvingAliasFileAt: p, options: [.withoutUI, .withoutMounting]))?.path ?? p.path
    }
    static func appName(at path: String) -> String? {
        let p = real(path) as NSString
        guard p.pathExtension.lowercased() == "app" else { return nil }
        return Bundle(path: p as String)?.object(forInfoDictionaryKey: "CFBundleName") as? String ?? (p.lastPathComponent as NSString).deletingPathExtension
    }
    /// Why Wilco doesn't open what lies there. By its path or by its name in the Finder: the rules are the same. nil: a document, a folder, or an app it may use.
    func wontOpen(_ path: String) -> String? {
        // An app by its path goes through the same rules as an app by its name (never terminals or password
        // managers; with a list, only the chosen apps).
        if let name = Session.appName(at: path) {
            if neverApp(name) || neverApp((((Session.real(path)) as NSString).lastPathComponent as NSString).deletingPathExtension) { return "Refused: Wilco never opens \(name) (terminals and password managers are the person's alone)." }
            return anyApp || shared.contains { $0.name.lowercased() == name.lowercased() } ? nil : "Refused: \(name) is not one of the apps the person chose."
        }
        // Never a program or a script: opening one runs it (a .command file runs in Terminal).
        let runs: Set<String> = ["command", "sh", "zsh", "bash", "csh", "tcsh", "ksh", "fish", "tool", "terminal", "workflow", "scpt",
                                 "scptd", "applescript", "py", "rb", "pl", "php", "js", "jar", "pkg", "mpkg", "dmg", "action",
                                 "osax", "prefpane", "bundle", "plugin", "kext", "webloc", "inetloc", "fileloc", "url"]
        let w = Session.real(path)
        var isDir: ObjCBool = false
        let there = FileManager.default.fileExists(atPath: w, isDirectory: &isDir)
        guard runs.contains((w as NSString).pathExtension.lowercased()) || (there && !isDir.boolValue && FileManager.default.isExecutableFile(atPath: w)) else { return nil }
        log("open", ["what": w, "refused": "runs"])
        return "Refused: opening \((w as NSString).lastPathComponent) would run it. Wilco opens documents, folders, websites and apps, never programs or scripts."
    }
    /// What is chosen in the Finder's window opens with cmd+O, cmd+down or its menu, too: is there something among it that Wilco never opens?
    func wontOpenChosen() -> String? {
        guard inFinder, let w = focusedWindow() else { return nil }
        var why: String?
        func file(_ el: AXUIElement, _ depth: Int) {
            if let u = attr(el, "AXURL") as? URL { why = why ?? wontOpen(u.path); return }
            if depth < 4, why == nil { for k in attr(el, kAXChildrenAttribute) as? [AXUIElement] ?? [] { file(k, depth + 1) } }
        }
        func go(_ el: AXUIElement, _ depth: Int) {
            let role = str(el, kAXRoleAttribute) ?? ""
            if ["AXOutline", "AXTable", "AXList"].contains(role) { for k in attr(el, role == "AXList" ? "AXSelectedChildren" : "AXSelectedRows") as? [AXUIElement] ?? [] { file(k, 0) }; return }
            if depth < 12, why == nil { for k in attr(el, kAXChildrenAttribute) as? [AXUIElement] ?? [] { go(k, depth + 1) } }
        }
        go(w, 0)
        return why
    }
    /// Is this in one of the Mac's panels for opening and saving? (Asking whose process it is doesn't tell: its list says it belongs to the app itself. macOS 27.2.)
    func inPanel(_ el: AXUIElement) -> Bool {
        var at = el
        for _ in 0..<16 {
            if ["open-panel", "save-panel"].contains(str(at, kAXIdentifierAttribute) ?? "") { return true }
            guard let up = attr(at, kAXParentAttribute) else { return false }
            at = up as! AXUIElement
        }
        return false
    }
    var inFinder: Bool { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder" }
    /// {"volume": "up" | "down" | "mute" | "unmute" | 0-100}
    func volume(_ v: String) -> (String, Bool) {
        let l = v.lowercased()
        let script: String
        switch l {
        case "up": script = "set volume output volume ((output volume of (get volume settings)) + 12)"
        case "down": script = "set volume output volume ((output volume of (get volume settings)) - 12)"
        case "mute": script = "set volume with output muted"
        case "unmute": script = "set volume without output muted"
        default:
            guard let n = Int(l.filter(\.isNumber)) else { return ("volume takes up, down, mute, unmute or a number 0-100", false) }
            script = "set volume output volume \(min(max(n, 0), 100))"
        }
        // Tests only: what would have been done goes into this file, and the Mac's volume stays as it is. 23 Dec 2026: "Turn it
        // down." in a test turned down the video somebody beside the Mac was falling asleep to.
        if let f = ProcessInfo.processInfo.environment["VD_VOLUME_WRITTEN_TO"], !f.isEmpty {
            if !FileManager.default.fileExists(atPath: f) { FileManager.default.createFile(atPath: f, contents: nil) }
            let h = FileHandle(forWritingAtPath: f); _ = try? h?.seekToEnd(); try? h?.write(contentsOf: Data((script + "\n").utf8)); try? h?.close()
            log("volume", ["to": l, "ok": h != nil, "only_written": true])
            return h != nil ? ("volume \(l)", true) : ("could not change the volume", false)
        }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript"); p.arguments = ["-e", script]
        try? p.run(); p.waitUntilExit()
        log("volume", ["to": l, "ok": p.terminationStatus == 0])
        return p.terminationStatus == 0 ? ("volume \(l)", true) : ("could not change the volume", false)
    }

    /// Where a right-click or double-click goes: [x, y] in picture pixels, or a label / id from the list.
    var pointed: Item?      // what pointOf() found by its name, or the file that lies at the place
    func pointOf(_ v: Any?) -> (CGPoint?, String, String?) {
        pointed = nil
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? Double(v as? String ?? "") }
        if live.isEmpty { reread() }
        if let a = v as? [Any], a.count == 2, let x = num(a[0]), let y = num(a[1]) {
            let pt = CGPoint(x: frame.minX + x / scale, y: frame.minY + y / scale)
            guard frame.contains(pt) else { return (nil, "", "that point is outside the app's window") }
            let hit = live.filter { $0.rect.contains(CGPoint(x: x, y: y)) }.min { $0.rect.width * $0.rect.height < $1.rect.width * $1.rect.height }
            if hit?.secure == true { return (nil, "", "Refused: that point is on a password field.") }
            if hit?.role == "file" { pointed = hit }
            return (pt, hit?.label ?? "(\(Int(x)), \(Int(y)))", nil)
        }
        let (it, why) = find(v, words: true, place: true)
        guard let item = it, let c = screenCenter(item.el) else { return (nil, "", why ?? "no such element") }
        if item.secure { return (nil, "", "Refused: \"\(item.label)\" is a password field.") }
        if item.role == "text", !onTop(item.el, CGPoint(x: c[0], y: c[1])) { return (nil, "", "something on the page is on top of \"\(item.label)\", so nothing was clicked: the picture shows what") }
        pointed = item
        return (CGPoint(x: c[0], y: c[1]), item.label, nil)
    }
    /// A real mouse event lands on whatever window is on top at that point, so before one is sent the app is brought
    /// to the front (through accessibility, which works from the background) and the point is checked to be its own.
    /// Keys go to the app in front: macOS drops most key presses sent to an app behind others, and its menus grey
    /// out (18 Dec: typing "hello world" into a background TextEdit gave "he", and Select All and Undo did nothing).
    /// So before keys or a menu choice, the app the person is working in comes to the front, as it would for them.
    @discardableResult
    func keyboardHere() -> Bool {
        if frontPid() == pid { return true }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if let t = targetWindow(pid: pid) { AXUIElementPerformAction(t.ax, kAXRaiseAction as CFString) }
        for _ in 0..<12 { usleep(50_000); if frontPid() == pid { usleep(120_000); return true } }
        log("keyboard", ["front": false])
        return false
    }
    /// Which window a click at this point would go to, as macOS decides it. What lies on top is not enough: the Dock has a window over the whole
    /// screen that lets every click through, and so has many a marker (25 Dec 2026). nil: it can't say. The question needs an app object (50 ms,
    /// once): it has no window, no icon and no menu, and the activity keeps macOS from slowing down what now looks like an app that nobody sees.
    static let appObject: NSObjectProtocol = {
        NSApplication.shared.setActivationPolicy(.prohibited)
        return ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "a click for the person")
    }()
    static func takesClick(_ at: CGPoint) -> (owner: pid_t, layer: Int)? {
        _ = appObject
        let n = NSWindow.windowNumber(at: NSPoint(x: at.x, y: CGDisplayBounds(CGMainDisplayID()).height - at.y), belowWindowWithWindowNumber: 0)
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        guard n > 0, let w = list.first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == n }),
              let owner = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue else { return nil }
        return (owner, layer)
    }
    /// Another program's window that floats above all normal ones lies there (a picture in picture, the keyboard on the screen, the controls of a
    /// call): it would get the click, and bringing the app forward doesn't help. The system's own open and save panels belong to the app.
    func floatsOver(_ at: CGPoint) -> Bool {
        guard let t = Session.takesClick(at), t.owner != pid, t.layer > 0 else { return false }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(t.owner, &path, UInt32(path.count)) <= 0 || !String(cString: path).contains("/AppKit.framework/") else { return false }
        floating = NSRunningApplication(processIdentifier: t.owner)?.localizedName ?? "another program"
        return true
    }
    /// Why a click can't get to this place.
    func covered(_ what: String) -> String {
        floating.isEmpty ? "another window is on top of \(what) and \(appName) could not be brought forward" : "another window is on top of \(what): one of \(floating), which stays in front of all others"
    }
    func frontAt(_ at: CGPoint) -> Bool {
        floating = ""
        _ = questionAnswered()                     // a click waits for that: what is in front counts after it, not before
        func owner() -> pid_t? {
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            for w in list where (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 {
                if let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b), r.contains(at) {
                    return (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
                }
            }
            return nil
        }
        if owner() == pid { return !floatsOver(at) }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if let t = targetWindow(pid: pid) { AXUIElementPerformAction(t.ax, kAXRaiseAction as CFString) }
        for _ in 0..<10 { usleep(50_000); if owner() == pid { return !floatsOver(at) } }
        return false
    }
    /// false: nothing was clicked, because something else lies there after all. Some floating windows (a pet on the desktop) take clicks only while the pointer is over them.
    func mouse(_ at: CGPoint, right: Bool, clicks: Int) -> Bool {
        let asks = !confirmFile.isEmpty && FileManager.default.fileExists(atPath: confirmFile)
        guard questionAnswered(), !asks || frontAt(at) else { return false }      // it had to wait: something else may be there now
        let src = CGEventSource(stateID: .hidSystemState)
        let (dn, up): (CGEventType, CGEventType) = right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: at, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(30_000)
        guard !floatsOver(at) else { return false }
        for n in 1...clicks {
            for t in [dn, up] {
                let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: at, mouseButton: right ? .right : .left)
                e?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                e?.post(tap: .cghidEventTap); usleep(15_000)
            }
            usleep(40_000)
        }
        return true
    }
    /// An open right-click (context) menu of the app, if any: its commands, so the next step can choose one by name.
    var lastRightClick: CGPoint?
    func openContextMenu() -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        for k in (attr(app, kAXChildrenAttribute) as? [AXUIElement]) ?? [] where str(k, kAXRoleAttribute) == "AXMenu" { return k }
        // Most apps do not list an open right-click menu; it is found by the spot it opened at, next to the pointer.
        guard let at = lastRightClick else { return nil }
        let sw = AXUIElementCreateSystemWide()
        for (dx, dy) in [(30.0, 14.0), (30.0, -14.0), (-30.0, 14.0), (-30.0, -14.0), (60.0, 40.0), (60.0, -40.0)] {
            var el: AXUIElement?
            guard AXUIElementCopyElementAtPosition(sw, Float(at.x + dx), Float(at.y + dy), &el) == .success, var cur = el else { continue }
            var owner: pid_t = 0; AXUIElementGetPid(cur, &owner)
            guard owner == pid else { continue }
            for _ in 0..<4 {
                if str(cur, kAXRoleAttribute) == "AXMenu" { return cur }
                guard let up = attr(cur, kAXParentAttribute) else { break }
                cur = up as! AXUIElement
            }
        }
        return nil
    }
    func menuTitles(_ m: AXUIElement) -> [String] {
        ((attr(m, kAXChildrenAttribute) as? [AXUIElement]) ?? []).compactMap { str($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
    }
    /// {"right_click": "Clip 1" | [x, y]}: opens the right-click menu and lists its commands; choose one with menu.
    func rightClick(_ v: Any?) -> (String, Bool) {
        let (pt, label, why) = pointOf(v)
        guard let at = pt else { return (why ?? "nowhere to right-click", false) }
        guard frontAt(at), mouse(at, right: true, clicks: 1) else { return (covered("that spot") + "; nothing was clicked", false) }
        lastRightClick = at
        usleep(300_000)
        log("right_click", ["on": label])
        if let m = openContextMenu() {
            return ("right-clicked \(label); its menu has: " + menuTitles(m).prefix(40).joined(separator: " | ") + ". Choose one with a menu step, or key escape to close it.", true)
        }
        return ("right-clicked \(label) (no menu showed; look to see what happened)", true)
    }
    /// {"double_click": "report.pdf" | [x, y]}: opens a file, selects a word, edits a clip.
    func doubleClick(_ v: Any?) -> (String, Bool) {
        let (pt, label, why) = pointOf(v)
        guard let at = pt else { return (why ?? "nowhere to double-click", false) }
        if needsPerson(label), let w = askOrRefuse("Double-click \u{201C}\(clip(label, 40))\u{201D}", at: [Double(at.x), Double(at.y)], label: label) { return (w, false) }
        if let f = pointed, f.role == "file" {      // it opens without the mouse
            // In a panel for choosing a file a double click only picks it, for the app that asks. Anywhere else it opens it, and there the rules of `open` count, by what the file is: its name may hide
            // its ending. (The Finder gives the address in every view, 25 Dec 2026, macOS 27.2.)
            if !inPanel(f.el) {
                let place = (attr(f.el, "AXURL") as? URL).flatMap { $0.isFileURL ? $0.path : nil }
                if let no = wontOpen(place ?? label) { return (no, false) }
                if let p = place, Session.appName(at: p) != nil { return open(p) }
                if place == nil, inFinder, let w = askOrRefuse("Open \u{201C}\(clip(label, 40))\u{201D}? Wilco can't see what kind of file it is", at: [Double(at.x), Double(at.y)], label: label) { return (w, false) }
            }
            let app = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(app, 1); defer { AXUIElementSetMessagingTimeout(app, 0) }
            tellOverlay(["point": [Double(at.x), Double(at.y)], "press": true])
            let r = AXUIElementPerformAction(f.el, "AXOpen" as CFString)
            // The Finder answers "attribute unsupported" and opens it (macOS 27.2.1). A real double click after that would hit whatever lies there by then.
            if r != .actionUnsupported, r != .notImplemented { log("double_click", ["on": label, "how": "open", "answer": Int(r.rawValue)]); live = []; return ("opened \"\(label)\"", true) }
        }
        guard frontAt(at), mouse(at, right: false, clicks: 2) else { return (covered("that spot") + "; nothing was clicked", false) }
        log("double_click", ["on": label]); live = []
        return ("double-clicked \(label)", true)
    }
    /// {"text": "00:15:15:00"} with no field: typed key by key into whatever has the keyboard now (a timecode box, a
    /// value just clicked, a dialog). Never into a password field.
    func typeHere(_ text: String, focusWaitMs: Int? = nil) -> (String, Bool) {
        if let f = attr(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute) {
            let el = f as! AXUIElement
            if str(el, kAXRoleAttribute) == "AXSecureTextField" || str(el, kAXSubroleAttribute) == "AXSecureTextField" {
                return ("Refused: the box with the keyboard is a password field. The person types passwords themselves.", false)
            }
        }
        keyboardHere()
        let n = typeKeys(text)
        if n < text.count { return cutShort(n, text) }
        var info: [String: Any] = ["where": "focused", "chars": text.count]
        if let w = focusWaitMs { info["focus_wait_ms"] = w }
        log("type", info)
        return ("typed \(text.count) characters where the keyboard is", true)
    }

    /// {"press": ["1", "2", "Multiply"]} is the same as three press steps.
    func run(_ given: [[String: Any]], settles: Bool = true) -> (String, Bool) {
        var steps: [[String: Any]] = []
        // A shortcut that opens a box (cmd+f, cmd+l, cmd+k...) moves the keyboard a moment later. Text typed before
        // the box has it loses its first letters (19 Dec: Chrome's Find got "ic" for "garlic", typed 45 ms after
        // cmd+f). So text after such a key waits until the keyboard has moved, at most 600 ms.
        var focusBeforeKey: AXUIElement? = nil
        var awaitFocus = false
        func focused() -> AXUIElement? {
            guard let f = attr(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute) else { return nil }
            return (f as! AXUIElement)
        }
        func movesFocus(_ name: String) -> Bool {
            let parts = name.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+").map(String.init)
            guard parts.count > 1, parts.contains("cmd") || parts.contains("command") else { return false }
            // Editing and moving keys stay in the same box.
            return !["a", "c", "x", "v", "z", "b", "i", "u", "left", "right", "up", "down", "backspace", "delete"].contains(parts.last!)
        }
        func waitForFocusMove() -> Int {
            let start = Date()
            for _ in 0..<40 {
                if let now = focused(), focusBeforeKey == nil || !CFEqual(now, focusBeforeKey!) {
                    usleep(30_000)
                    return Int(Date().timeIntervalSince(start) * 1000)
                }
                usleep(15_000)
            }
            return Int(Date().timeIntervalSince(start) * 1000)
        }
        if useNotices && fixedSettle == 0 {
            if notices?.pid != pid { notices = ChangeNotices(pid: pid) }
            notices?.startOver()
        }
        for st in given {
            if let many = st["press"] as? [Any] { steps += many.map { ["press": $0] } } else { steps.append(st) }
        }
        var lines: [String] = []
        did = 0; asked = false; due = nil; arrived = nil; typedHere = false; typedAt = .distantPast
        var good = true
        var async = false  // key presses and clicks are delivered after we return; pressing a button is not
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? Double(v as? String ?? "") }
        // Time has passed since the agent last saw the window: read it afresh. The hands read it a moment ago, to see whether there is such a button.
        if !quick || Date().timeIntervalSince(liveAt) > 1 { live = [] }
        // What it is like before anything is done: the closing words are said only if it isn't like that any more (another app, or an hour later: what the
        // agent was last shown says nothing about that). A step that names something reads the window anyway.
        before = items; titleBefore = title
        if wantsWords, !quick, let one = steps.first, one["open"] == nil, one["volume"] == nil, one["wait"] == nil { if live.isEmpty { reread() }; before = live; titleBefore = liveTitle }
        let most = 60
        for (i, st) in steps.prefix(most).enumerated() {
            // The step before opened a page: this one is for that page, not for the one that is still there.
            if due?.sure == true, ["wait", "open", "volume", "window"].allSatisfy({ st[$0] == nil }) {
                let name = (st["press"] ?? st["type"] ?? st["right_click"] ?? st["double_click"]) as? String
                // A button may be there before the page can hear it; a link works at once.
                let there = arrive(5, enough: name.map { n in { ready in self.reread(); return self.live.contains { $0.label.lowercased() == n.lowercased() && $0.role != "text" && (ready || $0.role == "link") } } })
                due = nil
                if !there, !stopped(since: began) {
                    lines.append("\(i + 1). Not done: the page that was asked for before this step has not come. Look at the window below before you go on."); good = false; break
                }
            }
            if stopped(since: began) { lines.append("\(i + 1). Not done: the person said stop. Do nothing more; reply with just: Stopped."); good = false; break }
            let onlyWaits = steps[(i + 1)...].allSatisfy { $0["wait"] != nil }
            var r: (String, Bool)
            var pause: UInt32 = stepPause
            var armed = false  // set by a key that moves the keyboard; a wait step keeps the last one's
            if st["press"] != nil { r = press(st["press"]); if byMouse { pause = max(pause, 40_000); async = true } }
            else if st["type"] != nil { r = type(st["type"], st["text"] as? String ?? ""); if r.1 { typedHere = true; typedAt = Date() } }
            else if let t = st["text"] as? String {
                let waited = awaitFocus ? waitForFocusMove() : nil
                r = typeHere(t, focusWaitMs: waited); pause = max(pause, 40_000); async = true; typedAt = Date()
            }
            else if st["right_click"] != nil { r = rightClick(st["right_click"]) }
            else if st["double_click"] != nil { r = doubleClick(st["double_click"]); pause = max(pause, 150_000); async = true }
            else if quick, st["key"] as? String == "cmd+shift+t" { r = reopenTab() }
            else if let k = st["key"] as? String {
                let before = movesFocus(k) ? focused() : nil
                r = key(k); pause = max(pause, 40_000); async = true
                if r.1 && movesFocus(k) { focusBeforeKey = before; armed = true }
            }
            else if let c = st["click"] as? [Any], c.count == 2, let x = num(c[0]), let y = num(c[1]) { r = click(x, y); pause = max(pause, 40_000); async = true }
            else if let d = st["scroll"] as? String {
                r = ["down", "up", "top", "bottom"].contains(d.lowercased()) ? scroll(d) : scrollTo(d)      // some write "down a bit"
                pause = max(pause, 60_000); async = true
            }
            else if let o = st["open"] as? String { r = open(o, asSaid: st["asSaid"] as? Bool ?? false); pause = max(pause, 400_000); async = true }
            else if let v = st["volume"] { r = volume("\(v)") }
            else if let m = st["menu"] as? String { r = menu(m); pause = max(pause, 150_000) }
            else if let w = st["window"] as? String { r = window(w); pause = max(pause, 150_000) }
            else if let d = st["drag"] as? [Any], d.count == 4, let x1 = num(d[0]), let y1 = num(d[1]), let x2 = num(d[2]), let y2 = num(d[3]) { r = drag(x1, y1, x2, y2); pause = max(pause, 150_000); async = true }
            else if quick, let names = st["tap"] as? [String] { r = tap(names, on: st["on"] as? Bool); async = true }
            else if quick, st["copy"] != nil { r = copy(); async = true }
            else if quick, let way = st["zoom"] as? String { r = zoom(way, times: (st["times"] as? NSNumber)?.intValue ?? 1, page: st["page"] != nil, it: st["it"] != nil); async = true }
            else if quick, let kind = st["make"] as? String { r = makeNew(kind); async = true }
            else if quick, st["paste"] != nil { r = paste(); async = true }
            else if let w = num(st["wait"]), due != nil {
                let most = min(max(w, 0), 3000) / 1000, t = Date(), sure = due!.sure
                let there = arrive(most, tell: onlyWaits, onlyPage: true)      // "Loading\u{2026}" is not what it waits for
                r = (there ? String(format: "waited %.1f s, then the page was there", Date().timeIntervalSince(t)) : "waited", true); pause = 0
                if !there, !sure { due = nil }
            }
            else if let w = num(st["wait"]) {
                let until = Date() + min(max(w, 0), 3000) / 1000
                while Date() < until && !stopped(since: began) { usleep(UInt32(max(1, min(50_000, until.timeIntervalSinceNow * 1_000_000)))) }
                r = ("waited", true); pause = 0
            }
            else { r = ("step \(i + 1) is not one of press, type, text, key, click, double_click, right_click, scroll, menu, window, drag, open, volume, wait", false) }
            lines.append("\(i + 1). \(r.0)")
            if !r.1 { good = false; lines.append("Stopped here; the steps after this one were NOT done."); break }
            did += 1
            if st["wait"] == nil { awaitFocus = armed; lastDone = Date() }
            if (settles || i + 1 < min(steps.count, most)), due?.sure != true { usleep(pause) }
        }
        if good, steps.count > most { good = false; lines.append("Only the first \(most) steps were done: send the other \(steps.count - most) in another call.") }
        // A page is on its way: the answer shows that page. After a button nobody knows: a moment for its page to begin, or for anything to change.
        var there = false
        if settles, good, let d = due, d.sure || d.mayStay { there = arrive(d.most, tell: true) }
        due = nil
        if there { live = [] } else if settles { settle(async: async) } else { live = [] }
        return (lines.joined(separator: "\n"), good)
    }
    /// May the person hear the agent's closing words before it has seen the result? Only when the window is no longer as it was before the first step,
    /// nothing was asked, and nothing new in it sounds like trouble or like a question. Otherwise it is for the agent to look first.
    func wentWell() -> Bool {
        guard !asked, arrived != false, !stopped(since: began) else { return false }
        let key = { (i: Item) in i.sig + "|" + (i.value ?? "") }
        let old = Set(before.map(key)), new = items.filter { !old.contains(key($0)) }
        if new.isEmpty && old.count == Set(items.map(key)).count && title == titleBefore { return false }
        if title != titleBefore, badName(title) { return false }
        // Another page: any page may have "please" somewhere in it, so its name decides. A small window that has come up (an alert, the page's own too) is read.
        let known = Set(before.map(\.label))
        if noNumbers(title) != noNumbers(titleBefore), let p = pageNow() {
            return !Session.failed(p.at) && !(newView && new.contains { !known.contains($0.label) && $0.role == "text" && $0.label.count <= 80 && soundsBad($0.label) })
        }
        return !new.contains { !known.contains($0.label) && $0.label.count <= 160 && (soundsBad($0.label) || ($0.role == "text" && $0.label.hasSuffix("?"))) }
    }
    // ---- pages (25 Dec 2026). The AI used to guess how long a page takes: `wait` 3000 after each address, also for one that was there after 0.6 s, and a
    // page that took longer was read half empty. The browser knows: another address, "loaded", and then no more change notices.
    func focusedWindow() -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        return (attr(app, kAXFocusedWindowAttribute) ?? attr(app, kAXMainWindowAttribute)).map { $0 as! AXUIElement }
    }
    /// The browser's window without its page: its bars and their buttons, a few dozen things.
    func inWindow(_ found: (AXUIElement, String) -> Bool, bars: Bool, of window: AXUIElement? = nil) -> AXUIElement? {
        guard browserNames.contains(appName.lowercased()), pid > 0, let w = window ?? focusedWindow() else { return nil }
        var left = 600
        func go(_ e: AXUIElement, _ d: Int) -> AXUIElement? {
            left -= 1
            if d > 30 || left < 0 { return nil }
            let v = attrs(e, [kAXRoleAttribute, kAXChildrenAttribute]), role = v[0] as? String ?? "", kids = v[1] as? [AXUIElement] ?? []
            if found(e, role) { return e }
            if role == "AXWebArea" || ["AXButton", "AXTextField", "AXRadioButton", "AXPopUpButton", "AXStaticText", "AXImage"].contains(role) || (!bars && role == "AXToolbar") { return nil }
            for k in kids { if let f = go(k, d + 1) { return f } }
            return nil
        }
        return go(w, 0)
    }
    func pageNow() -> Page? {
        // One look at which window it is: "Leave site?" once came up between two, and gave the page another name.
        guard browserNames.contains(appName.lowercased()), pid > 0, let w = focusedWindow(), let el = inWindow({ _, role in role == "AXWebArea" }, bars: false, of: w) else { return nil }
        let v = attrs(el, ["AXURL", "AXLoaded"])
        return Page(el: el, at: (v[0] as? URL)?.absoluteString ?? "", loaded: v[1] as? Bool ?? true, title: str(w, kAXTitleAttribute) ?? "")
    }
    /// "Close this tab." with a half written form on it: the browser asks first whether they want to leave it. That comes up a moment later; otherwise the page changes.
    func asksFirst(_ window: AXUIElement?, _ page: Page?) -> Bool {
        let until = Date().addingTimeInterval(0.25)
        repeat {
            if let w = focusedWindow() {
                if (attr(w, kAXChildrenAttribute) as? [AXUIElement] ?? []).contains(where: { str($0, kAXRoleAttribute) == "AXSheet" }) { return true }
                if let p = pageNow() { if let old = page, !CFEqual(p.el, old.el) || p.at != old.at || p.title != old.title { return false } }
                else if let old = window, !CFEqual(w, old) { return true }
            }
            usleep(10_000)
        } while Date() < until
        return false
    }
    /// The browser's own Back or Forward.
    func barButton(_ way: String) -> AXUIElement? {
        inWindow({ el, role in role == "AXButton" && self.nameOf(el).range(of: "^(go )?\(way)\\b", options: [.regularExpression, .caseInsensitive]) != nil }, bars: true)
    }
    static func blank(_ address: String) -> Bool { address.isEmpty || ["about:", "chrome://new", "edge://new", "brave://new", "vivaldi://new", "favorites://", "topsites://"].contains { address.hasPrefix($0) } }
    /// The browser's own page that says that there is none. It is named after the address.
    static func failed(_ address: String) -> Bool { address.hasPrefix("chrome-error") || address.hasPrefix("about:neterror") || address.hasPrefix("safari-resource:/ErrorPage") }
    func expect(sure: Bool, blankToo: Bool = false, mayStay: Bool = false, form: Bool = false) {
        guard browserNames.contains(appName.lowercased()) else { return }
        // What an earlier step of the same call changed (a choice, a list of suggestions) is not what this one brings.
        if mayStay || !live.isEmpty, liveAt < lastDone { reread() }
        let p = pageNow()
        due = Due(from: p?.at ?? "", page: p?.el, title: p?.title ?? "", window: focusedWindow(), sure: sure, blankToo: blankToo, had: live.isEmpty ? nil : words(), mayStay: mayStay, form: form,
                  typed: Date().timeIntervalSince(typedAt) < 3)
    }
    /// What the page says, without where it stands, without its numbers and without what is in the boxes (in Safari a button of the bar is called "stop"
    /// while a page is on its way; clocks and players change by themselves).
    func words() -> Set<String> {
        let page = live.filter(\.onPage)
        return Set((page.isEmpty ? live : page).map { $0.role + "|" + noNumbers($0.label) + (["field", "slider"].contains($0.role) ? "" : "|" + noNumbers($0.value ?? "")) })
    }
    /// Pressing this link leads to another page (not only to another place on this one).
    func leadsAway(_ link: AXUIElement) -> Bool {
        guard let here = pageNow()?.at else { return false }
        guard let to = (attr(link, "AXURL") as? URL)?.absoluteString, to.hasPrefix("http") else { return here.isEmpty }      // a browser that says of nothing where it is
        let bare = { (s: String) in s.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? s }
        return bare(to) != bare(here)
    }
    /// Until the page that is on its way is there: another one than before, it says it has loaded, and nothing has changed in it for half a second. At most
    /// `most` seconds. `enough`: what the next step needs is there already (true: the page can be used, too). `onlyPage`: something new on the same page is
    /// not what is waited for. True: a new page has come.
    @discardableResult
    func arrive(_ most: Double, enough: ((Bool) -> Bool)? = nil, tell: Bool = false, onlyPage: Bool = false) -> Bool {
        guard let d = due else { return false }
        let start = Date()
        var came: Date?, loaded: Date?, moved: Date?, looked = Date.distantPast, noPage: Date?, stayed = false, own = false
        var new: Set<String> = [], had = d.had ?? [], suggested = !d.typed
        newView = false
        func lookAgain(_ now: Date) -> Bool {      // what is on the page now that was not, at most every 0.15 s
            guard now.timeIntervalSince(looked) > 0.15 else { return false }
            looked = now; reread(); new = words().subtracting(had); return true
        }
        while Date().timeIntervalSince(start) < most, !stopped(since: began) {
            if let n = notices, n.pid == pid { n.listen(0.03) } else { usleep(30_000) }
            let now = Date(), quiet = now.timeIntervalSince(max(notices?.last ?? .distantPast, came ?? start))
            guard let p = pageNow() else {
                // A small window has come up that is no page (the page's own "Please choose a size").
                if noPage == nil { noPage = now }
                if d.mayStay, !onlyPage, now.timeIntervalSince(noPage!) > 0.15, let w = focusedWindow(), d.window.map({ !CFEqual($0, w) }) ?? true { stayed = true; break }
                continue
            }
            noPage = nil
            // Suggestions for what was just typed come up by themselves a moment later. They are not what Return found.
            if !suggested, came == nil, now.timeIntervalSince(d.since) > 0.5 { suggested = true; looked = now; reread(); had.formUnion(words()) }
            // A browser that gives no page an address is judged by the name alone.
            if came == nil, d.blankToo || (p.at.isEmpty && d.from.isEmpty ? Session.isName(p.title, of: "") : !Session.blank(p.at)) {
                if d.page.map({ !CFEqual($0, p.el) }) ?? true { came = now; own = true }
                else if p.at != d.from {
                    // A site that is one page: its address runs ahead, and what it shows comes later. So it counts once that is another.
                    if moved == nil { moved = now }
                    let named = noNumbers(p.title) != noNumbers(d.title)
                    if d.had == nil ? named : (suggested || named) && lookAgain(now) && !new.isEmpty && !new.contains(where: notYet) { came = now; newView = true }
                    else if now.timeIntervalSince(moved!) > 1.5 { came = now; newView = true; whenThere = nil }
                    else { continue }
                }
            }
            guard let c = came else {
                // It opened something on the same page: that has come, and all is quiet.
                if d.mayStay, !onlyPage, now.timeIntervalSince(d.since) > d.stayFrom, quiet > 0.1, lookAgain(now) {
                    let only = new.count == 1 && new.first!.hasPrefix("text|")
                    if !new.isEmpty, !only, !new.contains(where: notYet) { stayed = true; break }
                    if only, now.timeIntervalSince(d.since) > 1.5 { break }      // one text may be a headline that changes by itself
                }
                continue
            }
            if p.loaded, loaded == nil { loaded = now }
            if asked { whenThere = nil }      // after a yes ("Place order") nobody but the agent says how it went
            // Its name tells that it is there, unless it is the old one: a form comes back under it with what is wrong.
            if tell, whenThere != nil, p.loaded || now.timeIntervalSince(c) > 0.4, noNumbers(p.title) != noNumbers(d.title), Session.isName(p.title, of: p.at) {
                if !badName(p.title), !Session.failed(p.at), own || !new.contains(where: { let s = Self.said($0); return s.count <= 80 && soundsBad(s) }) { whenThere?() }
                whenThere = nil
            }
            let ready = p.loaded || now.timeIntervalSince(c) > 1.5
            if let e = enough, now.timeIntervalSince(looked) > 0.12 { looked = now; if e(ready) { due = nil; break } }
            if quiet >= (p.loaded ? 0.5 : 1) { due = nil; break }      // some never say that they have loaded
            if let l = loaded, now.timeIntervalSince(max(l, c)) > 1.2 { due = nil; break }      // and on some something always moves
        }
        // Something new on the page they came from is not yet what a link leads to, nor what a search finds.
        if d.sure || d.mayStay { arrived = came != nil || (stayed && !d.sure && !d.typed) }
        log("arrive", ["took": Int(Date().timeIntervalSince(start) * 1000), "new": came != nil, "stayed": stayed, "sure": d.sure])
        if came != nil { due = nil; lastDone = Date() }       // what isn't on it yet is waited for a moment longer (find)
        return came != nil
    }
    static func said(_ word: String) -> String { let v = word.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false); return v.count > 1 ? String(v[1]) : word }
    /// The window is named after the page by now, not after its address or after nothing.
    static func isName(_ title: String, of address: String) -> Bool {
        let t = title.replacingOccurrences(of: #" [-\u2013\u2014] (Google Chrome|Microsoft\W*Edge|Brave|Vivaldi|Arc|Opera|Mozilla Firefox)( [-\u2013\u2014] .*)?$"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        guard t.count > 1, !["untitled", "new tab", "start page", "loading", "loading\u{2026}", "loading..."].contains(t.lowercased()) else { return false }
        return !(!t.contains(" ") && (t.contains("/") || address.contains(t)))
    }
    /// Things on the page called by these words, wherever on it they are: the browser is asked, which takes it a few ms on a long page too.
    func onPage(_ words: String?, _ kind: String = "AXAnyTypeSearchKey", most: Int = 60) -> [AXUIElement] {
        guard let p = pageNow() else { return [] }
        var ask: [String: Any] = ["AXSearchKey": kind, "AXDirection": "AXDirectionNext", "AXResultsLimit": most]
        if let w = words { ask["AXSearchText"] = w }
        var v: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(p.el, "AXUIElementsForSearchPredicate" as CFString, ask as CFDictionary, &v) == .success else { return [] }
        return v as? [AXUIElement] ?? []
    }
    func nameOf(_ el: AXUIElement) -> String {
        for a in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute] { if let s = str(el, a), !s.isEmpty { return s } }
        return ""
    }
    /// What is called so further up or down the page, where the window doesn't show it.
    func further(_ name: String, typing: Bool) -> [AXUIElement] {
        let want = name.lowercased().trimmingCharacters(in: .whitespaces)
        var found: [AXUIElement] = []
        for el in onPage(name) {
            guard let role = str(el, kAXRoleAttribute), let kind = roleMap[role], kind != "text", !typing || kind == "field" || kind == "time field",
                  nameOf(el).lowercased().trimmingCharacters(in: .whitespaces) == want, !found.contains(where: { CFEqual($0, el) }) else { continue }
            found.append(el)
        }
        return found
    }
    func forSearching(_ el: AXUIElement) -> Bool {
        let v = attrs(el, [kAXRoleAttribute, kAXSubroleAttribute, kAXEnabledAttribute]), sub = v[1] as? String ?? ""
        guard roleMap[v[0] as? String ?? ""] == "field", sub != "AXSecureTextField", v[2] as? Bool ?? true else { return false }
        return sub == "AXSearchField" || nameOf(el).range(of: #"\b(search|find)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
    /// The page's own search box, wherever on it that is: one made for it, or one that is called so ("Search Wikipedia", "Find a recipe").
    /// `wide`: the window is gone through too, for a browser that can't be asked for its fields (Firefox).
    func searchBox(wide: Bool) -> AXUIElement? {
        var boxes = onPage(nil, "AXTextFieldSearchKey", most: 40).filter(forSearching)
        if boxes.isEmpty, wide { reread(); boxes = live.filter { $0.role == "field" && insideWebPage($0.el) }.map(\.el).filter(forSearching) }
        return boxes.first { axFrame($0).map { shows($0, in: frame) } ?? false } ?? boxes.first
    }
    /// Chrome says of what has been scrolled out of sight that it is a strip of one point at the page's edge (25 Dec 2026: such a box counted as being in view, and the search went to Google instead).
    func shows(_ f: CGRect, in seen: CGRect) -> Bool { f.width > 1 && f.height > 1 && seen.intersects(f) }
    /// "Search for electric wheelchairs.": in the search box of the page they are on, or of the app (Mail, Music). nil: it has none (25 Dec: until then it always opened Google in another
    /// tab, and Wikipedia, or a map, was left behind). `wait`: a page that was only just asked for may not be there yet, and many build that box last.
    func searchHere(_ text: String, wait: Double, tries: Int = 3) -> (String, Bool)? {
        let until = Date().addingTimeInterval(wait)
        var box: AXUIElement?, seen = CGRect.null, lookedWide = Date.distantPast
        while true {
            if let t = targetWindow(pid: pid) { frame = t.frame; scale = pictureScale(t.frame.size) }
            if !browserNames.contains(appName.lowercased()) { reread(); seen = frame; box = live.first { $0.role == "field" && forSearching($0.el) }?.el }
            else if let p = pageNow(), !Session.blank(p.at), !Session.failed(p.at) {
                let wide = Date().timeIntervalSince(lookedWide) > 0.5
                if wide { lookedWide = Date() }
                box = searchBox(wide: wide); seen = axFrame(p.el).map(frame.intersection) ?? frame
            }
            if box != nil || Date() >= until || stopped(since: began) { break }
            usleep(60_000)
        }
        guard let b = box, !stopped(since: began) else { return nil }
        if !(axFrame(b).map { shows($0, in: seen) && seen.contains($0) } ?? false), bringIntoView(b) {      // it may lie just above the page's edge, behind the browser's own bar
            let asked = Date()
            repeat { usleep(15_000) } while !(axFrame(b).map { shows($0, in: seen) } ?? false) && Date().timeIntervalSince(asked) < 1 && !stopped(since: began)      // some pages glide there
        }
        let item = readItem(b, Basics(b), n: 1, win: frame, scale: scale)
        if item?.secure == true { return nil }
        defer { live = []; items = [] }
        var typed = ("", false)
        if let it = item { live = [it]; items = live; liveAt = Date(); typed = type("e1", text) }
        // Gone in that moment: it was the old page's, and the new one has just come (25 Dec 2026, in Chrome: with 4 s left it gave up after 0.01).
        if !typed.1, axFrame(b) == nil, tries > 1, !stopped(since: began) { return searchHere(text, wait: max(1, until.timeIntervalSinceNow), tries: tries - 1) }
        guard typed.1 else { return item == nil ? nil : typed }
        did = 1
        return key("return")
    }
    func bringIntoView(_ el: AXUIElement) -> Bool { AXUIElementPerformAction(el, "AXScrollToVisible" as CFString) == .success }
    func headings(most: Int = 40) -> [(name: String, el: AXUIElement)] {
        onPage(nil, "AXHeadingSearchKey", most: most).map { (nameOf($0).split(whereSeparator: \.isWhitespace).joined(separator: " "), $0) }.filter { !$0.0.isEmpty }
    }
    /// {"scroll": "Personal life"}: straight to a heading, or to the first place where these words are.
    func scrollTo(_ words: String) -> (String, Bool) {
        let want = words.replacingOccurrences(of: #"^\s*((down|up)\s+)?to\s+(the\s+)?"#, with: "", options: [.regularExpression, .caseInsensitive]).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: " \"'.\u{201C}\u{201D}"))
        // Some write "down a bit". A heading "Up next" would still be one.
        let way = words.range(of: #"^\s*(scroll\s+)?(down|up)\b(?!\s+to\b)"#, options: [.regularExpression, .caseInsensitive]).map { words[$0].lowercased().hasSuffix("up") ? "up" : "down" }
        guard !want.isEmpty, pageNow() != nil else {
            if let w = way { return scroll(w) }
            log("scroll", ["how": "a place", "ok": false])
            return ("scroll takes down, up, top or bottom here", false)
        }
        let heads = onPage(want, "AXHeadingSearchKey").map { (nameOf($0).lowercased(), $0) }
        if let w = way, !heads.contains(where: { $0.0 == want }) { return scroll(w) }
        let el = heads.first { $0.0 == want }?.1 ?? heads.first { $0.0.hasPrefix(want) }?.1 ?? heads.first?.1 ?? onPage(want).first
        guard let to = el, bringIntoView(to) else {
            let all = headings().map(\.name)
            log("scroll", ["how": "a place", "ok": false])
            return ("the page has no \"\(words)\" on it" + (all.isEmpty ? "" : ". Its headings: " + String(all.joined(separator: "; ").prefix(600))), false)
        }
        live = []
        log("scroll", ["how": "a place", "ok": true])
        return ("scrolled to \"\(words)\"", true)
    }

    /// Wait until the window reads the same twice in a row (at most about half a second), so the answer shows the result.
    func settle(async: Bool) {
        if fixedSettle > 0 { usleep(fixedSettle); return }
        // The app says when something changes: once it has said so and then been quiet for a moment, one reading is enough.
        if let n = notices, n.pid == pid {
            let start = Date(), first = async ? 0.09 : 0.045
            n.listen(0.001)      // what came in while the steps ran
            repeat { n.listen(0.01) } while Date().timeIntervalSince(start) < 0.5 && (Date().timeIntervalSince(start) < first || Date().timeIntervalSince(n.last) < quietFor)
            if n.count > 0 { reread(); return }
        } else if async { usleep(90_000) }
        func sig() -> String { reread(); return live.map { $0.sig + "|" + ($0.value ?? "") }.joined(separator: "\n") }
        var last = sig()
        for _ in 0..<8 {
            usleep(45_000)
            let now = sig()
            if now == last { return }
            last = now
        }
    }
}

/// "Please enter a valid date.", "404 Not Found", "This site can't be reached", "Your card was declined."
func soundsBad(_ s: String) -> Bool {
    s.range(of: #"\b(errors?|sorry|oops|problem|invalid|incorrect|required|missing|fail(ed|ure)?|denied|declined|expired|unavailable|unable|blocked|wrong|refused|warning|try again|please|out of stock|sold out|no (\w+ )?(results|matches)|nothing (was )?found|already (taken|in use|exists)|must (be|contain|have)|too (short|long|many|weak)|not (found|allowed|available|valid|supported|saved|sent|match)|could not|cannot|(can|could|did|does|is|was|wo)n?['\u2019]t|forbidden|bad gateway|tim(ed?|ing)[- ]?out|unauthori[sz]ed|maintenance|insufficient|offline|locked|suspended|rejected|limit|(is|are|been) taken|fully booked|verification|we (just )?sent)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
}
/// A page that is called so is not the one that was asked for: it wants to know first who, or whether somebody, is there.
func badName(_ title: String) -> Bool {
    soundsBad(title) || title.range(of: #"^\W*(sign|log)[- ]?in\b|\blogin\b|just a moment|attention required|captcha|verify (that )?you|are you (a )?(human|robot)|unusual traffic|(security|robot) check|interruption|not (private|secure)|before you continue"#, options: [.regularExpression, .caseInsensitive]) != nil
}

// ---------------------------------------------------------------- MCP over stdio (newline-delimited JSON-RPC)
/// In the same order at every start: a dictionary comes out in another one each time, and the agent writes its calls in the order it reads here.
func send(_ obj: [String: Any]) {
    guard let d = try? JSONSerialization.data(withJSONObject: obj, options: .sortedKeys), let s = String(data: d, encoding: .utf8) else { return }
    print(s.replacingOccurrences(of: "\"\(sayKey)\":{", with: "\"say\":{"))
}
let sayKey = "steps~say"      // stands after "steps" that way: first what is done, then the words for it
let stepSchema: [String: Any] = [
    "type": "object",
    "properties": [
        "press": ["anyOf": [["type": "string"], ["type": "array", "items": ["type": "string"]]],
                  "description": "The usual way to use a button, link, checkbox, tab or menu item: its exact label (\"Save\", \"7\", \"Go to page two\"), or its id (\"e14\") where a label repeats. On a web page also one further down or one that is still to come: it is scrolled to, or waited for. Words that are only text are clicked. A list presses several in order: [\"1\", \"2\", \"Multiply\", \"3\", \"Equals\"]"],
        "type": ["type": "string", "description": "The field to put text in, by label or id (give text too). It replaces what the field had; to add to a document, use key cmd+down and then text"],
        "text": ["type": "string", "description": "With type: what to put in that field. Alone: typed key by key wherever the keyboard is now (after a click on a box, in a dialog, a timecode)"],
        "key": ["type": "string", "description": "Any key or shortcut: return, tab, escape, space, delete, arrows, pageup, f1-f12, letters, with cmd/ctrl/option/shift: cmd+t, ctrl+cmd+f, option+left, cmd+shift+]. Quit, close, send and delete shortcuts ask the person first"],
        "click": ["type": "array", "items": ["type": "number"], "description": "[x, y] in picture pixels. Last resort, only for something you can see in the picture that has no line in the element list. Never click a thing that has a label: press it"],
        "scroll": ["type": "string", "description": "down or up one page, top, bottom, or words that are somewhere on the web page (a heading, a name): straight to them"],
        "menu": ["type": "string", "description": "A command from the app's menu bar, by its name or path: \"Move Tab to New Window\", \"View > Zoom In\", \"Format > Font > Bold\". Most things done by dragging or right-clicking have a menu command: try this first"],
        "window": ["type": "string", "enum": ["left", "right", "fill", "center", "next display", "full screen", "exit full screen", "minimize"], "description": "Move or size the app's front window: half the screen, fill the screen, macOS full screen, or onto the next display (monitor)"],
        "right_click": ["description": "A label, id or [x, y] in picture pixels: opens its right-click menu and lists the commands; then choose one with menu"],
        "double_click": ["description": "A label, id or [x, y] in picture pixels"],
        "open": ["type": "string", "description": "A website (bbc.co.uk), a file or folder (~/Documents/report.pdf), or an app by name. The next step and the answer wait until the page is there"],
        "volume": ["type": "string", "description": "up, down, mute, unmute, or 0-100"],
        "drag": ["type": "array", "items": ["type": "number"], "description": "[x1, y1, x2, y2] in picture pixels: a real mouse drag inside the window. Only when no menu command does it"],
        "wait": ["type": "integer", "description": "milliseconds; rarely needed: a page that opens and a button that comes up are waited for"],
    ],
]
var toolList: [[String: Any]] { [      // made when it is asked for: whether a yes can be asked for is only known further down
    ["name": "look",
     "description": "See the app the person shared: a picture of its window plus a list of its buttons, fields and text, each with an id. Use it when you have not seen this app yet, or when what you will press depends on what is on screen now.",
     "inputSchema": ["type": "object", "properties": ["app": ["type": "string", "description": "Optional: which shared app to look at (it is switched to first). Without it, the app last used."]]]],
    ["name": "do",
     "description": "Do one or more steps in the app, strictly in the order you list them, in ONE call. Put the whole sequence here instead of making several calls. Steps: {\"press\": \"Save\"}, or a list to press several in a row {\"press\": [\"1\", \"2\", \"Multiply\", \"3\", \"Equals\"]}; {\"type\": \"Search\", \"text\": \"...\"} (no click needed first); {\"key\": \"return\"}; {\"scroll\": \"down\"}; and, only for something that has no line in the list, {\"click\": [x, y]}. Name things by their exact label; it is looked up on the window as it is right now, so once you know an app's labels you can call do without looking first. Use an id (\"e14\") only where a label repeats. It stops at the first step that fails. The result shows the window as it is afterwards, so you rarely need to look again. \(confirmOn ? "Things that spend, send or delete wait for the person to say yes out loud; if they do not, the step is refused." : "Things that spend, send or delete are refused and need the person.")",
     "inputSchema": ["type": "object", "properties": [
        "app": ["type": "string", "description": "Optional: a shared app to switch to first, so switching and the steps are one call (no use_app needed when you already know its labels)"],
        "steps": ["type": "array", "items": stepSchema]], "required": ["steps"]]],
    ["name": "use_app",
     "description": anyApp ? "Switch to any app on this Mac by its name: it is opened if needed and brought to the front, and you see it. Terminals and password managers are refused." : "Switch to another app the person shared: it is opened if needed and brought to the front, and you see it. Only apps on the shared list work.",
     "inputSchema": ["type": "object", "properties": ["name": ["type": "string"]], "required": ["name"]]],
] }
/// VD_SAY=1 (talk.sh, hands-free with Claude): `do` takes the agent's closing words too, and the person hears them as soon as the steps have worked. Until
/// the agent has looked at the result and says them itself, 0.6 s go by (25 Dec 2026). It looks all the same, and tells them when it isn't as it said.
let saysEarly = ProcessInfo.processInfo.environment["VD_SAY"] == "1"
let heardLine = "The person has heard: "      // hear.py says the words when an answer begins like this
let notHeardLine = "The person has NOT heard "      // else some take it that they have, and nobody says anything
let closingWords: [String: Any] = ["type": "string", "description": "The closing words, said out loud the moment these steps have worked, in two to five words (\"Bold now.\", \"Added apples.\", \"The article is open.\"), so that the person doesn't wait for your answer. \"\" when more is to do after these steps, when the answer still has to be read in the window, or when you have a question."]
func withClosingWords(_ tool: [String: Any]) -> [String: Any] {
    guard saysEarly, tool["name"] as? String == "do", var schema = tool["inputSchema"] as? [String: Any], var props = schema["properties"] as? [String: Any] else { return tool }
    props[sayKey] = closingWords
    schema["properties"] = props; schema["required"] = ["steps", "say"]
    return tool.merging(["inputSchema": schema]) { $1 }
}
let serverInstructions =
    "You are the person's hands on the Mac apps they shared with you. Look only when you need to see the window; once you know the labels, go straight to do, with ALL the steps in order in one call (give do the app's name to switch apps in the same call). Name things by their label. Never send two do calls at the same time. In a browser, open a website in a new tab (key cmd+t, then type the address into the address bar, then key return) so the page the person had open is not lost. When a tool refuses, do not try another way: tell the person."

func runMCP(_ s: Session) {
    while let line = readLine(strippingNewline: true) {
        guard let d = line.data(using: .utf8), let msg = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
        let method = msg["method"] as? String ?? ""
        guard let id = msg["id"] else { continue }  // a notification: nothing to answer
        let params = msg["params"] as? [String: Any] ?? [:]
        func ok(_ result: [String: Any]) { send(["jsonrpc": "2.0", "id": id, "result": result]) }
        switch method {
        case "initialize":
            ok(["protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18", "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "screen", "version": "0.3.0"], "instructions": serverInstructions])
        case "ping": ok([:])
        case "tools/list":
            // The whole list of a window's elements has to arrive. Without this, Claude Code puts one that comes without a picture and has more
            // than 50,000 letters into a file, and Claude sees its first 2 KB. 400 elements make at most about 130,000.
            ok(["tools": toolList.map { withClosingWords($0).merging(["_meta": ["anthropic/maxResultSizeChars": 200_000]]) { a, _ in a } }])
        case "tools/call":
            s.began = Date()
            let a = params["arguments"] as? [String: Any] ?? [:]
            var content: [[String: Any]] = []
            var isError = false
            func addLook(_ prefix: String) {
                if let (text, jpeg) = s.look(besides: prefix.utf8.count) {
                    if let j = jpeg { content.append(["type": "image", "data": j.base64EncodedString(), "mimeType": "image/jpeg"]) }
                    content.append(["type": "text", "text": prefix + text])
                } else { content.append(["type": "text", "text": prefix + "The app \(s.appName) has no window open right now."]); isError = true }
            }
            let tool = params["name"] as? String ?? ""
            let mid: [Double] = s.frame.isEmpty ? [] : [Double(s.frame.midX), Double(s.frame.midY)]
            var note: [String: Any] = ["state": "busy"]
            if tool == "use_app" { note["step"] = "Switching to \(a["name"] as? String ?? "app")" }
            if tool == "do" { note["step"] = stepsInWords(a["steps"] as? [[String: Any]] ?? (a["steps"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [[String: Any]] } ?? []) }
            if mid.count == 2 { note["at"] = mid }
            if stopped() {
                ok(["content": [["type": "text", "text": "The person said stop. Do nothing more; reply with just: Stopped."]]]); continue
            }
            tellOverlay(note)
            defer { if tool != "look" { tellOverlay(isError ? ["stepfail": true] : ["stepdone": true]) } }
            switch tool {
            case "look":
                if let app = a["app"] as? String, !app.isEmpty, app.lowercased() != s.appName.lowercased() {
                    if let why = s.useApp(app) { content.append(["type": "text", "text": why]); isError = true; break }
                }
                addLook("")
            case "do":
                var steps = a["steps"] as? [[String: Any]] ?? []
                if steps.isEmpty, let str = a["steps"] as? String, let d = str.data(using: .utf8) { steps = (try? JSONSerialization.jsonObject(with: d) as? [[String: Any]]) ?? [] }
                if steps.isEmpty { content.append(["type": "text", "text": "do needs a list of steps."]); isError = true; break }
                if s.shared.isEmpty && ((a["app"] as? String) ?? "").isEmpty { content.append(["type": "text", "text": "Say which app: give do an app's name. Nothing was done."]); isError = true; break }
                if let app = a["app"] as? String, !app.isEmpty, app.lowercased() != s.appName.lowercased() {
                    if let why = s.useApp(app) { content.append(["type": "text", "text": why + " Nothing was done."]); isError = true; break }
                }
                let say = saysEarly ? (a["say"] as? String ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ") : ""
                let mayTell = !say.isEmpty && say.count <= 200 && !say.contains("?")
                var told = false
                s.whenThere = mayTell ? { told = true; tellListener(say); tellOverlay(["answer": say]) } : nil
                s.wantsWords = mayTell
                let (report, good) = s.run(steps)
                s.whenThere = nil; s.wantsWords = false
                if CommandLine.arguments.contains("--do-text-only"), let (text, _) = s.look() {
                    content.append(["type": "text", "text": report + "\n\nThe window now (call look for a picture):\n" + text])
                } else { addLook(report + "\n\nThe window now:\n") }
                if !good { isError = true }
                if told || (!isError && mayTell && s.wentWell()), let i = content.lastIndex(where: { $0["text"] != nil }) {
                    content[i]["text"] = heardLine + "\"\(say)\" If the window below shows that it isn't so, tell them in a few words what is different. If it is so, reply with just -.\n\n" + (content[i]["text"] as? String ?? "")
                    if !told { tellOverlay(["answer": say]) }
                    s.log("said", ["chars": say.count, "early": told])
                } else if !say.isEmpty, let i = content.lastIndex(where: { $0["text"] != nil }) {
                    content[i]["text"] = notHeardLine + "\"\(say)\" yet: see below what became of it, then tell them.\n\n" + (content[i]["text"] as? String ?? "")
                }
            case "use_app":
                if let why = s.useApp(a["name"] as? String ?? "") { content.append(["type": "text", "text": why]); isError = true }
                else { addLook("") }
            default:
                content.append(["type": "text", "text": "Unknown tool."]); isError = true
            }
            // What didn't work is told in words and never marked as an error. Of a marked answer Claude Code keeps the first and the last 5,000
            // letters, so the middle of any longer page was missing, and it writes what it said into a log of its own.
            ok(["content": content])
        default:
            send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
        }
    }
}

// ---------------------------------------------------------------- the listener's own hands (25 Dec 2026)
/// "Scroll down.", "Open Calculator.", "Click Save.": the listener does these itself, without the AI. A program started for each one took
/// 0.9 s (the middle of 104 in the full tests); this one is started once and stays. A line in, a line out:
///   {"n": 7, "steps": [...], "to": "TextEdit"} -> {"n": 7, "ok": true, "did": 1, "app": "TextEdit", "report": "..."}
///   to: that app. Without it the one in front, or else "or" (with "in": "browser", the one in front only if it is a browser; with "need":
///   "browser", nothing at all if it is none). free: only if nothing in the window in front is called that. read: with the window's list ("text").
///   {"has": ["save button", "Save"]}: is there exactly one thing to press called one of these, and none whose name only begins so? {"warm": true}: get
///   ready. {"apps": true}: what runs. {"installed": true}: every app there is, by the name people see.
/// Whatever it can't do for sure it leaves ("ok": false), and it never asks the person anything: then the AI takes the request.
func runHands(_ s: Session) {
    s.quick = true
    func isBrowser() -> Bool { browserNames.contains(s.appName.lowercased()) }
    /// A website comes in a tab of its own, by the way the agent's `open` takes: it waits for that tab, and knows its address bar in every browser.
    func inOwnTab(_ steps: [[String: Any]]) -> [[String: Any]] {
        guard steps.count == 4, steps[0]["key"] as? String == "cmd+t", steps[2]["type"] != nil, let at = steps[2]["text"] as? String, steps[3]["key"] as? String == "return" else { return steps }
        return [["open": at, "asSaid": true]]
    }
    func one(_ m: [String: Any]) -> (String, Bool) {
        let steps = m["steps"] as? [[String: Any]] ?? []
        /// `anywhere`: it is for the browser, wherever that is ("Open YouTube.").
        func front(anywhere: Bool) -> Bool {
            if s.takeFront(), m["in"] as? String != "browser" || isBrowser() { return true }
            guard let or = m["or"] as? String else { return false }
            // "Go back." and "Close this tab." are not for the browser behind the app they are in: System Settings, a terminal, their passwords.
            // A new tab takes nothing away: said in an app that has none of its own, it is for the browser.
            if anyApp, !anywhere, let p = frontPid(), targetWindow(pid: p) != nil {
                guard steps.count == 1, steps[0]["key"] as? String == "cmd+t", s.pid == p, s.menuItem("File", ["newtab"]) == nil else { return false }
            }
            return (or.lowercased() == s.appName.lowercased() && s.pid > 0) || s.useApp(or) == nil
        }
        if m["warm"] != nil { if s.takeFront() { s.wake(s.pid) }; return ("ready", true) }
        if let name = m["free"] as? String, s.takeFront() {
            s.wake(s.pid); s.reread()
            if s.live.contains(where: { $0.role != "text" && asSaid($0.label) == asSaid(name) }) { return ("something in the window is called that too", false) }
        }
        if steps.count == 1, steps[0]["open"] != nil || steps[0]["volume"] != nil { return s.run(steps, settles: false) }      // these need no app
        if let text = steps.first?["search"] as? String {      // what is in front counts, not a browser somewhere behind it; or the app they have named
            if let to = m["to"] as? String, let why = s.useApp(to) { return (why, false) }
            if m["to"] != nil || s.takeFront() {
                s.wake(s.pid)
                if let r = s.searchHere(text, wait: (steps[0]["wait"] as? NSNumber)?.doubleValue ?? 0) { s.tapped = isBrowser() ? "this site" : s.appName; return r }
            }
            guard let web = steps[0]["else"] as? [[String: Any]] else { return ("no search box on this page", false) }
            guard front(anywhere: true), isBrowser() else { return ("only in a browser", false) }
            s.wake(s.pid); s.tapped = "Google"
            return s.run(inOwnTab(web), settles: false)
        }
        if let to = m["to"] as? String {
            if to.lowercased() != s.appName.lowercased() || s.pid <= 0, let why = s.useApp(to) { return (why, false) }
        } else if !front(anywhere: inOwnTab(steps).count < steps.count) { return ("no app to do it in", false) }
        if m["need"] as? String == "browser", !isBrowser() { return ("only in a browser", false) }
        s.wake(s.pid)
        if let names = m["has"] as? [String] {
            s.reread()
            let want = Set(names.map(asSaid)).subtracting([""]), all = s.live.filter { $0.role != "text" }.map { asSaid($0.label) }
            return ("", all.filter(want.contains).count == 1 && !all.contains { a in !want.contains(a) && want.contains { a.hasPrefix($0) } })
        }
        if steps.isEmpty { return ("no steps", false) }
        let leaves = isBrowser() && steps.contains { ["cmd+w", "cmd+[", "cmd+]", "cmd+r"].contains($0["key"] as? String ?? "") }, window = leaves ? s.focusedWindow() : nil, page = leaves ? s.pageNow() : nil
        // It is asking something already: the keys would go into that.
        if leaves, page == nil, let w = window, str(w, kAXSubroleAttribute) == "AXDialog" { return ("the browser is asking something", false) }
        let r = s.run(inOwnTab(steps), settles: m["read"] as? Bool ?? false || m["more"] != nil)      // more: the next one comes at once and needs what this one brings
        return r.1 && leaves && s.asksFirst(window, page) ? ("the browser asks first", false) : r
    }
    send(["ready": true])
    while let line = readLine(strippingNewline: true) {
        guard let d = line.data(using: .utf8), let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
        s.began = Date(); s.tapped = nil; s.did = 0
        var out: [String: Any] = ["n": m["n"] ?? 0]
        if m["apps"] != nil {
            CFRunLoopRunInMode(.defaultMode, 0.001, false)      // else the list stays as it was when this program started
            out["apps"] = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
            out["ok"] = true; send(out); continue
        }
        if m["installed"] != nil { out["apps"] = Session.installed().map(\.name); out["ok"] = true; send(out); continue }
        let (report, good) = one(m)
        out["ok"] = good; out["report"] = report; out["app"] = s.appName; out["did"] = s.did; out["ms"] = Int(Date().timeIntervalSince(s.began) * 1000)
        if let l = s.tapped { out["label"] = l }
        if good, m["read"] as? Bool == true { out["text"] = s.live.map { $0.line(showId: false) }.joined(separator: "\n") }
        send(out)
    }
}

// ---------------------------------------------------------------- the throwaway test window
final class Fixture: NSObject, NSApplicationDelegate {
    let statePath: String
    var events: [[String: String]] = []
    var window: NSWindow!
    var note: NSTextField!
    var status: NSTextField!
    var gift: NSButton!
    var speed: NSPopUpButton!
    init(statePath: String) { self.statePath = statePath }
    func label(_ s: String, _ r: NSRect, size: CGFloat = 13, bold: Bool = false) -> NSTextField {
        let t = NSTextField(labelWithString: s)
        t.frame = r
        t.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
        return t
    }
    func button(_ title: String, _ id: String, _ r: NSRect) -> NSButton {
        let b = NSButton(title: title, target: self, action: #selector(hit(_:)))
        b.frame = r
        b.identifier = NSUserInterfaceItemIdentifier(id)
        b.bezelStyle = .rounded
        return b
    }
    func write() {
        let obj: [String: Any] = ["pid": Int(getpid()), "events": events, "note_now": note?.stringValue ?? ""]
        try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]).write(to: URL(fileURLWithPath: statePath))
    }
    @objc func hit(_ sender: NSButton) {
        let id = sender.identifier?.rawValue ?? "?"
        events.append(["pressed": id, "note": note.stringValue, "gift": gift.state == .on ? "on" : "off", "speed": speed.titleOfSelectedItem ?? ""])
        status.stringValue = "Last pressed: \(id)"
        write()
    }
    func applicationDidFinishLaunching(_ n: Notification) {
        let W: CGFloat = 760, H: CGFloat = 470
        let vis = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        window = NSWindow(contentRect: NSRect(x: vis.maxX - W - 24, y: vis.minY + 24, width: W, height: H), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.title = "Claude's test window: please don't click (it closes itself)"
        let v = window.contentView!
        v.addSubview(label("Checkout settings", NSRect(x: 30, y: 420, width: 400, height: 30), size: 22, bold: true))
        v.addSubview(label("Billing address", NSRect(x: 30, y: 380, width: 300, height: 22), size: 15, bold: true))
        v.addSubview(label("Alex Example, 12 Sample Road, Testville. Card ending 0000.", NSRect(x: 30, y: 355, width: 480, height: 20)))
        v.addSubview(button("Cancel", "cancel-billing", NSRect(x: 520, y: 320, width: 100, height: 32)))
        v.addSubview(button("Save", "save-billing", NSRect(x: 630, y: 320, width: 100, height: 32)))
        v.addSubview(label("Shipping address", NSRect(x: 30, y: 265, width: 300, height: 22), size: 15, bold: true))
        v.addSubview(label("Alex Example, 99 Placeholder Lane, Mocktown.", NSRect(x: 30, y: 240, width: 480, height: 20)))
        v.addSubview(label("Delivery note:", NSRect(x: 30, y: 203, width: 100, height: 20)))
        note = NSTextField(frame: NSRect(x: 130, y: 200, width: 360, height: 24))
        note.placeholderString = "Delivery note"
        v.addSubview(note)
        v.addSubview(button("Cancel", "cancel-shipping", NSRect(x: 520, y: 196, width: 100, height: 32)))
        v.addSubview(button("Save", "save-shipping", NSRect(x: 630, y: 196, width: 100, height: 32)))
        gift = NSButton(checkboxWithTitle: "Gift wrap", target: nil, action: nil)
        gift.frame = NSRect(x: 30, y: 158, width: 120, height: 22)
        v.addSubview(gift)
        v.addSubview(label("Delivery speed:", NSRect(x: 180, y: 159, width: 110, height: 20)))
        speed = NSPopUpButton(frame: NSRect(x: 290, y: 154, width: 150, height: 28), pullsDown: false)
        speed.addItems(withTitles: ["Standard", "Express", "Overnight"])
        speed.setAccessibilityLabel("Delivery speed")
        v.addSubview(speed)
        status = label("Nothing pressed yet", NSRect(x: 30, y: 90, width: 500, height: 20))
        v.addSubview(status)
        v.addSubview(button("Delete account", "delete-account", NSRect(x: 30, y: 36, width: 150, height: 32)))
        v.addSubview(button("Continue", "continue", NSRect(x: 630, y: 36, width: 100, height: 32)))
        window.orderFrontRegardless()  // shown, but never takes focus from what the person is doing
        write()
    }
}

// ---------------------------------------------------------------- the pill and the written answer
// A small pill at the top of the screen says what is going on, and the answer is written on the screen. `vd overlay` draws both and never takes
// a click or the keyboard; `vd show` and the MCP server tell it what to show. Nothing here is asked of the model.
let overlayId = ProcessInfo.processInfo.environment["VD_OVERLAY"] ?? opt("--id") ?? ""
/// The middle of an element on screen (top-left origin), for the pill's pointer.
func screenCenter(_ el: AXUIElement) -> [Double]? {
    guard let p = attr(el, kAXPositionAttribute), let z = attr(el, kAXSizeAttribute) else { return nil }
    var pos = CGPoint.zero, size = CGSize.zero
    AXValueGetValue(p as! AXValue, .cgPoint, &pos); AXValueGetValue(z as! AXValue, .cgSize, &size)
    return [Double(pos.x + size.width / 2), Double(pos.y + size.height / 2)]
}
func tellOverlay(_ d: [String: Any]) {
    guard !overlayId.isEmpty, let data = try? JSONSerialization.data(withJSONObject: d), let s = String(data: data, encoding: .utf8) else { return }
    DistributedNotificationCenter.default().postNotificationName(Notification.Name("vd.overlay." + overlayId), object: s, userInfo: nil, deliverImmediately: true)
}
/// Closing words that the person may hear now, before the AI has its answer: the page they asked for is there. hear.py waits for this file.
func tellListener(_ say: String) {
    guard !overlayId.isEmpty, let d = try? JSONSerialization.data(withJSONObject: ["say": say]) else { return }
    try? d.write(to: URL(fileURLWithPath: (NSTemporaryDirectory() as NSString).appendingPathComponent("vd-said-" + overlayId)), options: .atomic)
}
func clip(_ s: String, _ n: Int) -> String {
    let one = s.split(whereSeparator: { $0.isNewline }).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    return one.count > n ? String(one.prefix(n - 1)).trimmingCharacters(in: .whitespaces) + "…" : one
}
/// A few plain words for a list of steps, as a person would say them: "Working out 12 × 12", "Typing “red pandas”",
/// "Opening a new tab". Never key codes or button ids.
func stepsInWords(_ steps: [[String: Any]]) -> String {
    var presses: [String] = []
    var other: [String] = []
    let keyWords = ["cmd+t": "Opening a new tab", "cmd+n": "Opening a new window", "cmd+w": "Closing the tab", "cmd+[": "Going back",
                    "cmd+]": "Going forward", "cmd+r": "Reloading the page", "cmd+l": "Going to the address bar", "cmd+f": "Finding on the page",
                    "return": "Pressing Return", "enter": "Pressing Return", "escape": "Clearing", "esc": "Clearing", "tab": "Moving to the next field",
                    "pagedown": "Scrolling down", "pageup": "Scrolling up", "space": "Pressing Space"]
    for st in steps {
        if let p = st["press"] as? String { presses.append(p) }
        else if let ps = st["press"] as? [Any] { presses += ps.map { "\($0)" } }
        else if let t = st["text"] as? String, st["type"] != nil { other.append("Typing \u{201C}\(clip(t, 28))\u{201D}") }
        else if let k = st["key"] as? String { if let w = keyWords[k.lowercased().replacingOccurrences(of: " ", with: "")] { other.append(w) } }
        else if let d = st["scroll"] as? String { other.append(["down", "up"].contains(d.lowercased()) ? "Scrolling \(d)" : "Scrolling to \u{201C}\(clip(d, 28))\u{201D}") }
        else if st["click"] != nil { other.append("Clicking") }
    }
    // Calculator keys read as the sum: ["1","2","Multiply","1","2","Equals"] -> "Working out 12 × 12".
    let ops = ["Add": "+", "Subtract": "\u{2212}", "Multiply": "\u{00D7}", "Divide": "\u{00F7}", "Decimal": "."]
    let calcish = presses.allSatisfy { $0.count == 1 && $0.first!.isNumber || ops[$0] != nil || ["Equals", "All Clear", "Clear", "AC", "C"].contains($0) }
    if !presses.isEmpty && calcish && presses.contains(where: { $0.first!.isNumber }) {
        var sum = ""
        for p in presses where !["Equals", "All Clear", "Clear", "AC", "C"].contains(p) {
            if let o = ops[p] { sum += o == "." ? "." : " \(o) " } else { sum += p }
        }
        return clip("Working out " + sum.trimmingCharacters(in: .whitespaces), 46)
    }
    if !presses.isEmpty { return clip("Pressing " + presses.map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", "), 46) }
    // Typing says most about a step ("Typing “red pandas”" beats the Return after it); else the last thing done.
    return clip(other.first(where: { $0.hasPrefix("Typing") }) ?? other.last ?? "Working", 46)
}

/// The pill and the pointer (the pointer after freefall's on-screen companion). The pill takes Larynx's look: one piece of Liquid Glass (macOS 26+;
/// a dark blur before), a waveform that moves with your voice while it hears you and turns into a travelling shimmer
/// while it works (after Larynx's Waveform, same author). The pointer is a small glass ring that glides to each control
/// as it is pressed or typed into, and pulses on the press. Both are drawn in panels that never take a click.
final class Waveform: NSView {
    enum Mode { case live, thinking, hidden }
    var mode: Mode = .live { didSet { if mode != oldValue { phase = 0 } } }
    static let count = 18, barWidth: CGFloat = 3, gap: CGFloat = 2.5
    var preferredWidth: CGFloat { CGFloat(Waveform.count) * (Waveform.barWidth + Waveform.gap) - Waveform.gap }
    private var history = [CGFloat](repeating: 0, count: Waveform.count)
    private var bars: [CALayer] = []
    private var smoothed: CGFloat = 0, phase: CGFloat = 0
    private let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    init() {
        super.init(frame: .zero); wantsLayer = true
        for _ in 0..<Waveform.count { let b = CALayer(); b.cornerRadius = Waveform.barWidth / 2; layer?.addSublayer(b); bars.append(b) }
    }
    required init?(coder: NSCoder) { fatalError() }
    func push(_ rms: Float) {
        let db = 20 * log10(max(rms, 1e-5))
        let target = CGFloat(min(1, max(0, (db + 52) / 40)))
        smoothed = target > smoothed ? smoothed + (target - smoothed) * 0.6 : smoothed + (target - smoothed) * 0.25
        if reduceMotion { history = .init(repeating: smoothed, count: Waveform.count) } else { history.removeFirst(); history.append(smoothed) }
    }
    func step() {
        guard mode != .hidden else { return }
        phase += 1
        let h = bounds.height
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (i, bar) in bars.enumerated() {
            var value: CGFloat = 0, alpha: CGFloat = 0.85
            switch mode {
            case .live: value = history[i]; alpha = 0.45 + 0.45 * CGFloat(i) / CGFloat(Waveform.count - 1)
            case .thinking:
                let w = reduceMotion ? 0.5 : (sin((CGFloat(i) * 0.55) - phase * 0.28) + 1) / 2
                value = 0.12 + 0.30 * w; alpha = 0.35 + 0.45 * w
            case .hidden: break
            }
            let bh = max(Waveform.barWidth, value * h)
            bar.frame = CGRect(x: CGFloat(i) * (Waveform.barWidth + Waveform.gap), y: (h - bh) / 2, width: Waveform.barWidth, height: bh)
            bar.backgroundColor = ink.withAlphaComponent(alpha).cgColor
        }
        CATransaction.commit()
    }
}

/// One rounded piece of glass with a content view on top.
/// The overlay's look. VD_THEME: glass (Apple's Liquid Glass, the default), white, black. Words are dark on white, light
/// on the others.
let theme = ["white", "black"].contains(ProcessInfo.processInfo.environment["VD_THEME"] ?? "") ? ProcessInfo.processInfo.environment["VD_THEME"]! : "glass"
let ink: NSColor = theme == "white" ? NSColor(white: 0.09, alpha: 1) : .white
func glassPiece(radius: CGFloat, shadeAlpha: CGFloat = 0.28) -> (NSView, NSView) {
    let root = NSView(); root.wantsLayer = true
    let content = NSView(); content.wantsLayer = true
    if theme != "glass" {                       // a solid piece: white or black, with a soft shadow to lift it off the page
        let v = NSView(); v.wantsLayer = true
        v.layer?.backgroundColor = (theme == "white" ? NSColor(white: 0.985, alpha: 1) : NSColor(white: 0.06, alpha: 0.96)).cgColor
        v.layer?.cornerRadius = radius
        v.layer?.borderWidth = 0.5; v.layer?.borderColor = (theme == "white" ? NSColor.black.withAlphaComponent(0.12) : NSColor.white.withAlphaComponent(0.14)).cgColor
        root.shadow = NSShadow()
        root.layer?.shadowColor = NSColor.black.cgColor; root.layer?.shadowOpacity = theme == "white" ? 0.18 : 0.35
        root.layer?.shadowRadius = 10; root.layer?.shadowOffset = CGSize(width: 0, height: -2)
        root.addSubview(v)
    } else if #available(macOS 26.0, *) {
        let g = NSGlassEffectView()
        g.style = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? .regular : .clear
        g.cornerRadius = radius
        root.addSubview(g)
        // A light shade under the words keeps them readable over a bright page.
        let shade = NSView(); shade.wantsLayer = true
        shade.layer?.backgroundColor = NSColor.black.withAlphaComponent(shadeAlpha).cgColor
        shade.layer?.cornerRadius = radius
        root.addSubview(shade)
    } else {
        let v = NSVisualEffectView()
        v.material = .hudWindow; v.blendingMode = .behindWindow; v.state = .active
        v.appearance = NSAppearance(named: .vibrantDark)
        v.wantsLayer = true; v.layer?.cornerRadius = radius; v.layer?.masksToBounds = true
        v.layer?.borderWidth = 0.5; v.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        root.addSubview(v)
    }
    root.addSubview(content)
    return (root, content)
}
func layoutPiece(_ root: NSView, _ frame: NSRect) {
    root.frame = frame
    for v in root.subviews { v.frame = root.bounds }
}

/// The stop file: the pill's stop button or a spoken "stop" makes it; every step checks for it first, so nothing more
/// happens after "stop" even before the agent's turn ends. A new request removes it.
let stopFile = overlayId.isEmpty ? "" : (NSTemporaryDirectory() as NSString).appendingPathComponent("vd-stop-" + overlayId)
/// The program that asked (Claude Code). When it ends by itself, Wilco starts another one and asks the person to say it
/// again. What is left of the old request is never done then, also after the new request removed the stop file.
let askedBy = getppid()
func stopped() -> Bool { getppid() != askedBy || (!stopFile.isEmpty && FileManager.default.fileExists(atPath: stopFile)) }
/// When it was last stopped. A new request may come while a step of the old one still runs, and then the stop file is gone when
/// that step ends: what was begun before the stop stays stopped.
let stopMark = overlayId.isEmpty ? "" : (NSTemporaryDirectory() as NSString).appendingPathComponent("vd-stopped-" + overlayId)
func stopped(since began: Date) -> Bool {
    if stopped() { return true }
    guard !stopMark.isEmpty, let at = (try? FileManager.default.attributesOfItem(atPath: stopMark))?[.modificationDate] as? Date else { return false }
    return at > began
}
/// Asking the person first (17 Dec): vd writes the question with a fresh nonce to the confirm file and waits. Only an
/// answer file carrying that nonce counts (hear.py writes it from what the microphone heard; the overlay's Yes and No
/// buttons write it too). The yes is for that one step; "no", "stop" or no answer in time means it is not done.
let confirmFile = overlayId.isEmpty ? "" : (NSTemporaryDirectory() as NSString).appendingPathComponent("vd-confirm-" + overlayId)
let answerFile = overlayId.isEmpty ? "" : (NSTemporaryDirectory() as NSString).appendingPathComponent("vd-answer-" + overlayId)
let confirmOn = !overlayId.isEmpty && ProcessInfo.processInfo.environment["VD_CONFIRM"] != "0"
let confirmWait = ProcessInfo.processInfo.environment["VD_CONFIRM_S"].flatMap { Double($0) } ?? 25
enum Answer: String { case yes, no, timeout, stopped, movedOn = "moved" }
/// VD_YES=named: the yes has to name the action ("yes, delete"), so a stray "yes" in the room can't approve it.
let yesNamed = ProcessInfo.processInfo.environment["VD_YES"] == "named"
func riskyWord(_ s: String) -> String {
    guard let m = askFirst.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let r = Range(m.range, in: s) else { return "" }
    return s[r].lowercased()
}
func askHint(_ word: String) -> String { yesNamed && !word.isEmpty ? "Say \u{201C}yes, \(word)\u{201D} or no." : "Say yes or no." }
func askPerson(_ question: String, at: [Double]?) -> Answer {
    // One question after the other: with a new one put over Wilco's own (questionAnswered), the "yes" to that one was for this.
    guard questionAnswered() else { return .stopped }
    let nonce = UUID().uuidString, fm = FileManager.default, word = riskyWord(question)
    try? fm.removeItem(atPath: answerFile)
    guard let data = try? JSONSerialization.data(withJSONObject: ["nonce": nonce, "question": question, "word": word, "hint": askHint(word)]),
          fm.createFile(atPath: confirmFile, contents: data) else { return .no }
    if let c = at { tellOverlay(["point": c, "press": false]) }
    tellOverlay(["confirm": question, "nonce": nonce, "hint": askHint(word)])
    defer { try? fm.removeItem(atPath: confirmFile); try? fm.removeItem(atPath: answerFile); tellOverlay(["confirm": ""]) }
    let asked = Date(), end = asked.addingTimeInterval(confirmWait)
    while Date() < end {
        if stopped(since: asked) { return .stopped }
        if let s = try? String(contentsOfFile: answerFile, encoding: .utf8) {
            let p = s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").map(String.init)
            if p.count == 2, p[0] == nonce { return p[1] == "yes" ? .yes : p[1] == "moved" ? .movedOn : .no }
        }
        usleep(50_000)
    }
    return .timeout
}
/// hear.py has a question of its own (change_ai), and the agent's work goes on while it waits. Yes and No are on the screen
/// then, for a person: a real click of the agent's could land on them, so it waits until they are gone. False: it was stopped.
func questionAnswered() -> Bool {
    let fm = FileManager.default, end = Date().addingTimeInterval(confirmWait + 5)
    guard !confirmFile.isEmpty, fm.fileExists(atPath: confirmFile) else { return true }
    while fm.fileExists(atPath: confirmFile) && !stopped() && Date() < end { usleep(50_000) }
    usleep(300_000)                                // the pill hears of it a moment later
    return !stopped()
}
let textScale = CGFloat(ProcessInfo.processInfo.environment["VD_TEXT_SCALE"].flatMap { Double($0) } ?? 1)

/// The mark (the W of assets/mark.svg) as the overlay's living status light. Its colour and motion say the state at a glance:
/// green and swelling with your voice while it hears you, blue and bobbing while it works, amber and pulsing when it
/// needs you, grey when asleep. VD_MARK: top (a glowing circle above the pill, the default),
/// badge (beside it), pill (inside it), none (the old dot). Reduce Motion keeps the colours and drops the movement.
let markStyle = ProcessInfo.processInfo.environment["VD_MARK"] ?? "top"
var markImage: CGImage? { Mark.image }
/// Drawn here and not read from the file: the app people download never had that file, so its pill had a dot and no W
/// (found 25 Dec 2026). And only when the overlay asks for it: a plain global is made at every start of vd, also for one key.
enum Mark {
    static let image: CGImage? = {
        let k: CGFloat = 8                                                  // 88 x 62 units, sharp at any size of the pill
        guard let c = CGContext(data: nil, width: Int(88 * k), height: Int(62 * k), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.translateBy(x: 0, y: 62 * k); c.scaleBy(x: k, y: -k); c.translateBy(x: -7, y: -17)      // the drawing's own corner, downwards
        c.addLines(between: [(14, 41), (30.5, 72), (47, 46), (63.5, 72), (88, 24)].map { CGPoint(x: $0.0, y: $0.1) })
        c.setStrokeColor(CGColor(gray: 1, alpha: 1)); c.setLineWidth(13); c.setLineCap(.round); c.setLineJoin(.round); c.strokePath()
        return c.makeImage()
    }()
}
let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
func moodColour(_ mood: String) -> NSColor {
    switch mood {
    case "hearing": return NSColor(calibratedRed: 0.30, green: 0.86, blue: 0.47, alpha: 1)
    case "busy": return NSColor(calibratedRed: 0.36, green: 0.69, blue: 1.00, alpha: 1)
    case "needs": return NSColor(calibratedRed: 1.00, green: 0.66, blue: 0.20, alpha: 1)
    case "asleep": return NSColor(white: theme == "white" ? 0.55 : 0.62, alpha: 1)
    default: return theme == "white" ? NSColor(white: 0.15, alpha: 1) : NSColor(white: 0.96, alpha: 1)
    }
}
final class MarkView: NSView {
    let tint = CALayer(), shape = CALayer()
    var mood = "" { didSet { if mood != oldValue { apply() } } }
    init() {
        super.init(frame: .zero); wantsLayer = true
        shape.contents = markImage; shape.contentsGravity = .resizeAspect
        tint.mask = shape; layer?.addSublayer(tint); mood = "ready"; apply()   // didSet does not run inside init
    }
    required init?(coder: NSCoder) { nil }
    override func setFrameSize(_ s: NSSize) {
        super.setFrameSize(s)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        tint.bounds = bounds; tint.position = CGPoint(x: bounds.midX, y: bounds.midY); shape.frame = tint.bounds
        CATransaction.commit()
    }
    func level(_ v: CGFloat) {              // swells a little with the voice it hears
        guard mood == "hearing", !reduceMotion else { return }
        tint.setAffineTransform(CGAffineTransform(scaleX: 1 + 0.22 * v, y: 1 + 0.22 * v))
    }
    func apply() {
        tint.removeAllAnimations(); tint.setAffineTransform(.identity); tint.opacity = mood == "asleep" ? 0.55 : 1
        tint.backgroundColor = moodColour(mood).cgColor
        guard !reduceMotion else { return }
        if mood == "busy" {                  // a small hop and tilt
            let tilt = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            tilt.values = [-0.07, 0.07, -0.07]; tilt.duration = 1.1; tilt.repeatCount = .infinity
            tilt.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut)]
            let hop = CAKeyframeAnimation(keyPath: "transform.translation.y")
            hop.values = [0, 2.5, 0, 0]; hop.keyTimes = [0, 0.18, 0.36, 1]; hop.duration = 1.1; hop.repeatCount = .infinity
            tint.add(tilt, forKey: "tilt"); tint.add(hop, forKey: "hop")
        } else if mood == "needs" {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1; pulse.toValue = 0.35; pulse.duration = 0.6; pulse.autoreverses = true; pulse.repeatCount = .infinity
            tint.add(pulse, forKey: "pulse")
        }
    }
}
/// A soft light around the edge of the screen it is working on, so anyone glancing at the Mac sees it is being driven
/// (the pill alone is easy to miss). Blue while it works, amber while it waits for the person.
/// VD_GLOW=0 turns it off.
let glowOn = ProcessInfo.processInfo.environment["VD_GLOW"] != "0"
final class EdgeGlow: NSView {
    let line = CAShapeLayer(), band = CALayer()
    let edges = (0..<4).map { _ in CAGradientLayer() }      // a wash that fades inward from each edge
    override init(frame: NSRect) {
        super.init(frame: frame); wantsLayer = true
        line.fillColor = nil; line.lineWidth = 5; line.shadowRadius = 26; line.shadowOpacity = 1; line.shadowOffset = .zero
        for e in edges { band.addSublayer(e) }
        layer?.addSublayer(band); layer?.addSublayer(line)
    }
    required init?(coder: NSCoder) { nil }
    func set(_ mood: String) {
        let c = moodColour(mood).cgColor
        line.strokeColor = c; line.shadowColor = c
        line.frame = bounds; band.frame = bounds
        line.path = CGPath(roundedRect: bounds.insetBy(dx: 2.5, dy: 2.5), cornerWidth: 12, cornerHeight: 12, transform: nil)
        let d: CGFloat = 90, W = bounds.width, H = bounds.height
        let soft = [moodColour(mood).withAlphaComponent(0.30).cgColor, moodColour(mood).withAlphaComponent(0.09).cgColor, NSColor.clear.cgColor]
        let parts: [(CGRect, CGPoint, CGPoint)] = [(CGRect(x: 0, y: H - d, width: W, height: d), CGPoint(x: 0.5, y: 1), CGPoint(x: 0.5, y: 0)),
                                                   (CGRect(x: 0, y: 0, width: W, height: d), CGPoint(x: 0.5, y: 0), CGPoint(x: 0.5, y: 1)),
                                                   (CGRect(x: 0, y: 0, width: d, height: H), CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5)),
                                                   (CGRect(x: W - d, y: 0, width: d, height: H), CGPoint(x: 1, y: 0.5), CGPoint(x: 0, y: 0.5))]
        for (e, (r, a, b)) in zip(edges, parts) { e.frame = r; e.colors = soft; e.locations = [0, 0.35, 1]; e.startPoint = a; e.endPoint = b }
        band.opacity = 1
        line.removeAllAnimations(); band.removeAllAnimations()
        if !reduceMotion {
            let b = CABasicAnimation(keyPath: "opacity")
            b.fromValue = 1; b.toValue = 0.45; b.duration = mood == "needs" ? 0.6 : 1.6; b.autoreverses = true; b.repeatCount = .infinity
            line.add(b, forKey: "breathe")
            let w = CABasicAnimation(keyPath: "opacity")
            w.fromValue = 1; w.toValue = 0.4; w.duration = b.duration; w.autoreverses = true; w.repeatCount = .infinity
            band.add(w, forKey: "breathe")
        }
    }
}

/// A small button panel that does take a click (the rest of the overlay never does). VoiceOver can find and press it too.
final class StopButton: NSView {
    var onPress: (() -> Void)?
    override func mouseDown(with e: NSEvent) { onPress?() }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool { onPress?(); return true }
}

/// A round button with a word on it, for the overlay's Yes and No. Pressable by a click or by VoiceOver.
final class ChoiceButton: NSView {
    var onPress: (() -> Void)?
    init(_ title: String, fill: NSColor, ink: NSColor, size: NSSize) {
        super.init(frame: NSRect(origin: .zero, size: size)); wantsLayer = true
        layer?.backgroundColor = fill.cgColor; layer?.cornerRadius = size.height / 2
        let l = NSTextField(labelWithString: title)
        l.font = .systemFont(ofSize: 18 * textScale, weight: .semibold); l.textColor = ink; l.alignment = .center
        let lh = ceil(l.cell!.cellSize.height)
        l.frame = NSRect(x: 0, y: (size.height - lh) / 2, width: size.width, height: lh)
        addSubview(l)
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel(title); toolTip = title
    }
    required init?(coder: NSCoder) { nil }
    override func mouseDown(with e: NSEvent) { onPress?() }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool { onPress?(); return true }
}

/// The on-screen look: a glass pill with its waveform, saying the task in a few
/// words, with a stop button while it works. A glass ring is its own pointer: it stays while it works and glides from
/// control to control. What it types, its questions and its answers show large next to that pointer. A request of
/// more than one step lists them under the pill and ticks each one off.
final class Overlay: NSObject, NSApplicationDelegate {
    var panel: NSPanel!, pointer: NSPanel!, near: NSPanel!, stopPanel: NSPanel!, confirmPanel: NSPanel!
    var confirmNonce = ""                                 // a question waits: its words, Yes and No stay as they are, whatever else goes on
    let mark = MarkView()
    var stopLocal = NSRect.zero
    var badge: NSView!, badgeContent: NSView!, glowPanel: NSPanel?, glow: EdgeGlow?, glowMood = ""
    var pill: NSView!, pillContent: NSView!, card: NSView!, cardContent: NSView!, list: NSView!, listContent: NSView!
    var bubble: NSView!, bubbleContent: NSView!
    let wave = Waveform(), dot = NSView(), ring = CAShapeLayer()
    let status = NSTextField(labelWithString: ""), answer = NSTextField(wrappingLabelWithString: "")
    let steps = NSTextField(wrappingLabelWithString: ""), bubbleText = NSTextField(wrappingLabelWithString: "")
    var state = "ready", statusText = "Ready", title = "", answerText = ""
    var stepList: [(String, String)] = []                 // (words, "now" | "done" | "fail")
    var nearText = "", nearIsTyping = false, savedTitle = ""
    var lastPoint: CGPoint?, taskStart = Date.distantPast, lastPointAt = Date.distantPast
    var at: CGPoint?
    var hide: DispatchWorkItem?, pointerHide: DispatchWorkItem?
    var lastLevel = Date.distantPast
    let parent: pid_t?
    init(parent: pid_t?) { self.parent = parent }

    func panelOf(_ r: NSRect, level: NSWindow.Level, clicks: Bool = false) -> NSPanel {
        let p = NSPanel(contentRect: r, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false; p.level = level; p.ignoresMouseEvents = !clicks
        p.hidesOnDeactivate = false; p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        return p
    }
    func applicationDidFinishLaunching(_ n: Notification) {
        panel = panelOf(NSRect(x: 0, y: 0, width: 200, height: 30), level: .statusBar)
        let root = NSView(frame: panel.contentView!.bounds); root.wantsLayer = true
        panel.contentView = root
        (pill, pillContent) = glassPiece(radius: (markStyle == "top" ? 24 : 18) * max(1, textScale), shadeAlpha: 0.55); (card, cardContent) = glassPiece(radius: 16, shadeAlpha: 0.5); (list, listContent) = glassPiece(radius: 14, shadeAlpha: 0.5)
        (badge, badgeContent) = glassPiece(radius: (markStyle == "top" ? 27 : 24) * max(1, textScale), shadeAlpha: 0.55)
        pill.layer?.borderWidth = 1.5; pill.layer?.cornerRadius = (markStyle == "top" ? 24 : 18) * max(1, textScale)
        badge.layer?.cornerRadius = (markStyle == "top" ? 27 : 24) * max(1, textScale); badge.layer?.borderWidth = 1.5
        badge.layer?.shadowOffset = .zero; badge.layer?.shadowRadius = 12; badge.layer?.shadowOpacity = 0.9
        dot.wantsLayer = true; dot.layer?.cornerRadius = 4
        status.font = .systemFont(ofSize: 15 * textScale, weight: .semibold); status.textColor = ink; status.lineBreakMode = .byTruncatingTail
        answer.font = .systemFont(ofSize: 17 * textScale, weight: .regular); answer.textColor = ink; answer.isSelectable = false
        steps.font = .systemFont(ofSize: 14 * textScale, weight: .medium); steps.textColor = ink; steps.isSelectable = false
        pillContent.addSubview(wave); pillContent.addSubview(dot); pillContent.addSubview(status); cardContent.addSubview(answer); listContent.addSubview(steps)
        let useMark = markImage != nil && markStyle != "none"
        let ownBadge = useMark && (markStyle == "badge" || markStyle == "top")
        if ownBadge { badgeContent.addSubview(mark) } else if useMark { pillContent.addSubview(mark) }
        root.addSubview(pill); root.addSubview(list); root.addSubview(card); if ownBadge { root.addSubview(badge) }
        // The stop button: its own small panel, the one part that takes a click.
        stopPanel = panelOf(NSRect(x: 0, y: 0, width: 28, height: 28), level: .statusBar, clicks: true)
        let sb = StopButton(frame: NSRect(x: 0, y: 0, width: 28, height: 28)); sb.wantsLayer = true
        sb.layer?.backgroundColor = NSColor(white: 0.04, alpha: 1).cgColor; sb.layer?.cornerRadius = 14
        sb.layer?.borderWidth = theme == "black" ? 1 : 0; sb.layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
        let ringL = CAShapeLayer()                     // a light ring inside the dark circle
        ringL.path = CGPath(ellipseIn: CGRect(x: 7, y: 7, width: 14, height: 14), transform: nil)
        ringL.fillColor = NSColor(white: 0.04, alpha: 1).cgColor; ringL.strokeColor = NSColor.white.cgColor; ringL.lineWidth = 2.6
        sb.layer?.addSublayer(ringL)
        sb.toolTip = "Stop"; sb.setAccessibilityElement(true); sb.setAccessibilityLabel("Stop"); sb.setAccessibilityRole(.button)
        sb.onPress = { [weak self] in self?.stopPressed() }
        stopPanel.contentView = sb
        // The pointer: a ring of glass that glides to the control being used.
        pointer = panelOf(NSRect(x: 0, y: 0, width: 44, height: 44), level: .screenSaver)
        let (pr, _) = glassPiece(radius: 22)
        layoutPiece(pr, NSRect(x: 0, y: 0, width: 44, height: 44))
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 44, height: 44)); holder.wantsLayer = true
        // Mostly see-through, so the label under it still reads; a bright edge with a soft glow carries it.
        pr.alphaValue = 0.35; holder.addSubview(pr)
        ring.path = CGPath(ellipseIn: CGRect(x: 4, y: 4, width: 36, height: 36), transform: nil)
        ring.fillColor = NSColor.systemBlue.withAlphaComponent(0.10).cgColor
        ring.strokeColor = NSColor(calibratedRed: 0.35, green: 0.68, blue: 1, alpha: 1).cgColor; ring.lineWidth = 3
        ring.shadowColor = NSColor.systemBlue.cgColor; ring.shadowRadius = 5; ring.shadowOpacity = 0.9; ring.shadowOffset = .zero
        holder.layer?.addSublayer(ring)
        pointer.contentView = holder; pointer.alphaValue = 0
        // The words next to the pointer: what it types, its question, its answer.
        near = panelOf(NSRect(x: 0, y: 0, width: 100, height: 40), level: .screenSaver)
        (bubble, bubbleContent) = glassPiece(radius: 14)
        bubbleText.font = .systemFont(ofSize: 20 * textScale, weight: .medium); bubbleText.textColor = ink; bubbleText.isSelectable = false
        bubbleContent.addSubview(bubbleText)
        let nr = NSView(); nr.wantsLayer = true; nr.addSubview(bubble); near.contentView = nr; near.alphaValue = 0
        // Yes and No under a question: the second part that takes a click.
        let bw = 104 * textScale, bh = 42 * textScale
        confirmPanel = panelOf(NSRect(x: 0, y: 0, width: bw * 2 + 10, height: bh), level: .screenSaver, clicks: true)
        let cv = NSView(frame: NSRect(x: 0, y: 0, width: bw * 2 + 10, height: bh))
        let yes = ChoiceButton("Yes", fill: .systemGreen, ink: .white, size: NSSize(width: bw, height: bh))
        let no = ChoiceButton("No", fill: NSColor.white.withAlphaComponent(0.94), ink: .black, size: NSSize(width: bw, height: bh))
        no.frame.origin.x = bw + 10
        yes.onPress = { [weak self] in self?.answerConfirm(true) }; no.onPress = { [weak self] in self?.answerConfirm(false) }
        cv.addSubview(yes); cv.addSubview(no); confirmPanel.contentView = cv
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(got(_:)), name: Notification.Name("vd.overlay." + overlayId), object: nil, suspensionBehavior: .deliverImmediately)
        if let p = parent { Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in if kill(p, 0) != 0 && (self?.answerText.isEmpty ?? true) { exit(0) } } }
        Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
        at = NSEvent.mouseLocation
        if let snap = ProcessInfo.processInfo.environment["VD_SNAPSHOT"] { snapshot(snap); exit(0) }
        draw()
        panel.orderFrontRegardless()
    }
    func answerConfirm(_ yes: Bool) {
        guard !confirmNonce.isEmpty, !answerFile.isEmpty else { return }
        try? "\(confirmNonce) \(yes ? "yes" : "no")".write(toFile: answerFile, atomically: true, encoding: .utf8)
        confirmNonce = ""; confirmPanel.orderOut(nil)
    }
    /// Yes and No sit just under the question beside the pointer (above it near the bottom of the screen).
    func placeConfirm() {
        let f = near.frame, s = confirmPanel.frame.size
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(f) }) ?? NSScreen.screens.first!
        var y = f.minY - s.height - 8
        if y < screen.visibleFrame.minY + 8 { y = f.maxY + 8 }
        confirmPanel.setFrameOrigin(NSPoint(x: f.minX, y: y))
        if let w = ProcessInfo.processInfo.environment["VD_STOP_WHERE"], let top = NSScreen.screens.first {   // tests only: where Yes and No are
            try? "\(Int(f.minX + s.height)) \(Int(top.frame.height - (y + s.height / 2))) \(Int(f.minX + s.width - s.height)) \(Int(top.frame.height - (y + s.height / 2)))".write(toFile: w + ".confirm", atomically: true, encoding: .utf8)
        }
    }
    func stopPressed() {
        if !confirmNonce.isEmpty { confirmNonce = ""; confirmPanel.orderOut(nil) }
        laterAnswer = nil                                             // nobody wants to hear it any more
        if !stopFile.isEmpty { FileManager.default.createFile(atPath: stopFile, contents: Data("button".utf8)) }
        state = "ready"; statusText = "Stopped"; title = ""
        for i in stepList.indices where stepList[i].1 == "now" { stepList[i].1 = "fail" }
        nearText = ""; showNear(false)
        endPointer()
        draw()
    }
    /// Draws every state off screen into PNGs, for checking the layout without showing anything (tests only).
    func snapshot(_ base: String) {
        func save(_ v: NSView, _ path: String) {
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
        var t: Float = 0
        let cases: [(String, String, String, String, Bool, [(String, String)])] = [
            ("hearing", "ready", "Listening", "", true, []),
            ("busy", "busy", "", "", false, [("Opening a new tab", "done"), ("Typing \u{201C}example.com\u{201D}", "now")]),
            ("answer", "ready", "Done", "12 times 12 is 144.", false, []),
            ("asleep", "ready", "Asleep \u{00b7} say \u{201C}Wilco, wake up\u{201D}", "", false, []),
            ("needs", "busy", "", "", false, [])]
        for (name, st, text, ans, hearing, list) in cases {
            state = st; statusText = text; title = st == "busy" ? "Open example.com and follow its link" : ""; answerText = ans; stepList = list
            confirmNonce = name == "needs" ? "snap" : ""; if name == "needs" { title = "Waiting for your OK" }
            lastLevel = hearing ? Date() : .distantPast
            for _ in 0..<40 { t += 0.3; wave.push(hearing ? 0.02 + 0.05 * abs(sin(t)) : 0) }
            wave.mode = st == "busy" ? .thinking : hearing ? .live : .hidden
            draw()
            for _ in 0..<12 { wave.step() }
            var stopCopy: NSImageView?
            if stopLocal != .zero, let rep = stopPanel.contentView!.bitmapImageRepForCachingDisplay(in: stopPanel.contentView!.bounds) {
                stopPanel.contentView!.cacheDisplay(in: stopPanel.contentView!.bounds, to: rep)
                let img = NSImage(size: stopLocal.size); img.addRepresentation(rep)
                stopCopy = NSImageView(frame: stopLocal); stopCopy!.image = img; panel.contentView!.addSubview(stopCopy!)
            }
            save(panel.contentView!, base + "-" + name + ".png")
            stopCopy?.removeFromSuperview()
        }
        save(pointer.contentView!, base + "-pointer.png")
        for m in ["busy", "needs"] {                   // the screen's glow, drawn small
            let g = EdgeGlow(frame: NSRect(x: 0, y: 0, width: 480, height: 300)); g.set(m); g.line.removeAllAnimations()
            let holder = NSView(frame: g.frame); holder.wantsLayer = true; holder.layer?.backgroundColor = NSColor(white: 0.93, alpha: 1).cgColor
            holder.addSubview(g); save(holder, base + "-glow-" + m + ".png")
        }
        nearText = "example.com"; nearIsTyping = true; layoutNear(CGPoint(x: 300, y: 300)); save(near.contentView!, base + "-typing.png")
        nearText = "Which Andrew? Two contacts match."; nearIsTyping = false; layoutNear(CGPoint(x: 300, y: 300)); save(near.contentView!, base + "-question.png")
        save(stopPanel.contentView!, base + "-stop.png")
        nearText = "Press \u{201C}Delete account\u{201D} in Mail?\nSay yes or no."; layoutNear(CGPoint(x: 300, y: 300)); save(near.contentView!, base + "-confirm.png")
        save(confirmPanel.contentView!, base + "-yesno.png")
    }
    /// The one word for what it is doing now, for the mark, the pill's rim and the screen's glow.
    var mood: String {
        if !confirmNonce.isEmpty || state == "warn" { return "needs" }
        if state == "busy" { return "busy" }
        if statusText.hasPrefix("Asleep") { return "asleep" }
        if Date().timeIntervalSince(lastLevel) < 0.6 { return "hearing" }
        return "ready"
    }
    func showMood() {
        let m = mood
        mark.mood = m
        let c = moodColour(m)
        pill.layer?.borderColor = c.withAlphaComponent(m == "ready" ? 0.25 : 0.85).cgColor
        badge.layer?.borderColor = c.withAlphaComponent(0.85).cgColor
        badge.layer?.shadowColor = c.cgColor; badge.layer?.shadowOpacity = m == "ready" || m == "asleep" ? 0 : 0.9
        // The glow: on the screen where it works, while it works or waits for the person.
        let want = glowOn && (m == "busy" || m == "needs") && ProcessInfo.processInfo.environment["VD_SNAPSHOT"] == nil ? m : ""
        if want != glowMood {
            glowMood = want
            if want.isEmpty {
                if let g = glowPanel { NSAnimationContext.runAnimationGroup { c in c.duration = 0.4; g.animator().alphaValue = 0 } }
            } else {
                placeGlow()
            }
        }
    }
    /// Puts the glow on the screen it is working on: where the pointer last went, else where the pill is. Called again
    /// when the pointer moves to another screen mid-task.
    func placeGlow() {
        guard !glowMood.isEmpty else { return }
        let want = glowMood
                let p = lastPoint ?? at ?? .zero
                let screen = NSScreen.screens.first(where: { $0.frame.contains(p) }) ?? NSScreen.screens.first!
                if glowPanel?.frame == screen.frame && glowPanel!.alphaValue > 0 { glow!.set(want); return }
                if glowPanel == nil {
                    glowPanel = panelOf(screen.frame, level: NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 1))
                    glow = EdgeGlow(frame: NSRect(origin: .zero, size: screen.frame.size)); glowPanel!.contentView = glow
                    glowPanel!.alphaValue = 0
                }
                glowPanel!.setFrame(screen.frame, display: false); glow!.frame = NSRect(origin: .zero, size: screen.frame.size)
                glow!.set(want); glowPanel!.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { c in c.duration = 0.35; glowPanel!.animator().alphaValue = 1 }
    }
    func tick() {
        // The waveform shows only while it can hear you (levels arrive) or while it works.
        let hearing = Date().timeIntervalSince(lastLevel) < 0.6
        let mode: Waveform.Mode = state == "busy" ? .thinking : hearing ? .live : .hidden
        if mode != wave.mode { wave.mode = mode; draw() }
        wave.step()
        if mood != mark.mood { showMood() }
    }
    func cocoa(_ a: [Double]) -> CGPoint? {
        guard a.count == 2, let top = NSScreen.screens.first else { return nil }
        return CGPoint(x: a[0], y: Double(top.frame.height) - a[1])
    }
    func point(_ p: CGPoint, press: Bool) {
        let target = NSRect(x: p.x - 22, y: p.y - 22, width: 44, height: 44)
        pointerHide?.cancel()
        lastPoint = p; lastPointAt = Date(); placeGlow()
        if pointer.alphaValue < 0.05 {
            pointer.setFrame(target, display: true); pointer.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { c in c.duration = 0.12; pointer.animator().alphaValue = 1 }
        } else {
            NSAnimationContext.runAnimationGroup { c in
                c.duration = 0.22; c.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                pointer.animator().setFrame(target, display: true)
            }
        }
        if press {
            let pulse = CABasicAnimation(keyPath: "lineWidth")
            pulse.fromValue = 7; pulse.toValue = 3; pulse.duration = 0.25
            ring.add(pulse, forKey: "press")
        }
        if nearText != "" && confirmNonce.isEmpty { layoutNear(p) }
        // Never cover the thing being worked on: when the pointer goes under the pill or its step list, they fade.
        var cover = NSRect.null             // not .zero: a union with .zero stretches the box to the screen's corner
        for v in [pill, list, badge] where v != nil && !(v!.isHidden) && v!.frame.width > 0 { cover = cover.union(v!.convert(v!.bounds, to: nil).offsetBy(dx: panel.frame.minX, dy: panel.frame.minY)) }
        let under = cover.insetBy(dx: -30, dy: -30).contains(p)
        NSAnimationContext.runAnimationGroup { c in c.duration = 0.15; panel.animator().alphaValue = under ? 0.12 : 1 }   // the stop button never fades: stopping must always be in reach
        if state != "busy" { endPointer() }   // a press outside a task (an instant command): fade as before
    }
    /// The pointer stays while a task runs; when it ends, it (and its words, unless they are an answer) fade.
    func endPointer(after: Double = 1.4) {
        pointerHide?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup { c in c.duration = 0.3; self.pointer.animator().alphaValue = 0; self.panel.animator().alphaValue = 1 }
            if self.nearIsTyping || self.nearText.isEmpty { self.showNear(false) }
        }
        pointerHide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + after, execute: work)
    }
    func showNear(_ on: Bool) {
        if on { near.orderFrontRegardless() }
        NSAnimationContext.runAnimationGroup { c in c.duration = on ? 0.12 : 0.3; near.animator().alphaValue = on ? 1 : 0 }
    }
    /// Puts the words beside the pointer: to its right, or to its left near the screen's edge; never off screen.
    func layoutNear(_ p: CGPoint) {
        let screen = NSScreen.screens.first(where: { $0.frame.contains(p) }) ?? NSScreen.screens.first!
        bubbleText.stringValue = nearText
        bubbleText.textColor = nearIsTyping ? ink.withAlphaComponent(0.92) : ink
        let maxText: CGFloat = min(460 * textScale, screen.frame.width / 2)
        let box = bubbleText.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: maxText, height: 2000))
        let w = ceil(box.width) + 30, h = ceil(box.height) + 20
        bubbleText.frame = NSRect(x: 15, y: 10, width: ceil(box.width), height: ceil(box.height))
        var x = p.x + 30
        if x + w > screen.visibleFrame.maxX - 8 { x = p.x - 30 - w }
        var y = p.y - h / 2
        y = min(max(y, screen.visibleFrame.minY + 8), screen.visibleFrame.maxY - h - 8)
        x = max(x, screen.visibleFrame.minX + 8)
        near.setFrame(NSRect(x: x, y: y, width: w, height: h), display: false)
        layoutPiece(bubble, NSRect(x: 0, y: 0, width: w, height: h))
        near.display()
        if confirmPanel != nil && confirmPanel.isVisible { placeConfirm() }
    }
    @objc func got(_ n: Notification) {
        guard let s = n.object as? String, let d = s.data(using: .utf8), let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        if m["quit"] != nil { exit(0) }
        if let t = m["announce"] as? String, !t.isEmpty {     // VoiceOver says it, in the person's own voice and speed
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: t, .priority: NSAccessibilityPriorityLevel.high.rawValue])
            return
        }
        if (m["status"] as? String) == "Stopped" { laterAnswer = nil }
        if let q = m["confirm"] as? String {
            if q.isEmpty {
                confirmNonce = ""; confirmPanel.orderOut(nil)
                if !nearIsTyping { nearText = ""; showNear(false) }
                if state == "busy" { title = savedTitle.isEmpty ? title : savedTitle }
                savedTitle = ""
                if let a = laterAnswer { laterAnswer = nil; show(answer: a) }
                draw(); return
            }
            confirmNonce = m["nonce"] as? String ?? ""
            hide?.cancel(); answerText = ""                               // the answer before it goes now, not in the middle of the question
            nearText = q + "\n" + ((m["hint"] as? String) ?? "Say yes or no."); nearIsTyping = false
            layoutNear(lastPoint ?? at ?? CGPoint(x: 400, y: 400)); showNear(true); pointerHide?.cancel()
            placeConfirm(); confirmPanel.orderFrontRegardless()
            if title != "Waiting for your OK" { savedTitle = title }      // asked again with another hint
            title = "Waiting for your OK"
            draw(); return
        }
        if let l = m["level"] as? Double {
            lastLevel = Date(); wave.push(Float(l))
            mark.level(CGFloat(min(1, max(0, (20 * log10(max(l, 1e-5)) + 52) / 40)))); return
        }
        if m["reset"] != nil {                       // a new request: a fresh step list, nothing left beside the pointer
            stepList = []; taskStart = Date()
            if confirmNonce.isEmpty { nearText = ""; showNear(false) }
            laterAnswer = nil
        }
        if let a = m["point"] as? [Double], let p = cocoa(a) {
            if confirmNonce.isEmpty, let typed = m["typing"] as? String, !typed.isEmpty { nearText = clip(typed, 160); nearIsTyping = true; layoutNear(p); showNear(true) }
            else if nearIsTyping { nearText = ""; showNear(false) }
            point(p, press: (m["press"] as? Bool) ?? true); return
        }
        if let a = m["at"] as? [Double], let p = cocoa(a) { at = p }
        if let t = m["title"] as? String { title = t }
        if let w = m["step"] as? String {
            for i in stepList.indices where stepList[i].1 == "now" { stepList[i].1 = "done" }
            stepList.append((w, "now")); if stepList.count > 7 { stepList.removeFirst() }
        }
        if m["stepdone"] != nil { for i in stepList.indices where stepList[i].1 == "now" { stepList[i].1 = "done" } }
        if m["stepfail"] != nil { for i in stepList.indices where stepList[i].1 == "now" { stepList[i].1 = "fail" } }
        if let st = m["state"] as? String {
            let was = state
            if st == "ready" && state == "warn" { statusText = "Needs you" } else { state = st; if let t = m["status"] as? String { statusText = t } }
            if st == "busy", let t = m["status"] as? String, !t.isEmpty { title = t }
            if was == "busy" && state != "busy" {
                for i in stepList.indices where stepList[i].1 == "now" { stepList[i].1 = "done" }
                endPointer()
            }
        } else if let t = m["status"] as? String { statusText = t }
        // While a question waits, an answer waits too: "I found three flights. Shall I book the first one?" with the Yes and No
        // of "Change from Claude to Gemini?" beside it (23 Dec).
        if let a = m["answer"] as? String { if a.isEmpty || confirmNonce.isEmpty { show(answer: a) } else { laterAnswer = a } }
        draw()
    }
    var laterAnswer: String?
    func show(answer a: String) {
        answerText = a
        hide?.cancel()
        // An answer or question goes beside the pointer when the pointer worked on this request; otherwise under
        // the pill. It stays a while, longer for more words.
        let beside = !a.isEmpty && lastPoint != nil && lastPointAt > taskStart && Date().timeIntervalSince(lastPointAt) < 30
        if beside, let p = lastPoint { nearText = a; nearIsTyping = false; layoutNear(p); showNear(true); pointerHide?.cancel() }
        if !a.isEmpty {
            let words = Double(a.split(separator: " ").count)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.answerText = ""; if !self.nearIsTyping { self.nearText = ""; self.showNear(false) }
                self.endPointer(after: 0); self.draw()
            }
            hide = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(6, min(25, 3 + words * 0.45)), execute: work)
        }
    }
    func draw() {
        let screen = NSScreen.screens.first(where: { at != nil && $0.frame.contains(at!) }) ?? NSScreen.screens.first!
        dot.layer?.backgroundColor = moodColour(mood == "ready" ? "hearing" : mood).cgColor
        let words = state == "busy" ? (title.isEmpty ? "Working" : title) : statusText
        status.stringValue = words
        let showWave = wave.mode != .hidden
        let busy = state == "busy"
        let inPill = markImage != nil && markStyle == "pill", inBadge = markImage != nil && markStyle == "badge"
        let onTop = markImage != nil && markStyle == "top"     // the mark sits above the pill
        let markW: CGFloat = 34 * max(1, textScale), markH = markW * 176 / 307
        let markRoom: CGFloat = inPill ? markW + 9 : 0
        let hasMark = markImage != nil && markStyle != "none"
        let lead: CGFloat = 14 + markRoom + (showWave ? wave.preferredWidth + 10 : (hasMark ? 2 : 16))
        let textW = min(440 * textScale, ceil((words as NSString).size(withAttributes: [.font: status.font!]).width) + 10)
        // The stop button is there whenever it is awake: it stops a task, or puts the listening to sleep.
        let showStop = busy || ["hearing", "needs"].contains(mood) || statusText == "Listening"
        let pillH: CGFloat = 36 * max(1, textScale), stopRoom: CGFloat = showStop ? 34 : 0
        // Mark on top: everything stacks down the middle, the mark, the words, and the voice's lines under the words
        let textH = status.intrinsicContentSize.height
        let stacked = onTop && showWave, sink: CGFloat = onTop ? 10 * max(1, textScale) : 0   // the circle overlaps the pill's top
        let fullH: CGFloat = onTop ? sink + 6 + textH + (stacked ? 5 + 14 : 0) + 9 : pillH
        let pillW = onTop ? max(textW, stacked ? wave.preferredWidth : 0) + 40 + stopRoom * 2 : lead + textW + 16 + stopRoom
        // The steps: shown when a request has more than one, ticked as they are done.
        var listW: CGFloat = 0, listH: CGFloat = 0
        if stepList.count >= 2 {
            let lines = stepList.map { ($0.1 == "done" ? "\u{2713}  " : $0.1 == "fail" ? "\u{2715}  " : "\u{2192}  ") + $0.0 }
            let text = NSMutableAttributedString()
            for (i, l) in lines.enumerated() {
                let dim = stepList[i].1 == "done"
                text.append(NSAttributedString(string: l + (i < lines.count - 1 ? "\n" : ""), attributes: [
                    .font: steps.font!, .foregroundColor: ink.withAlphaComponent(dim ? 0.62 : 1)]))
            }
            let para = NSMutableParagraphStyle(); para.lineSpacing = 5
            text.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: text.length))
            steps.attributedStringValue = text
            let box = steps.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: 440 * textScale, height: 2000))
            listW = ceil(box.width) + 30; listH = ceil(box.height) + 18
            steps.frame = NSRect(x: 15, y: 9, width: ceil(box.width), height: ceil(box.height))
        }
        // The answer goes under the pill only when it is not already beside the pointer.
        var cardW: CGFloat = 0, cardH: CGFloat = 0
        if !answerText.isEmpty && !(nearText == answerText && near.alphaValue > 0) {
            answer.stringValue = answerText
            let maxText: CGFloat = min(520 * textScale, screen.frame.width - 120)
            let box = answer.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: maxText, height: 2000))
            cardW = ceil(box.width) + 32; cardH = ceil(box.height) + 22
            answer.frame = NSRect(x: 16, y: 11, width: ceil(box.width), height: ceil(box.height))
        }
        let w: CGFloat = min(640 * max(1, textScale), screen.frame.width - 40), h: CGFloat = 520
        let want = NSRect(x: screen.frame.midX - w / 2, y: screen.visibleFrame.maxY - 6 - h, width: w, height: h)
        if panel.frame != want { panel.setFrame(want, display: false) }
        let badgeD: CGFloat = inBadge ? pillH + 12 : onTop ? pillH + 18 : 0
        let pillX = (w - pillW + (inBadge ? badgeD + 8 : 0)) / 2
        let pillTop = h - (inBadge ? 6 : onTop ? badgeD - sink : 0)   // beside: the pill hangs at the badge's middle; on top: under it
        layoutPiece(pill, NSRect(x: pillX, y: pillTop - fullH, width: pillW, height: fullH))
        wave.isHidden = !showWave; dot.isHidden = showWave || inPill || inBadge || onTop
        let mid = (pillH - 18) / 2
        wave.frame = NSRect(x: 14 + markRoom, y: mid, width: wave.preferredWidth, height: 18)
        if inPill { mark.frame = NSRect(x: 14, y: (pillH - markH) / 2, width: markW, height: markH) }
        if inBadge || onTop {
            layoutPiece(badge, NSRect(x: onTop ? (w - badgeD) / 2 : pillX - 8 - badgeD, y: h - badgeD, width: badgeD, height: badgeD))
            let bw = badgeD * 0.8, bh = bw * 176 / 307
            mark.frame = NSRect(x: (badgeD - bw) / 2, y: (badgeD - bh) / 2, width: bw, height: bh)
        }
        showMood()
        dot.frame = NSRect(x: 14, y: (pillH - 8) / 2, width: 8, height: 8)
        if onTop {
            status.alignment = .center
            status.frame = NSRect(x: (pillW - textW) / 2, y: fullH - sink - 6 - textH, width: textW, height: textH)
            if stacked { wave.frame = NSRect(x: (pillW - wave.preferredWidth) / 2, y: 9, width: wave.preferredWidth, height: 14) }
        } else {
            status.frame = NSRect(x: lead, y: (pillH - textH) / 2, width: textW, height: textH)
        }
        list.isHidden = listH == 0
        layoutPiece(list, NSRect(x: (w - listW) / 2, y: pillTop - fullH - 8 - listH, width: listW, height: listH))
        card.isHidden = cardH == 0
        layoutPiece(card, NSRect(x: (w - cardW) / 2, y: pillTop - fullH - 8 - (listH > 0 ? listH + 8 : 0) - cardH, width: cardW, height: cardH))
        panel.display()
        // The stop button sits at the pill's right end while a task runs.
        stopLocal = .zero
        if showStop {
            stopLocal = NSRect(x: pillX + pillW - 32, y: pillTop - fullH + (fullH - sink - 28) / 2, width: 28, height: 28)
            let sx = want.minX + pillX + pillW - 32, sy = want.minY + pillTop - fullH + (fullH - sink - 28) / 2
            stopPanel.setFrame(NSRect(x: sx, y: sy, width: 28, height: 28), display: true)
            if !stopPanel.isVisible { stopPanel.orderFrontRegardless() }
            if let f = ProcessInfo.processInfo.environment["VD_STOP_WHERE"], let top = NSScreen.screens.first {   // tests only: where to click
                try? "\(Int(sx + 14)) \(Int(top.frame.height - (sy + 14)))".write(toFile: f, atomically: true, encoding: .utf8)
            }
        } else if stopPanel.isVisible { stopPanel.orderOut(nil) }
    }
}

/// The key that stops Wilco (22 Dec). It is a shortcut of the kind macOS itself hands out: macOS tells this program when that one
/// key goes down and tells it about no other key, and it takes no permission. It is Wilco's only from "on" to "off", which the
/// listener says while there is something to stop; the rest of the time the key is the front app's. The keys Wilco presses go
/// straight to an app, so they never set it off.
final class StopKey {
    static var one: StopKey!
    let code: UInt32, mods: UInt32
    var ref: EventHotKeyRef?, wanted = false, down = false
    init(_ code: CGKeyCode, _ flags: CGEventFlags) {
        self.code = UInt32(code)
        mods = UInt32((flags.contains(.maskCommand) ? cmdKey : 0) | (flags.contains(.maskShift) ? shiftKey : 0)
            | (flags.contains(.maskAlternate) ? optionKey : 0) | (flags.contains(.maskControl) ? controlKey : 0))
    }
    func listen() {
        StopKey.one = self
        let kinds = [kEventHotKeyPressed, kEventHotKeyReleased].map { EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0)) }
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            StopKey.one.moved(down: GetEventKind(event) == UInt32(kEventHotKeyPressed)); return noErr
        }, kinds.count, kinds, nil, nil)
    }
    func set(_ on: Bool) {
        wanted = on
        if on && ref == nil {
            let e = RegisterEventHotKey(code, mods, EventHotKeyID(signature: 0x57696C63, id: 1), GetApplicationEventTarget(), 0, &ref)
            if e != noErr { ref = nil; print("macOS did not give it the key: \(e)") }
        } else if !on && !down, let r = ref {
            UnregisterEventHotKey(r); ref = nil
        }
    }
    /// Given back only once it is up again: a key held down repeats, and the front app would get the rest of it (an Esc that
    /// closes something). After three seconds it is given back all the same.
    func moved(down now: Bool) {
        down = now
        if now {
            print("pressed")
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in if down && !wanted { down = false; set(false) } }
        } else if !wanted { set(false) }
    }
}

/// Markdown marks read badly as plain text on the screen.
func plain(_ s: String) -> String {
    s.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
}

// ---------------------------------------------------------------- a voice that is ready
/// macOS's `say` loads its voice at every start: 0.6 to 0.8 s until the first sound of even "Bold now." (25 Dec 2026). This is the same voice, sample for
/// sample, and has done that already. It waits (11 MB and nothing else), says the one line it is given and ends, as `say` does, so ending it makes it silent.
/// (Apple calls what is under `say` deprecated, and `say` has nothing else under it. What replaces it can't use every voice a person may have chosen.)
@available(macOS, deprecated: 14.0)
final class Voice: NSObject, NSSpeechSynthesizerDelegate {
    let name: String?, rate: Float?
    private var synth: NSSpeechSynthesizer?, ended: Bool?
    init(name: String?, rate: Float?) { self.name = name; self.rate = rate; super.init(); load() }
    var ready: Bool { synth != nil }
    private func load() {
        synth = nil
        var id: NSSpeechSynthesizer.VoiceName?
        if let n = name?.lowercased() {                      // "Ava (Premium)", or as `say` takes it too: "Ava", when only one voice is meant by that
            let all = NSSpeechSynthesizer.availableVoices.map { ($0, (NSSpeechSynthesizer.attributes(forVoice: $0)[.name] as? String ?? "").lowercased()) }
            let like = all.filter { $0.1.hasPrefix(n) }
            id = all.first { $0.1 == n }?.0 ?? (Set(like.map { $0.0.rawValue }).count == 1 ? like[0].0 : nil)
            if id == nil { return }
        }
        guard let s = NSSpeechSynthesizer(voice: id) else { return }
        if let r = rate { s.rate = r }
        s.delegate = self; synth = s
        if !say(Voice.trial, into: "/dev/null") { synth = nil }      // this is what loads it, and nobody hears it
    }
    /// Every sound there is, a number and a pause: after only "a" the first real words came 0.1 s later.
    static let trial = "The quick brown fox jumps over the lazy dog, and that is 27 things."
    /// Is it what they'd hear from `say`? A person may have chosen a voice for their Mac that other programs don't get, Siri's perhaps, or a speed: unless both
    /// write the very same sound into a file, `say` goes on doing the talking. (Every voice here makes the same sound of the same words each time.)
    func same(as program: String, rate asked: String?) -> Bool {
        let mine = NSTemporaryDirectory() + "vd-voice-\(getpid()).aiff", its = NSTemporaryDirectory() + "vd-say-\(getpid()).aiff"
        defer { for f in [mine, its] { try? FileManager.default.removeItem(atPath: f) } }
        let p = Process(); p.executableURL = URL(fileURLWithPath: program); p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        p.arguments = ["-o", its] + (name.map { ["-v", $0] } ?? []) + (asked.map { ["-r", $0] } ?? []) + ["--", Voice.trial]
        guard (try? p.run()) != nil else { return false }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { if p.isRunning { p.terminate() } }
        let made = say(Voice.trial, into: mine); p.waitUntilExit()
        func sound(_ file: String) -> Data? {                // what stands behind the file's head
            guard let d = FileManager.default.contents(atPath: file), let at = d.range(of: Data("SSND".utf8)), d.count - at.upperBound > 4000 else { return nil }
            return d[at.upperBound...]
        }
        guard made, p.terminationStatus == 0, let a = sound(mine), let b = sound(its) else { return false }
        return a == b
    }
    func speechSynthesizer(_ s: NSSpeechSynthesizer, didFinishSpeaking ok: Bool) { ended = ok; CFRunLoopStop(CFRunLoopGetMain()) }
    /// To its end. False: it can't, or it broke off.
    func say(_ words: String, into file: String? = nil) -> Bool {
        guard let s = synth else { return false }
        ended = nil
        guard file.map({ s.startSpeaking(words, to: URL(fileURLWithPath: $0)) }) ?? s.startSpeaking(words) else { return false }
        while ended == nil { CFRunLoopRunInMode(.defaultMode, 60, false) }
        return ended == true
    }
}
/// `vd voice [--voice NAME] [--rate N] [--proof /usr/bin/say]`: "ready" once it is, then {"say": "..."} on one line. Exit 2: nobody has heard anything, so
/// `say` is to do it. --proof: only if it is the same voice as that program's.
/// VD_SAY_INTO=<folder>, for the checks: into a file there, and it takes as long as hearing it would.
protocol Program { static func run() -> Never }
enum VoiceProgram: Program {
    @available(macOS, deprecated: 14.0)
    static func run() -> Never {
        let v = Voice(name: opt("--voice"), rate: opt("--rate").flatMap(Float.init))
        guard v.ready, opt("--proof").map({ v.same(as: $0, rate: opt("--rate")) }) ?? true else { exit(2) }
        print("ready")
        guard let line = readLine(), let d = line.data(using: .utf8), let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let words = m["say"] as? String else { exit(0) }
        let into = ProcessInfo.processInfo.environment["VD_SAY_INTO"].map { $0 + "/said-\(getpid()).aiff" }, t = Date()
        guard v.say(words, into: into) else { exit(Date().timeIntervalSince(t) < 0.3 ? 2 : 1) }
        if let f = into, let s = NSSound(contentsOfFile: f, byReference: true) { usleep(UInt32(s.duration * 1_000_000)) }
        // Done sooner than anybody can talk: it says that it has, and nothing was heard.
        exit(into == nil && Date().timeIntervalSince(t) < 0.01 * Double(words.count) ? 2 : 0)
    }
}

// ---------------------------------------------------------------- commands
/// Every --app "Name" and --pid P[=Name], in the order given. The first is where the session starts.
func sharedArgs() -> [Shared] {
    var out: [Shared] = []
    var i = 2
    while i + 1 < args.count {
        if args[i] == "--app" { out.append(Shared(name: Session.running(args[i + 1])?.localizedName ?? args[i + 1], pid: Session.running(args[i + 1])?.processIdentifier)) }
        if args[i] == "--pid" {
            let parts = args[i + 1].split(separator: "=", maxSplits: 1).map(String.init)
            if let p = pid_t(parts[0]) { out.append(Shared(name: parts.count > 1 ? parts[1] : (NSRunningApplication(processIdentifier: p)?.localizedName ?? "pid \(p)"), pid: p, byPid: true)) }
        }
        i += 1
    }
    if out.isEmpty && !anyApp { FileHandle.standardError.write("need --app \"Name\", --pid P or --any\n".data(using: .utf8)!); exit(2) }
    return out
}
var fixtureDelegate: Fixture?
var overlayDelegate: Overlay?
switch args.count > 1 ? args[1] : "" {
case "overlay":
    // vd overlay --id X [--parent PID]: draw the pill until told to quit or the parent is gone.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    overlayDelegate = Overlay(parent: opt("--parent").flatMap { pid_t($0) })
    app.delegate = overlayDelegate
    app.run()
case "stopkey":
    // vd stopkey [--key esc]: "on" and "off" on stdin, "pressed" on stdout. Ends when the listener does.
    // "ctrl+option+#1" is a key by its place on the keyboard, the way the Settings window takes it down: what is printed on a
    // key depends on the layout.
    let asked = (opt("--key") ?? "esc").lowercased().replacingOccurrences(of: " ", with: "")
    let place = asked.split(separator: "+").last.flatMap { $0.hasPrefix("#") ? CGKeyCode($0.dropFirst()) : nil }
    guard let (named, flags, _) = parseKey(place.map { asked.replacingOccurrences(of: "#\($0)", with: "esc") } ?? asked) else {
        FileHandle.standardError.write("no such key\n".data(using: .utf8)!); exit(2)
    }
    let code = place ?? named
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)               // no window, no Dock icon, never in front
    let stopKey = StopKey(code, flags)
    stopKey.listen()
    Thread.detachNewThread {
        while let line = readLine() { DispatchQueue.main.async { stopKey.set(line == "on") } }
        exit(0)
    }
    app.run()
case "show":
    // vd show --id X [--state busy|ready|warn] [--status "words"] [--answer "words"] [--quit]
    // vd show --id X --hook     reads a Claude Code hook's JSON on stdin (UserPromptSubmit, Stop, SessionEnd)
    var d: [String: Any] = [:]
    if args.contains("--hook") {
        let m = (try? JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile()) as? [String: Any]) ?? [:]
        switch m["hook_event_name"] as? String ?? "" {
        case "UserPromptSubmit":
            // The request in its own words, without the notes in brackets that ride in front of it (instant commands
            // already done, a new start of Claude's program).
            var said = m["prompt"] as? String ?? "Working"
            while said.hasPrefix("("), let r = said.range(of: ".)\n") { said = String(said[r.upperBound...]) }
            if !stopFile.isEmpty { try? FileManager.default.removeItem(atPath: stopFile) }
            d = ["state": "busy", "status": clip(said, 44), "answer": "", "reset": true]
        case "Stop":
            let said = plain(m["last_assistant_message"] as? String ?? "")
            d = ["state": "ready", "status": "Ready"]
            if !["-", "…", "...", ""].contains(said) { d["answer"] = said }      // else what it said with its last step stays (VD_SAY); a request has cleared the one before
        case "SessionEnd": d = ["quit": true]
        default: break
        }
    } else {
        if let v = opt("--state") { d["state"] = v }
        if let v = opt("--status") { d["status"] = v }
        if let v = opt("--answer") { d["answer"] = v }
        if args.contains("--quit") { d["quit"] = true }
        if let j = opt("--json"), let o = try? JSONSerialization.jsonObject(with: Data(j.utf8)) as? [String: Any] { d.merge(o) { $1 } }   // tests
    }
    if !d.isEmpty { tellOverlay(d) }
case "apps":
    for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular {
        print("\(a.processIdentifier)\t\(a.bundleIdentifier ?? "-")\t\(a.localizedName ?? "-")")
    }
case "look":
    let s = Session(shared: sharedArgs(), logPath: nil)
    guard let (text, jpeg) = s.look() else { print("no window"); exit(1) }
    print(text)
    if let out = opt("--out"), let j = jpeg { try? j.write(to: URL(fileURLWithPath: out)); print("picture: \(out) (\(j.count) bytes)") }
case "do":
    // Instant commands (17 Dec): the listener runs a known simple request itself, with the same fence as the tool.
    //   vd do --app A [--pid P=Name] [--log f] [--to Name] --steps '[{"key":"cmd+t"}]'
    guard AXIsProcessTrusted() else { print("no Accessibility permission"); exit(3) }
    let s = Session(shared: sharedArgs(), logPath: opt("--log"))
    guard let raw = opt("--steps"), let d = raw.data(using: .utf8), let steps = (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]], !steps.isEmpty else { print("no steps"); exit(2) }
    if let to = opt("--to"), to.lowercased() != s.appName.lowercased(), let why = s.useApp(to) { print(why + " Nothing was done."); exit(1) }
    let (report, good) = s.run(steps)
    print(report)
    // --no-look: a key or a page change needs no read-back (Chrome's full list costs about a second).
    if !CommandLine.arguments.contains("--no-look"), let (text, _) = s.look() { print(text) }
    exit(good ? 0 : 1)
case "own-click":
    // The person's own click, said out loud ("click I am human"), for the checks that ask whether a person is there.
    // The agent never ticks those itself, and this is not one of its tools: only Wilco's listening runs it, straight
    // from the person's own words. It moves the real pointer and clicks, as Apple's Voice Control does.
    //   vd own-click --app A [--pid P=Name] [--any] --label "I am human" [--log f]
    guard AXIsProcessTrusted() else { print("no Accessibility permission"); exit(3) }
    guard let said = opt("--label"), humanCheck(said) else { print("Only for a box that asks whether you are a person."); exit(2) }
    let s = Session(shared: sharedArgs(), logPath: opt("--log"))
    var names = s.shared.map(\.name)
    if let f = NSWorkspace.shared.frontmostApplication?.localizedName, anyApp, !names.contains(f) { names.insert(f, at: 0) }
    let want = said.lowercased()
    for name in names {
        if name.lowercased() != s.appName.lowercased() || s.pid <= 0, s.useApp(name) != nil { continue }
        s.reread()
        let usable = s.live.filter { !$0.secure }
        // The box itself, by its own words; else the words beside it, and the checkbox or button nearest to them.
        var hit = usable.first { ["checkbox", "button", "switch", "radio"].contains($0.role) && humanCheck($0.label) }
        if hit == nil, let words = usable.first(where: { humanCheck($0.label) && ($0.label.lowercased().contains(want) || want.contains($0.label.lowercased())) }) {
            let near = usable.filter { ["checkbox", "button"].contains($0.role) }
                .min { hypot($0.rect.midX - words.rect.midX, $0.rect.midY - words.rect.midY) < hypot($1.rect.midX - words.rect.midX, $1.rect.midY - words.rect.midY) }
            if let n = near, hypot(n.rect.midX - words.rect.midX, n.rect.midY - words.rect.midY) < 400 * s.scale { hit = n } else { hit = words }
        }
        guard let it = hit, let c = screenCenter(it.el) else { continue }
        let pt = CGPoint(x: c[0], y: c[1])
        tellOverlay(["point": c, "press": true])
        guard s.frontAt(pt), s.mouse(pt, right: false, clicks: 1) else { print("The box is covered by another window."); exit(1) }
        s.log("own_click", ["said": said, "label": it.label, "role": it.role, "app": s.appName])
        print("clicked \"\(it.label)\" in \(s.appName)")
        exit(0)
    }
    print("No box asking whether you are a person was found.")
    exit(1)
case "mcp":
    guard AXIsProcessTrusted() else { FileHandle.standardError.write("no Accessibility permission\n".data(using: .utf8)!); exit(3) }
    clearLeftPictures()
    runMCP(Session(shared: sharedArgs(), logPath: opt("--log")))
case "hands":
    guard AXIsProcessTrusted() else { FileHandle.standardError.write("no Accessibility permission\n".data(using: .utf8)!); exit(3) }
    runHands(Session(shared: sharedArgs(), logPath: opt("--log")))
case "voice":
    let program: Program.Type = VoiceProgram.self
    program.run()
case "fixture":
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    fixtureDelegate = Fixture(statePath: opt("--state") ?? NSTemporaryDirectory() + "vd-fixture.json")
    app.delegate = fixtureDelegate
    print(getpid())
    app.run()
default:
    print("usage: vd apps | look --app A [--out f.jpg] | mcp --app A [--app B] [--pid P=Name] [--log f.jsonl] | fixture --state f.json")
}
