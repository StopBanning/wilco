// vd: the "eyes and hands" of a voice drive, as one small Mac helper.
//   vd apps                          list running apps (pid, bundle id, name)
//   (--app "Name" works wherever --pid does)
//   vd look --pid P [--out f.jpg]    print one app's window as a numbered element list (and save its picture)
//   vd mcp  --app A [--app B] [--pid P=Name] [--log f.jsonl]
//                                    serve look / do / use_app over MCP (stdio), scoped to the apps the person shared
//   vd fixture --state f.json        a throwaway test window with two Save buttons; writes what was pressed
//   vd overlay --id X                the pill at the top of the screen and the written answer (no speech)
//   vd show --id X --status "..."    tell that pill what to show (see "show" below)
// Part of Wilco (MIT licence). Some ideas from freefall (MIT); no code copied.
import AppKit
import ApplicationServices
import ImageIO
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

struct Item {
    let n: Int
    let el: AXUIElement
    let role: String
    let label: String
    let value: String?
    let rect: CGRect  // picture pixels, window's top-left = (0, 0)
    let secure: Bool
    var sig: String { "\(role)|\(label)|\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))" }
    /// Ids are shown only where a label cannot name the element by itself (two "Save" buttons, an unlabelled field).
    func line(showId: Bool) -> String {
        var s = "\(role) \"\(label)\""
        if showId { s += " [id e\(n)]" }
        if let v = value, !v.isEmpty || role == "field" { s += " value \"\(v.prefix(120))\"" }
        return s + " at (\(Int(rect.midX)), \(Int(rect.midY)))"
    }
}

let roleMap: [String: String] = [
    "AXButton": "button", "AXTextField": "field", "AXTextArea": "field", "AXSearchField": "field", "AXComboBox": "field",
    "AXSecureTextField": "password field", "AXCheckBox": "checkbox", "AXRadioButton": "radio", "AXPopUpButton": "popup",
    "AXLink": "link", "AXMenuButton": "menu button", "AXStaticText": "text", "AXSlider": "slider", "AXTab": "tab",
    "AXMenuItem": "menu item", "AXDisclosureTriangle": "disclosure", "AXSwitch": "switch",
]
let chromeSubroles: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"]

func readItem(_ el: AXUIElement, n: Int, win: CGRect, scale: CGFloat) -> Item? {
    let role = str(el, kAXRoleAttribute) ?? ""
    guard let short = roleMap[role], let fr = axFrame(el), fr.width > 1, fr.height > 1, win.intersects(fr) else { return nil }
    let sub = str(el, kAXSubroleAttribute) ?? ""
    if chromeSubroles.contains(sub) { return nil }
    let secure = role == "AXSecureTextField" || sub == "AXSecureTextField"
    var label = str(el, kAXTitleAttribute) ?? ""
    if label.isEmpty { label = str(el, kAXDescriptionAttribute) ?? "" }
    var value: String?
    if !secure, let v = attr(el, kAXValueAttribute) {  // a password field's value is never read
        if let s = v as? String { value = s } else if let num = v as? NSNumber { value = num.stringValue }
    }
    if short == "text" { if label.isEmpty || label == value { label = value ?? label; value = nil } }
    if label.isEmpty, let ph = str(el, kAXPlaceholderValueAttribute) { label = ph }
    if label.isEmpty, let h = str(el, kAXHelpAttribute) { label = h }
    if short == "text" && label.isEmpty { return nil }
    let r = CGRect(x: (fr.minX - win.minX) * scale, y: (fr.minY - win.minY) * scale, width: fr.width * scale, height: fr.height * scale)
    return Item(n: n, el: el, role: secure ? "password field" : short, label: String(label.prefix(160)), value: value, rect: r, secure: secure)
}

let walkLimit = 400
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
    func go(_ el: AXUIElement, _ depth: Int, page: Bool) {
        if depth > 40 || seen > 6000 || out.count >= walkLimit { lastWalkCut = lastWalkCut || depth <= 40; return }
        let role = str(el, kAXRoleAttribute) ?? ""
        if !page && role == "AXWebArea" { pages.append((el, depth)); return }
        seen += 1
        if let it = readItem(el, n: out.count + 1, win: win, scale: scale) { out.append(it) }
        if depth > 1, roleMap[role] == nil, let fr = axFrame(el), fr.width > 1, fr.height > 1, !win.intersects(fr) { return }
        if let kids = attr(el, kAXChildrenAttribute) as? [AXUIElement] { for k in kids { go(k, depth + 1, page: page) } }
    }
    go(root, 0, page: false)
    for (el, depth) in pages { go(el, depth, page: true) }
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

func capture(windowID: CGWindowID, size: CGSize) -> Data? {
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
    pattern: "\\b(delete|erase|remove|uninstall|trash|format|empty|discard|archive|buy|pay|purchase|order|checkout|subscribe|unsubscribe|send|post|publish|block|report|accept|agree|confirm|transfer|sign out|log out|reset)\\b",
    options: [.caseInsensitive])
let composeWords = try! NSRegularExpression(pattern: "\\b(message|reply|comment|compose|chat|write|post|tweet|email|mail|say something|send)\\b", options: [.caseInsensitive])
func needsPerson(_ label: String) -> Bool { askFirst.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil }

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

struct Shared { var name: String; var pid: pid_t?; var byPid = false }
/// --any (18 Dec, Colin: "most people let their agents use all apps"): any app on this Mac, opened by name, except the
/// ones where one misheard word costs too much: terminals (a typed command runs at once) and password managers.
let anyApp = CommandLine.arguments.contains("--any")
let neverApps: Set<String> = ["terminal", "iterm", "iterm2", "warp", "ghostty", "alacritty", "kitty", "wezterm", "hyper",
                              "keychain access", "passwords", "1password", "1password 7", "bitwarden", "lastpass", "dashlane",
                              "keeper password manager", "enpass", "wilco"]
func neverApp(_ name: String) -> Bool { neverApps.contains(name.lowercased()) }   // byPid: that one process, never another of the same name
// Pauses, in microseconds. VD_STEP_MS and VD_SETTLE_MS are for measuring; VD_SETTLE_MS=0 means "watch the window".
let stepPause = UInt32(ProcessInfo.processInfo.environment["VD_STEP_MS"].flatMap { Double($0) } ?? 12) * 1000
let fixedSettle = UInt32(ProcessInfo.processInfo.environment["VD_SETTLE_MS"].flatMap { Double($0) } ?? 0) * 1000

final class Session {
    var shared: [Shared]
    var current = 0
    var items: [Item] = []  // the list the agent was last shown: ids mean these
    var live: [Item] = []   // the window as last read: labels are found here, so a do needs no look before it
    var scale: CGFloat = 1
    var frame = CGRect.zero
    var axOn: Set<pid_t> = []
    let logPath: String?
    init(shared: [Shared], logPath: String?) { self.shared = shared; self.logPath = logPath }
    var pid: pid_t { shared.isEmpty ? -1 : shared[current].pid ?? -1 }
    var appName: String { shared.isEmpty ? "no app yet" : shared[current].name }

    func log(_ tool: String, _ detail: [String: Any]) {
        guard let path = logPath else { return }
        var d = detail
        d["tool"] = tool
        d["app"] = appName
        d["pid"] = Int(pid)
        d["ms"] = Int(Date().timeIntervalSince1970 * 1000)
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        guard let line = try? JSONSerialization.data(withJSONObject: d), let fh = FileHandle(forWritingAtPath: path) else { return }
        fh.seekToEndOfFile(); fh.write(line); fh.write("\n".data(using: .utf8)!); fh.closeFile()
    }
    static func running(_ name: String) -> NSRunningApplication? {
        let n = name.lowercased()
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        if let exact = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName?.lowercased() == n || $0.bundleIdentifier?.lowercased() == n }) { return exact }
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
        // with something in it: at once when the app was already awake, up to 2 s when it builds it from nothing.
        func pageReady() -> Bool {
            guard let t = targetWindow(pid: p) else { return false }
            var seen = 0
            func go(_ el: AXUIElement, _ depth: Int) -> Bool {
                if depth > 40 || seen > 3000 { return false }
                seen += 1
                let kids = attr(el, kAXChildrenAttribute) as? [AXUIElement] ?? []
                if str(el, kAXRoleAttribute) == "AXWebArea" && !kids.isEmpty { return true }
                return kids.contains { go($0, depth + 1) }
            }
            return go(t.ax, 0)
        }
        for _ in 0..<15 where !pageReady() { usleep(100_000) }
    }
    /// Switch to another app the person shared, opening it if it is not running. Never an app outside the list.
    func useApp(_ name: String) -> String? {
        if anyApp, !shared.contains(where: { $0.name.lowercased() == name.lowercased() }) {
            let found = Session.running(name)
            let real = found?.localizedName ?? name
            if neverApp(real) || neverApp(name) {
                log("use_app", ["asked": name, "refused": "never"])
                return "Refused: Wilco never uses \(real) (terminals and password managers are the person's alone). Tell the person."
            }
            if found == nil {   // not running: is there an app by that name to open?
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-Ra", name]
                p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
                try? p.run(); p.waitUntilExit()
                if p.terminationStatus != 0 { return "There is no app called \"\(name)\" on this Mac. Use its exact name." }
            }
            shared.append(Shared(name: real, pid: found?.processIdentifier))
        }
        guard let i = shared.firstIndex(where: { $0.name.lowercased() == name.lowercased() }) else {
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
                p.arguments = ["-g", "-a", shared[i].name]  // -g: opened behind, never takes the person's focus
                try? p.run(); p.waitUntilExit()
                for _ in 0..<40 where shared[i].pid == nil { usleep(200_000); shared[i].pid = Session.running(shared[i].name)?.processIdentifier }
                usleep(800_000)
            }
        }
        guard shared[i].pid != nil else { return "Could not open \"\(name)\"." }
        current = i
        items = []
        live = []
        log("use_app", ["asked": name])
        return nil
    }
    /// (text, jpeg). The picture is that one window; nothing else on the screen is captured.
    func look() -> (String, Data?)? {
        if shared.isEmpty { return ("No app chosen yet: give look or do an app's name (any app on this Mac).", nil) }
        if shared[current].pid == nil { shared[current].pid = Session.running(appName)?.processIdentifier }
        guard pid > 0 else { return nil }
        wake(pid)
        guard let t = targetWindow(pid: pid) else { return nil }
        scale = pictureScale(t.frame.size)
        frame = t.frame
        let t0 = Date()
        items = walk(t.ax, win: t.frame, scale: scale)
        live = items
        let t1 = Date()
        let size = CGSize(width: t.frame.width * scale, height: t.frame.height * scale)
        let jpeg = capture(windowID: t.id, size: size)
        let t2 = Date()
        var text = "App: \(appName). Window: \"\(t.title)\". Picture: \(Int(size.width)) x \(Int(size.height)) pixels.\n"
        if anyApp { text += "You may use any app on this Mac except terminals and password managers: give do (or look) its name to switch.\n" }
        else if shared.count > 1 { text += "Shared apps: " + shared.enumerated().map { $1.name + ($0 == current ? " (this one)" : "") }.joined(separator: ", ") + ". To act in another, give do its name (do with app and steps).\n" }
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
        text += shown.map { $0.line(showId: $0.role != "text" && ($0.label.isEmpty || count[$0.label.lowercased(), default: 0] > 1)) }.joined(separator: "\n")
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
    }
    func gate(_ it: Item) -> String? {
        guard needsPerson(it.label) else { return nil }
        return askOrRefuse((it.role == "field" ? "Type into" : "Press") + " \u{201C}\(clip(it.label, 40))\u{201D}", at: screenCenter(it.el), label: it.label)
    }
    /// A step that can spend, send or delete: nil when the person said yes to this one step, else why it was not done.
    /// The yes comes from the person (said out loud, heard by hear.py, or clicked on the overlay), never from the agent.
    func askOrRefuse(_ what: String, at: [Double]?, label: String) -> String? {
        guard confirmOn else {
            return "Refused: \"\(label)\" can spend, send or delete, so it needs the person's own OK. It was not pressed. Tell the person what you wanted to press and stop."
        }
        let a = askPerson(what + " in \(appName)?", at: at)
        log("confirm", ["label": label, "answer": a.rawValue])
        switch a {
        case .yes: return nil
        case .no: return "The person said no, so \"\(label)\" was not pressed. Don't try another way now; say so in a few words. If they ask for it again later, try again: they will be asked again."
        case .timeout: return "The person did not answer, so \"\(label)\" was not pressed. Don't try another way now; say so in a few words. If they ask for it again later, try again: they will be asked again."
        case .stopped: return "Not done: the person said stop. Do nothing more; reply with just: Stopped."
        }
    }
    /// The element a step names, as it is NOW, or why it may not be used.
    /// A label is looked up on the live window (read again if the label is not there, or the element is gone).
    /// "e14" is an id from the list the agent was last shown, refused if that element has changed since.
    func find(_ v: Any?) -> (Item?, String?) {
        var raw = (v as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        if let n = v as? NSNumber { raw = "e\(n.intValue)" }
        guard !raw.isEmpty else { return (nil, "that step names no element") }
        // An agent may copy the list's own line: "Save [id e11]" or "Save [e11]". Take the id, and refuse if the
        // label written beside it is not that element's label. (Seen live with Codex, 16 Dec 2026.)
        if let m = raw.range(of: #"\s*\[(id )?e\d+\]$"#, options: .regularExpression) {
            let said = String(raw[..<m.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            let id = "e" + raw[m].filter(\.isNumber)
            if !said.isEmpty, let n = Int(id.dropFirst()), let it = items.first(where: { $0.n == n }), it.label.lowercased() != said.lowercased() {
                return (nil, "\(id) is \"\(it.label)\", not \"\(said)\". Nothing was pressed; name it by its label or by its id alone.")
            }
            raw = id
        }
        for attempt in 0..<2 {
            if live.isEmpty || attempt == 1 { reread() }
            let hits = live.filter { $0.role != "text" && $0.label.lowercased() == raw.lowercased() }
            if hits.count > 1 {
                items = live
                return (nil, "\(hits.count) elements are labelled \"\(raw)\": \(hits.map { "e\($0.n)" }.joined(separator: ", ")). Use the id of the one you mean (the picture and centre points tell them apart).")
            }
            if let hit = hits.first {
                guard let now = readItem(hit.el, n: hit.n, win: frame, scale: scale), now.role == hit.role, now.label == hit.label else { continue }
                if let why = gate(now) { return (nil, why) }
                return (now, nil)
            }
        }
        let digits = raw.lowercased().hasPrefix("e") || raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
        guard let n = Int(digits) else { return (nil, "nothing in the window is labelled \"\(raw)\"") }
        guard let saved = items.first(where: { $0.n == n }) else { return (nil, "There is no element e\(n) in the list you were last shown.") }
        guard let now = readItem(saved.el, n: n, win: frame, scale: scale), now.role == saved.role, now.label == saved.label else {
            return (nil, "Element e\(n) changed since you last saw the window. It was not used.")
        }
        if let why = gate(now) { return (nil, why) }
        return (now, nil)
    }
    func press(_ v: Any?) -> (String, Bool) {
        let (it, why) = find(v)
        guard let item = it else { log("press", ["asked": "\(v ?? "")", "refused": why ?? ""]); return (why!, false) }
        // A popup or menu button runs its menu inside the press, so the call would not come back until the menu
        // closes: give it a short limit and take "no answer" as "the menu is open".
        if let c = screenCenter(item.el) { tellOverlay(["point": c, "press": true]) }
        let opensMenu = item.role == "popup" || item.role == "menu button"
        let app = AXUIElementCreateApplication(pid)
        if opensMenu { AXUIElementSetMessagingTimeout(app, 0.35) }
        let err = AXUIElementPerformAction(item.el, kAXPressAction as CFString)
        if opensMenu { AXUIElementSetMessagingTimeout(app, 0); usleep(150_000); live = [] }
        if item.role == "menu item" { usleep(280_000); live = [] }  // the menu takes a moment to close and apply the choice
        let ok = err == .success || (opensMenu && err == .cannotComplete)
        log("press", ["element": item.n, "label": item.label, "role": item.role, "ok": ok])
        return (ok ? "pressed \"\(item.label)\"" : "the app did not accept a press on \"\(item.label)\"", ok)
    }
    func typeKeys(_ text: String) {
        for ch in text {
            var u = Array(String(ch).utf16)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: &u)
                e?.postToPid(pid)
            }
            usleep(4_000)
        }
    }
    func type(_ v: Any?, _ text: String) -> (String, Bool) {
        let (it, why) = find(v)
        guard let item = it else { log("type", ["asked": "\(v ?? "")", "refused": why ?? ""]); return (why!, false) }
        let n = item.n
        if item.secure { log("type", ["element": n, "refused": "password field"]); return ("Refused: \"\(item.label)\" is a password field. The person types passwords themselves.", false) }
        if let c = screenCenter(item.el) { tellOverlay(["point": c, "press": false, "typing": text]) }
        guard item.role == "field" else { return ("\"\(item.label)\" is a \(item.role), not a text field", false) }
        AXUIElementSetAttributeValue(item.el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        var ok = AXUIElementSetAttributeValue(item.el, kAXValueAttribute as CFString, text as CFString) == .success
        var how = "set"
        var landed = false
        for _ in 0..<6 where !landed {  // a web page takes a moment to show a value it accepted
            usleep(60_000)
            landed = (attr(item.el, kAXValueAttribute) as? String) == text
        }
        if !ok || !landed {  // the field did not take it: select what is there and type it key by key
            _ = key("cmd+a"); usleep(60_000); typeKeys(text); how = "keys"
            var now = ""
            for _ in 0..<8 { usleep(60_000); now = (attr(item.el, kAXValueAttribute) as? String) ?? ""; if now == text { break } }
            ok = now == text || now.hasSuffix(text) || attr(item.el, kAXValueAttribute) == nil   // some fields never say
            if !ok {
                log("type", ["element": n, "label": item.label, "chars": text.count, "ok": false, "how": how])
                return ("typed \(text.count) characters into \"\(item.label)\", but the field now shows \"\(clip(now, 60))\": check it", false)
            }
        }
        log("type", ["element": n, "label": item.label, "chars": text.count, "ok": ok, "how": how])
        return ("typed \(text.count) characters into \"\(item.label)\"", ok)
    }
    func key(_ name: String) -> (String, Bool) {
        let k = name.lowercased().replacingOccurrences(of: " ", with: "")
        var flags: CGEventFlags = []
        let code: CGKeyCode
        if let c = keyCodes[k] { code = c } else if let c = comboCodes[k] { code = c; flags = .maskCommand }
        else if let c = ctrlCodes[k] { code = c.0; flags = c.1 } else {
            log("key", ["key": name, "refused": "not offered"])
            return ("Refused: the key \"\(name)\" is not offered. Offered: \((Array(keyCodes.keys) + Array(comboCodes.keys) + Array(ctrlCodes.keys)).sorted().joined(separator: ", ")).", false)
        }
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
            // Return in a message or comment box sends it. Search and address fields are fine.
            let sends = k != "space" && isField && !label.lowercased().contains("search") && !label.lowercased().contains("address")
                && (role == "AXTextArea" || composeWords.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil)
            if needsPerson(label) || sends,
               let why = askOrRefuse(sends ? "Press Return in \u{201C}\(clip(label.isEmpty ? "the text box" : label, 40))\u{201D}? It may send it" : "Press \(name.capitalized) on \u{201C}\(clip(label, 40))\u{201D}",
                                     at: screenCenter(el), label: label) {
                log("key", ["key": name, "refused": label])
                return (why, false)
            }
        }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.postToPid(pid)
        }
        log("key", ["key": k])
        return ("key \(k)", true)
    }
    /// Scrolls the biggest scrolling area of the window by its own scroll bar; a page without one gets Page Down/Up.
    func scroll(_ dir: String) -> (String, Bool) {
        if frame.width <= 0 { reread() }
        guard frame.width > 0, let t = targetWindow(pid: pid) else { return ("look first", false) }
        let up = dir.lowercased() == "up"
        var best: (AXUIElement, CGFloat)?
        var seen = 0
        func go(_ el: AXUIElement, _ depth: Int) {
            if depth > 30 || seen > 4000 { return }
            seen += 1
            if str(el, kAXRoleAttribute) == "AXScrollArea", let f = axFrame(el), attr(el, kAXVerticalScrollBarAttribute) != nil {
                if best == nil || f.width * f.height > best!.1 { best = (el, f.width * f.height) }
            }
            if let kids = attr(el, kAXChildrenAttribute) as? [AXUIElement] { for k in kids { go(k, depth + 1) } }
        }
        go(t.ax, 0)
        if let area = best, let bar = attr(area.0, kAXVerticalScrollBarAttribute), let v = attr(bar as! AXUIElement, kAXValueAttribute) as? NSNumber {
            let next = min(1, max(0, v.doubleValue + (up ? -0.25 : 0.25)))
            if AXUIElementSetAttributeValue(bar as! AXUIElement, kAXValueAttribute as CFString, NSNumber(value: next)) == .success {
                log("scroll", ["dir": dir, "how": "bar", "to": next])
                return ("scrolled \(dir) (now \(Int(next * 100))% of the way down)", true)
            }
        }
        let r = key(up ? "pageup" : "pagedown")
        log("scroll", ["dir": dir, "how": "page key"])
        return ("scrolled \(dir) one page", r.1)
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
            if needsPerson(hit.label), let why = askOrRefuse("Press \u{201C}\(clip(hit.label, 40))\u{201D}", at: screenCenter(hit.el), label: hit.label) {
                log("click", ["x": x, "y": y, "refused": hit.label])
                return (why, false)
            }
            if ProcessInfo.processInfo.environment["VD_RAW_CLICK"] == nil {
                if hit.role == "field" {
                    let ok = AXUIElementSetAttributeValue(hit.el, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
                    log("click", ["x": x, "y": y, "label": hit.label, "how": "focus", "ok": ok])
                    return ("put the cursor in \"\(hit.label)\"", true)
                }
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
    /// {"press": ["1", "2", "Multiply"]} is the same as three press steps.
    func run(_ given: [[String: Any]]) -> (String, Bool) {
        var steps: [[String: Any]] = []
        for st in given {
            if let many = st["press"] as? [Any] { steps += many.map { ["press": $0] } } else { steps.append(st) }
        }
        var lines: [String] = []
        var good = true
        var async = false  // key presses and clicks are delivered after we return; pressing a button is not
        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? Double(v as? String ?? "") }
        live = []          // time has passed since the agent last saw the window: read it afresh
        for (i, st) in steps.prefix(60).enumerated() {
            if stopped() { lines.append("\(i + 1). Not done: the person said stop. Do nothing more; reply with just: Stopped."); good = false; break }
            var r: (String, Bool)
            var pause: UInt32 = stepPause
            if st["press"] != nil { r = press(st["press"]) }
            else if st["type"] != nil { r = type(st["type"], st["text"] as? String ?? "") }
            else if let k = st["key"] as? String { r = key(k); pause = max(pause, 40_000); async = true }
            else if let c = st["click"] as? [Any], c.count == 2, let x = num(c[0]), let y = num(c[1]) { r = click(x, y); pause = max(pause, 40_000); async = true }
            else if let d = st["scroll"] as? String { r = scroll(d); pause = max(pause, 60_000); async = true }
            else if let w = num(st["wait"]) { usleep(UInt32(min(max(w, 0), 3000)) * 1000); r = ("waited", true); pause = 0 }
            else { r = ("step \(i + 1) is not one of press, type, key, click, scroll, wait", false) }
            lines.append("\(i + 1). \(r.0)")
            if !r.1 { good = false; lines.append("Stopped here; the steps after this one were NOT done."); break }
            usleep(pause)
        }
        settle(async: async)
        return (lines.joined(separator: "\n"), good)
    }
    /// Wait until the window reads the same twice in a row (at most about half a second), so the answer shows the result.
    func settle(async: Bool) {
        if fixedSettle > 0 { usleep(fixedSettle); return }
        if async { usleep(90_000) }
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

// ---------------------------------------------------------------- MCP over stdio (newline-delimited JSON-RPC)
func send(_ obj: [String: Any]) {
    guard let d = try? JSONSerialization.data(withJSONObject: obj), let s = String(data: d, encoding: .utf8) else { return }
    print(s)
}
let stepSchema: [String: Any] = [
    "type": "object",
    "properties": [
        "press": ["anyOf": [["type": "string"], ["type": "array", "items": ["type": "string"]]],
                  "description": "The usual way to use a button, link, checkbox, tab or menu item: its exact label (\"Save\", \"7\", \"Go to page two\"), or its id (\"e14\") where a label repeats. A list presses several in order: [\"1\", \"2\", \"Multiply\", \"3\", \"Equals\"]"],
        "type": ["type": "string", "description": "The field to put text in, by label or id (give text too)"],
        "text": ["type": "string"],
        "key": ["type": "string", "description": "return, tab, escape, space, delete, up, down, left, right, pageup, pagedown, cmd+l, cmd+t, cmd+f, cmd+a, cmd+r, cmd+[ (back), cmd+] (forward), ctrl+tab (next tab), ctrl+shift+tab (previous tab), cmd+1 to cmd+9 (that tab)"],
        "click": ["type": "array", "items": ["type": "number"], "description": "[x, y] in picture pixels. Last resort, only for something you can see in the picture that has no line in the element list. Never click a thing that has a label: press it"],
        "scroll": ["type": "string", "enum": ["down", "up"]],
        "wait": ["type": "integer", "description": "milliseconds"],
    ],
]
let toolList: [[String: Any]] = [
    ["name": "look",
     "description": "See the app the person shared: a picture of its window plus a list of its buttons, fields and text, each with an id. Use it when you have not seen this app yet, or when what you will press depends on what is on screen now.",
     "inputSchema": ["type": "object", "properties": ["app": ["type": "string", "description": "Optional: which shared app to look at (it is switched to first). Without it, the app last used."]]]],
    ["name": "do",
     "description": "Do one or more steps in the app, strictly in the order you list them, in ONE call. Put the whole sequence here instead of making several calls. Steps: {\"press\": \"Save\"}, or a list to press several in a row {\"press\": [\"1\", \"2\", \"Multiply\", \"3\", \"Equals\"]}; {\"type\": \"Search\", \"text\": \"...\"} (no click needed first); {\"key\": \"return\"}; {\"scroll\": \"down\"}; {\"wait\": 300}; and, only for something that has no line in the list, {\"click\": [x, y]}. Name things by their exact label; it is looked up on the window as it is right now, so once you know an app's labels you can call do without looking first. Use an id (\"e14\") only where a label repeats. It stops at the first step that fails. The result shows the window as it is afterwards, so you rarely need to look again. \(confirmOn ? "Things that spend, send or delete wait for the person to say yes out loud; if they do not, the step is refused." : "Things that spend, send or delete are refused and need the person.")",
     "inputSchema": ["type": "object", "properties": [
        "app": ["type": "string", "description": "Optional: a shared app to switch to first, so switching and the steps are one call (no use_app needed when you already know its labels)"],
        "steps": ["type": "array", "items": stepSchema]], "required": ["steps"]]],
    ["name": "use_app",
     "description": anyApp ? "Switch to any app on this Mac by its name (it is opened if needed) and see it. Terminals and password managers are refused." : "Switch to another app the person shared (it is opened if needed) and see it. Only apps on the shared list work.",
     "inputSchema": ["type": "object", "properties": ["name": ["type": "string"]], "required": ["name"]]],
]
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
        case "tools/list": ok(["tools": toolList])
        case "tools/call":
            let a = params["arguments"] as? [String: Any] ?? [:]
            var content: [[String: Any]] = []
            var isError = false
            func addLook(_ prefix: String) {
                if let (text, jpeg) = s.look() {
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
                ok(["content": [["type": "text", "text": "The person said stop. Do nothing more; reply with just: Stopped."]], "isError": true]); continue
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
                let (report, good) = s.run(steps)
                if CommandLine.arguments.contains("--do-text-only"), let (text, _) = s.look() {
                    content.append(["type": "text", "text": report + "\n\nThe window now (call look for a picture):\n" + text])
                } else { addLook(report + "\n\nThe window now:\n") }
                if !good { isError = true }
            case "use_app":
                if let why = s.useApp(a["name"] as? String ?? "") { content.append(["type": "text", "text": why]); isError = true }
                else { addLook("") }
            default:
                content.append(["type": "text", "text": "Unknown tool."]); isError = true
            }
            ok(["content": content, "isError": isError])
        default:
            send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
        }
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
        else if let d = st["scroll"] as? String { other.append("Scrolling \(d)") }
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
func stopped() -> Bool { !stopFile.isEmpty && FileManager.default.fileExists(atPath: stopFile) }
/// Asking the person first (17 Dec): vd writes the question with a fresh nonce to the confirm file and waits. Only an
/// answer file carrying that nonce counts (hear.py writes it from what the microphone heard; the overlay's Yes and No
/// buttons write it too). The yes is for that one step; "no", "stop" or no answer in time means it is not done.
let confirmFile = overlayId.isEmpty ? "" : (NSTemporaryDirectory() as NSString).appendingPathComponent("vd-confirm-" + overlayId)
let answerFile = overlayId.isEmpty ? "" : (NSTemporaryDirectory() as NSString).appendingPathComponent("vd-answer-" + overlayId)
let confirmOn = !overlayId.isEmpty && ProcessInfo.processInfo.environment["VD_CONFIRM"] != "0"
let confirmWait = ProcessInfo.processInfo.environment["VD_CONFIRM_S"].flatMap { Double($0) } ?? 25
enum Answer: String { case yes, no, timeout, stopped }
/// VD_YES=named: the yes has to name the action ("yes, delete"), so a stray "yes" in the room can't approve it.
let yesNamed = ProcessInfo.processInfo.environment["VD_YES"] == "named"
func riskyWord(_ s: String) -> String {
    guard let m = askFirst.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let r = Range(m.range, in: s) else { return "" }
    return s[r].lowercased()
}
func askHint(_ word: String) -> String { yesNamed && !word.isEmpty ? "Say \u{201C}yes, \(word)\u{201D} or no." : "Say yes or no." }
func askPerson(_ question: String, at: [Double]?) -> Answer {
    let nonce = UUID().uuidString, fm = FileManager.default, word = riskyWord(question)
    try? fm.removeItem(atPath: answerFile)
    guard let data = try? JSONSerialization.data(withJSONObject: ["nonce": nonce, "question": question, "word": word, "hint": askHint(word)]),
          fm.createFile(atPath: confirmFile, contents: data) else { return .no }
    if let c = at { tellOverlay(["point": c, "press": false]) }
    tellOverlay(["confirm": question, "nonce": nonce, "hint": askHint(word)])
    defer { try? fm.removeItem(atPath: confirmFile); try? fm.removeItem(atPath: answerFile); tellOverlay(["confirm": ""]) }
    let end = Date().addingTimeInterval(confirmWait)
    while Date() < end {
        if stopped() { return .stopped }
        if let s = try? String(contentsOfFile: answerFile, encoding: .utf8) {
            let p = s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").map(String.init)
            if p.count == 2, p[0] == nonce { return p[1] == "yes" ? .yes : .no }
        }
        usleep(50_000)
    }
    return .timeout
}
let textScale = CGFloat(ProcessInfo.processInfo.environment["VD_TEXT_SCALE"].flatMap { Double($0) } ?? 1)

/// The mark (assets/mark.svg) as the overlay's living status light. Its colour and motion say the state at a glance:
/// green and swelling with your voice while it hears you, blue and bobbing while it works, amber and pulsing when it
/// needs you, grey when asleep. VD_MARK: top (a glowing circle above the pill, the default),
/// badge (beside it), pill (inside it), none (the old dot). Reduce Motion keeps the colours and drops the movement.
let markStyle = ProcessInfo.processInfo.environment["VD_MARK"] ?? "top"
let markImage: CGImage? = {
    let dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
    let found = [dir, dir.deletingLastPathComponent(), dir.deletingLastPathComponent().deletingLastPathComponent()]
        .map { $0.appendingPathComponent("assets/mark.svg") }.first { FileManager.default.fileExists(atPath: $0.path) }
    guard let url = found, let img = NSImage(contentsOf: url) else { return nil }
    var r = NSRect(x: 0, y: 0, width: img.size.width * 8, height: img.size.height * 8)   // its own shape, sharp
    return img.cgImage(forProposedRect: &r, context: nil, hints: nil)
}()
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

/// A small button panel that does take a click (the rest of the overlay never does).
final class StopButton: NSView {
    var onPress: (() -> Void)?
    override func mouseDown(with e: NSEvent) { onPress?() }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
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
    var confirmNonce = ""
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
        sb.toolTip = "Stop"; sb.setAccessibilityLabel("Stop"); sb.setAccessibilityRole(.button)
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
        if nearText != "" { layoutNear(p) }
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
        if let q = m["confirm"] as? String {
            if q.isEmpty {
                confirmNonce = ""; confirmPanel.orderOut(nil)
                if !nearIsTyping { nearText = ""; showNear(false) }
                if state == "busy" { title = savedTitle.isEmpty ? title : savedTitle }
                savedTitle = ""; draw(); return
            }
            confirmNonce = m["nonce"] as? String ?? ""
            nearText = q + "\n" + ((m["hint"] as? String) ?? "Say yes or no."); nearIsTyping = false
            layoutNear(lastPoint ?? at ?? CGPoint(x: 400, y: 400)); showNear(true); pointerHide?.cancel()
            placeConfirm(); confirmPanel.orderFrontRegardless()
            savedTitle = title; title = "Waiting for your OK"
            draw(); return
        }
        if let l = m["level"] as? Double {
            lastLevel = Date(); wave.push(Float(l))
            mark.level(CGFloat(min(1, max(0, (20 * log10(max(l, 1e-5)) + 52) / 40)))); return
        }
        if m["reset"] != nil {                       // a new request: a fresh step list, nothing left beside the pointer
            stepList = []; nearText = ""; showNear(false); taskStart = Date()
        }
        if let a = m["point"] as? [Double], let p = cocoa(a) {
            if let typed = m["typing"] as? String, !typed.isEmpty { nearText = clip(typed, 160); nearIsTyping = true; layoutNear(p); showNear(true) }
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
        if let a = m["answer"] as? String {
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
        draw()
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

/// Markdown marks read badly as plain text on the screen.
func plain(_ s: String) -> String {
    s.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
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
case "show":
    // vd show --id X [--state busy|ready|warn] [--status "words"] [--answer "words"] [--quit]
    // vd show --id X --hook     reads a Claude Code hook's JSON on stdin (UserPromptSubmit, Stop, SessionEnd)
    var d: [String: Any] = [:]
    if args.contains("--hook") {
        let m = (try? JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile()) as? [String: Any]) ?? [:]
        switch m["hook_event_name"] as? String ?? "" {
        case "UserPromptSubmit":
            // The request in its own words, without the note about instant commands that rides in front of it.
            var said = m["prompt"] as? String ?? "Working"
            if said.hasPrefix("(Already done"), let r = said.range(of: ".)\n") { said = String(said[r.upperBound...]) }
            if !stopFile.isEmpty { try? FileManager.default.removeItem(atPath: stopFile) }
            d = ["state": "busy", "status": clip(said, 44), "answer": "", "reset": true]
        case "Stop":
            let said = plain(m["last_assistant_message"] as? String ?? "")
            d = ["state": "ready", "status": "Ready", "answer": ["-", "…", "..."].contains(said) ? "" : said]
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
case "mcp":
    guard AXIsProcessTrusted() else { FileHandle.standardError.write("no Accessibility permission\n".data(using: .utf8)!); exit(3) }
    runMCP(Session(shared: sharedArgs(), logPath: opt("--log")))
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
