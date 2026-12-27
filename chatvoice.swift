// chatvoice: plays ChatGPT's own voice (chatgpt_voice.py starts it). A web view nobody sees holds the connection, because
// macOS has WebRTC in there and nowhere else. It gets no microphone: what it sends is silence.
//
// In, one JSON a line:  {"answer": sdp}   {"play": least seconds the words need, "most": seconds}   {"mute": true}
// Out: offer (sdp), ready, armed, audio, quiet, timeout, loose (sound nobody asked for), lost (the line broke), error.
// VD_VOICE_SHUT=1 keeps the speaker shut, for tests: all else is the same.
import AppKit
import WebKit

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

final class Said: NSObject, WKScriptMessageHandler {
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let line = m.body as? String else { return }
        FileHandle.standardOutput.write((line + "\n").data(using: .utf8)!)
    }
}
// The page itself: its web process may be ended by macOS, and then nobody would ever hear of it.
final class Watch: NSObject, WKNavigationDelegate {
    func webViewWebContentProcessDidTerminate(_ w: WKWebView) { exit(3) }
}

let page = """
<!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; media-src mediastream: blob:"><script>
const shut = \(ProcessInfo.processInfo.environment["VD_VOICE_SHUT"] == "1");
const send = (event, more) => webkit.messageHandlers.w.postMessage(JSON.stringify({event, ...more}));
onerror = e => send('error', {why: String(e)}); onunhandledrejection = e => send('error', {why: String(e.reason)});
const pc = new RTCPeerConnection(), pull = new Audio(), ctx = new AudioContext();
// The voice only starts on a line that lives, so it gets silence.
const silence = ctx.createMediaStreamDestination(), zero = ctx.createConstantSource();
zero.offset.value = 0; zero.connect(silence); zero.start();
pc.addTrack(silence.stream.getAudioTracks()[0], silence.stream);
// The meter is clocked by the sound itself: a page nobody sees gets its timers once a second, and words would be cut.
const meter = ctx.createScriptProcessor(512, 1, 1), gate = ctx.createGain();
gate.gain.value = 0; gate.connect(ctx.destination); meter.connect(ctx.destination);      // the meter hands on nothing but silence
let keep, line = null, loose = 0;
pc.ontrack = ({track}) => {
  const s = new MediaStream([track]);
  pull.muted = true; pull.srcObject = s; pull.play().catch(e => send('error', {why: 'play: ' + e}));      // without it no sound comes in at all
  keep = ctx.createMediaStreamSource(s); keep.connect(meter); keep.connect(gate);
};
pc.onconnectionstatechange = () => { if (['failed', 'closed', 'disconnected'].includes(pc.connectionState)) send('lost') };
const channel = pc.createDataChannel('oai-events');
// Open is not ready: a line sent before OpenAI has begun the talk is swallowed (6 of 8), or answered. (Or 1.5 s, in case that is
// called something else one day.)
let told = 0;
channel.onopen = () => setTimeout(ready, 1500);
channel.onmessage = m => { try { if (JSON.parse(m.data).type === 'session.started') ready() } catch {} };
function ready() { if (!told++) send('ready') }
channel.onclose = () => send('lost');
meter.onaudioprocess = e => {
  const now = performance.now(), loud = e.inputBuffer.getChannelData(0).some(v => Math.abs(v) > 0.004);
  if (!line) {
    loose = loud ? loose + 1 : 0;
    if (loose === 8) send('loose');                             // a tenth of a second of it: not a click
    return;
  }
  if (loud) { if (!line.first) { line.first = now; send('audio') } line.last = now }
  // Between two sentences it is silent, too. The sooner it is for the words to have been said, the longer a silence has to be the end.
  const spoken = line.last - line.first, patience = spoken >= line.least * 1.6 ? 650 : spoken >= line.least ? 1200 : 2200;
  if (line.first ? now - line.last > patience || now - line.first > line.most : now - line.start > 8000) {
    const l = line; line = null; loose = 0; gate.gain.value = 0;
    send(l.first ? 'quiet' : 'timeout', {ms: Math.round(l.last - l.first), cut: !!l.first && now - l.last < 650});
  }
};
function command(m) {
  if (ctx.state !== 'running') ctx.resume();                    // what the app itself calls counts as a click
  if (m.answer) pc.setRemoteDescription({type: 'answer', sdp: m.answer});
  else if (m.mute) { gate.gain.value = 0; line = null }
  else if (m.play !== undefined) { gate.gain.value = shut ? 0 : 1; line = {start: performance.now(), first: 0, last: 0, least: m.play * 1000, most: m.most * 1000}; send('armed') }
}
(async () => {
  await pc.setLocalDescription(await pc.createOffer());
  if (pc.iceGatheringState !== 'complete') await new Promise(done => {
    pc.onicegatheringstatechange = () => pc.iceGatheringState === 'complete' && done(); setTimeout(done, 3000);
  });
  send('offer', {sdp: pc.localDescription.sdp});
})();
</script>
"""

let conf = WKWebViewConfiguration(), said = Said(), watch = Watch()
conf.userContentController.add(said, name: "w")
conf.websiteDataStore = .nonPersistent()
conf.mediaTypesRequiringUserActionForPlayback = []
conf.preferences.inactiveSchedulingPolicy = .none
let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 10, height: 10), configuration: conf)
web.navigationDelegate = watch
// WebKit starts no sound for a page that is in no window. This one is never put on the screen.
let home = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: true)
home.isReleasedWhenClosed = false
home.contentView = web
web.loadHTMLString(page, baseURL: URL(string: "https://localhost/"))

Thread.detachNewThread {
    while let line = readLine() {
        guard (try? JSONSerialization.jsonObject(with: Data(line.utf8))) is [String: Any] else { continue }      // it goes into the page as code
        DispatchQueue.main.async { web.evaluateJavaScript("command(\(line)); 0") }
    }
    exit(0)                                                     // whoever started it is gone
}
app.run()
