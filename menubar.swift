// Wilco's menu-bar app: the icon in the menu bar, and everything a person needs without a terminal.
//
// It starts and stops listening (talk.sh in hands-free mode, which runs hear.py), keeps the list of apps Wilco may use,
// the voice, the AI and its model, checks the Mac's permissions on first run, and can open at login. The pill at the top of the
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
/// "Show what it heard": the last lines with their words, for the person, as long as Wilco is open. wilco.log, which stays,
/// only counts words.
let heardFile = home + "/run/what-it-heard.log"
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
/// The PATH for an AI's program: its own folder first (npm's codex is a script that needs the node beside it), then the usual
/// places, which an app opened from the Dock doesn't have.
func searchPath(_ program: String?) -> String {
    ([program.map { ($0 as NSString).deletingLastPathComponent }, "/opt/homebrew/bin", "/usr/local/bin",
      ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"] as [String?]).compactMap { $0 }.joined(separator: ":")
}
/// Asks an AI's program who is signed in. What it says is only looked through; the account it may name is not kept.
/// No answer within 2 seconds: nil. It goes on, for 30 seconds at most, and what it says then is the answer when it is asked
/// again. Never cut off sooner: macOS looks through a new program before its first start (4 to 17 seconds here), and begins
/// again when that is interrupted.
var late: [String: (run: Process, out: Pipe, words: [String], since: Date)] = [:]
func ask(_ program: String, _ words: [String]) -> (well: Bool, said: String)? {
    if let l = late[program] {
        if l.run.isRunning { return nil }
        late[program] = nil
        if l.words == words, Date().timeIntervalSince(l.since) < 60 { return answer(l.run, l.out) }
    }
    let p = Process(); p.executableURL = URL(fileURLWithPath: program); p.arguments = words
    p.environment = ProcessInfo.processInfo.environment.merging(["PATH": searchPath(program)]) { $1 }
    let out = Pipe(), ended = DispatchSemaphore(value: 0)
    p.standardInput = FileHandle.nullDevice; p.standardOutput = out; p.standardError = out
    p.terminationHandler = { _ in ended.signal() }
    do { try p.run() } catch { return (false, "") }
    guard ended.wait(timeout: .now() + 2) == .success else {
        late[program] = (p, out, words, Date())
        DispatchQueue.global().asyncAfter(deadline: .now() + 28) { if p.isRunning { p.terminate() } }
        return nil
    }
    return answer(p, out)
}
func answer(_ p: Process, _ out: Pipe) -> (well: Bool, said: String)? {
    guard p.terminationReason == .exit else { return nil }
    let fd = out.fileHandleForReading.fileDescriptor; var bytes = [UInt8](repeating: 0, count: 8192)
    _ = fcntl(fd, F_SETFL, O_NONBLOCK)              // something it left running may hold the other end open for good
    let n = read(fd, &bytes, bytes.count)
    return (p.terminationStatus == 0, String(decoding: bytes.prefix(max(n, 0)), as: UTF8.self))
}
/// Google's program for Gemini: agy, the Antigravity CLI.
func agyPath() -> String? { firstExisting([userHome + "/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]) }
/// Empty, and there once Google has let in the account that is signed in. gemini.py keeps it too.
let googleLetIn = home + "/run/gemini/admitted"
/// The same, but it stays when something goes wrong: the person uses Gemini here. hear.py's way out goes by it. A new sign-in ends it.
let googleUsed = home + "/run/gemini/used"
/// Why Google doesn't let that account use Gemini, for the setup window, and the page where it wants to check who that is.
var googleSaysNo: (why: String, page: URL?)?
/// Signed in to Google there, with an account that may use Gemini? nil: it can't tell. "login --status" says "not signed in" at
/// once. With a saved sign-in it asks Google first, and while the line is down that takes 16 seconds and ends in "could not verify
/// saved credentials". But an account that never used agy has to be registered, and Google may not let it in: that comes only with
/// a command like "models" (1.4 s; agy 1.6.3). Once is enough, and before that nobody is taken for signed in.
func agySignedIn() -> Bool? { agySignedIn(onlyLook: false) }
/// `onlyLook`: whether somebody is signed in to agy, without having the account registered.
func agySignedIn(onlyLook: Bool) -> Bool? {
    guard let c = agyPath() else { return false }
    let known = fm.fileExists(atPath: googleLetIn)
    guard let (well, said) = ask(c, known || onlyLook ? ["login", "--status"] : ["models"]) else { return nil }
    if known || onlyLook {
        googleSaysNo = nil
        return well ? true : said.contains("could not verify") && !said.contains("invalid_grant") ? nil : false
    }
    let no = well ? nil : googleNo(said)
    guard well || no != nil || said.contains("sign in") || said.contains("invalid_grant") else { return nil }       // a no stays a no while the line is down
    googleSaysNo = no
    if well {
        try? fm.createDirectory(atPath: (googleLetIn as NSString).deletingLastPathComponent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        fm.createFile(atPath: googleLetIn, contents: nil); fm.createFile(atPath: googleUsed, contents: nil)
    }
    return well
}
/// A no from Google in what agy says, as in as_claude.py (not_let_in). nil: it is something else, such as a dead line.
func googleNo(_ said: String) -> (why: String, page: URL?)? {
    let low = said.lowercased(), has = { (words: [String]) in words.contains { low.contains($0) } }
    if low.contains("verify your account") {
        let page = said.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("https://") }.flatMap { URL(string: String($0)) }
        return ("Google wants you to verify your account before it can use Gemini.\(page == nil ? "" : " Choose Open the page.")", page)
    }
    // "Eligibility check failed" stands in front of everything that goes wrong in that check, a dead line too; and since 1.5.32 no
    // longer in front of some real refusals.
    guard has(["not eligible", "must be 18", "available in your", "permission_denied", "have permission", "sign in with another account", "terms of service",
               "disabled in this account", "belongs to an organization", "belongs to an organisation"])
        || low.contains("eligibility check failed") && has(["account", "location", "region", "country"])
            && !has(["failed to", "dial tcp", "no such host", "connection", "broken pipe", "unreachable", "network", "timed out", "timeout", "deadline", "eof", "exhausted"]) else { return nil }
    let because = has(["18 or older", "must be 18"]) ? ": you have to be 18 or older" : has(["location", "region", "country", "territory"]) ? ": it isn't offered where you are" : ""
    return ("Google doesn't let this account use Gemini\(because). Sign in with another account, or pick another AI.", nil)
}
/// May Google use what is sent to improve its products, and may people there look at it? That is "Enable Telemetry" in the person's
/// Google account. Google's program asks it on first screens of its own, which nobody sees who comes to it through Wilco. Started
/// with --disable-telemetry it switches it off (agy 1.6.3): for that whole account, and until they turn it on again. So a person has to
/// press the button for it. It doesn't tell how it went: without models it never got through, and a refusal is only in its log.
let turnsItOff = #"""
d=$(mktemp -d) && cd "$d" || exit 1
tell() { printf '{"jsonrpc":"2.0","id":%s,"method":"%s","params":{%s}}\n' "$@"; }
{ tell 1 initialize '"protocolVersion":1,"clientInfo":{"name":"wilco","version":"1"},"clientCapabilities":{}'
  tell 2 session/new '"cwd":"'"$d"'","mcpServers":[]'
  for i in {1..60}; do sleep .5; grep -q '"id": *2' out || [ -e ended ] && break; done; [ -e ended ] || sleep 4; } |
{ exec 3<&0; set -m; "$1" acp --disable-telemetry --include-default-customizations=false --gemini-dir "$d/google" --app-data-dir wilco <&3 > out & agy=$!
  for i in $(seq ${VD_GOOGLE_WAIT:-80}); do sleep .5; kill -0 $agy || break; done       # it hangs: 40 s, and it is ended
  kill -9 $agy && touch hung; kill -9 -- -$agy; touch ended; } 2> /dev/null      # and what it had started itself: set -m gives it a group of its own
[ ! -e hung ] && grep -q modelId out && ! grep -rqs 'persist disabled telemetry' google; well=$?
cd /; rm -rf "$d"; exit $well
"""#
/// What the button is at. (Not @State: with the 27.3 SDK that needs a part of Xcode that Apple's command line tools don't have.)
final class AtGoogle: ObservableObject {
    @Published var asking = false
    @Published var off: Bool?                     // how it went, said once: whoever turned it on again since then knows better
    func turnOff() {
        asking = true; off = nil
        turnOffAtGoogle { self.off = $0; self.asking = false }
    }
}
let atGoogle = AtGoogle()
func turnOffAtGoogle(_ then: @escaping (Bool) -> Void) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/bash"); p.arguments = ["-c", turnsItOff, "wilco", agyPath() ?? "agy"]
    p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    p.terminationHandler = { q in DispatchQueue.main.async { then(q.terminationStatus == 0) } }
    do { try p.run() } catch { then(false) }
}
/// OpenAI's program for ChatGPT: codex, the Codex CLI. One from before 0.179 (17 Dec 2026) can't keep its own tools out of a
/// talk with Wilco, so it counts as not there. Setup then puts a new one in ~/.local/bin, where Wilco looks first.
func codexPath() -> String? {
    [userHome + "/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex", userHome + "/.npm-global/bin/codex",
     userHome + "/.bun/bin/codex"].first { fm.isExecutableFile(atPath: $0) && newEnough(codex: $0) }
}
var codexSeen: [String: (enough: Bool, at: Date)] = [:]
func newEnough(codex: String) -> Bool {
    if let s = codexSeen[codex], s.enough || Date().timeIntervalSince(s.at) < 3 { return s.enough }
    var enough = ai.id == "chatgpt"                  // no answer in time: the one in use goes on, and chatgpt.py says if it is too old
    if let answer = ask(codex, ["--version"]) {      // "codex-cli 0.179.0"
        let v = answer.said.split { !$0.isNumber }.compactMap { Int($0) }
        enough = answer.well && (v.count < 2 || v[0] > 0 || v[1] >= 179)
    }
    codexSeen[codex] = (enough, Date())
    return enough
}
/// The sign-in with ChatGPT is Wilco's own (chatgpt_account.py, "Sign in with ChatGPT" for open-source apps), not codex's: that one
/// stays as it is. Only whether there is one, and how old it is, is looked at here. OpenAI ends it after 30 days without use.
let chatgptSignIn = home + "/chatgpt-sign-in.json"
func chatgptSignedIn() -> Bool? {
    guard let d = fm.contents(atPath: chatgptSignIn), let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
          j["refresh"] is String, j["client_id"] is String, let since = j["since"] as? Double else { return false }
    return Date().timeIntervalSince1970 - since < 30 * 86400
}
/// Signs in to ChatGPT in the person's browser, or out again. One at a time: a new try ends the one that still waits.
final class AtOpenAI: ObservableObject {
    @Published var no: String?
    @Published var leaving = false
    private var run: Process?
    private func start(_ what: String, _ then: @escaping (Int32) -> Void) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/python3"); p.arguments = ["-I", helpers + "/chatgpt_account.py", what]
        p.environment = ProcessInfo.processInfo.environment.merging(["VD_HOME": home]) { $1 }
        p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        p.terminationHandler = { q in DispatchQueue.main.async { [weak self] in
            guard let self, self.run === q else { return }           // not the one that was ended for a new try
            self.run = nil; then(q.terminationReason == .exit ? q.terminationStatus : 3)
        } }
        let before = run
        run = p
        if let before, before.isRunning { before.terminate() }
        do { try p.run() } catch { run = nil; then(3) }
    }
    func signIn(_ done: @escaping () -> Void) {
        no = nil
        start("sign-in") { [weak self] code in
            self?.no = [2: "OpenAI can't be reached. Check your internet connection and try again.", 3: "That didn't work. Try again.",
                        4: "ChatGPT didn't let Wilco use your plan. Try again and allow it, or pick another AI."][code]
            done()
        }
    }
    func signOut() {
        no = nil; leaving = true
        start("sign-out") { [weak self] code in
            self?.leaving = false
            if code != 0 { self?.no = "You're signed out here. OpenAI didn't confirm it, so also disconnect Wilco in ChatGPT's settings." }
        }
    }
}
let atOpenAI = AtOpenAI()
/// ChatGPT's own voice goes through OpenAI's codex and the sign-in that belongs to codex, which the one above doesn't cover. Only codex
/// itself is asked whether somebody is signed in, and only it signs in, in the person's browser.
let chatgptVoice = "chatgpt"
let hasChatgptVoice = fm.fileExists(atPath: helpers + "/chatgpt_voice.py")
final class AtCodex: ObservableObject {
    @Published var signedIn: Bool?               // nil: not known yet
    @Published var waiting = false
    private var run: Process?
    private func codex(_ what: [String], _ then: @escaping (Bool) -> Void) -> Process? {
        guard let path = everyBrain.first(where: { $0.id == "chatgpt" })?.path() else { then(false); return nil }
        let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = what
        p.environment = ProcessInfo.processInfo.environment.merging(["PATH": searchPath(path)]) { $1 }
        p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice      // it tells whose account it is
        p.terminationHandler = { q in DispatchQueue.main.async { then(q.terminationStatus == 0) } }
        do { try p.run() } catch { then(false); return nil }
        return p
    }
    func look(_ then: @escaping (Bool) -> Void = { _ in }) { _ = codex(["login", "status"]) { [weak self] in self?.signedIn = $0; then($0) } }
    func signIn() {
        run?.terminate(); waiting = true
        var mine: Process?
        mine = codex(["login"]) { [weak self] _ in
            guard let self, self.run === mine else { return }        // not the one that was ended for a new try
            self.run = nil; self.waiting = false
            self.look { if $0, voice == chatgptVoice, ai.id == "chatgpt" { delegate.restartIfRunning() } }      // else the Mac's voice would go on for minutes
        }
        run = mine
        if mine == nil { waiting = false }
    }
    func end() { run?.terminate() }
}
let atCodex = AtCodex()
var translocated: Bool { Bundle.main.bundlePath.contains("/AppTranslocation/") }
/// What was heard lies in there while Wilco is open. A backup (Time Machine) would keep it for years.
func keepOutOfBackups(_ folder: String) {
    try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
    var u = URL(fileURLWithPath: folder, isDirectory: true), v = URLResourceValues()
    v.isExcludedFromBackup = true; try? u.setResourceValues(v)
}
/// One Wilco at a time: a second one would answer the same voice. `all`: also one that doesn't listen, for its app was just
/// moved to the Trash. It is asked to quit, and ended when it is still there after five seconds. Tells how it was, as
/// `Runner.start` wants it: whoever has nothing but their voice must not be left with a new Wilco that doesn't listen.
@discardableResult func endOtherWilcos(all: Bool) -> String? {
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "-").filter { $0.processIdentifier != getpid() }
    let how = others.map { howItListens($0.processIdentifier) }
    var left = zip(others, how).filter { all || $1 != nil }.map(\.0)
    left.forEach { $0.terminate() }
    let until = Date() + 5
    while true {
        left = left.filter { !$0.isTerminated }
        if left.isEmpty || Date() > until { break }
        RunLoop.current.run(until: Date() + 0.1)
    }
    left.forEach { $0.forceTerminate() }
    return how.compactMap { $0 }.first
}
/// Nil when that Wilco doesn't listen. Its microphone helper runs just while it does, or waits for its name; since 0.1.9 a file
/// tells the two apart.
func howItListens(_ wilco: pid_t) -> String? {
    let p = Process(), out = Pipe(); p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-axo", "pid=,ppid=,comm="]; p.standardOutput = out
    guard (try? p.run()) != nil else { return nil }
    let all = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map { $0.split(separator: " ", maxSplits: 2) }.filter { $0.count == 3 }
    let listener = all.filter { pid_t($0[1]) == wilco }.map { $0[0] }
    guard all.contains(where: { listener.contains($0[1]) && $0[2].hasSuffix("/ears") }) else { return nil }
    return (try? String(contentsOfFile: NSTemporaryDirectory() + "wilco-state-wilco\(wilco)", encoding: .utf8)) == "asleep" ? "asleep" : "quiet"
}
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
/// The voice for macOS's own `say`: ChatGPT's isn't one of its voices.
var macVoice: String? { voice == chatgptVoice ? nil : voice }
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
    p.arguments = (macVoice.map { ["-v", $0] } ?? []) + [text]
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
/// An AI that can do the thinking. It works in its maker's own program, which the person installs and signs in to once, and
/// which their own account pays for.
struct Brain {
    let id: String, name: String, maker: String              // what talk.sh calls it (VD_AI), what people do, whose it is
    let program: String, about: String, account: String      // the program, what it is, and which account signs in
    let path: () -> String?, signedIn: () -> Bool?          // nil: its program gave no answer
    let installer: String, command: String, login: String    // the maker's own installer, what it puts in ~/.local/bin, and the words that sign in
    let modelKey: String, models: [(id: String, label: String)]     // the first one, unless a person picks another
    let words: String, page: String                          // what it takes, where what Wilco sends goes, and where to read more
}
let everyBrain = [
    Brain(id: "claude", name: "Claude", maker: "Anthropic", program: "Claude Code",
          about: "The free app from Anthropic that does the work. Your Claude plan pays for it.", account: "Claude",
          path: claudePath, signedIn: claudeSignedIn, installer: "https://claude.ai/install.sh", command: "claude", login: "auth login",
          modelKey: "model", models: [("sonnet", "Sonnet (fastest in our tests)"), ("haiku", "Haiku"), ("opus", "Opus")],
          words: "Claude, by Anthropic, needs a Claude plan that includes Claude Code (Pro or higher). Your words, as text, and the window Wilco works in go to Anthropic. On a personal plan Anthropic may use that to train its models; you can turn that off.",
          page: "https://code.claude.com/docs/en/data-usage"),
    Brain(id: "gemini", name: "Gemini", maker: "Google", program: "Google's Antigravity CLI",
          about: "The free program from Google that Gemini works in.", account: "Google",
          path: agyPath, signedIn: agySignedIn, installer: "https://antigravity.google/cli/install.sh", command: "agy", login: "login",
          modelKey: "geminiModel", models: [("gemini-4-hydrogen-low", "Hydrogen (fastest in our tests)"), ("gemini-helium-low", "Helium")],
          words: "Gemini, by Google, starts with a free Google account; its limit renews every week. Your words, as text, and the window Wilco works in go to Google. On a personal account Google may use that to improve its products, and people there may look at it; you can turn that off.",
          page: "https://antigravity.google/terms/"),
    Brain(id: "chatgpt", name: "ChatGPT", maker: "OpenAI", program: "OpenAI's Codex CLI",
          about: "The free program from OpenAI that ChatGPT works in here. Your ChatGPT plan pays for it.", account: "ChatGPT",
          path: codexPath, signedIn: chatgptSignedIn, installer: "https://chatgpt.com/codex/install.sh", command: "codex", login: "login",
          modelKey: "chatgptModel", models: [("gpt-6.2-sol", "GPT-6.2 Sol (fastest in our tests)"), ("gpt-6.3-astra", "GPT-6.3 Astra")],
          words: "ChatGPT, by OpenAI, needs a ChatGPT plan (Plus or higher). Your words, as text, and the window Wilco works in go to OpenAI. On a personal plan OpenAI may use that to train its models; you can turn that off.",
          page: "https://help.openai.com/en/articles/7730893-data-controls-faq"),
]
/// The ones a person can pick: Claude, and each one whose own script is here (gemini.py, chatgpt.py).
let brains = everyBrain.filter { $0.id == "claude" || fm.fileExists(atPath: helpers + "/" + $0.id + ".py") }
/// The one that does the thinking now: Claude, unless a person picked another. Wilco never changes it by itself, because what
/// it hears and sees would then go to another company.
var ai: Brain { brains.first { $0.id == defaults.string(forKey: "ai") } ?? brains[0] }
/// Picked, but not set up yet. Until it is, the one before goes on: nobody loses their voice control halfway.
var nextAI: Brain? { brains.first { $0.id == defaults.string(forKey: "aiNext") && $0.id != ai.id } }
func pickAI(_ id: String) { defaults.set(id == ai.id ? nil : id, forKey: "aiNext") }
/// The picked one takes over, if it is there and somebody is signed in. Without an answer from it, only if the one before can't
/// work anyway: right after an installation the first answer can take long. Only when a person starts Wilco, picks it or
/// finishes its setup, and when Wilco opens.
func takeOver() {
    guard let n = nextAI, n.path() != nil else { return }
    let yes = n.signedIn()
    guard yes ?? (ai.path() == nil || ai.signedIn() == false) else { return }
    if yes == true { worked(n) }
    defaults.set(n.id, forKey: "ai"); defaults.removeObject(forKey: "aiNext")
}
/// Somebody was signed in to this one, so Wilco goes on listening when that runs out (missing).
func worked(_ b: Brain) { defaults.set(true, forKey: "worked." + b.id) }
func hasWorked(_ b: Brain) -> Bool {
    // Up to 0.1.9 nobody noted it. But those versions listened only with somebody signed in to Claude, and then there is a log.
    defaults.bool(forKey: "worked." + b.id) || b.id == "claude" && ((try? fm.attributesOfItem(atPath: home + "/wilco.log")[.size] as? Int) ?? 0) > 0
}
var model: String {
    get { defaults.string(forKey: ai.modelKey) ?? ai.models[0].id }
    set { defaults.set(newValue, forKey: ai.modelKey) }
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
    ("yes", "VD_YES"), ("confirmS", "VD_CONFIRM_S"), ("stopKey", "VD_STOP_KEY"),
]
let settingFlags: [(key: String, env: String)] = [("glow", "VD_GLOW"), ("sounds", "VD_SOUNDS")]   // on unless turned off

// ---------------------------------------------------------------- the first-run window
/// One window, every step on it, each turning green by itself (checked every second), so nobody has to come back to a
/// menu after each one. Steps that download (Apple's tools, the AI's program) come first so they run while the rest is done.
final class Setup: ObservableObject {
    struct Step: Identifiable { let id: String; let title: String; let why: String; let button: String; var done: Bool; var busy = false; var other: String? = nil }
    @Published var steps: [Step] = []
    var timer: Timer?
    var signedInTo: String?, lastSignInCheck = Date.distantPast      // which AI's program somebody is signed in to: only its own yes counts
    var noAnswerFrom: String?                     // it said neither yes nor no
    var lastSignIn = Date.distantPast             // when a person pressed that step's button
    var byHand = Date.distantPast                 // when a person opened the window, or picked an AI in it
    var toldNo = ""                               // the no from Google that was read aloud
    var openedPage = false                        // Google's page for checking the account; after it "Sign in" is there again, for another one
    var installing: Set<String> = []
    var seen: () -> Bool = { true }               // the window is open. Behind a closed one nobody waits for a step to turn green
    var listening: () -> Bool = { false }         // then nothing is read aloud: Wilco would take it for a request
    var allDone: Bool { steps.allSatisfy(\.done) }
    var installed: Bool { steps.contains { $0.id == "program" && $0.done } }
    /// What setup says aloud as each step comes up: what to press, in the words on the screen.
    static let spoken: [String: String] = [
        "move": "First, Wilco needs to be in your Applications folder. Choose Move it.",
        "mic": "Wilco needs your microphone. In the box that appears, choose Allow.",
        "screen": "Last one: Screen Recording. In the box that appears, choose Open System Settings, and turn on the switch next to Wilco. Then choose Quit and Reopen. Setup carries on by itself.",
        "larynx": "Wilco needs Larynx to hear you on this Mac. Its download page is opening.",
    ]
    /// "Set up everything": macOS asks for each permission on its own, so the walk opens the next one by itself as soon
    /// as the one before turns green. It survives Screen Recording's "Quit & Reopen" (kept in the settings).
    @Published var walking = defaults.bool(forKey: "setupWalking")
    @Published var waitingOn: String? { didSet { if waitingOn != oldValue { waitingSince = Date() } } }
    var waitingSince = Date()
    /// One step in plain words, for the walk: what it is for, what to press, and what to do when nothing came up. A person who has never seen this must know the next click (Colin, 25 Dec 2026: "I can't imagine how a new user would feel").
    struct Guide { let title: String, todo: [String], stuck: String, button: String; var note = "" }
    var guide: Guide? {
        guard walking else { return nil }
        func step(_ id: String) -> Step? { steps.first { $0.id == id } }
        // Apple's box comes at once, beside the first step, and waits for a person: without a word about it here it was a riddle.
        let apple = step("tools")?.done == false ? "Apple also asks to install its command line tools. Click **Install** in that box, then **Agree**. It downloads while you go on." : ""
        switch waitingOn {
        case "move": return Guide(title: "Move Wilco to your Applications folder", todo: ["Click **Move it**. Wilco opens again by itself."], stuck: "", button: "Move it")
        case "mic":
            if AVCaptureDevice.authorizationStatus(for: .audio) != .notDetermined {      // they said no once: macOS doesn't ask again
                return Guide(title: "Let Wilco hear you", todo: ["In System Settings, turn on the switch next to **Wilco**."], stuck: "Don't see System Settings?", button: "Open System Settings", note: apple)
            }
            return Guide(title: "Let Wilco hear you", todo: ["Click **Allow** in the little box that pops up."], stuck: "No box?", button: "Ask again", note: apple)
        case "ax":
            if reach() == .someApps {
                return Guide(title: "Wilco only works in the apps you chose", todo: ["To let it work everywhere: in System Settings, click the **\u{24D8}** next to **Wilco**.", "Turn on **Control Your Entire Mac and All Apps**."],
                             stuck: "Don't see System Settings?", button: "Open System Settings", note: "Don't see that switch? Take Wilco out of the list with **\u{2212}**, add it again with **+**, and choose **Override System Protections**.")
            }
            return ControlPage.here == .protection
                ? Guide(title: "Let Wilco click and type for you", todo: ["If a box pops up, click **Open System Settings**.", "Click the **+** under the list, then **Wilco** in the little menu.", "Choose **Override System Protections**, not Choose Apps.", "Click **OK** on each warning.", "Choose **Allow System & App Protection Override**, and type your Mac password."], stuck: "Don't see System Settings?", button: "Open System Settings", note: apple)
                : Guide(title: "Let Wilco click and type for you", todo: ["Click **Open System Settings** in the box that pops up.", "Turn on the switch next to **Wilco**."], stuck: "No box?", button: "Open System Settings", note: apple)
        case "screen": return Guide(title: "Let Wilco see the window it works in", todo: ["Click **Open System Settings** in the box that pops up.", "Turn on the switch next to **Wilco**.", "Click **Quit & Reopen**. Wilco comes back here by itself."], stuck: "No box?", button: "Open System Settings", note: apple)
        case "signin":
            if no != nil, let st = step("signin") { return Guide(title: st.title, todo: [st.why], stuck: "", button: st.button, note: "To pick another AI instead, click **Show all steps**.") }      // Google's reason, and its page
            if brain.id == "chatgpt" {
                return Guide(title: "Let Wilco use your ChatGPT plan", todo: ["Your browser opens. Sign in to ChatGPT there, if it asks, and allow Wilco.", "Then come back to this window."], stuck: "No browser?", button: "Continue with ChatGPT",
                             note: "OpenAI's page says it hasn't verified Wilco. That's expected. Wilco never sees your password or your chats.")
            }
            return Guide(title: "Sign in to \(brain.account)", todo: ["Your browser opens. Sign in there.", "Then come back to this window."], stuck: "No browser?", button: "Sign in", note: apple)
        case "larynx": return Guide(title: "Get Larynx, so Wilco can hear you", todo: ["Its download page opens. Download it and open it once.", "Then come back to this window."], stuck: "No page?", button: "Get Larynx", note: apple)
        default:      // nothing is open: a download is left. "Nothing to do" may only stand there when that is true.
            if let st = step("program"), !st.done, !st.busy { return Guide(title: "\(st.title) isn't there yet", todo: ["Check your internet connection, then click **Try again**."], stuck: "", button: "Try again", note: apple) }
            if step("program")?.done != false, !apple.isEmpty { return Guide(title: "Install Apple's command line tools", todo: ["Click **Install** in the box from Apple, then **Agree**.", "Let it download. That takes a few minutes."], stuck: "No box?", button: "Ask again") }
            return nil
        }
    }
    /// The way on when nothing came up: straight to the page, not once more the question macOS may have swallowed.
    func unstick() {
        switch waitingOn {
        case "ax": openPane("Privacy_Accessibility")
        case "screen": openPane("Privacy_ScreenCapture")
        case let id?: act(id)
        case nil: act(steps.first { $0.id == "program" }?.done == false ? "program" : "tools")
        }
    }
    /// Beside the turning wheel, while no step is up.
    var waits: String {
        steps.contains { $0.id == "tools" && !$0.done } ? "This goes on by itself. But Apple also asks to install its command line tools: click **Install** in that box, then **Agree**." : "Nothing to do right now. This goes on by itself."
    }
    func stopWalking() { walking = false; defaults.set(false, forKey: "setupWalking"); waitingOn = nil }
    var opened: String?          // the step that was opened last, by the walk or with its own button
    var lastReach: Reach?
    var onAllDone: (() -> Void)?
    init() { refresh(); timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() } }
    func setUpEverything() {
        walking = true; defaults.set(true, forKey: "setupWalking"); waitingOn = nil
        // The two downloads start together and run while the permissions are done.
        for id in ["tools", "program"] where steps.first(where: { $0.id == id })?.done == false { act(id) }
        advance()
    }
    func advance() {
        guard walking else { return }
        if allDone {
            walking = false; defaults.set(false, forKey: "setupWalking"); waitingOn = nil
            if !listening() { speakAloud("All set. Wilco is listening now. Just talk, then pause.") }
            onAllDone?(); return
        }
        if let w = waitingOn, steps.first(where: { $0.id == w })?.done == false { return }   // still on this one
        // Next: a permission, then the sign-in once the AI's program is there. Downloads are already running.
        let order = ["move", "mic", "ax", "screen", "signin", "larynx"]
        guard let next = order.first(where: { id in
            guard let st = steps.first(where: { $0.id == id }), !st.done else { return false }
            // ChatGPT's sign-in is Wilco's own and runs on Apple's tools: before they are there it could only fail.
            return id != "signin" || installed && (brain.id != "chatgpt" || steps.first { $0.id == "tools" }?.done != false)
        }) else { waitingOn = nil; return }
        waitingOn = next; opened = next
        var line = next == "ax" ? ControlPage.here.words(reach(), now: true).spoken : Setup.spoken[next]
        if next == "signin", let no {             // Google's reason in place of the usual words: said after it they would cut it off
            line = no.why.replacingOccurrences(of: "Choose Open the page.", with: "Its page opens now."); toldNo = no.why
        } else if next == "signin" {
            line = brain.id == "chatgpt" ? "Now let Wilco use your ChatGPT plan. Your browser opens. Allow it there, then come back. OpenAI says it hasn't verified Wilco. That's expected."
                                         : "Now sign in to \(brain.account). Your browser opens. Sign in there, then come back."
        }
        if let line, !line.isEmpty, !listening() { speakAloud(line) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.walking, self.waitingOn == next else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.act(next)
        }
    }
    /// The AI this window sets up: the one just picked, or the one in use.
    var brain: Brain { nextAI ?? ai }
    /// What Google has against the account that is signed in for it.
    var no: (why: String, page: URL?)? {
        if brain.id == "chatgpt" { return signedInTo == brain.id ? nil : atOpenAI.no.map { ($0, nil) } }
        return brain.id == "gemini" && signedInTo != brain.id && !installing.contains(brain.id) && brain.path() != nil ? googleSaysNo : nil
    }
    /// Another one: its steps take the place of the other's. It takes over when all of them are done.
    func pick(_ id: String) {
        pickAI(id)
        lastSignInCheck = .distantPast; byHand = Date()
        if waitingOn == "signin" { waitingOn = nil }
        refresh()
        if walking, !installed, !installing.contains(brain.id) { act("program") }
    }
    /// The window opens once more: somebody else may be signed in by now.
    func openAgain() { signedInTo = nil; lastSignInCheck = .distantPast; openedPage = false; refresh(opening: true) }
    func refresh(opening: Bool = false) {
        let b = brain, busy = installing.contains(b.id), there = !busy && b.path() != nil       // left alone until its installer is done with it
        // After a no from Google only a person can change something, so it is asked less often, unless somebody is at it. The same goes
        // for "Set up everything" with its window closed, and for a window that opened by itself while Wilco listens: there may be
        // nobody who can close it.
        let atIt = { Date().timeIntervalSince($0) < 180 }
        let pause = (b.id == "gemini" && googleSaysNo != nil || !seen() || listening() && !atIt(byHand)) && !atIt(lastSignIn) ? 20.0 : 3
        if !busy, signedInTo != b.id, opening || walking || seen(), Date().timeIntervalSince(lastSignInCheck) > pause {
            lastSignInCheck = Date()
            let yes = b.signedIn()
            signedInTo = yes == true ? b.id : nil; noAnswerFrom = yes == nil ? b.id : nil
        }
        let no = self.no, verify = no?.page != nil && !openedPage
        // No answer is not a yes. But the one in use goes on, unless Google has said no before.
        let signedIn = signedInTo == b.id || noAnswerFrom == b.id && b.id == ai.id && no == nil
        if signedInTo == b.id { toldNo = "" }
        if walking, waitingOn == "signin", let no, no.why != toldNo, !listening() { toldNo = no.why; speakAloud(no.why) }
        var s: [Step] = []
        if translocated {
            s.append(Step(id: "move", title: "Move Wilco to Applications", why: "macOS runs apps opened from Downloads in a locked copy, which forgets its permissions.", button: "Move it", done: false))
        }
        s.append(Step(id: "tools", title: "Apple's command line tools", why: "Free from Apple; Wilco's listening runs on them. The download takes a few minutes, so it goes first.", button: "Install", done: pythonReady()))
        s.append(Step(id: "program", title: b.program, why: b.about, button: "Install", done: there, busy: busy))
        s.append(Step(id: "signin", title: verify ? "Verify your \(b.account) account" : "Sign in to \(b.account)",
                      why: no?.page != nil && !verify ? "Once Google has verified your account, this turns green by itself. Or sign in with another account."
                          : no?.why ?? (b.id != "chatgpt" ? "Opens your browser to sign in with your own \(b.account) account. Wilco never sees your password."
                              : signedIn ? "You're using your ChatGPT plan." : "Opens your browser. There you let Wilco use your ChatGPT plan. Wilco never sees your password or your chats. OpenAI's page says it hasn't verified Wilco: that's expected."),
                      button: verify ? "Open the page" : b.id == "chatgpt" ? "Continue with ChatGPT" : "Sign in", done: there && signedIn))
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
        if walking, waitingOn == "ax", far == .someApps, lastReach == .nothing, !keepsSomeApps, !listening() { speakAloud(words.spoken) }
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
        return "One step at a time."
    }
    func act(_ id: String) {
        opened = id
        switch id {
        case "move": moveToApplications()
        case "tools":
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select"); p.arguments = ["--install"]; try? p.run()
        case "program":
            // The maker's own installer, run as the person, into ~/.local/bin.
            let b = brain
            installing.insert(b.id); refresh()
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/bash")
            // Without pipefail, no internet looks like success. The first start is the slow one (see ask), so it belongs to this step.
            p.arguments = ["-c", "set -o pipefail; curl -fsSL \(b.installer) | bash && { '\(userHome)/.local/bin/\(b.command)' --version; true; }"]
            p.environment = ProcessInfo.processInfo.environment.merging(["CODEX_NON_INTERACTIVE": "1"]) { $1 }      // OpenAI's asks nothing then
            let log = home + "/install-\(b.id).log"; fm.createFile(atPath: log, contents: nil)
            if let fh = FileHandle(forWritingAtPath: log) { p.standardOutput = fh; p.standardError = fh }
            p.terminationHandler = { [weak self] q in DispatchQueue.main.async {
                self?.installing.remove(b.id); self?.refresh()
                if q.terminationStatus != 0 {
                    let a = NSAlert(); a.messageText = "\(b.program) did not install"
                    a.informativeText = "Check your internet connection and try again. Details are in \(log)."; a.runModal()
                }
            } }
            do { try p.run() } catch { installing.remove(b.id) }
        case "signin":
            // The program's own sign-in, in Terminal so its browser step and messages show. Wilco reads only "signed in: yes or no".
            lastSignIn = Date(); lastSignInCheck = .distantPast
            if brain.id == "gemini" {
                if let page = googleSaysNo?.page, !openedPage { openedPage = true; NSWorkspace.shared.open(page); return }
                openedPage = false
                for f in [googleLetIn, googleUsed] { try? fm.removeItem(atPath: f) }; atGoogle.off = nil            // it may be another account from now on
            }
            if brain.id == "chatgpt" {               // Wilco's own sign-in, so no Terminal
                atOpenAI.signIn { [weak self] in self?.lastSignInCheck = .distantPast; self?.refresh() }
                refresh(); return
            }
            let b = brain, cmd = home + "/sign-in-to-\(b.account.lowercased()).command"
            try? "#!/bin/zsh\nexport PATH=\"\(searchPath(b.path()))\"\nclear\necho 'Signing in to \(b.account). Your browser will open: sign in there, then come back to Wilco.'\n\"\(b.path() ?? b.command)\" \(b.login)\necho\necho 'Done. You can close this window.'\n".write(toFile: cmd, atomically: true, encoding: .utf8)
            chmod(cmd, 0o755)
            NSWorkspace.shared.open(URL(fileURLWithPath: cmd))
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
    private var moving = false
    func moveToApplications() {
        if moving { return }
        moving = true; defer { moving = false }
        let dest = "/Applications/Wilco.app", fresh = dest + ".new"
        do {
            // The copy first: when it fails (a full disk), the Wilco that is there stays, and goes on listening.
            try? fm.removeItem(atPath: fresh)
            try fm.copyItem(atPath: Bundle.main.bundlePath, toPath: fresh)
            if fm.fileExists(atPath: dest) { try fm.trashItem(at: URL(fileURLWithPath: dest), resultingItemURL: nil) }
            try fm.moveItem(atPath: fresh, toPath: dest)
            let goOn = endOtherWilcos(all: true).map { ["--args", "-goOn", $0] } ?? []
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-n", dest] + goOn; try p.run()
            NSApp.terminate(nil)
        } catch {
            try? fm.removeItem(atPath: fresh)
            let a = NSAlert(); a.messageText = "Drag Wilco into Applications"
            a.informativeText = "Wilco could not move itself (\(error.localizedDescription)). In Finder, drag Wilco into the Applications folder, then open it from there."
            a.runModal()
        }
    }
}

/// What an AI takes and where what Wilco sends it goes, with the way to its maker's own page.
struct AboutAI: View {
    let brain: Brain
    @ObservedObject var google = atGoogle
    @ObservedObject var openAI = atOpenAI
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(brain.words).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("What \(brain.maker) does with it") { NSWorkspace.shared.open(URL(string: brain.page)!) }.buttonStyle(.link)
            if brain.id == "chatgpt", chatgptSignedIn() == true {
                if ai.id != "chatgpt" {
                    Text("You're signed in to ChatGPT.").foregroundStyle(.secondary)
                } else if defaults.bool(forKey: "chatgptTold") {
                    Text("Using ChatGPT plan").foregroundStyle(.secondary)
                } else {                // once, as OpenAI asks; not a box in front, which a voice alone can't close
                    HStack(spacing: 6) {
                        Text("You're using your ChatGPT plan.")
                        Button("Got it") { openAI.objectWillChange.send(); defaults.set(true, forKey: "chatgptTold") }
                    }
                }
                Button("Manage usage") { NSWorkspace.shared.open(URL(string: "https://chatgpt.com/settings/usage")!) }.buttonStyle(.link)
                Button("Sign out of ChatGPT") { openAI.signOut() }.buttonStyle(.link).disabled(openAI.leaving)
            } else if brain.id == "chatgpt", let no = openAI.no {
                Text(no).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if brain.id == "gemini", fm.fileExists(atPath: googleUsed) || fm.fileExists(atPath: googleLetIn) {        // somebody is signed in
                Button("Turn that off in my Google account") { google.turnOff() }.buttonStyle(.link).disabled(google.asking)
                if google.asking || google.off != nil {
                    Text(google.asking ? "One moment\u{2026}" : google.off == true
                         ? "It's off now, for your whole Google account, so in Antigravity too. You can turn it on again in Antigravity's settings: Enable Telemetry."
                         : "That didn't work. Check your internet connection and try again.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// Under the voice in Settings, once ChatGPT's own is picked.
struct AboutChatgptVoice: View {
    @ObservedObject var codex = atCodex
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(ai.id == "chatgpt"
                 ? "What Wilco says goes to OpenAI, which says it. It comes about a second later than the Mac's voice, uses your ChatGPT plan, and has one speed. If it doesn't work, you hear the Mac's voice."
                 : "\(ai.name) does the work now, so you hear the Mac's voice: what \(ai.name) says doesn't go to OpenAI.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if ai.id == "chatgpt", codex.signedIn == false {
                Text(codex.waiting ? "Go on in your browser\u{2026}" : "The voice needs a sign-in of its own, to OpenAI's program Codex.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(codex.waiting ? "Open the page again" : "Sign in for the voice") { codex.signIn() }
            }
        }
        .onAppear { codex.look() }
    }
}

struct SetupView: View {
    @ObservedObject var setup: Setup
    var tallest = (NSScreen.main?.visibleFrame.height ?? 800) - 32          // what the title bar leaves
    let start: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Set up Wilco").font(.title2.bold())
                    Text(setup.walking ? "A few minutes, once." : "A few minutes, once. Each step turns green by itself.").foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Read steps aloud", isOn: Binding(get: { speakSetup }, set: { speakSetup = $0; if !$0 { setupSpeech?.terminate() } }))
                    .toggleStyle(.switch).controlSize(.small).font(.callout)
            }
            if !setup.walking {      // while it goes step by step only the step that is up is there
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "hand.raised").foregroundStyle(.secondary).padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Can't use a mouse or trackpad yet? macOS asks for a few clicks here, before Wilco can help. Someone can click them for you, or Apple's Voice Control can: say \"Click\" and the button's name.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    voiceControl
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10).background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Which AI does the thinking?").font(.headline)
                    Spacer()
                    Picker("Which AI does the thinking?", selection: Binding(get: { setup.brain.id }, set: { setup.pick($0) })) {
                        ForEach(brains, id: \.id) { Text($0.name).tag($0.id) }
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                AboutAI(brain: setup.brain).font(.callout)
            }
            }
            if let g = setup.guide { guided(g) } else if setup.walking { waitingForDownloads } else {
            ViewThatFits(in: .vertical) {
                list
                ScrollViewReader { to in ScrollView { list }.onChange(of: setup.waitingOn) { _, step in withAnimation { to.scrollTo(step, anchor: .center) } } }
            }
            }
            Divider()
            HStack {
                Text(setup.foot)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if setup.allDone {
                    Button("Start Wilco") { start() }.keyboardShortcut(.defaultAction).controlSize(.large)
                } else {
                    if setup.walking { voiceControl; Button("Show all steps") { setup.stopWalking() }.controlSize(.large) }
                    else { Button("Set up everything") { setup.setUpEverything() }.keyboardShortcut(.defaultAction).controlSize(.large) }
                }
            }
        }
        .padding(22)
        .frame(width: 640)
        .frame(maxHeight: tallest)
    }
    var voiceControl: some View {
        Button(setup.walking ? "Can't click? Open Voice Control" : "Open Voice Control") {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?VoiceControl")!)
        }.buttonStyle(.link).font(.callout)
    }
    /// The walk: only the step that is up, large, and what to press.
    func guided(_ g: Setup.Guide) -> some View {
        let at = setup.steps.filter(\.done).count + 1      // in the order they are done, which isn't the list's
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                Text("Step \(at) of \(setup.steps.count)").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(1...setup.steps.count, id: \.self) { n in Circle().fill(n < at ? Color.green : n == at ? Color.accentColor : Color.secondary.opacity(0.25)).frame(width: 8, height: 8) }
            }.accessibilityElement(children: .combine)
            Text(g.title).font(.title.bold()).fixedSize(horizontal: false, vertical: true)
            ForEach(Array(g.todo.enumerated()), id: \.offset) { i, t in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    if g.todo.count > 1 { Text("\(i + 1)").font(.title3.bold()).foregroundStyle(Color.accentColor).frame(width: 18) }
                    Text(LocalizedStringKey(t)).font(.title3).fixedSize(horizontal: false, vertical: true)
                }.accessibilityElement(children: .combine)
            }
            Text("Wilco goes on by itself when that's done.").foregroundStyle(.secondary)
            HStack(spacing: 10) {
                if !g.stuck.isEmpty { Text(g.stuck).foregroundStyle(.secondary) }
                Button(g.button) { setup.unstick() }.controlSize(.large)
                if setup.waitingOn == "ax", let other = setup.steps.first(where: { $0.id == "ax" })?.other { Button(other) { setup.keepSomeApps(!keepsSomeApps) }.controlSize(.large) }
            }
            if !g.note.isEmpty { Text(LocalizedStringKey(g.note)).font(.callout).fixedSize(horizontal: false, vertical: true) }
        }.padding(18).frame(maxWidth: .infinity, alignment: .leading).background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
    }
    var waitingForDownloads: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Downloading what Wilco needs").font(.title.bold())
            HStack(alignment: .firstTextBaseline, spacing: 10) { ProgressView().controlSize(.small); Text(LocalizedStringKey(setup.waits)).font(.title3).fixedSize(horizontal: false, vertical: true) }
        }.padding(18).frame(maxWidth: .infinity, alignment: .leading).background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
    }
    /// The steps. On a screen too small for all of them they scroll, to the one that is up by themselves, and the button that
    /// starts it all stays in sight.
    var list: some View {
        VStack(alignment: .leading, spacing: 14) {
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
        }
    }
}

/// As high as what is in it. Left to itself it opened at the least height the steps can scroll in, and none of them showed
/// (0.2.0 to 0.2.2, found 25 Dec 2026).
func setUpWindow(_ m: Setup, done: @escaping () -> Void) -> NSWindow {
    let c = NSHostingController(rootView: SetupView(setup: m, start: done)); c.sizingOptions = [.preferredContentSize]
    let w = NSWindow(contentViewController: c)
    w.title = "Wilco"; w.styleMask = [.titled, .closable]; w.isReleasedWhenClosed = false
    return w
}

// ---------------------------------------------------------------- the Settings window
// ---------------------------------------------------------------- the person's own commands and keys
/// What they say, and what it stands for. commands.py reads the same file, and writes it when a command is made by voice.
final class OwnCommands: ObservableObject {
    struct Row: Identifiable, Equatable {
        let id = UUID()
        var fields: [String: String] = [:]
        var say: String { get { fields["say"] ?? "" } set { fields["say"] = newValue } }
        var what: String { get { fields["do"] ?? "" } set { fields["do"] = newValue } }
        var whole: Bool { ![say, what].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty } }
    }
    @Published var rows: [Row] = []
    private let file = home + "/commands.json"
    private var seen: Date?
    private var written: [[String: String]] = []
    private var onDisk: Date? { (try? fm.attributesOfItem(atPath: file))?[.modificationDate] as? Date }
    private var others: [Any] = []          // lines this list has no use for: they stay in the file
    private func read() -> [[String: String]]? {
        guard let raw = fm.contents(atPath: file).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [Any] else { return nil }
        let good = raw.map { (($0 as? [String: Any]) ?? [:]).compactMapValues { $0 as? String } }
        let usable = good.map { $0["say"] != nil && $0["do"] != nil }
        others = zip(raw, usable).filter { !$0.1 }.map(\.0)
        return zip(good, usable).filter(\.1).map(\.0)
    }
    private func words(_ fields: [String: String]) -> String { (fields["say"] ?? "").lowercased().filter { $0.isLetter || $0.isNumber } }
    /// Words Wilco has a use for itself (hear.py's needed() knows all of them): a command by such a name would never run.
    static let taken: Set<String> = ["yes", "yeah", "yep", "yup", "ok", "okay", "sure", "sure thing", "confirm", "correct", "that's right", "do it", "go ahead", "go for it",
                                     "press it", "yes please", "yes do it", "yes go ahead", "yes okay", "yes confirm", "yes press it", "yes yes",
                                     "no", "nope", "nah", "never", "not now", "don't", "stop", "stop it", "cancel", "wait", "hold on", "hang on", "never mind", "nevermind", "forget it",
                                     "abort", "go to sleep", "stop listening", "new command", "change the ai", "switch the ai", "use another ai",
                                     "hang up", "hang up now", "goodbye", "end the call", "mute", "wake up", "again", "repeat", "say that again"]

    init() { look() }

    /// Made by voice while the window is open: it shows up here, and what is half typed stays.
    func look() {
        let now = onDisk
        guard now != seen else { return }
        seen = now
        guard let read = now == nil ? [] : read() else { return }            // it can't be read: what was there stays
        written = read
        guard written != rows.filter(\.whole).map(\.fields) else { return }
        rows = written.map { fields in rows.first { $0.fields == fields } ?? Row(fields: fields) } + rows.filter { !$0.whole }
    }
    func save() {
        var whole = rows.filter(\.whole).map(\.fields)
        guard whole != written else { return }
        let disk = read()
        if let now = onDisk, now != seen || disk == nil {               // the voice has just written, too: neither loses the other's
            if let disk {
                let typed = Set(whole.filter { !written.contains($0) }.map(words))          // changed on both sides: what they typed just now counts
                let new = disk.filter { !written.contains($0) && !whole.contains($0) && !typed.contains(words($0)) }, gone = written.filter { !disk.contains($0) }
                rows = rows.filter { !gone.contains($0.fields) } + new.map { Row(fields: $0) }
                whole = rows.filter(\.whole).map(\.fields)
            } else {                                     // somebody wrote it by hand, and a comma is wrong: theirs is kept
                let old = home + "/commands (unreadable).json"
                try? fm.removeItem(atPath: old); try? fm.copyItem(atPath: file, toPath: old)
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: others + whole, options: [.prettyPrinted, .withoutEscapingSlashes]) else { return }
        try? fm.createDirectory(atPath: home, withIntermediateDirectories: true)
        guard (try? data.write(to: URL(fileURLWithPath: file), options: .atomic)) != nil else { return }
        written = whole
        seen = onDisk
    }
}

struct OwnCommandsSection: View {
    @ObservedObject var own: OwnCommands

    var body: some View {
        Section("Your own commands") {
            ForEach($own.rows) { $row in
                HStack(spacing: 8) {
                    TextField("When I say", text: $row.say, prompt: Text("Lights out")).frame(width: 150)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Wilco does", text: $row.what, prompt: Text("Pause the music and close every window"))
                    Button { own.rows.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Remove this command")
                        .accessibilityLabel("Remove the command \(row.say)")
                }
                .labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.leading)
                if OwnCommands.taken.contains(row.say.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .!?,"))) {
                    Text("Wilco needs \u{201C}\(row.say)\u{201D} itself. Please choose other words.").font(.footnote).foregroundStyle(.orange)
                }
            }
            Button("Add a command") { own.rows.append(OwnCommands.Row()) }
            Text("Say the words on the left, and Wilco does what is on the right. You can make one by voice, too: say \u{201C}New command.\u{201D} Before anything is sent, bought or deleted, Wilco still asks you.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .onChange(of: own.rows) { _, _ in own.save() }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in own.look() }
    }
}

/// A key of their own: press the button, then the key, or let the switch press it. Only this window hears it.
final class KeyCatcher: ObservableObject {
    @Published var catching = false
    @Published var hint = ""
    private var monitor: Any?
    static let names: [UInt16: String] = [53: "Esc", 36: "Return", 48: "Tab", 49: "Space", 51: "Delete", 117: "Forward Delete", 76: "Enter", 115: "Home", 119: "End",
        116: "Page Up", 121: "Page Down", 123: "\u{2190}", 124: "\u{2192}", 125: "\u{2193}", 126: "\u{2191}", 122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
        98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20"]

    func start(_ got: @escaping (_ key: String, _ name: String) -> Void) {
        stop(); catching = true; hint = ""
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let mods: [(NSEvent.ModifierFlags, String, String)] = [(.control, "ctrl", "\u{2303}"), (.option, "option", "\u{2325}"), (.shift, "shift", "\u{21E7}"), (.command, "cmd", "\u{2318}")]
            let held = mods.filter { event.modifierFlags.contains($0.0) }
            let special = KeyCatcher.names[event.keyCode]
            // A letter alone would stop Wilco whenever somebody types it.
            if special == nil, !held.contains(where: { $0.1 != "shift" }) {
                self.hint = "A letter needs \u{2303}, \u{2325} or \u{2318} with it."
                return nil
            }
            let name = special ?? (event.charactersIgnoringModifiers ?? "?").uppercased()
            self.stop()
            got((held.map(\.1) + ["#\(event.keyCode)"]).joined(separator: "+"), held.map(\.2).joined() + name)
            return nil
        }
    }
    func stop() {
        monitor.map(NSEvent.removeMonitor); monitor = nil; catching = false
    }
}

struct StoppingSection: View {
    @AppStorage("stopKey") var stopKey = ""
    @AppStorage("stopKeyName") var stopKeyName = ""
    @ObservedObject var catcher: KeyCatcher

    var body: some View {
        Section("Stopping") {
            Picker("Key that stops it", selection: Binding(get: { stopKey }, set: { pick in
                if pick == "?" { catcher.start { key, name in stopKeyName = name; stopKey = ["#53": "", "#105": "f13"][key] ?? key } } else { catcher.stop(); stopKey = pick }
            })) {
                Text("Esc").tag(""); Text("F13, for a switch or a spare key").tag("f13")
                if !["", "f13", "off"].contains(stopKey) { Text(stopKeyName.isEmpty ? stopKey : stopKeyName).tag(stopKey) }
                Text("Another key\u{2026}").tag("?"); Text("No key").tag("off")
            }
            if catcher.catching {
                HStack {
                    Text(catcher.hint.isEmpty ? "Press the key now, or let your switch press it." : catcher.hint)
                    Spacer()
                    Button("Cancel") { catcher.stop() }
                }
            }
            Text("It works while Wilco is busy, asking or talking. The rest of the time the key does what it always does. You can also say \u{201C}stop\u{201D}, or press the button on the pill.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

struct SettingsView: View {
    @AppStorage("anyApp") var anyApp = true
    @AppStorage("ai") var aiNow = "claude"
    @AppStorage("aiNext") var aiNext = ""
    @AppStorage("model") var model = "sonnet"
    @AppStorage("geminiModel") var geminiModel = "gemini-4-hydrogen-low"
    @AppStorage("chatgptModel") var chatgptModel = "gpt-6.2-sol"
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
    @AppStorage("stopKey") var stopKey = ""
    let voices: [String]
    @ObservedObject var own: OwnCommands
    @ObservedObject var catcher: KeyCatcher
    var pick: (String) -> Void = { _ in }         // another AI
    var setUp: () -> Void = {}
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
                Picker("AI", selection: Binding(get: { aiNext.isEmpty ? aiNow : aiNext }, set: { pick($0) })) {
                    ForEach(brains, id: \.id) { Text($0.name).tag($0.id) }
                }
                if let next = nextAI {
                    HStack {
                        Text("\(next.name) isn't set up yet. Until it is, \(ai.name) goes on.")
                        Spacer()
                        Button("Set up \(next.name)…") { setUp() }
                    }
                }
                if let other = brains.first(where: { $0.id != ai.id }) {
                    Text("Or say it: \u{201C}Change the AI to \(other.name).\u{201D} That works for one that is set up here already.").font(.footnote).foregroundStyle(.secondary)
                }
                Picker("\(ai.name) model", selection: ["gemini": $geminiModel, "chatgpt": $chatgptModel][ai.id] ?? $model) {
                    ForEach(ai.models, id: \.id) { Text($0.label).tag($0.id) }
                }
                ForEach(brains, id: \.id) { AboutAI(brain: $0).font(.footnote) }
            }
            Section("Its name and voice") {
                TextField("Its name (wakes to \u{201C}Hey ...\u{201D})", text: $name, prompt: Text("Wilco"))
                Picker("Voice", selection: $voice) {
                    Text("The Mac's spoken-content voice").tag("")
                    ForEach(voices, id: \.self) { Text($0).tag($0) }
                    if hasChatgptVoice, ai.id == "chatgpt" || voice == chatgptVoice { Text("ChatGPT's voice").tag(chatgptVoice) }
                    Text("Don't speak").tag("-")
                }
                if voice == chatgptVoice { AboutChatgptVoice().font(.footnote) }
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
            OwnCommandsSection(own: own)
            StoppingSection(catcher: catcher)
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
        .onChange(of: [anyApp ? "1" : "0", model, geminiModel, chatgptModel, voice, rate, name, theme, textScale, mark, glow ? "1" : "0", sounds ? "1" : "0",
                       patience, pause, sleepMin, closeMin, minLevel, yes, confirmS, stopKey]) { _, _ in changed() }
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
    /// It ended because it was asked to. Should another one start in its place? Then what it is told, as `back` in make.
    var goesOn: () -> String? = { nil }
    var stopFile = ""                             // the screen tool looks for it between two steps
    var waits: [Double] = [1, 5, 15, 60, 300]
    var settled: Double = 120                     // it ran this long: earlier ends no longer count

    enum By { case itself, hand }                 // who wants it to start: a word from a person counts like a hand

    private(set) var process: Process?
    private var input: FileHandle?, asked = false, changed = false
    private var again: DispatchWorkItem?, soon = 0, startedAt = Date(), was = "listening"
    var running: Bool { process != nil }
    var waiting: Bool { again != nil }

    /// Nil, or why it could not start.
    @discardableResult func start(_ back: String? = nil, by: By = .itself) -> Error? {
        guard process == nil else { return nil }
        again?.cancel(); again = nil
        if back == nil || by == .hand { soon = 0; was = "listening" }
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
    /// The app is closing: at most three seconds, and one or two more when something hangs.
    func quit(wait: Bool = true) {
        again?.cancel(); again = nil
        guard let p = process else { return }
        process = nil
        try? input?.close()
        let deadline = Date().addingTimeInterval(wait ? 3 : 0)
        while p.isRunning && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        if p.isRunning { Runner.endRest(of: p.processIdentifier, stopFile: stopFile) }      // with all it had started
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
        if new || !wanted, meant, let back = goesOn() { start(back, by: .hand); return }      // a yes counts, with a new setting too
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
        for (signal, tries) in [(SIGTERM, 40), (SIGKILL, 100)] {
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
        try? fm.removeItem(atPath: heardFile)        // left by a Wilco that was killed, or by a Mac that was switched off
        keepOutOfBackups(home + "/run")
        item.button?.image = markIcon(filled: false)
        item.button?.toolTip = "Wilco"
        let menu = NSMenu(); menu.delegate = self; menu.autoenablesItems = false
        item.menu = menu
        runner.make = { [unowned self] in self.listener($0) }
        runner.tell = { [unowned self] in self.setStatus($0) }
        runner.state = { [unowned self] in self.status }
        runner.stopFile = NSTemporaryDirectory() + "vd-stop-" + overlayId
        runner.keepsEnding = { if voice != "-" { sayAloud("Wilco keeps stopping. I'll keep trying, and tell you when it's back.") } }
        runner.goesOn = { [unowned self] in self.anotherAI() }
        // The pill's news, mirrored here: what state it is in, in words.
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("vd.overlay." + overlayId), object: nil, queue: .main) { [weak self] note in
            guard let self, let s = note.object as? String, let d = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else { return }
            if let st = d["status"] as? String, !st.isEmpty, d["level"] == nil { self.setStatus(st) }
        }
        let needs = missing()
        if translocated || !needs.isEmpty || !defaults.bool(forKey: "setUp") || defaults.bool(forKey: "setupWalking") {
            defaults.set(true, forKey: "setUp")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.welcome(); self.setupModel?.byHand = .distantPast }     // nobody has asked for it
        }
        let goOn = defaults.string(forKey: "goOn")                  // an older Wilco listened until this one took its place
        opener.wanted = { (listensWhenOpened || goOn != nil) && !translocated }      // that copy has to move to Applications first
        opener.alone = { NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").count < 2 }
        opener.missing = { [unowned self] in self.toListen(self.missing()) }
        opener.start = { [unowned self] in if !self.somethingWaits { self.setupWindow?.close() }; takeOver(); return self.runner.start(goOn) == nil }
        opener.say = { if voice != "-" { sayAloud($0) } }
        opener.begin(toListen(needs))
    }
    var somethingWaits = false                     // it listens, and the setup window stays open for what is still to do
    /// What it still needs before it can listen, in plain words.
    func toListen(_ needs: [Need]) -> [String] {
        somethingWaits = needs.contains(where: \.later)
        return needs.filter { !$0.later }.map(\.what) + (!anyApp && chosenApps.isEmpty ? ["choose the apps it may use, in its menu"] : [])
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
        if hasChatgptVoice, ai.id == "chatgpt" {
            let it = NSMenuItem(title: "ChatGPT's voice", action: #selector(pickVoice(_:)), keyEquivalent: ""); it.target = self
            it.representedObject = chatgptVoice; it.state = voice == chatgptVoice ? .on : .off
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

        let modelItem = NSMenuItem(title: "\(ai.name) model", action: nil, keyEquivalent: "")
        let mm = NSMenu()
        for (m, label) in ai.models {
            let it = NSMenuItem(title: label, action: #selector(pickModel(_:)), keyEquivalent: ""); it.target = self
            it.representedObject = m; it.state = model == m ? .on : .off
            mm.addItem(it)
        }
        mm.addItem(.separator())
        add(mm, "Use another AI…", #selector(showSettings))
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
        add(menu, "Show what it heard", #selector(openHeard))
        menu.addItem(.separator())
        add(menu, "Quit Wilco", #selector(quit), key: "q")
    }
    @discardableResult func add(_ m: NSMenu, _ t: String, _ a: Selector, key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: t, action: a, keyEquivalent: key); it.target = self; m.addItem(it); return it
    }

    // ---- setup: what is missing, in plain words
    /// `later`: it listens all the same.
    struct Need { let what: String; let fix: String; var later = false; let act: () -> Void }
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
        // What the AI needs. If it can't work and another one is picked, as in a first setup: what that one needs, if anything.
        if let own = needs(of: ai), var n = nextAI.map(needs) ?? own { n.later = own.later; out.append(n) }
        if !pythonReady() {
            out.append(Need(what: "Apple's command line tools", fix: "Wilco's listening runs on them") {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select"); p.arguments = ["--install"]; try? p.run()
            })
        }
        return out
    }
    func needs(of b: Brain) -> Need? {
        if b.path() == nil { return Need(what: b.program, fix: "does the work; signs in with your \(b.account) account") { self.welcome() } }
        let yes = b.signedIn()
        if yes == true { worked(b) }
        if yes ?? true { return nil }
        // Google turns away the account Wilco has worked with so far. It listens all the same: websites, tabs, scrolling and sums need no
        // AI, gemini.py says what is wrong at every request, and there may be nobody who can press anything.
        if b.id == ai.id, b.id == "gemini", googleSaysNo != nil { return nil }
        // The same when a sign-in has run out: "Change the AI to Gemini." needs none either. In a first setup there is nothing to go on with.
        return Need(what: "Sign in to \(b.account)", fix: "with your own \(b.account) account", later: b.id == ai.id && hasWorked(b)) { self.welcome() }
    }
    func openSettings(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane)!)
    }

    var setupWindow: NSWindow?
    var setupModel: Setup?
    @objc func welcome() {
        if setupWindow == nil {
            let m = Setup(); setupModel = m
            m.onAllDone = { [weak self] in self?.setUpDone() }
            m.listening = { [weak self] in self?.runner.running ?? false }
            m.seen = { [weak self] in self?.setupWindow?.isVisible ?? false }
            setupWindow = setUpWindow(m) { [weak self] in self?.setUpDone() }
        } else if !(setupModel?.seen() ?? true) { setupModel?.openAgain() } else { setupModel?.refresh() }
        setupModel?.byHand = Date()
        NSApp.activate(ignoringOtherApps: true)
        setupWindow?.center(); setupWindow?.makeKeyAndOrderFront(nil)
    }

    /// Every step is done, and the person pressed "Start Wilco" or had asked for all of it.
    func setUpDone() {
        setupWindow?.close()
        guard runner.running else { start(); return }
        if nextAI != nil { takeOver(); restartIfRunning() }
    }

    // ---- choices
    /// Another AI. One that is set up takes over at once; for one that isn't, setup opens and the one before goes on.
    func pick(_ id: String) {
        let before = ai.id
        pickAI(id); takeOver()
        if nextAI != nil { welcome() } else if ai.id != before { settingsChanged() }
    }
    var settingsWindow: NSWindow?
    let own = OwnCommands(), keyCatcher = KeyCatcher()
    @objc func showSettings() {
        if settingsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(
                voices: goodVoices(), own: own, catcher: keyCatcher, pick: { [weak self] in self?.pick($0) }, setUp: { [weak self] in self?.welcome() }) { [weak self] in
                self?.settingsChanged()
            }))
            // Closed while it waits for a key: the next key pressed in another window of Wilco's is not that one.
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in self?.keyCatcher.stop() }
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
        if let v = macVoice, v != "-" { say("Hello. This is how I sound.", v) }
        if voice == chatgptVoice {               // without its sign-in, Settings has the button
            atCodex.look { [weak self] in if !$0 { self?.showSettings() } }
        }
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
    @objc func pickModel(_ s: NSMenuItem) { model = s.representedObject as? String ?? ai.models[0].id; restartIfRunning() }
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
    @objc func openHeard() {
        if !fm.fileExists(atPath: heardFile) {
            keepOutOfBackups(home + "/run")
            let off = ProcessInfo.processInfo.environment["VD_NO_LOG"] == "1"
            fm.createFile(atPath: heardFile, contents: Data((off ? "Nothing is written here: VD_NO_LOG=1 is set.\n" : "What Wilco hears is written here while it is open, and deleted when you quit it.\n").utf8))
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: heardFile))
    }

    // ---- listening
    @objc func start() {
        guard !runner.running else { return }
        takeOver()
        let needs = missing()
        if !needs.isEmpty { welcome() }
        guard needs.allSatisfy(\.later) else { return }
        if !anyApp && chosenApps.isEmpty {
            let a = NSAlert(); a.messageText = "Choose an app first"
            a.informativeText = "Wilco is set to use only the apps you choose. Pick some under \u{201C}Apps Wilco may use\u{201D} in its menu, or turn on Any app."
            a.runModal(); item.button?.performClick(nil); return
        }
        opener.end()
        endOtherWilcos(all: false)
        if let error = runner.start() {
            let a = NSAlert(); a.messageText = "Wilco could not start"; a.informativeText = error.localizedDescription; a.runModal()
        }
    }
    /// "Change the AI to Gemini.", and a yes: hear.py (change_ai) has left the name in a file of this Wilco's own, and ended.
    /// Nobody may be able to use their hands, so something starts in any case.
    func anotherAI() -> String? {
        let f = NSTemporaryDirectory() + "wilco-ai-" + overlayId
        guard let id = try? String(contentsOfFile: f, encoding: .utf8) else { return nil }
        try? fm.removeItem(atPath: f)
        guard let b = brains.first(where: { $0.id == id }), b.path() != nil else { return "kept" }
        worked(b)                                  // hear.py has just asked: somebody is signed in
        defaults.set(b.id, forKey: "ai"); defaults.removeObject(forKey: "aiNext")
        return "changed"
    }
    /// Its program, with the settings as they are now. No window from here: when it starts again by itself, nobody may be
    /// able to close one.
    func listener(_ back: String?) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = [helpers + "/talk.sh"] + (anyApp ? [] : chosenApps)
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = searchPath(ai.path())
        env["VD_LISTEN"] = "1"; env["VD_LISTEN_NOW"] = back == "paused" ? "0" : "1"; env["VD_HOME"] = home; env["VD_ID"] = overlayId
        env["VD_CAME_BACK"] = back; env["VD_HEARD"] = heardFile
        env["VD_AI"] = ai.id; env["VD_MODEL"] = model; env["VD_APP"] = Bundle.main.executablePath      // it asks this program which AIs are ready
        if let v = voice { if v == "-" { env["VD_SPEAK"] = "0" } else if v != chatgptVoice || ai.id == "chatgpt" { env["VD_VOICE"] = v } }
        for (k, e) in settingEnv { if let v = defaults.string(forKey: k), !v.isEmpty { env[e] = v } }
        for (k, e) in settingFlags where defaults.object(forKey: k) as? Bool == false { env[e] = "0" }
        if anyApp { env["VD_ANY"] = "1" }
        env.removeValue(forKey: "CLAUDECODE")
        let logURL = URL(fileURLWithPath: home + "/wilco.log"), noLog = env["VD_NO_LOG"] == "1"
        if noLog { p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice }
        if !noLog && !fm.fileExists(atPath: logURL.path) { fm.createFile(atPath: logURL.path, contents: nil) }
        if !noLog, let fh = try? FileHandle(forWritingTo: logURL) {
            // `write(contentsOf:)`, not `write`: on a full disk that one ended the app the moment it was told to listen.
            _ = try? fh.seekToEnd()
            let why = back.map { $0 == "changed" ? " with another AI" : $0 == "kept" ? " with the same AI" : " again (\($0))" } ?? ""
            try? fh.write(contentsOf: Data("\n--- \(Date()) start\(why): \(anyApp ? "any app" : chosenApps.joined(separator: ", ")) (\(ai.name), \(model))\n".utf8))
            p.standardOutput = fh; p.standardError = fh
        }
        p.environment = env
        return p
    }
    @objc func toggle() { runner.enter() }
    @objc func stop() { opener.end(); runner.stop() }
    func restartIfRunning() { runner.restart() }
    @objc func quit() { opener.end(); runner.quit(); NSApp.terminate(nil) }
    func applicationWillTerminate(_ n: Notification) { atCodex.end(); runner.quit(wait: false); try? fm.removeItem(atPath: heardFile) }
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
    let asItComes: [String: Any] = ["anyApp": true, "ai": "claude", "aiNext": "", "model": "sonnet", "voice": "", "rate": "", "name": "",
                                    "theme": "glass", "textScale": "1", "stopKey": ""]
    UserDefaults.standard.setVolatileDomain(asItComes, forName: UserDefaults.argumentDomain)
    let setup = Setup(); setup.timer?.invalidate()
    // A first run part of the way through: only Screen Recording and signing in are left.
    for (k, st) in setup.steps.enumerated() {
        setup.steps[k].done = !["screen", "signin"].contains(st.id)
        if st.id == "move" { setup.steps[k].done = true }
    }
    setup.steps.removeAll { $0.id == "move" || $0.id == "larynx" }
    setup.walking = true; setup.waitingOn = "screen"
    for dark in [false, true] {
        shoot(SetupView(setup: setup) {}, title: "Wilco", dark: dark, file: "setup-\(dark ? "dark" : "light").png")
        shoot(SettingsView(voices: goodVoices(), own: OwnCommands(), catcher: KeyCatcher()) {}.frame(height: 540, alignment: .top).clipped(), title: "Wilco Settings", dark: dark, file: "settings-\(dark ? "dark" : "light").png")
        UserDefaults.standard.setVolatileDomain(asItComes.merging(["stopKey": "ctrl+option+#1", "stopKeyName": "\u{2303}\u{2325}S"]) { $1 }, forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(asItComes, forName: UserDefaults.argumentDomain) }
        shoot(Form { OwnCommandsSection(own: OwnCommands()); StoppingSection(catcher: KeyCatcher()) }.formStyle(.grouped).frame(width: 640).fixedSize(horizontal: false, vertical: true),
              title: "Wilco Settings", dark: dark, file: "own-commands-\(dark ? "dark" : "light").png")
    }
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--check-file"), i + 1 < CommandLine.arguments.count {
    // open Wilco.app --args --check-file f: the same report, written to a file, as the app (not the terminal) sees it.
    freopen(CommandLine.arguments[i + 1], "w", stdout)
}
if CommandLine.arguments.contains("--stay") {
    // "Change the AI to Claude", while Claude does the thinking: one that was picked in Settings and isn't set up yet waits no longer.
    defaults.removeObject(forKey: "aiNext"); defaults.synchronize()
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--ready"), i + 1 < CommandLine.arguments.count {
    // Wilco --ready gemini: can that AI take over at once? "yes", "no" (nobody is signed in, or its maker says no) or
    // "missing"; nothing when its program gives no answer. For hear.py, before it asks whether to change to it.
    let b = brains.first { $0.id == CommandLine.arguments[i + 1] }, end = Date().addingTimeInterval(14)
    // Its program is there and hasn't answered yet (codex is asked for its version): that isn't "missing".
    while let b, b.path() == nil, !late.isEmpty, Date() < end { usleep(200_000) }
    guard let b, b.path() != nil else { print(late.isEmpty ? "missing" : ""); exit(0) }
    // --look: hear.py hasn't asked the person yet, so nobody's account is registered with Google for it.
    let look = b.id == "gemini" && CommandLine.arguments.contains("--look") ? { agySignedIn(onlyLook: true) } : b.signedIn
    var known = look()
    while known == nil && Date() < end { usleep(200_000); known = look() }
    print(known.map { $0 ? "yes" : "no" } ?? "")
    exit(0)
}
if CommandLine.arguments.contains("--check") || CommandLine.arguments.contains("--check-file") {
    // Wilco --check: what is missing, in words, and nothing on screen (for tests and for help by email).
    print("helpers: \(helpers)")
    print("home: \(home)")
    print("ai: \(ai.name)\(nextAI.map { ", then \($0.name) once it is set up" } ?? "")")
    print("claude: \(claudePath() ?? "missing")")
    print("speech: \(builtInSpeech ? "built into macOS" : larynxPath() ?? "missing: Larynx")")
    print("signed in to Claude: \(claudeSignedIn() ? "yes" : "no")")
    for b in [ai, nextAI].compactMap({ $0 }) where b.id != "claude" {
        print("\(b.id): \(b.path() ?? "missing")"); print("signed in to \(b.account): \(b.signedIn().map { $0 ? "yes" : "no" } ?? "no answer")")
    }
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
