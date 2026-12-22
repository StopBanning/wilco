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
import ScreenCaptureKit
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
/// macOS 26 and later turn speech into words on the Mac itself (ears --serve), so Larynx is only needed before that.
var builtInSpeech: Bool { if #available(macOS 26, *) { return true } else { return false } }
/// Signed in to Claude Code? Only the loggedIn field of `claude auth status` is read; nothing else is kept.
func claudeSignedIn() -> Bool {
    guard let c = claudePath() else { return false }
    let p = Process(); p.executableURL = URL(fileURLWithPath: c); p.arguments = ["auth", "status", "--json"]
    let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
    var env = ProcessInfo.processInfo.environment; env.removeValue(forKey: "CLAUDECODE"); p.environment = env
    do { try p.run() } catch { return false }
    let d = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])?["loggedIn"] as? Bool ?? false
}
var translocated: Bool { Bundle.main.bundlePath.contains("/AppTranslocation/") }
/// /usr/bin/python3 is only a stand-in until Apple's command line tools are installed.
func pythonReady() -> Bool {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select"); p.arguments = ["-p"]
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0 && fm.isExecutableFile(atPath: "/usr/bin/python3")
}

// ---------------------------------------------------------------- permissions
let defaults = UserDefaults.standard
func openPrivacyPane(_ pane: String) {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane)!)
}
/// Is macOS showing its own permission box right now ("Wilco would like to…", owned by universalAccessAuthWarn)?
func macOSAskingNow() -> Bool {
    let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return l.contains { ($0[kCGWindowOwnerName as String] as? String) == "universalAccessAuthWarn" }
}
/// Lets macOS's own box speak first: the list is opened only if no box shows (it was answered before, for example).
func openPaneUnlessAsking(_ pane: String, done: @escaping () -> Bool) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if !done() && !macOSAskingNow() { openPrivacyPane(pane) } }
}
/// How far macOS lets Wilco reach. Since macOS 27.3 a person can allow only some apps, and AXIsProcessTrusted() says yes to
/// that too: "every app?" is a question of its own there. Asked again each time, because the answer can change at any moment.
/// (vd.swift asks the same: each program is built from one file.)
enum Reach { case everyApp, someApps, nothing }
/// That question's two words, or nil before 27.3, where there is no such limit. Looked up by name while Wilco runs (Apple:
/// "Use the constant, not its value"), so Wilco still builds with tools that don't know them yet.
let everyAppQuestion: [String: Any]? = {
    func word(_ name: String) -> CFString? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)?.assumingMemoryBound(to: CFString?.self).pointee   // -2: RTLD_DEFAULT
    }
    guard let key = word("kAXTrustedCheckOptionTargetBundleIdentifier"),
          let every = word("kAXTrustedCheckTargetAllApplications") else { return nil }
    return [key as String: every]
}()
func reach() -> Reach {
    guard AXIsProcessTrusted() else { return .nothing }
    guard let question = everyAppQuestion else { return .everyApp }
    return AXIsProcessTrustedWithOptions(question as CFDictionary) ? .everyApp : .someApps
}
/// Allowed only some apps, and fine with it: setup then counts it as done.
var keepsSomeApps: Bool {
    get { defaults.bool(forKey: "keepsSomeApps") }
    set { defaults.set(newValue, forKey: "keepsSomeApps") }
}
/// The page in System Settings: a switch under "Accessibility", the same switch under a new name (27.0 to 27.2), or a list
/// where a person chooses between every app and only some (27.3 and later).
enum ControlPage: String {
    case accessibility = "Accessibility", deviceControl = "Device Control and Data Access", protection = "System & App Protection Override"
    static let here: ControlPage = {
        if everyAppQuestion != nil { return .protection }
        if #available(macOS 27, *) { return .deviceControl }
        return .accessibility
    }()
    /// What setup shows for it, and says aloud: what to press, in the words on the screen. On 27.3 macOS may or may not show
    /// its own box first, so the steps are right either way, and they show only when it is its turn (`now`): the window
    /// doesn't scroll, and its own buttons have to stay on a small screen. `other` is a second choice, where there is one.
    func words(_ reach: Reach, now: Bool) -> (why: String, button: String, spoken: String, other: String?) {
        guard self == .protection else {
            return ("So Wilco can press buttons and type for you. In the box that appears, choose Open System Settings, then turn on the switch next to Wilco.",
                    "Allow", "Next, \(rawValue). In the box that appears, choose Open System Settings. Then turn on the switch next to Wilco.", nil)
        }
        if reach == .everyApp { return ("So Wilco can press buttons and type for you.", "Allow", "", nil) }
        if reach == .someApps {
            // Then macOS also drops the keys and clicks Wilco sends, even in those apps (seen by others on 27.3, not by us yet).
            let less = CGPreflightPostEventAccess() ? "" : ", and macOS blocks its keys and clicks even there"
            if keepsSomeApps { return ("Wilco works only in the apps you chose in System Settings\(less).", "Allow every app", "", "Allow every app") }
            return ("""
                Wilco now works only in the apps you chose\(less).
                To let it work everywhere:
                1. Press \u{24D8} next to Wilco in the list.
                2. Turn on Control Your Entire Mac and All Apps.
                If you don't see that, remove Wilco with \u{2212}, add it again with +, and choose Override System Protections.
                """, "Allow every app",
                "Wilco now works only in the apps you chose\(less). To let it work everywhere, press the i button next to Wilco, and turn on Control Your Entire Mac and All Apps. If only these apps is what you want, go back to Wilco and choose Keep only these apps.",
                "Keep only these apps")
        }
        return (now ? """
            So Wilco can press buttons and type for you.
            1. If a box appears, choose Open System Settings.
            2. In the list, press + and pick Wilco.
            3. Choose Override System Protections, not Choose Apps.
            4. Press OK on each warning. macOS shows them for every app that gets this permission.
            5. Choose Allow System & App Protection Override, and enter your password.
            """ : "So Wilco can press buttons and type for you. This one takes a few steps. They show here when it opens.", "Allow",
            "Next, System and App Protection Override. If a box appears, choose Open System Settings. In the list, press plus, and pick Wilco. Then choose Override System Protections, not Choose Apps. Press OK on each warning, choose Allow, and enter your password.", nil)
    }
}
func askAccessibility() {
    var ask: [String: Any] = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
    ask.merge(everyAppQuestion ?? [:]) { $1 }          // 27.3 and later: for every app, not only some
    _ = AXIsProcessTrustedWithOptions(ask as CFDictionary)
    openPaneUnlessAsking("Privacy_Accessibility") { reach() == .everyApp }
}
/// Screen Recording, asked the way that works on macOS 26 and later. CGRequestScreenCaptureAccess alone shows no box and
/// never puts the app in the list there; a ScreenCaptureKit request makes macOS show its own box, whose "Open System
/// Settings" lands on the list with Wilco in it (measured 18 Dec 2026, macOS 27.2.1, with two test apps).
func askScreenRecording() {
    _ = CGRequestScreenCaptureAccess()
    SCShareableContent.getWithCompletionHandler { _, _ in }
    openPaneUnlessAsking("Privacy_ScreenCapture") { CGPreflightScreenCaptureAccess() }
}
/// macOS ties a permission to how the app is signed. A build signed differently from the last (every unsigned build,
/// or the move to Wilco's own key) leaves entries that look switched on in System Settings but no longer count, and
/// they can't be turned on for the new build. So once per new build, before anything asks, Wilco clears its own
/// entries that don't count (tccutil reset, for Wilco only). Permissions that work are left alone, and it never runs
/// again for the same build, so a switch the person just turned on is never undone.
func clearStalePermissions() {
    guard let bid = Bundle.main.bundleIdentifier, let exe = Bundle.main.executablePath,
          let a = try? fm.attributesOfItem(atPath: exe) else { return }
    let stamp = "\(Int((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0))-\(a[.size] ?? 0)"
    guard defaults.string(forKey: "permStamp") != stamp else { return }
    defaults.set(stamp, forKey: "permStamp")
    var services: [String] = []
    // 27.3 keeps the apps a person chose in a list of their own. Whoever chose only some keeps them.
    if reach() == .nothing { services += everyAppQuestion == nil ? ["Accessibility"] : ["Accessibility", "AccessibilityPerTarget"] }
    if !CGPreflightScreenCaptureAccess() { services.append("ScreenCapture") }
    for svc in services {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil"); p.arguments = ["reset", svc, bid]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
    }
}
/// Setup reads each step aloud as it comes up, in Wilco's voice, unless turned off.
var speakSetup: Bool {
    get { defaults.object(forKey: "speakSetup") as? Bool ?? true }
    set { defaults.set(newValue, forKey: "speakSetup") }
}
var setupSpeech: Process?
func speakAloud(_ text: String) {
    if speakSetup { sayAloud(text) }
}
func sayAloud(_ text: String) {
    setupSpeech?.terminate()
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    p.arguments = (defaults.string(forKey: "voice").flatMap { $0.isEmpty ? nil : ["-v", $0] } ?? []) + [text]
    try? p.run(); setupSpeech = p
}

// ---------------------------------------------------------------- settings
/// Off until somebody turns it on: a microphone never opens by itself unless a person chose that.
var listensWhenOpened: Bool {
    get { defaults.bool(forKey: "listenOnOpening") }
    set { defaults.set(newValue, forKey: "listenOnOpening") }
}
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
    ("patience", "VD_PATIENCE"), ("pause", "VD_PAUSE"), ("sleepMin", "VD_SLEEP_MIN"), ("closeMin", "VD_CLOSE_MIN"),
    ("minLevel", "VD_MIN_LEVEL"),
    ("yes", "VD_YES"), ("confirmS", "VD_CONFIRM_S"),
]
let settingFlags: [(key: String, env: String)] = [("glow", "VD_GLOW"), ("sounds", "VD_SOUNDS")]   // on unless turned off

// ---------------------------------------------------------------- the first-run window
/// One window, every step on it, each turning green by itself (checked every second), so nobody has to come back to a
/// menu after each one. Steps that download (Apple's tools, Claude Code) come first so they run while the rest is done.
final class Setup: ObservableObject {
    struct Step: Identifiable { let id: String; let title: String; let why: String; let button: String; var done: Bool; var busy = false; var other: String? = nil }
    @Published var steps: [Step] = []
    var timer: Timer?
    var signedIn = false, lastSignInCheck = Date.distantPast
    var installing = false
    var allDone: Bool { steps.allSatisfy(\.done) }
    /// What setup says aloud as each step comes up: what to press, in the words on the screen.
    static let spoken: [String: String] = [
        "move": "First, Wilco needs to be in your Applications folder. Choose Move it.",
        "mic": "Wilco needs your microphone. In the box that appears, choose Allow.",
        "screen": "Last one: Screen Recording. In the box that appears, choose Open System Settings, and turn on the switch next to Wilco. Then choose Quit and Reopen. Setup carries on by itself.",
        "signin": "Now sign in to Claude. Your browser opens. Sign in there, then come back.",
        "larynx": "Wilco needs Larynx to hear you on this Mac. Its download page is opening.",
    ]
    /// "Set up everything": macOS asks for each permission on its own, so the walk opens the next one by itself as soon
    /// as the one before turns green. It survives Screen Recording's "Quit & Reopen" (kept in the settings).
    @Published var walking = defaults.bool(forKey: "setupWalking")
    var waitingOn: String?
    var opened: String?          // the step that was opened last, by the walk or with its own button
    var lastReach: Reach?
    var onAllDone: (() -> Void)?
    init() { refresh(); timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() } }
    func setUpEverything() {
        walking = true; defaults.set(true, forKey: "setupWalking"); waitingOn = nil
        // The two downloads start together and run while the permissions are done.
        for id in ["tools", "claude"] where steps.first(where: { $0.id == id })?.done == false { act(id) }
        advance()
    }
    func advance() {
        guard walking else { return }
        if allDone {
            walking = false; defaults.set(false, forKey: "setupWalking"); waitingOn = nil
            speakAloud("All set. Wilco is listening now. Just talk, then pause.")
            onAllDone?(); return
        }
        if let w = waitingOn, steps.first(where: { $0.id == w })?.done == false { return }   // still on this one
        // Next: a permission, then the sign-in once Claude Code is there. Downloads are already running.
        let order = ["move", "mic", "ax", "screen", "signin", "larynx"]
        guard let next = order.first(where: { id in
            guard let st = steps.first(where: { $0.id == id }), !st.done else { return false }
            return id != "signin" || claudePath() != nil
        }) else { waitingOn = nil; return }
        waitingOn = next; opened = next
        if let line = next == "ax" ? ControlPage.here.words(reach(), now: true).spoken : Setup.spoken[next], !line.isEmpty { speakAloud(line) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.walking, self.waitingOn == next else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.act(next)
        }
    }
    func refresh() {
        if !signedIn, Date().timeIntervalSince(lastSignInCheck) > 3 { lastSignInCheck = Date(); signedIn = claudeSignedIn() }
        var s: [Step] = []
        if translocated {
            s.append(Step(id: "move", title: "Move Wilco to Applications", why: "macOS runs apps opened from Downloads in a locked copy, which forgets its permissions.", button: "Move it", done: false))
        }
        s.append(Step(id: "tools", title: "Apple's command line tools", why: "Free from Apple; Wilco's listening runs on them. The download takes a few minutes, so it goes first.", button: "Install", done: pythonReady()))
        s.append(Step(id: "claude", title: "Claude Code", why: "The free app from Anthropic that does the work. Your Claude plan pays for it, not Wilco.", button: installing ? "Installing…" : "Install", done: claudePath() != nil, busy: installing))
        s.append(Step(id: "signin", title: "Sign in to Claude", why: "Opens your browser to sign in with your own Claude account. Wilco never sees your password.", button: "Sign in", done: claudePath() != nil && signedIn))
        if !builtInSpeech {
            s.append(Step(id: "larynx", title: "Larynx", why: "Free; turns your speech into words on this Mac (macOS 26 has this built in).", button: "Get Larynx", done: larynxPath() != nil))
        }
        s.append(Step(id: "mic", title: "Microphone", why: "So Wilco can hear you. What you say is turned into words on this Mac.", button: "Allow", done: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized))
        let far = reach(), words = ControlPage.here.words(far, now: opened == "ax")
        s.append(Step(id: "ax", title: ControlPage.here.rawValue, why: words.why, button: words.button,
                      done: far == .everyApp || (far == .someApps && keepsSomeApps), other: words.other))
        s.append(Step(id: "screen", title: "Screen Recording", why: "So Wilco can see the window it is working in, and nothing else. In the box that appears, choose Open System Settings and turn on the switch next to Wilco. Then choose Quit & Reopen: setup carries on by itself.", button: "Allow", done: CGPreflightScreenCaptureAccess()))
        steps = s
        // They chose only some apps while setup waited for this: say what that means, once. Nothing else happens by itself,
        // because they are still in System Settings.
        if walking, waitingOn == "ax", far == .someApps, lastReach == .nothing, !keepsSomeApps { speakAloud(words.spoken) }
        lastReach = far
        advance()
    }
    /// The second button of that step: only these apps are fine, or after all every app.
    func keepSomeApps(_ yes: Bool) {
        keepsSomeApps = yes
        if !yes { act("ax") }
        refresh()
    }
    /// The line at the bottom of the window.
    var foot: String {
        if allDone {
            return "All set. Wilco may use \(reach() == .someApps ? "the apps you chose in System Settings" : "any app") except terminals and password managers, and asks before it buys, sends or deletes."
        }
        guard walking else { return "One button does it all: each step opens by itself, one after another. Or press a step's own button." }
        return "Each step opens by itself when the one before is done. " + (everyAppQuestion == nil ? "Turn Wilco on in each list that opens." : "Each one says what to press.")
    }
    func act(_ id: String) {
        opened = id
        switch id {
        case "move": moveToApplications()
        case "tools":
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select"); p.arguments = ["--install"]; try? p.run()
        case "claude":
            // Anthropic's own installer (https://claude.ai/install.sh), run as the person, into ~/.local/bin.
            installing = true; refresh()
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-c", "curl -fsSL https://claude.ai/install.sh | bash"]
            let log = home + "/install-claude.log"; fm.createFile(atPath: log, contents: nil)
            if let fh = FileHandle(forWritingAtPath: log) { p.standardOutput = fh; p.standardError = fh }
            p.terminationHandler = { [weak self] q in DispatchQueue.main.async {
                self?.installing = false; self?.refresh()
                if q.terminationStatus != 0 {
                    let a = NSAlert(); a.messageText = "Claude Code did not install"
                    a.informativeText = "Check your internet connection and try again. Details are in \(log)."; a.runModal()
                }
            } }
            do { try p.run() } catch { installing = false }
        case "signin":
            // Claude's own sign-in, in Terminal so its browser step and messages show. Wilco reads only "signed in: yes or no".
            let cmd = home + "/sign-in-to-claude.command"
            try? "#!/bin/zsh\nclear\necho 'Signing in to Claude. Your browser will open: sign in there, then come back to Wilco.'\n\"\(claudePath() ?? "claude")\" auth login\necho\necho 'Done. You can close this window.'\n".write(toFile: cmd, atomically: true, encoding: .utf8)
            chmod(cmd, 0o755)
            NSWorkspace.shared.open(URL(fileURLWithPath: cmd))
            lastSignInCheck = .distantPast
        case "larynx": NSWorkspace.shared.open(URL(string: "https://github.com/StopBanning/larynx#install")!)
        case "mic":
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { AVCaptureDevice.requestAccess(for: .audio) { _ in } }
            else { openPane("Privacy_Microphone") }
        case "ax": askAccessibility()
        case "screen": askScreenRecording()
        default: break
        }
    }
    func openPane(_ pane: String) { openPrivacyPane(pane) }
    func moveToApplications() {
        let dest = "/Applications/Wilco.app"
        do {
            if fm.fileExists(atPath: dest) { try fm.trashItem(at: URL(fileURLWithPath: dest), resultingItemURL: nil) }
            try fm.copyItem(atPath: Bundle.main.bundlePath, toPath: dest)
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-n", dest]; try p.run()
            NSApp.terminate(nil)
        } catch {
            let a = NSAlert(); a.messageText = "Drag Wilco into Applications"
            a.informativeText = "Wilco could not move itself (\(error.localizedDescription)). In Finder, drag Wilco into the Applications folder, then open it from there."
            a.runModal()
        }
    }
}

struct SetupView: View {
    @ObservedObject var setup: Setup
    let start: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Set up Wilco").font(.title2.bold())
                    Text("A few minutes, once. Each step turns green by itself.").foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Read steps aloud", isOn: Binding(get: { speakSetup }, set: { speakSetup = $0; if !$0 { setupSpeech?.terminate() } }))
                    .toggleStyle(.switch).controlSize(.small).font(.callout)
            }
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "hand.raised").foregroundStyle(.secondary).padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Can't use a mouse or trackpad yet? macOS asks for a few clicks here, before Wilco can help. Someone can click them for you, or Apple's Voice Control can: say \"Click\" and the button's name.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button("Open Voice Control") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?VoiceControl")!)
                    }.buttonStyle(.link).font(.callout)
                }
            }
            .padding(10).background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            ForEach(Array(setup.steps.enumerated()), id: \.element.id) { i, st in
                HStack(alignment: .top, spacing: 12) {
                    ZStack {
                        Circle().fill(st.done ? Color.green : Color.secondary.opacity(0.18)).frame(width: 26, height: 26)
                        if st.done { Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(.white) }
                        else { Text("\(i + 1)").font(.system(size: 13, weight: .semibold)) }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(st.title).font(.headline)
                        Text(st.why).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if st.done { Text("Done").foregroundStyle(.green).font(.callout.weight(.semibold)).padding(.top, 3) }
                    else if st.busy { ProgressView().controlSize(.small).padding(.top, 3) }
                    else { Button(st.button) { setup.act(st.id) }.controlSize(.large) }
                }
                .accessibilityElement(children: .combine)
                // On its own line, and not part of the row above, so that a voice can name it ("Click Keep only these apps").
                if let other = st.other { Button(other) { setup.keepSomeApps(!keepsSomeApps) }.padding(.leading, 38) }
            }
            Divider()
            HStack {
                Text(setup.foot)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if setup.allDone {
                    Button("Start Wilco") { start() }.keyboardShortcut(.defaultAction).controlSize(.large)
                } else {
                    Button(setup.walking ? "Setting up…" : "Set up everything") { setup.setUpEverything() }
                        .keyboardShortcut(.defaultAction).controlSize(.large).disabled(setup.walking)
                }
            }
        }
        .padding(22)
        .frame(width: 560)
    }
}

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
    @AppStorage("closeMin") var closeMin = "0"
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
                Picker("Microphone while asleep", selection: $closeMin) {
                    Text("Stays on, to hear its name").tag("0")
                    Text("Turns off after 20 minutes").tag("20")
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
                       patience, pause, sleepMin, closeMin, minLevel, yes, confirmS]) { _, _ in changed() }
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

// ---------------------------------------------------------------- the program that listens
/// Runs Wilco's own program (talk.sh, which becomes hear.py) and keeps it running. When it ends without being asked to,
/// someone who can't use their hands can't start it again, so it starts again by itself: at once, then a little later
/// each time it ends soon. What it had started is ended first. (Measured 22 Dec: with that program gone, Claude went on for
/// ten seconds and four more clicks, and nobody was there to hear "stop".)
final class Runner {
    /// The process, ready to run. `back` is nil when a person starts it. Else it is how Wilco was when it ended by itself:
    /// "listening", "quiet" (the same, but it ended soon more than twice: no more words about it yet), "asleep", "paused".
    var make: (_ back: String?) -> Process = { _ in Process() }
    var tell: (String) -> Void = { _ in }         // its status, for the menu
    var state: () -> String = { "" }              // the status the menu shows: the pill's news change it too
    var keepsEnding: () -> Void = {}              // four times in a row, each time soon after a start
    var stopFile = ""                             // the screen tool looks for it between two steps
    var waits: [Double] = [1, 5, 15, 60, 300]
    var settled: Double = 120                     // it ran this long: earlier ends no longer count

    private(set) var process: Process?
    private var input: FileHandle?, asked = false, changed = false
    private var again: DispatchWorkItem?, soon = 0, startedAt = Date(), was = "listening"
    var running: Bool { process != nil }
    var waiting: Bool { again != nil }

    /// Nil, or why it could not start.
    @discardableResult func start(_ back: String? = nil) -> Error? {
        guard process == nil else { return nil }
        again?.cancel(); again = nil
        if back == nil { soon = 0; was = "listening" }
        let p = make(back), pipe = Pipe(), stop = stopFile
        p.standardInput = pipe
        p.terminationHandler = { [weak self] p in
            let meant = p.terminationReason == .exit && p.terminationStatus == 0     // "goodbye", or its input was closed
            if !meant { Runner.endRest(of: p.processIdentifier, stopFile: stop) }
            DispatchQueue.main.async { self?.ended(p, meant) }
        }
        do { try p.run() } catch {
            if back != nil { soon += 1; startLater() }
            return error
        }
        process = p; input = pipe.fileHandleForWriting; asked = false; changed = false; startedAt = Date()
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)       // writing to it as it ends must not end the app
        tell("Starting\u{2026}")
        return nil
    }
    /// Enter, as in the terminal: listening on or off, or wake it from sleep.
    func enter() { try? input?.write(contentsOf: Data("\n".utf8)) }
    func stop() {
        changed = false; again?.cancel(); again = nil
        if process == nil { tell("Off") } else { close() }
    }
    /// A setting changed. Waiting to start again by itself, it will use it anyway.
    func restart() {
        guard process != nil else { return }
        close(); changed = true
    }
    /// The app is closing: at most three seconds.
    func quit(wait: Bool = true) {
        again?.cancel(); again = nil
        guard let p = process else { return }
        process = nil
        try? input?.close()
        let deadline = Date().addingTimeInterval(wait ? 3 : 0)
        while p.isRunning && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        if p.isRunning { killpg(p.processIdentifier, SIGTERM) }                      // with all it had started
    }

    private func close() {
        guard let p = process else { return }
        asked = true
        try? input?.close()                       // hear.py ends cleanly when its input ends
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if p.isRunning { p.terminate() } }
    }
    private func ended(_ p: Process, _ meant: Bool) {
        guard process === p else { return }       // the app is closing
        let last = state().lowercased(), wanted = asked, new = changed
        process = nil; input = nil; asked = false; changed = false
        tell("Off")
        if new { start(); return }
        if wanted || meant { return }
        soon = Date().timeIntervalSince(startedAt) < settled ? soon + 1 : 1
        // How it was. Had it not got that far, it is still what it was before.
        if last.hasPrefix("asleep") { was = "asleep" } else if last == "not listening" { was = "paused" } else if !last.hasPrefix("starting") { was = "listening" }
        if soon == 4 && was == "listening" { keepsEnding() }
        startLater()
    }
    private func startLater() {
        let back = was == "listening" && soon > 2 ? "quiet" : was
        let w = DispatchWorkItem { [weak self] in self?.again = nil; self?.start(back) }
        again = w
        tell("Starting again\u{2026}")
        DispatchQueue.main.asyncAfter(deadline: .now() + waits[min(max(soon, 1), waits.count) - 1], execute: w)
    }
    /// Ends what is left of its group: "stop" first, so that the screen tool ends between two steps, with no key or button
    /// left down. By the number of the program itself: were it ever not the head of a group, nothing is ended.
    private static func endRest(of group: pid_t, stopFile: String) {
        guard group > 1, killpg(group, 0) == 0 else { return }
        if !stopFile.isEmpty { FileManager.default.createFile(atPath: stopFile, contents: nil) }
        usleep(400_000)
        for (signal, tries) in [(SIGTERM, 25), (SIGKILL, 100)] {
            killpg(group, signal)
            for _ in 0..<tries where killpg(group, 0) == 0 { usleep(20_000) }
        }
        if !stopFile.isEmpty { try? FileManager.default.removeItem(atPath: stopFile) }
    }
}

/// "Start listening when Wilco opens": after a restart nobody has to click anything. When something is missing, the setup
/// window shows it as ever, and this looks again until it is there. (A check that failed for a moment at login would else
/// leave somebody who can't use their hands in front of a window with nothing but green marks.)
final class Opener {
    var wanted: () -> Bool = { false }            // the setting, as it is now
    var alone: () -> Bool = { true }              // a second Wilco would answer the same voice
    var missing: () -> [String] = { [] }          // in plain words
    var start: () -> Bool = { true }
    var say: (String) -> Void = { _ in }          // only when it takes long: with everything in place it starts without a word
    /// Seconds. The copy that just moved itself to Applications is gone in a moment; to one that stays, this leaves it.
    var every = 5.0, slower = 30.0, slowAfter = 120.0, sayAfter = 20.0, leaveAfter = 15.0

    private var next: DispatchWorkItem?, opened = Date(), said = false

    /// Wilco opened, and this is missing.
    func begin(_ needs: [String]) { opened = Date(); look(needs) }
    /// A person started or stopped it, or closes Wilco: from here on it is theirs.
    func end() { next?.cancel(); next = nil }

    private func look(_ known: [String]? = nil) {
        next = nil
        let waited = Date().timeIntervalSince(opened), one = alone()
        guard wanted(), one || waited < leaveAfter else { return }
        let needs = known ?? missing()
        if needs.isEmpty && one && start() { return }
        if !needs.isEmpty && waited >= sayAfter && !said {
            said = true
            say("Wilco isn't listening yet. Still to do: " + needs.joined(separator: ", ") + ".")
        }
        let w = DispatchWorkItem { [weak self] in self?.look() }
        next = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (waited < slowAfter ? every : slower), execute: w)
    }
}

// ---------------------------------------------------------------- the app
final class Wilco: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let runner = Runner(), opener = Opener()
    var status = "Off"
    let overlayId = "wilco\(getpid())"

    func applicationDidFinishLaunching(_ n: Notification) {
        clearStalePermissions()
        item.button?.image = markIcon(filled: false)
        item.button?.toolTip = "Wilco"
        let menu = NSMenu(); menu.delegate = self; menu.autoenablesItems = false
        item.menu = menu
        runner.make = { [unowned self] in self.listener($0) }
        runner.tell = { [unowned self] in self.setStatus($0) }
        runner.state = { [unowned self] in self.status }
        runner.stopFile = NSTemporaryDirectory() + "vd-stop-" + overlayId
        runner.keepsEnding = { if voice != "-" { sayAloud("Wilco keeps stopping. I'll keep trying, and tell you when it's back.") } }
        // The pill's news, mirrored here: what state it is in, in words.
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("vd.overlay." + overlayId), object: nil, queue: .main) { [weak self] note in
            guard let self, let s = note.object as? String, let d = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else { return }
            if let st = d["status"] as? String, !st.isEmpty, d["level"] == nil { self.setStatus(st) }
        }
        let needs = missing()
        if translocated || !needs.isEmpty || !defaults.bool(forKey: "setUp") || defaults.bool(forKey: "setupWalking") {
            defaults.set(true, forKey: "setUp")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.welcome() }
        }
        opener.wanted = { listensWhenOpened && !translocated }      // that copy has to move to Applications first
        opener.alone = { NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").count < 2 }
        opener.missing = { [unowned self] in self.toListen(self.missing()) }
        opener.start = { [unowned self] in self.setupWindow?.close(); return self.runner.start() == nil }
        opener.say = { if voice != "-" { sayAloud($0) } }
        opener.begin(toListen(needs))
    }
    /// What it still needs before it can listen, in plain words.
    func toListen(_ needs: [Need]) -> [String] {
        needs.map(\.what) + (!anyApp && chosenApps.isEmpty ? ["choose the apps it may use, in its menu"] : [])
    }

    func setStatus(_ s: String) {
        status = s
        let on = runner.running && !s.lowercased().hasPrefix("asleep") && !s.hasPrefix("Not listening") && s != "Off"
        item.button?.image = markIcon(filled: on)
        item.button?.toolTip = "Wilco: " + s
    }

    // ---- the menu, built fresh each time it opens
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let head = NSMenuItem(title: "Wilco: " + status, action: nil, keyEquivalent: ""); head.isEnabled = false
        menu.addItem(head)
        menu.addItem(.separator())
        if runner.waiting {
            add(menu, "Start now", #selector(start))
            add(menu, "Don't start again", #selector(stop))
        } else if !runner.running {
            add(menu, "Start listening", #selector(start), key: "")
        } else {
            let asleepOrOff = status.lowercased().hasPrefix("asleep") || status.hasPrefix("Not listening")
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
        let listens = add(menu, "Start listening when Wilco opens", #selector(toggleListens))
        listens.state = listensWhenOpened ? .on : .off; listens.isEnabled = login.isEnabled
        add(menu, "Settings…", #selector(showSettings), key: ",")
        add(menu, "Setup…", #selector(welcome))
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
        if reach() == .nothing {       // with only some apps it listens, and says so when one is off limits
            out.append(Need(what: ControlPage.here.rawValue, fix: "so Wilco can press buttons and type in the apps you choose") { askAccessibility() })
        }
        if !CGPreflightScreenCaptureAccess() {
            out.append(Need(what: "Screen Recording", fix: "so Wilco can see the windows of the apps you choose (and nothing else)") { askScreenRecording() })
        }
        if !builtInSpeech && larynxPath() == nil {
            out.append(Need(what: "Larynx", fix: "free, turns your speech into words on this Mac") {
                NSWorkspace.shared.open(URL(string: "https://github.com/StopBanning/larynx/releases/latest")!)
            })
        }
        if claudePath() == nil {
            out.append(Need(what: "Claude Code", fix: "does the work; signs in with your Claude account") {
                NSWorkspace.shared.open(URL(string: "https://docs.claude.com/en/docs/claude-code/setup")!)
            })
        }
        if claudePath() != nil && !claudeSignedIn() {
            out.append(Need(what: "Sign in to Claude", fix: "with your own Claude account") { self.welcome() })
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

    var setupWindow: NSWindow?
    var setupModel: Setup?
    @objc func welcome() {
        if setupWindow == nil {
            let m = Setup(); setupModel = m
            m.onAllDone = { [weak self] in self?.setupWindow?.close(); self?.start() }
            let w = NSWindow(contentViewController: NSHostingController(rootView: SetupView(setup: m) { [weak self] in
                self?.setupWindow?.close(); self?.start()
            }))
            w.title = "Wilco"; w.styleMask = [.titled, .closable]; w.isReleasedWhenClosed = false
            setupWindow = w
        }
        setupModel?.refresh()
        NSApp.activate(ignoringOtherApps: true)
        setupWindow?.center(); setupWindow?.makeKeyAndOrderFront(nil)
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
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister(); return }
            try SMAppService.mainApp.register()
        } catch where SMAppService.mainApp.status != .requiresApproval {
            let a = NSAlert(); a.messageText = "Could not change that"; a.informativeText = error.localizedDescription; a.runModal(); return
        } catch {}
        guard SMAppService.mainApp.status == .requiresApproval else { return }
        let a = NSAlert(); a.messageText = "macOS doesn't let Wilco open at login"
        a.informativeText = "Somebody turned that off in System Settings. Turn on Wilco there, under General > Login Items."
        a.addButton(withTitle: "Open Login Items"); a.addButton(withTitle: "Not now")
        if a.runModal() == .alertFirstButtonReturn { SMAppService.openSystemSettingsLoginItems() }
    }
    /// For somebody who can't click: after a restart Wilco opens and listens. That takes both, so it turns on "Open at
    /// login" too. Nothing changes for the Wilco that runs now.
    @objc func toggleListens() {
        listensWhenOpened.toggle()
        if listensWhenOpened && SMAppService.mainApp.status != .enabled { toggleLogin() }
    }
    @objc func openLog() {
        let f = home + "/wilco.log"
        if !fm.fileExists(atPath: f) { fm.createFile(atPath: f, contents: nil) }
        NSWorkspace.shared.open(URL(fileURLWithPath: f))
    }

    // ---- listening
    @objc func start() {
        guard !runner.running else { return }
        let needs = missing()
        if !needs.isEmpty { welcome(); return }
        if !anyApp && chosenApps.isEmpty {
            let a = NSAlert(); a.messageText = "Choose an app first"
            a.informativeText = "Wilco is set to use only the apps you choose. Pick some under \u{201C}Apps Wilco may use\u{201D} in its menu, or turn on Any app."
            a.runModal(); item.button?.performClick(nil); return
        }
        opener.end()
        if let error = runner.start() {
            let a = NSAlert(); a.messageText = "Wilco could not start"; a.informativeText = error.localizedDescription; a.runModal()
        }
    }
    /// Its program, with the settings as they are now. No window from here: when it starts again by itself, nobody may be
    /// able to close one.
    func listener(_ back: String?) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [helpers + "/talk.sh"] + (anyApp ? [] : chosenApps)
        var env = ProcessInfo.processInfo.environment
        let extra = [claudePath().map { ($0 as NSString).deletingLastPathComponent }, "/opt/homebrew/bin", "/usr/local/bin"].compactMap { $0 }
        env["PATH"] = (extra + [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]).joined(separator: ":")
        env["VD_LISTEN"] = "1"; env["VD_LISTEN_NOW"] = back == "paused" ? "0" : "1"; env["VD_HOME"] = home; env["VD_ID"] = overlayId
        env["VD_CAME_BACK"] = back
        env["VD_MODEL"] = model
        if let v = voice { if v == "-" { env["VD_SPEAK"] = "0" } else { env["VD_VOICE"] = v } }
        for (k, e) in settingEnv { if let v = defaults.string(forKey: k), !v.isEmpty { env[e] = v } }
        for (k, e) in settingFlags where defaults.object(forKey: k) as? Bool == false { env[e] = "0" }
        if anyApp { env["VD_ANY"] = "1" }
        env.removeValue(forKey: "CLAUDECODE")
        let logURL = URL(fileURLWithPath: home + "/wilco.log")
        if !fm.fileExists(atPath: logURL.path) { fm.createFile(atPath: logURL.path, contents: nil) }
        if let fh = try? FileHandle(forWritingTo: logURL) {
            fh.seekToEndOfFile()
            let why = back.map { " again, it ended by itself (\($0))" } ?? ""
            fh.write("\n--- \(Date()) start\(why): \(anyApp ? "any app" : chosenApps.joined(separator: ", ")) (\(model))\n".data(using: .utf8)!)
            p.standardOutput = fh; p.standardError = fh
        }
        p.environment = env
        return p
    }
    @objc func toggle() { runner.enter() }
    @objc func stop() { opener.end(); runner.stop() }
    func restartIfRunning() { runner.restart() }
    @objc func quit() { opener.end(); runner.quit(); NSApp.terminate(nil) }
    func applicationWillTerminate(_ n: Notification) { runner.quit(wait: false) }
}

if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    // Wilco --snapshot <folder>: pictures of the setup and Settings windows, light and dark, for the README. Drawn off
    // screen; nothing is shown and nothing is asked.
    let dir = CommandLine.arguments[i + 1]
    _ = NSApplication.shared
    func shoot<V: View>(_ view: V, title: String, dark: Bool, file: String) {
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light)
            .background(dark ? Color(white: 0.17) : Color(white: 0.97)))
        host.appearance = NSApp.appearance
        let size = host.fittingSize
        let bar: CGFloat = 32, pad: CGFloat = 40, radius: CGFloat = 12, scale: CGFloat = 2
        let win = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: size.width, height: size.height),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        win.appearance = host.appearance
        win.contentView = host; host.frame = NSRect(origin: .zero, size: size); host.layoutSubtreeIfNeeded()
        let content = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: content)
        let full = NSSize(width: size.width + pad * 2, height: size.height + bar + pad * 2)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(full.width * scale), pixelsHigh: Int(full.height * scale),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = full
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let frame = NSRect(x: pad, y: pad, width: size.width, height: size.height + bar)
        let shape = NSBezierPath(roundedRect: frame, xRadius: radius, yRadius: radius)
        let shadow = NSShadow(); shadow.shadowBlurRadius = 24; shadow.shadowOffset = NSSize(width: 0, height: -8)
        shadow.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.55 : 0.22)
        NSGraphicsContext.saveGraphicsState(); shadow.set()
        (dark ? NSColor(white: 0.17, alpha: 1) : NSColor(white: 0.97, alpha: 1)).setFill(); shape.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.saveGraphicsState(); shape.addClip()
        (dark ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
        NSRect(x: frame.minX, y: frame.maxY - bar, width: frame.width, height: bar).fill()
        content.draw(in: NSRect(x: pad, y: pad, width: size.width, height: size.height))
        NSGraphicsContext.restoreGraphicsState()
        for (k, c) in [NSColor(red: 1, green: 0.37, blue: 0.34, alpha: 1), NSColor(red: 1, green: 0.74, blue: 0.18, alpha: 1),
                       NSColor(red: 0.16, green: 0.78, blue: 0.25, alpha: 1)].enumerated() {
            c.setFill(); NSBezierPath(ovalIn: NSRect(x: frame.minX + 14 + CGFloat(k) * 20, y: frame.maxY - bar / 2 - 6, width: 12, height: 12)).fill()
        }
        let t = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                                                .foregroundColor: dark ? NSColor(white: 0.85, alpha: 1) : NSColor(white: 0.25, alpha: 1)])
        t.draw(at: NSPoint(x: frame.midX - t.size().width / 2, y: frame.maxY - bar / 2 - t.size().height / 2))
        (dark ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.12)).setStroke(); shape.lineWidth = 1; shape.stroke()
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/" + file))
    }
    // The pictures show Wilco as it comes, not this Mac's own choices.
    UserDefaults.standard.setVolatileDomain(["anyApp": true, "model": "sonnet", "voice": "", "rate": "", "name": "",
                                             "theme": "glass", "textScale": "1"], forName: UserDefaults.argumentDomain)
    let setup = Setup(); setup.timer?.invalidate()
    // A first run part of the way through: the downloads and the microphone done, Claude Code installing.
    for (k, st) in setup.steps.enumerated() {
        setup.steps[k].done = ["tools", "mic"].contains(st.id)
        setup.steps[k].busy = st.id == "claude"
        if st.id == "move" { setup.steps[k].done = true }
    }
    setup.steps.removeAll { $0.id == "move" || $0.id == "larynx" }
    setup.walking = true
    for dark in [false, true] {
        shoot(SetupView(setup: setup) {}, title: "Wilco", dark: dark, file: "setup-\(dark ? "dark" : "light").png")
        shoot(SettingsView(voices: goodVoices()) {}.frame(height: 492, alignment: .top).clipped(), title: "Wilco Settings", dark: dark, file: "settings-\(dark ? "dark" : "light").png")
    }
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--check-file"), i + 1 < CommandLine.arguments.count {
    // open Wilco.app --args --check-file f: the same report, written to a file, as the app (not the terminal) sees it.
    freopen(CommandLine.arguments[i + 1], "w", stdout)
}
if CommandLine.arguments.contains("--check") || CommandLine.arguments.contains("--check-file") {
    // Wilco --check: what is missing, in words, and nothing on screen (for tests and for help by email).
    print("helpers: \(helpers)")
    print("home: \(home)")
    print("claude: \(claudePath() ?? "missing")")
    print("speech: \(builtInSpeech ? "built into macOS" : larynxPath() ?? "missing: Larynx")")
    print("signed in to Claude: \(claudeSignedIn() ? "yes" : "no")")
    print("translocated: \(translocated ? "yes" : "no")")
    print("python: \(pythonReady() ? "ready" : "missing")")
    print("microphone: \(["not asked", "restricted", "denied", "allowed"][AVCaptureDevice.authorizationStatus(for: .audio).rawValue])")
    print("accessibility: \([Reach.everyApp: "allowed", .someApps: "only some apps", .nothing: "not allowed"][reach()]!)")
    print("screen recording: \(CGPreflightScreenCaptureAccess() ? "allowed" : "not allowed")")
    print("apps: \(chosenApps.joined(separator: ", "))")
    print("good voices: \(goodVoices().joined(separator: ", "))")
    fflush(stdout)
    exit(0)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = Wilco()
app.delegate = delegate
app.run()
