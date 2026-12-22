// ears: listen, and cut what is said into pieces at the pauses, for Wilco.
//   ears [--pause 800] [--out DIR]                 the default microphone, until stdin closes or "quit" arrives
//   ears --feed file.wav [--pace] [--pause 800] [--out DIR]   a recording instead (for tests); --pace plays it in real time
// Prints one JSON line per event: {"event":"ready"}, {"event":"speech"} when talking starts,
// {"event":"segment","path":...,"seconds":...,"silenceMs":...}, {"event":"muted"}, {"event":"listening"}, {"event":"end"}.
// stdin takes "mute", "unmute" and "quit". While muted nothing is kept, not even the sound level. "distrust" and "trust":
// whether to go by the voice filter (see Listener).
// Each segment is a 16 kHz mono WAV in --out; whoever reads it deletes it. Nothing else is written anywhere.
// The pause rule is plain sound level against what the room sounds like without speech; beside a machine, where the Mac's
// own voice filter hears somebody (Listener).
import AVFoundation
import Foundation
import Speech

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func say(_ d: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: d), let s = String(data: data, encoding: .utf8) else { return }
    print(s)
}

let rate = 16_000.0
let frame = 160                                          // 10 ms at 16 kHz
let pauseMs = Int(opt("--pause") ?? "800") ?? 800        // this much quiet ends a piece
// Early send (17 Dec): after this much quiet, hand over what was said so far as an "early" piece, once per piece,
// and keep listening. The listener sends it if it reads as a finished sentence; if it was sent, the final piece
// carries only what came after it ("rest"). 0 = off.
let earlyMs = Int(opt("--early") ?? "0") ?? 0
let minLevel = Float(ProcessInfo.processInfo.environment["VD_MIN_LEVEL"] ?? "") ?? 0.004   // the quietest sound that can be speech
let startMs = 80                                         // this much sound, within startWindowMs, starts one
let startWindowMs = 120                                  // (18 Dec: was 120 ms with no dip allowed; a soft "Yes." was never heard)
let preRollMs = 250                                      // kept from just before the sound started
let minSpeechMs = 80                                     // as much as starts a piece: a soft "Stop." has ~0.15 s of loud sound; a cough is dropped later as empty or filler
let maxPieceMs = 30_000                                  // a piece never runs longer than this
let outDir = opt("--out") ?? NSTemporaryDirectory()
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

let overlayName = (ProcessInfo.processInfo.environment["VD_OVERLAY"] ?? "").isEmpty ? "" : "vd.overlay." + ProcessInfo.processInfo.environment["VD_OVERLAY"]!
/// What the room sounds like when nobody speaks, and so how loud speech has to be.
///
/// In a quiet room speech is 2.8 times the floor, and at least minLevel; the floor follows the quiet frames.
/// That alone fails next to a machine (22 Dec: an air compressor, a fan, a vacuum cleaner 9 dB below the voice): its
/// hum is over the line from the start, so no frame is ever quiet, the floor never follows, and a piece ran to its
/// 30 s limit. So: when two seconds go by without one quiet moment, the room is noisy, and speech is what stands out
/// from the quietest moment of those two seconds and from how the noise itself goes up and down.
/// The same rule, with its tests, is in windows/src/cutter.rs: change both.
struct Room {
    var floor: Float = 0.003            // the level of the quiet frames, moved slowly
    var spread: Float = 0               // how far those frames stray from it
    var noisy = false
    private var tenth: [Float] = []     // the last 100 ms, as power
    var low: Float = 0                  // the quietest 100 ms of the last two seconds
    private var lows: [(at: Int, level: Float)] = []   // 100 ms levels that can still be the quietest of the last two seconds
    private var at = 0
    /// The level this frame has to be over to count as speech.
    mutating func need(_ rms: Float) -> Float {
        at += 1
        tenth.append(rms * rms)
        if tenth.count > 10 { tenth.removeFirst() }
        let now = (tenth.reduce(0, +) / Float(tenth.count)).squareRoot()
        while let last = lows.last, last.level >= now { lows.removeLast() }
        lows.append((at, now))
        if lows[0].at + 200 <= at { lows.removeFirst() }
        low = lows[0].level
        noisy = at > 50 && low > (noisy ? minLevel * 0.6 : minLevel)
        return noisy ? max(low * 1.5, floor + spread * 3, minLevel) : max(floor * 2.8, minLevel)
    }
    /// A frame nobody spoke in.
    mutating func learn(_ rms: Float) {
        floor = max(0.0008, min(floor * 0.995 + rms * 0.005, 0.05))
        spread = spread * 0.995 + abs(rms - floor) * 0.005
    }
}

/// The pause rule. Fed 10 ms frames of 16 kHz mono samples, in order.
final class Cutter {
    var room = Room()
    var inSpeech = false
    var quietRun = 0, speechFrames = 0
    var recent: [(loud: Bool, level: Float)] = []   // for the last startWindowMs
    var lately: [Bool] = []             // loud or not, for the last 80 ms
    var heard: [Float] = []             // the levels of the open piece, frame by frame
    var judged: Float = 0               // the level they were judged by
    var clear = 0                       // how many of its frames were clearly loud: twice what speech needs
    var ring: [Float] = []              // the last preRollMs of sound, while nothing is being kept
    var piece: [Float] = []
    var earlyAt: Int? = nil             // where the early piece was cut, in samples of `piece`
    var speechAtEarly = 0
    var onSpeech: () -> Void = {}
    var onShort: (Int) -> Void = { _ in }
    var onPiece: ([Float], Int, [Float]?, Int) -> Void = { _, _, _, _ in }
    var onEarly: ([Float], Int) -> Void = { _, _ in }

    /// One frame and its level. `speech`: whether somebody speaks in it, when that is known from something else than
    /// how loud it is.
    func feed(_ f: ArraySlice<Float>, _ rms: Float, speech: Bool? = nil) {
        // Speech is well above the floor and above an absolute minimum; the floor follows quiet stretches only.
        // 18 Dec: 2.8x and 0.004 (were 3.2x and 0.006). Measured on recorded short answers made 26 dB quieter over
        // light room noise: a soft "Yes." peaked at 0.0069 and "Stop." at 0.0056, so the old minimum missed them.
        // VD_MIN_LEVEL raises the minimum again (0.006 was the old one) in a room with a TV or radio on: the lower
        // minimum also hears a voice in the background about 30 dB down (measured 18 Dec).
        let need = speech == nil ? room.need(rms) : 0, loud = speech ?? (rms > need)
        if !loud, speech == nil { room.learn(rms) }
        lately.append(loud)
        if lately.count > 8 { lately.removeFirst() }
        if inSpeech, room.noisy, need > judged * 1.2 { judgeAgain(need) }
        if !inSpeech {
            ring.append(contentsOf: f)
            if ring.count > Int(rate) * preRollMs / 1000 { ring.removeFirst(ring.count - Int(rate) * preRollMs / 1000) }
            recent.append((loud, rms))
            if recent.count > startWindowMs / 10 { recent.removeFirst() }
            let loudRun = recent.filter { $0.loud }.count        // loud frames in the window: a short dip no longer resets it
            if loud && loudRun * 10 >= startMs {
                inSpeech = true; piece = ring; ring = []; quietRun = 0; speechFrames = loudRun
                heard = recent.map { $0.level }; judged = need; recent = []
                clear = heard.filter { $0 > need * 2 }.count
                onSpeech()
            }
            return
        }
        piece.append(contentsOf: f); heard.append(rms)
        if loud { speechFrames += 1 }
        if rms > need * 2 { clear += 1 }
        // One or two loud frames are a key, a click, a valve, not a voice that goes on: they no longer hold a piece open
        // (22 Dec: somebody typing nearby kept every request open). Except when nothing in the piece was clearly loud
        // yet: a very soft voice only peeks over the line now and then (8 of 120 were cut in two without this).
        let peeking = speech == nil && !room.noisy && clear < 8
        if loud && (peeking || lately.filter({ $0 }).count >= 3) { quietRun = 0 } else { quietRun += 1 }
        if earlyMs > 0, earlyMs < pauseMs, earlyAt == nil, quietRun * 10 == earlyMs, speechFrames * 10 >= minSpeechMs {
            let keepTail = Int(rate) * 300 / 1000
            let trailing = quietRun * frame
            earlyAt = piece.count; speechAtEarly = speechFrames
            onEarly(Array(piece.prefix(piece.count - max(0, trailing - keepTail))), quietRun * 10)
        }
        if quietRun * 10 >= pauseMs || piece.count >= Int(rate) * maxPieceMs / 1000 { close() }
    }
    /// The room turns out to be louder than it was taken for: what was kept so far is judged again by what counts as
    /// speech in it. A machine that was switched on is dropped; somebody who spoke over it is kept, and may have
    /// finished already.
    func judgeAgain(_ need: Float) {
        judged = need
        speechFrames = heard.reduce(0) { $0 + ($1 > need ? 1 : 0) }
        quietRun = heard.reversed().prefix { $0 <= need }.count
        if speechFrames * 10 >= minSpeechMs { return }
        onShort(speechFrames * 10)
        ring = Array(piece.suffix(Int(rate) * preRollMs / 1000))
        reset()
    }
    func reset() {
        inSpeech = false; recent = []; piece = []; heard = []
        speechFrames = 0; quietRun = 0; earlyAt = nil; speechAtEarly = 0
    }
    func close() {
        guard inSpeech else { return }
        // Keep a little of the quiet at the end; the speech model likes a clean stop.
        let keepTail = Int(rate) * 300 / 1000
        let trailing = quietRun * frame
        if trailing > keepTail { piece.removeLast(trailing - keepTail) }
        var rest: [Float]? = nil, restSpeech = 0
        if let at = earlyAt {
            restSpeech = (speechFrames - speechAtEarly) * 10
            rest = at < piece.count ? Array(piece[at...]) : []
        }
        if speechFrames * 10 >= minSpeechMs { onPiece(piece, quietRun * 10, rest, restSpeech) } else { onShort(speechFrames * 10) }
        reset()
    }
    func forget() { close(); ring = []; recent = []; lately = [] }
}

/// How loud 10 ms of sound are, without a constant that the microphone adds.
///
/// A webcam's turned out to add one (22 Dec, a Logitech C270: 0.0078 on every sample, in a room whose own sound was
/// 0.0016). That is no sound at all, but it counted as one that never stops, so a voice 12 dB softer than usual was
/// never heard: 0 of 120 requests, where the same room without the constant gave 117. The constant is the average of
/// about the last second. Only the measuring leaves it out; the recording stays as it is. (Taking away everything
/// below 20 Hz did as much, but made every click longer; below 80 Hz cost deep, soft voices 9 of 120.)
/// The same in windows/src/cutter.rs: change both.
struct Loudness {
    private(set) var constant = 0.0
    private var n = 0.0
    mutating func of(_ f: ArraySlice<Float>) -> Float {
        var sum = 0.0
        for v in f {
            n = min(n + 1, rate)
            constant += (Double(v) - constant) / n
            let x = Double(v) - constant
            sum += x * x
        }
        return Float((sum / Double(max(f.count, 1))).squareRoot())
    }
}

/// Apple's own voice isolation (what the Mac's microphone menu calls Voice Isolation): sound goes in, and only the voice in
/// it comes out, 94 ms later. Part of macOS, runs on this Mac: about 2 % of one core and 10 MB while it runs (M6, 22 Dec).
/// Its high quality setting needs macOS 15. nil when it is missing or will not start.
final class VoiceFilter {
    static let lag = 9                  // frames from sound in to voice out
    private let unit: AUAudioUnit, sound: AVAudioPCMBuffer, voice: AVAudioPCMBuffer
    private var time = AudioTimeStamp()
    init?() {
        guard #available(macOS 15, *) else { return nil }
        let kind = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_AUSoundIsolation,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1), let u = try? AUAudioUnit(componentDescription: kind),
              let what = u.parameterTree?.parameter(withAddress: AUParameterAddress(kAUSoundIsolationParam_SoundToIsolate)),
              let a = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frame)),
              let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frame)) else { return nil }
        what.value = AUValue(kAUSoundIsolationSoundType_HighQualityVoice)
        do {
            try u.inputBusses[0].setFormat(format); try u.outputBusses[0].setFormat(format)
            u.inputBusses[0].isEnabled = true; u.outputBusses[0].isEnabled = true
            try u.allocateRenderResources()
        } catch { return nil }
        unit = u; sound = a; voice = b
        sound.frameLength = AVAudioFrameCount(frame); voice.frameLength = AVAudioFrameCount(frame)
        time.mFlags = .sampleTimeValid
    }
    /// How loud the voice was, `lag` frames before this one. nil: it failed.
    func level(after f: ArraySlice<Float>) -> Float? {
        let from = sound.floatChannelData![0], to = voice.mutableAudioBufferList
        for (i, x) in f.enumerated() { from[i] = x }
        to.pointee.mBuffers.mDataByteSize = UInt32(frame * 4)
        var flags = AudioUnitRenderActionFlags()
        let failed = unit.renderBlock(&flags, &time, AUAudioFrameCount(frame), 0, to) { _, _, n, _, list in
            if list.pointee.mBuffers.mData == nil { list.pointee.mBuffers.mData = UnsafeMutableRawPointer(from) }
            else { memcpy(list.pointee.mBuffers.mData!, from, Int(n) * 4) }
            return noErr
        }
        time.mSampleTime += Double(frame)
        guard failed == noErr, let out = to.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self) else { return nil }
        var s: Float = 0
        for i in 0..<frame { s += out[i] * out[i] }
        return s.isFinite ? (s / Float(frame)).squareRoot() : nil
    }
}

/// Listens in two ways side by side (22 Dec). `plain` goes by how loud it is: right in a quiet room, and for every voice.
/// But beside a ventilator, an oxygen machine or a dishwasher the machine itself comes and goes as loudly as somebody
/// speaking. `voice` goes by where Apple's voice filter hears somebody: right beside machines, but it misses some hoarse
/// and whispered voices, and in a crowd it hears everybody.
///
/// So `plain` leads, and `voice` takes the lead only once the room has shown a machine (three sounds with no voice in
/// them within 20 seconds, a steady hum, or a noise that goes on where somebody just stopped speaking), only while it hears
/// nobody between requests (a crowd), and only while it is trusted: a sound it hears no voice in is still handed on,
/// marked "voice": false, and when there were words in it after all, whoever reads this says "distrust". Three, not two:
/// a chair and a cup in a quiet room cost a hoarse voice 3 of 12 requests.
/// Measured on 1,944 requests in 25 noisy rooms (made-up noise, 20 to 0 dB below the voice): 1,017 cut out whole and in
/// time with the rule before 22 Dec, 1,623 with `plain` alone, 1,750 with both.
final class Listener {
    let plain = Cutter(), voice = Cutter()
    private(set) var loudness = Loudness()
    func newMicrophone() { loudness = Loudness() }      // another one adds another constant, or none
    private var filter: VoiceFilter?
    private(set) var voiceLeads = false
    private var trusted = true, muted = false
    private struct Frame { var sound: [Float]; var level: Float; var loud: Bool }
    private var past: [Frame] = []      // the last second, for a filter that was at rest
    private var late: [Frame] = []      // what the filter has been given and not yet answered for
    private var running = false, still = 0
    private var voiceFloor: Float = 0.0008
    private var near: [Float] = []      // the last 30 ms of sound, as power
    private var frames = 0              // how many the filter has answered for
    private var voicedPiece = false     // `voice` heard somebody during the piece `plain` has open
    private var filteredPiece = false   // the filter ran for all of that piece
    private var noises: [Int] = []      // when a piece without a voice ended, in the last 20 seconds
    private var emptyRun = 0, voiceRun = 0, steadyRun = 0, lastNoise = -100_000
    private var empties: [Bool] = []
    private var others: Float = 0       // how much of the time a voice is heard while nothing stands out: other people
    private var levelFrames = 0

    init(useFilter: Bool) {
        filter = useFilter ? VoiceFilter() : nil
        plain.onSpeech = { [unowned self] in
            voicedPiece = voice.inSpeech; filteredPiece = filter != nil
            if !voiceLeads { say(["event": "speech"]) }
        }
        plain.onShort = { [unowned self] ms in if !voiceLeads { say(["event": "short", "loudMs": ms]) } }
        plain.onEarly = { [unowned self] in if !voiceLeads { early($0, $1, 0) } }
        plain.onPiece = { [unowned self] samples, silence, rest, restSpeech in
            if filteredPiece, !voicedPiece {
                noises.append(frames)
                if voiceLeads { segment(samples, silence, nil, 0, voice: false, aside: true) } else { segment(samples, silence, rest, restSpeech, voice: false) }
            } else if !voiceLeads { segment(samples, silence, rest, restSpeech, voice: filteredPiece ? true : nil) }
        }
        voice.onSpeech = { [unowned self] in voicedPiece = true; if voiceLeads { say(["event": "speech"]) } }
        voice.onShort = { [unowned self] ms in if voiceLeads { say(["event": "short", "loudMs": ms]) } }
        voice.onEarly = { [unowned self] in if voiceLeads { early($0, $1, VoiceFilter.lag) } }
        voice.onPiece = { [unowned self] in if voiceLeads { segment($0, $1, $2, $3, voice: true, late: VoiceFilter.lag) } }
    }

    func feed(_ f: ArraySlice<Float>) {
        if muted { return }
        let rms = loudness.of(f)
        // The pill's waveform (17 Dec): about 30 levels a second, only when a pill is listening for them.
        levelFrames += 1
        if !overlayName.isEmpty, levelFrames % 3 == 0 {
            DistributedNotificationCenter.default().postNotificationName(Notification.Name(overlayName), object: "{\"level\":\(rms)}", userInfo: nil, deliverImmediately: true)
        }
        plain.feed(f, rms)
        guard filter != nil else { return }
        let now = Frame(sound: Array(f), level: rms, loud: plain.lately.last ?? false)
        // In a quiet room the filter rests: it starts with a sound (and is given the second before it), and stops
        // five seconds after the last one.
        if running { filtered(now) } else {
            past.append(now)
            if past.count > 100 { past.removeFirst() }
            if plain.inSpeech || plain.room.noisy {
                running = true; still = 0
                let before = past; past = []
                for p in before { filtered(p) }
            }
        }
        if running {
            still = plain.inSpeech || voice.inSpeech || plain.room.noisy || voiceLeads ? 0 : still + 1
            if still > 500 { running = false }
        }
    }

    /// One more frame through the filter, and who leads after it.
    private func filtered(_ f: Frame) {
        guard let filter = filter else { return }                   // it failed a moment ago
        guard let out = filter.level(after: f.sound[...]) else { return failed() }
        late.append(f)
        if late.count <= VoiceFilter.lag { return }
        let was = late.removeFirst()
        frames += 1
        // The voice has to stand out from what the filter leaves of the noise, and the sound itself from the room.
        near.append(was.level * was.level)
        if near.count > 3 { near.removeFirst() }
        let sound = (near.reduce(0, +) / Float(near.count)).squareRoot()
        let somebody = out > max(0.004, voiceFloor * 2.8) && (!plain.room.noisy || sound > plain.room.low * 1.2)
        if !somebody { voiceFloor = max(0.0008, min(voiceFloor * 0.995 + out * 0.005, 0.05)) }
        voice.feed(was.sound[...], was.level, speech: somebody)

        let empty = was.loud && !somebody
        voiceRun = somebody ? voiceRun + 1 : 0
        emptyRun = voiceRun >= 3 ? 0 : emptyRun + (empty ? 1 : 0)
        empties.append(empty)
        if empties.count > 12 { empties.removeFirst() }
        if empty, empties.filter({ $0 }).count >= 8 { lastNoise = frames }
        steadyRun = plain.room.noisy && plain.room.spread < plain.room.floor * 0.2 ? steadyRun + 1 : 0
        others += ((somebody && !plain.inSpeech ? 1 : 0) - others) / 1000
        noises.removeAll { frames - $0 > 2000 }

        if !voiceLeads {
            if trusted, !voice.inSpeech, others < 0.05, noises.count >= 3 || (plain.room.noisy && emptyRun >= 200) || steadyRun >= 300 {
                plain.close()                                   // what it has open is handed on as it is
                lead(voice: true); lastNoise = frames
            }
        } else if !plain.inSpeech, others > 0.25 || (!voice.inSpeech && (!trusted || (steadyRun == 0 && frames - lastNoise > 4000))) {
            voice.close()
            lead(voice: false); noises = []; emptyRun = 0
        }
    }
    private func lead(voice v: Bool) {
        voiceLeads = v
        say(["event": "leads", "by": v ? "voice" : "loudness"])
    }
    private func failed() {
        filter = nil; running = false; late = []
        if voiceLeads { voice.close(); lead(voice: false) }
        say(["event": "leads", "by": "loudness", "why": "the voice filter failed"])
    }
    func trust(_ t: Bool) { trusted = t }

    func close() { voice.close(); plain.close() }
    func setMuted(_ m: Bool) {
        if m {
            voice.forget(); plain.forget(); past = []; late = []        // what the filter still owes for them is thrown away
        }
        muted = m
        say(["event": m ? "muted" : "listening"])
    }
    /// The end of a recording is silence that never ends: close what is open.
    func finish() {
        let quiet = [Float](repeating: Float(loudness.constant), count: frame)
        for _ in 0..<(pauseMs / 10 + 1 + VoiceFilter.lag) { feed(quiet[...]) }
    }
}

func writeWav(_ samples: [Float], to path: String) -> Bool {
    var data = Data()
    func u32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
    func u16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
    let bytes = UInt32(samples.count * 2)
    data.append("RIFF".data(using: .ascii)!); u32(36 + bytes); data.append("WAVEfmt ".data(using: .ascii)!)
    u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate) * 2); u16(2); u16(16)
    data.append("data".data(using: .ascii)!); u32(bytes)
    var pcm = [Int16](repeating: 0, count: samples.count)
    for (i, x) in samples.enumerated() { pcm[i] = Int16(max(-1, min(1, x)) * 32767) }
    pcm.withUnsafeBytes { data.append(contentsOf: $0) }
    return FileManager.default.createFile(atPath: path, contents: data)
}

var pieceCount = 0
/// `voice`: whether the voice filter heard somebody in it; nil when there is no filter. `aside`: a sound beside the
/// one that is listened to, handed on only in case there are words in it. `late`: how many frames ago it ended.
func segment(_ samples: [Float], _ silence: Int, _ rest: [Float]?, _ restSpeech: Int, voice: Bool? = nil, aside: Bool = false, late: Int = 0) {
    pieceCount += 1
    let path = (outDir as NSString).appendingPathComponent("piece-\(getpid())-\(pieceCount).wav")
    var ev: [String: Any] = ["event": "segment", "path": path, "seconds": Double(samples.count) / rate,
                             "silenceMs": silence, "at": Date().timeIntervalSince1970 - Double(late) / 100]
    if let v = voice { ev["voice"] = v }
    if aside { ev["aside"] = true }
    if let rest = rest {
        ev["early"] = true; ev["restSpeechMs"] = restSpeech
        let restPath = (outDir as NSString).appendingPathComponent("piece-\(getpid())-\(pieceCount)-rest.wav")
        if restSpeech >= 200, writeWav(rest, to: restPath) { ev["restPath"] = restPath }
    }
    if writeWav(samples, to: path) { say(ev) }
}
func early(_ samples: [Float], _ silence: Int, _ late: Int) {
    let path = (outDir as NSString).appendingPathComponent("piece-\(getpid())-\(pieceCount + 1)-early.wav")
    if writeWav(samples, to: path) {
        say(["event": "early", "path": path, "seconds": Double(samples.count) / rate, "silenceMs": silence,
             "at": Date().timeIntervalSince1970 - Double(late) / 100])
    }
}
let listener = Listener(useFilter: !args.contains("--serve") && !args.contains("--status") && ProcessInfo.processInfo.environment["VD_VOICE_FILTER"] != "0")

/// Turns any input format into 16 kHz mono and hands it to the listener in 10 ms frames.
final class Feeder {
    var converter: AVAudioConverter?
    var carry: [Float] = []
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    func take(_ buffer: AVAudioPCMBuffer) {
        if converter == nil || converter!.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: target) }
        guard let conv = converter else { return }
        let cap = AVAudioFrameCount(Double(buffer.frameLength) * rate / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
        var given = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true; status.pointee = .haveData; return buffer
        }
        guard let p = out.floatChannelData?[0] else { return }
        carry.append(contentsOf: UnsafeBufferPointer(start: p, count: Int(out.frameLength)))
        var i = 0
        while i + frame <= carry.count { listener.feed(carry[i..<(i + frame)]); i += frame }
        carry.removeFirst(i)
    }
}
let feeder = Feeder()
let audioQueue = DispatchQueue(label: "ears")   // the listener is touched only from here


if args.contains("--serve") {
  if #unavailable(macOS 26) { say(["event": "error", "message": "speech to text needs macOS 26 or later; install Larynx"]); exit(5) }
  if #available(macOS 26, *) {
    // ears --serve (18 Dec): speech to text with the Mac's own on-device recognizer (SpeechAnalyzer, macOS 26+), so
    // Wilco needs no other app. The same JSON lines as `larynx serve`: {"cmd":"transcribe","path":...,"id":n} in,
    // {"id":n,"text":...} out. The English model is part of macOS; if it is missing it is downloaded once.
    let locale = Locale(identifier: ProcessInfo.processInfo.environment["VD_LOCALE"] ?? "en-US")
    let ready = DispatchSemaphore(value: 0)
    var failure: String?
    Task {
        do {
            let probe = SpeechTranscriber(locale: locale, preset: .transcription)
            if let req = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
                say(["event": "installing", "what": "the Mac's English speech model"])
                try await req.downloadAndInstall()
            }
        } catch { failure = "\(error)" }
        ready.signal()
    }
    ready.wait()
    if let f = failure { say(["event": "error", "message": "speech recognition is not available: \(f)"]); exit(5) }
    say(["event": "ready", "engine": "apple"])
    while let line = readLine() {
        guard let d = line.data(using: .utf8), let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let path = m["path"] as? String else { continue }
        let id = m["id"] ?? 0
        let done = DispatchSemaphore(value: 0)
        var text = "", err: String?
        let t0 = Date()
        Task {
            do {
                let tr = SpeechTranscriber(locale: locale, preset: .transcription)
                let analyzer = SpeechAnalyzer(modules: [tr])
                let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
                async let words: String = {
                    var s = ""
                    for try await r in tr.results { s += String(r.text.characters) }
                    return s
                }()
                if let last = try await analyzer.analyzeSequence(from: file) { try await analyzer.finalizeAndFinish(through: last) }
                else { await analyzer.cancelAndFinishNow() }
                text = try await words
            } catch { err = "\(error)" }
            done.signal()
        }
        done.wait()
        var out: [String: Any] = ["id": id, "text": text.trimmingCharacters(in: .whitespaces), "ms": Int(Date().timeIntervalSince(t0) * 1000)]
        if let e = err { out["error"] = e }
        say(out)
    }
    exit(0)
  }
}
if args.contains("--status") {
    // Never prompts: only reads what macOS already decided for the app this was started from.
    print(["notDetermined", "restricted", "denied", "authorized"][AVCaptureDevice.authorizationStatus(for: .audio).rawValue],
          AVCaptureDevice.default(for: .audio)?.localizedName ?? "no microphone")
    exit(0)
}
if let dir = opt("--feed-dir") {
    // Tests: a folder that recordings are dropped into one at a time, like a person who speaks, waits for the answer,
    // then speaks again. Between recordings it hears real-time silence. Each one is renamed .played once heard, so a
    // restart of ears (hear.py mutes it while it speaks) never hears it twice. A file named STOP ends it.
    say(["event": "ready", "source": "folder", "pauseMs": pauseMs])
    let fmt = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    let quiet = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 1600)!; quiet.frameLength = 1600
    while !FileManager.default.fileExists(atPath: dir + "/STOP") {
        autoreleasepool {       // without it each look at the folder stays in memory: 6 MB an hour in the overnight test
            let next = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".wav") }.sorted().first
            if let n = next, let file = try? AVAudioFile(forReading: URL(fileURLWithPath: dir + "/" + n)) {
                try? FileManager.default.moveItem(atPath: dir + "/" + n, toPath: dir + "/" + n + ".played")
                let chunk = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
                while let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk), (try? file.read(into: buf)) != nil, buf.frameLength > 0 {
                    audioQueue.sync { feeder.take(buf) }
                    Thread.sleep(forTimeInterval: Double(buf.frameLength) / file.processingFormat.sampleRate)
                }
            } else {
                audioQueue.sync { feeder.take(quiet) }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
    }
    say(["event": "end"])
    exit(0)
}
if let feed = opt("--feed") {
    // A recording, read in 100 ms chunks as fast as possible.
    guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: feed)) else { say(["event": "error", "message": "cannot read \(feed)"]); exit(2) }
    say(["event": "ready", "source": "file", "pauseMs": pauseMs])
    let chunk = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
    if args.contains("--pace") {
        Thread { while let line = readLine() { let cmd = line.trimmingCharacters(in: .whitespaces); if cmd.hasSuffix("trust") { audioQueue.sync { listener.trust(cmd == "trust") } } } }.start()
    }
    while let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk), (try? file.read(into: buf)) != nil, buf.frameLength > 0 {
        audioQueue.sync { feeder.take(buf) }
        if args.contains("--pace") { Thread.sleep(forTimeInterval: Double(buf.frameLength) / file.processingFormat.sampleRate) }
    }
    audioQueue.sync { listener.finish() }
    say(["event": "end"])
    exit(0)
}

// stdin: mute / unmute / quit, trust / distrust (live only: a recording is read to its end whatever stdin does). Runs on its own thread; the listener is touched only from the audio queue.
Thread {
    while let line = readLine() {
        let cmd = line.trimmingCharacters(in: .whitespaces)
        audioQueue.sync {
            if cmd == "mute" { listener.setMuted(true) }
            if cmd == "unmute" { listener.setMuted(false) }
            if cmd == "distrust" || cmd == "trust" { listener.trust(cmd == "trust") }
        }
        if cmd == "quit" { audioQueue.sync { listener.close() }; say(["event": "end"]); exit(0) }
    }
    audioQueue.sync { listener.close() }
    say(["event": "end"]); exit(0)
}.start()
if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
    say(["event": "asking"])
    let asked = DispatchSemaphore(value: 0)
    AVCaptureDevice.requestAccess(for: .audio) { _ in asked.signal() }
    asked.wait()
}
guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
    say(["event": "error", "message": "no microphone permission for the app this was started from (System Settings > Privacy & Security > Microphone)"]); exit(3)
}
let engine = AVAudioEngine()
func startMicrophone() -> Error? {
    let input = engine.inputNode
    input.removeTap(onBus: 0)
    let format = input.outputFormat(forBus: 0)
    // No microphone at all (a Mac mini whose AirPods are in their case) has a format of zero, and a tap on it crashes.
    guard format.sampleRate > 0, format.channelCount > 0 else {
        return NSError(domain: "ears", code: 1, userInfo: [NSLocalizedDescriptionKey: "no microphone is connected"])
    }
    input.installTap(onBus: 0, bufferSize: 1600, format: format) { buf, _ in audioQueue.async { feeder.take(buf) } }
    do { try engine.start() } catch { return error }
    return nil
}
if let error = startMicrophone() { say(["event": "error", "message": "the microphone would not start: \(error.localizedDescription)"]); exit(4) }
say(["event": "ready", "source": "microphone", "pauseMs": pauseMs, "device": AVCaptureDevice.default(for: .audio)?.localizedName ?? "?"])
// 18 Dec: AirPods connecting, or another microphone becoming the default, stops the audio engine, and nothing said
// so: Wilco went deaf while the pill still said Listening. Start again on the new microphone, or say it failed.
NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
    audioQueue.sync { listener.close(); listener.newMicrophone(); feeder.converter = nil; feeder.carry = [] }
    engine.stop()
    var lastError: Error?
    for attempt in 0..<5 {
        if attempt > 0 { Thread.sleep(forTimeInterval: 0.4) }        // a new device can take a moment to settle
        lastError = startMicrophone()
        if lastError == nil { break }
    }
    if let error = lastError {
        say(["event": "error", "message": "the microphone changed and would not start again: \(error.localizedDescription)"])
    } else {
        say(["event": "ready", "source": "microphone", "pauseMs": pauseMs, "device": AVCaptureDevice.default(for: .audio)?.localizedName ?? "?", "restarted": true])
    }
}
RunLoop.main.run()
