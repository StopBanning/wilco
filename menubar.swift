// Wilco's menu-bar app: the icon in the menu bar, and everything a person needs without a terminal.
//
// It starts and stops listening (talk.sh in hands-free mode, which runs hear.py), keeps the list of apps Wilco may use,
// the voice and the model, checks the Mac's permissions on first run, and can open at login. The pill at the top of the
// screen still shows what Wilco hears and does; the menu-bar icon mirrors it (filled while listening, outlined when
// off or asleep).
//
// Build: ./build.sh makes the Wilco binary; ./make-app.sh puts it, the helpers and the scripts in Wilco.app.
import AppKit
import AVFoundation
import ApplicationServices
import ServiceManagement
import SwiftUI

// ---------------------------------------------------------------- where things are
let fm = FileManager.default
/// The scripts and helpers: Wilco.app/Contents/Resources/wilco, or the folder this binary sits in (run from the repo).
let helpers: String = {
    if let r = Bundle.main.resourcePath, fm.fileExists(atPath: r + "/wilco/talk.sh") { return r + "/wilco" }
    return ((Bundle.main.executablePath ?? CommandLine.arguments[0]) as NSString).deletingLastPathComponent
}()
/// Logs and sound pieces: ~/Library/Application Support/Wilco (VD_HOME overrides it, for tests).
let home: String = {
    let h = ProcessInfo.processInfo.environment["VD_HOME"]
        ?? (NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true).first! + "/Wilco")
    try? fm.createDirectory(atPath: h, withIntermediateDirectories: true)
    return h
}()
let userHome = NSHomeDirectory()

func firstExisting(_ paths: [String]) -> String? { paths.first { fm.isExecutableFile(atPath: $0) } }
/// Claude Code's command. An app started from the Dock has a short PATH, so the usual places are looked in.
func claudePath() -> String? {
    firstExisting([userHome + "/.local/bin/claude", userHome + "/.claude/local/claude", "/opt/homebrew/bin/claude",
                   "/usr/local/bin/claude", userHome + "/.npm-global/bin/claude", userHome + "/.bun/bin/claude"])
}
func larynxPath() -> String? {
    firstExisting([userHome + "/Applications/Larynx.app/Contents/MacOS/larynx", "/Applications/Larynx.app/Contents/MacOS/larynx"])
}
/// /usr/bin/python3 is only a stand-in until Apple's command line tools are installed.
func pythonReady() -> Bool {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select"); p.arguments = ["-p"]
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0 && fm.isExecutableFile(atPath: "/usr/bin/python3")
}

// ---------------------------------------------------------------- settings
let defaults = UserDefaults.standard
var chosenApps: [String] {
    get { defaults.stringArray(forKey: "apps") ?? [] }
    set { defaults.set(newValue, forKey: "apps") }
}
var voice: String? {
    get { let v = defaults.string(forKey: "voice"); return v?.isEmpty == false ? v : nil }
    set { defaults.set(newValue ?? "", forKey: "voice") }
}
var model: String {
    get { defaults.string(forKey: "model") ?? "sonnet" }
    set { defaults.set(newValue, forKey: "model") }
}
/// Any app on the Mac (the default, 18 Dec: "most people let their agents use all apps"), or only the ones chosen.
var anyApp: Bool {
    get { defaults.object(forKey: "anyApp") as? Bool ?? true }
    set { defaults.set(newValue, forKey: "anyApp") }
}
/// Settings that become the helpers' VD_ variables. Only what was changed from the default is passed on.
let settingEnv: [(key: String, env: String)] = [
    ("name", "VD_NAME"), ("theme", "VD_THEME"), ("textScale", "VD_TEXT_SCALE"), ("mark", "VD_MARK"), ("rate", "VD_RATE"),
    ("patience", "VD_PATIENCE"), ("pause", "VD_PAUSE"), ("sleepMin", "VD_SLEEP_MIN"), ("minLevel", "VD_MIN_LEVEL"),
    ("yes", "VD_YES"), ("confirmS", "VD_CONFIRM_S"),
]
let settingFlags: [(key: String, env: String)] = [("glow", "VD_GLOW"), ("sounds", "VD_SOUNDS")]   // on unless turned off

// ---------------------------------------------------------------- the Settings window
struct SettingsView: View {
    @AppStorage("anyApp") var anyApp = true
    @AppStorage("model") var model = "sonnet"
    @AppStorage("voice") var voice = ""
    @AppStorage("rate") var rate = ""
    @AppStorage("name") var name = ""
    @AppStorage("theme") var theme = "glass"
    @AppStorage("textScale") var textScale = "1"
    @AppStorage("mark") var mark = "top"
    @AppStorage("glow") var glow = true
    @AppStorage("sounds") var sounds = true
    @AppStorage("patience") var patience = "2"
    @AppStorage("pause") var pause = "800"
    @AppStorage("sleepMin") var sleepMin = "5"
    @AppStorage("minLevel") var minLevel = "0.004"
    @AppStorage("yes") var yes = ""
    @AppStorage("confirmS") var confirmS = "25"
    let voices: [String]
    let changed: () -> Void

    var body: some View {
        Form {
            Section("What Wilco may use") {
                Picker("Apps", selection: $anyApp) {
                    Text("Any app (never terminals or password managers)").tag(true)
                    Text("Only the apps I choose in the menu").tag(false)
                }
                Picker("Before it buys, sends or deletes", selection: $yes) {
                    Text("Ask; a plain \u{201C}yes\u{201D} is enough").tag("")
                    Text("Ask; I say the action (\u{201C}yes, delete\u{201D})").tag("named")
                }
                Picker("Wait for my answer", selection: $confirmS) {
                    ForEach(["15", "25", "45", "90"], id: \.self) { Text("\($0) seconds").tag($0) }
                }
            }
            Section("Brain") {
                Picker("Claude model", selection: $model) {
                    Text("Sonnet (fastest in our tests)").tag("sonnet"); Text("Haiku").tag("haiku"); Text("Opus").tag("opus")
                }
            }
            Section("Its name and voice") {
                TextField("Its name (wakes to \u{201C}Hey ...\u{201D})", text: $name, prompt: Text("Wilco"))
                Picker("Voice", selection: $voice) {
                    Text("The Mac's spoken-content voice").tag("")
                    ForEach(voices, id: \.self) { Text($0).tag($0) }
                    Text("Don't speak").tag("-")
                }
                Picker("Speaking speed", selection: $rate) {
                    Text("Normal").tag(""); Text("Slower").tag("150"); Text("Faster").tag("230")
                }
                Button("Get a natural voice (free)…") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent")!)
                }
            }
            Section("Listening") {
                Picker("Wait for the rest of a sentence", selection: $patience) {
                    ForEach(["1", "2", "3", "5"], id: \.self) { Text("\($0) s").tag($0) }
                }
                Picker("A pause this long ends what I said", selection: $pause) {
                    Text("0.6 s").tag("600"); Text("0.8 s").tag("800"); Text("1.2 s").tag("1200"); Text("1.6 s").tag("1600")
                }
                Picker("Microphone", selection: $minLevel) {
                    Text("Normal").tag("0.004"); Text("I speak softly").tag("0.003"); Text("A TV or radio is often on").tag("0.006")
                }
                Picker("Fall asleep after", selection: $sleepMin) {
                    ForEach(["2", "5", "10", "30"], id: \.self) { Text("\($0) minutes with no request").tag($0) }
                }
            }
            Section("Look and sound") {
                Picker("The pill", selection: $theme) { Text("Glass").tag("glass"); Text("White").tag("white"); Text("Black").tag("black") }
                Picker("Text size", selection: $textScale) { Text("Normal").tag("1"); Text("Larger").tag("1.4"); Text("Largest").tag("1.8") }
                Picker("Status mark", selection: $mark) {
                    Text("Above the pill").tag("top"); Text("Badge").tag("badge"); Text("In the pill").tag("pill"); Text("None").tag("none")
                }
                Toggle("Glow around the screen while it works", isOn: $glow)
                Toggle("Sounds", isOn: $sounds)
            }
            Text("Changes apply the next time Wilco starts listening; if it is listening now, it restarts.").font(.footnote).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 640)
        .onChange(of: [anyApp ? "1" : "0", model, voice, rate, name, theme, textScale, mark, glow ? "1" : "0", sounds ? "1" : "0",
                       patience, pause, sleepMin, minLevel, yes, confirmS]) { _, _ in changed() }
    }
}

/// English voices worth hearing that are installed: Premium and Enhanced ones, the best the Mac offers to other apps.
func goodVoices() -> [String] {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/say"); p.arguments = ["-v", "?"]
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return [] }
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    p.waitUntilExit()
    var names: [String] = []
    for line in out.split(separator: "\n") {
        // "Zoe (Premium)       en_US    # Hello! My name is Zoe."
        guard let hash = line.range(of: "#") else { continue }
        let head = line[..<hash.lowerBound].trimmingCharacters(in: .whitespaces)
        guard let lang = head.split(separator: " ").last, lang.hasPrefix("en") else { continue }
        let name = head.dropLast(lang.count).trimmingCharacters(in: .whitespaces)
        if name.contains("(Premium)") || name.contains("(Enhanced)") { names.append(name) }
    }
    return names
}

// ---------------------------------------------------------------- the menu-bar mark: Wilco's tick-w, drawn as a template
func markIcon(filled: Bool) -> NSImage {
    let size = NSSize(width: 20, height: 16)
    let img = NSImage(size: size, flipped: true) { rect in
        // assets/mark.svg: M14,41 L30.5,72 L47,46 L63.5,72 L88,24 in a 7 17 88 62 box
        let sx = rect.width / 88, sy = rect.height / 62, s = min(sx, sy)
        let ox = (rect.width - 88 * s) / 2, oy = (rect.height - 62 * s) / 2
        func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: ox + (x - 7) * s, y: oy + (y - 17) * s) }
        let path = NSBezierPath()
        path.move(to: p(14, 41)); path.line(to: p(30.5, 72)); path.line(to: p(47, 46)); path.line(to: p(63.5, 72)); path.line(to: p(88, 24))
        path.lineWidth = 13 * s; path.lineCapStyle = .round; path.lineJoinStyle = .round
        NSColor.black.withAlphaComponent(filled ? 1 : 0.45).setStroke()
        path.stroke()
        return true
    }
    img.isTemplate = true
    return img
}

// ---------------------------------------------------------------- the app
final class Wilco: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var run: Process?
    var input: FileHandle?
    var status = "Off"
    var restartWhenDone = false
    let overlayId = "wilco\(getpid())"

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.image = markIcon(filled: false)
        item.button?.toolTip = "Wilco"
        let menu = NSMenu(); menu.delegate = self; menu.autoenablesItems = false
        item.menu = menu
        // The pill's news, mirrored here: what state it is in, in words.
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("vd.overlay." + overlayId), object: nil, queue: .main) { [weak self] note in
            guard let self, let s = note.object as? String, let d = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else { return }
            if let st = d["status"] as? String, !st.isEmpty, d["level"] == nil { self.setStatus(st) }
        }
        if !missing().isEmpty { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.welcome() } }
    }

    func setStatus(_ s: String) {
        status = s
        let on = run != nil && !s.lowercased().hasPrefix("asleep") && s != "Not listening" && s != "Off"
        item.button?.image = markIcon(filled: on)
        item.button?.toolTip = "Wilco: " + s
    }

    // ---- the menu, built fresh each time it opens
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let head = NSMenuItem(title: "Wilco: " + status, action: nil, keyEquivalent: ""); head.isEnabled = false
        menu.addItem(head)
        menu.addItem(.separator())
        if run == nil {
            add(menu, "Start listening", #selector(start), key: "")
        } else {
            let asleepOrOff = status.lowercased().hasPrefix("asleep") || status == "Not listening"
            add(menu, asleepOrOff ? "Listen again" : "Pause listening", #selector(toggle))
            add(menu, "Stop Wilco", #selector(stop))
        }
        menu.addItem(.separator())

        // Apps it may use: only these, never anything else.
        let appsItem = NSMenuItem(title: "Apps Wilco may use", action: nil, keyEquivalent: "")
        let apps = NSMenu()
        let any = NSMenuItem(title: "Any app (not terminals or password managers)", action: #selector(toggleAny), keyEquivalent: ""); any.target = self
        any.state = anyApp ? .on : .off
        apps.addItem(any); apps.addItem(.separator())
        let only = NSMenuItem(title: "Or only these:", action: nil, keyEquivalent: ""); only.isEnabled = false
        apps.addItem(only)
        var names = chosenApps
        for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular {
            if let n = a.localizedName, n != "Wilco", !names.contains(n) { names.append(n) }
        }
        for n in names.sorted(by: { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }) {
            let it = NSMenuItem(title: n, action: #selector(toggleApp(_:)), keyEquivalent: ""); it.target = self
            it.state = chosenApps.contains(n) ? .on : .off
            it.isEnabled = !anyApp
            apps.addItem(it)
        }
        apps.addItem(.separator())
        let other = NSMenuItem(title: "Another app…", action: #selector(pickApp), keyEquivalent: ""); other.target = self
        apps.addItem(other)
        appsItem.submenu = apps
        menu.addItem(appsItem)

        // The voice it answers in.
        let voiceItem = NSMenuItem(title: "Voice", action: nil, keyEquivalent: "")
        let vm = NSMenu()
        let sys = NSMenuItem(title: "The Mac's spoken-content voice", action: #selector(pickVoice(_:)), keyEquivalent: ""); sys.target = self
        sys.state = voice == nil ? .on : .off; sys.representedObject = nil
        vm.addItem(sys)
        let good = goodVoices()
        for v in good {
            let it = NSMenuItem(title: v, action: #selector(pickVoice(_:)), keyEquivalent: ""); it.target = self
            it.representedObject = v; it.state = voice == v ? .on : .off
            vm.addItem(it)
        }
        let silent = NSMenuItem(title: "Don't speak", action: #selector(pickVoice(_:)), keyEquivalent: ""); silent.target = self
        silent.representedObject = "-"; silent.state = voice == "-" ? .on : .off
        vm.addItem(silent)
        vm.addItem(.separator())
        let more = NSMenuItem(title: good.isEmpty ? "Get a natural voice (free)…" : "Get more voices…", action: #selector(getVoices), keyEquivalent: ""); more.target = self
        vm.addItem(more)
        voiceItem.submenu = vm
        menu.addItem(voiceItem)

        let modelItem = NSMenuItem(title: "Claude model", action: nil, keyEquivalent: "")
        let mm = NSMenu()
        for (m, label) in [("sonnet", "Sonnet (fastest in our tests)"), ("haiku", "Haiku"), ("opus", "Opus")] {
            let it = NSMenuItem(title: label, action: #selector(pickModel(_:)), keyEquivalent: ""); it.target = self
            it.representedObject = m; it.state = model == m ? .on : .off
            mm.addItem(it)
        }
        modelItem.submenu = mm
        menu.addItem(modelItem)

        menu.addItem(.separator())
        let login = NSMenuItem(title: "Open at login", action: #selector(toggleLogin), keyEquivalent: ""); login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        login.isEnabled = Bundle.main.bundleIdentifier != nil
        menu.addItem(login)
        add(menu, "Settings…", #selector(showSettings), key: ",")
        add(menu, "Check setup…", #selector(welcome))
        add(menu, "Show what it heard (log)", #selector(openLog))
        menu.addItem(.separator())
        add(menu, "Quit Wilco", #selector(quit), key: "q")
    }
    @discardableResult func add(_ m: NSMenu, _ t: String, _ a: Selector, key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: t, action: a, keyEquivalent: key); it.target = self; m.addItem(it); return it
    }

    // ---- setup: what is missing, in plain words
    struct Need { let what: String; let fix: String; let act: () -> Void }
    func missing() -> [Need] {
        var out: [Need] = []
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            out.append(Need(what: "Microphone", fix: "so Wilco can hear you") {
                if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                    AVCaptureDevice.requestAccess(for: .audio) { _ in }
                } else { self.openSettings("Privacy_Microphone") }
            })
        }
        if !AXIsProcessTrusted() {
            out.append(Need(what: "Accessibility", fix: "so Wilco can press buttons and type in the apps you choose") {
                _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                self.openSettings("Privacy_Accessibility")
            })
        }
        if !CGPreflightScreenCaptureAccess() {
            out.append(Need(what: "Screen Recording", fix: "so Wilco can see the windows of the apps you choose (and nothing else)") {
                _ = CGRequestScreenCaptureAccess()
                self.openSettings("Privacy_ScreenCapture")
            })
        }
        if larynxPath() == nil {
            out.append(Need(what: "Larynx", fix: "free, turns your speech into words on this Mac") {
                NSWorkspace.shared.open(URL(string: "https://github.com/StopBanning/larynx/releases/latest")!)
            })
        }
        if claudePath() == nil {
            out.append(Need(what: "Claude Code", fix: "does the work; signs in with your Claude account") {
                NSWorkspace.shared.open(URL(string: "https://docs.claude.com/en/docs/claude-code/setup")!)
            })
        }
        if !pythonReady() {
            out.append(Need(what: "Apple's command line tools", fix: "Wilco's listening runs on them") {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select"); p.arguments = ["--install"]; try? p.run()
            })
        }
        return out
    }
    func openSettings(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane)!)
    }

    @objc func welcome() {
        NSApp.activate(ignoringOtherApps: true)
        let needs = missing()
        let a = NSAlert()
        a.icon = NSApp.applicationIconImage
        if needs.isEmpty && (anyApp || !chosenApps.isEmpty) {
            a.messageText = "Wilco is ready"
            a.informativeText = (anyApp ? "It may use any app except terminals and password managers" : "It may use: " + chosenApps.joined(separator: ", ")) + ".\n\nChoose Start listening in the menu bar, then just talk. When you pause, what you said is sent. Say \u{201C}stop\u{201D} at any time. Anything that spends, sends or deletes waits for your yes."
            a.addButton(withTitle: run == nil ? "Start listening" : "OK"); a.addButton(withTitle: "Close")
            if a.runModal() == .alertFirstButtonReturn && run == nil { start() }
            return
        }
        if let n = needs.first {
            a.messageText = needs.count == 1 ? "One thing before Wilco can work" : "\(needs.count) things before Wilco can work"
            a.informativeText = needs.map { "\u{2022} \($0.what): \($0.fix)" }.joined(separator: "\n")
                + "\n\nNext: \(n.what). Come back to this from the menu bar (Check setup…) after each one."
            a.addButton(withTitle: "Set up \(n.what)"); a.addButton(withTitle: "Later")
            if a.runModal() == .alertFirstButtonReturn { n.act() }
            return
        }
        a.messageText = "Which apps may Wilco use?"
        a.informativeText = "Wilco only touches the apps you choose, under \u{201C}Apps Wilco may use\u{201D} in its menu. Pick one or two to start, for example your web browser."
        a.addButton(withTitle: "OK")
        a.runModal()
        item.button?.performClick(nil)
    }

    // ---- choices
    var settingsWindow: NSWindow?
    @objc func showSettings() {
        if settingsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(voices: goodVoices()) { [weak self] in
                self?.settingsChanged()
            }))
            w.title = "Wilco Settings"; w.styleMask = [.titled, .closable]; w.isReleasedWhenClosed = false
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.center(); settingsWindow?.makeKeyAndOrderFront(nil)
    }
    var pendingRestart: DispatchWorkItem?
    func settingsChanged() {          // a burst of changes restarts listening once
        pendingRestart?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.restartIfRunning() }
        pendingRestart = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
    }
    @objc func toggleAny() { anyApp.toggle(); restartIfRunning() }
    @objc func toggleApp(_ s: NSMenuItem) {
        var a = chosenApps
        if let i = a.firstIndex(of: s.title) { a.remove(at: i) } else { a.append(s.title) }
        chosenApps = a
        restartIfRunning()
    }
    @objc func pickApp() {
        NSApp.activate(ignoringOtherApps: true)
        let p = NSOpenPanel(); p.directoryURL = URL(fileURLWithPath: "/Applications"); p.allowedContentTypes = [.application]
        p.message = "Choose an app Wilco may use"
        guard p.runModal() == .OK, let url = p.url else { return }
        let name = (Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        if !chosenApps.contains(name) { chosenApps = chosenApps + [name]; restartIfRunning() }
    }
    @objc func pickVoice(_ s: NSMenuItem) {
        voice = s.representedObject as? String
        if let v = voice, v != "-" { say("Hello. This is how I sound.", v) }
        restartIfRunning()
    }
    func say(_ text: String, _ v: String) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/say"); p.arguments = ["-v", v, text]; try? p.run()
    }
    @objc func getVoices() {
        let a = NSAlert()
        a.messageText = "Get a natural voice, free"
        a.informativeText = "In System Settings: Accessibility > Spoken Content > System voice > Manage Voices. Pick an English voice marked Premium (for example Zoe, Ava or Evan) and download it. Then choose it here under Voice."
        a.addButton(withTitle: "Open System Settings"); a.addButton(withTitle: "Close")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent")!)
        }
    }
    @objc func pickModel(_ s: NSMenuItem) { model = s.representedObject as? String ?? "sonnet"; restartIfRunning() }
    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            let a = NSAlert(); a.messageText = "Could not change that"; a.informativeText = error.localizedDescription; a.runModal()
        }
    }
    @objc func openLog() {
        let f = home + "/wilco.log"
        if !fm.fileExists(atPath: f) { fm.createFile(atPath: f, contents: nil) }
        NSWorkspace.shared.open(URL(fileURLWithPath: f))
    }

    // ---- listening
    @objc func start() {
        guard run == nil else { return }
        let needs = missing()
        if !needs.isEmpty || (!anyApp && chosenApps.isEmpty) { welcome(); return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [helpers + "/talk.sh"] + (anyApp ? [] : chosenApps)
        var env = ProcessInfo.processInfo.environment
        let extra = [claudePath().map { ($0 as NSString).deletingLastPathComponent }, "/opt/homebrew/bin", "/usr/local/bin"].compactMap { $0 }
        env["PATH"] = (extra + [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]).joined(separator: ":")
        env["VD_LISTEN"] = "1"; env["VD_LISTEN_NOW"] = "1"; env["VD_HOME"] = home; env["VD_ID"] = overlayId
        env["VD_MODEL"] = model
        if let v = voice { if v == "-" { env["VD_SPEAK"] = "0" } else { env["VD_VOICE"] = v } }
        for (k, e) in settingEnv { if let v = defaults.string(forKey: k), !v.isEmpty { env[e] = v } }
        for (k, e) in settingFlags where defaults.object(forKey: k) as? Bool == false { env[e] = "0" }
        if anyApp { env["VD_ANY"] = "1" }
        env.removeValue(forKey: "CLAUDECODE")
        let pipe = Pipe(); p.standardInput = pipe
        let logURL = URL(fileURLWithPath: home + "/wilco.log")
        if !fm.fileExists(atPath: logURL.path) { fm.createFile(atPath: logURL.path, contents: nil) }
        if let fh = try? FileHandle(forWritingTo: logURL) {
            fh.seekToEndOfFile()
            fh.write("\n--- \(Date()) start: \(anyApp ? "any app" : chosenApps.joined(separator: ", ")) (\(model))\n".data(using: .utf8)!)
            p.standardOutput = fh; p.standardError = fh
        }
        p.environment = env
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.run = nil; self.input = nil
                self.setStatus("Off")
                if self.restartWhenDone { self.restartWhenDone = false; self.start() }
            }
        }
        do { try p.run() } catch {
            let a = NSAlert(); a.messageText = "Wilco could not start"; a.informativeText = error.localizedDescription; a.runModal(); return
        }
        run = p; input = pipe.fileHandleForWriting
        setStatus("Starting…")
    }
    /// Enter, as in the terminal: listening on or off, or wake it from sleep.
    @objc func toggle() { input?.write("\n".data(using: .utf8)!) }
    @objc func stop() {
        guard let p = run else { return }
        try? input?.close()                       // hear.py ends cleanly when its input ends
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if p.isRunning { p.terminate() } }
    }
    func restartIfRunning() {
        guard run != nil else { return }
        restartWhenDone = true
        stop()
    }
    @objc func quit() {
        if let p = run {
            run = nil
            try? input?.close()
            let deadline = Date().addingTimeInterval(3)
            while p.isRunning && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
            if p.isRunning { p.terminate() }
        }
        NSApp.terminate(nil)
    }
    func applicationWillTerminate(_ n: Notification) {
        if let p = run, p.isRunning { try? input?.close(); p.terminate() }
    }
}

if CommandLine.arguments.contains("--check") {
    // Wilco --check: what is missing, in words, and nothing on screen (for tests and for help by email).
    print("helpers: \(helpers)")
    print("home: \(home)")
    print("claude: \(claudePath() ?? "missing")")
    print("larynx: \(larynxPath() ?? "missing")")
    print("python: \(pythonReady() ? "ready" : "missing")")
    print("microphone: \(["not asked", "restricted", "denied", "allowed"][AVCaptureDevice.authorizationStatus(for: .audio).rawValue])")
    print("accessibility: \(AXIsProcessTrusted() ? "allowed" : "not allowed")")
    print("screen recording: \(CGPreflightScreenCaptureAccess() ? "allowed" : "not allowed")")
    print("apps: \(chosenApps.joined(separator: ", "))")
    print("good voices: \(goodVoices().joined(separator: ", "))")
    exit(0)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = Wilco()
app.delegate = delegate
app.run()
