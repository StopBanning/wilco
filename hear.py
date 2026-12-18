"""hear.py: the voice drive with nothing to press. Started by listen.sh (or `VD_LISTEN=1 talk.sh ...`).

Talk; when you pause, what you said goes to the agent on its own, and the pill at the top of the screen shows what was
heard and what is being done. Nothing is spoken back. In the terminal:
  Enter on an empty line   stop listening / listen again
  type words + Enter       send them instead of speaking
  Ctrl-C                   end
Saying "stop listening" stops listening (Enter starts it again); "hang up" ends the session.

Pieces: ./ears cuts the microphone at pauses into short WAV files; Larynx's own engine (`larynx serve`, from the
installed app, read-only: no history, no dictionary changes) turns each into text; one open Claude Code session
(stream-json) gets the text; the pill (`vd overlay`) shows the state. Each WAV is deleted as soon as it is read.

Test mode: --feed file.wav plays a recording in real time instead of the microphone, and --log f.jsonl records timings.
"""
import argparse, json, os, re, subprocess, sys, tempfile, threading, time, queue
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import instant
import wake as wakeword

ap = argparse.ArgumentParser()
ap.add_argument("--mcp-config", required=True)
ap.add_argument("--settings", required=True)
ap.add_argument("--model", default="sonnet")
ap.add_argument("--prompt", required=True, help="the system prompt, as text")
ap.add_argument("--overlay-id", default="")
ap.add_argument("--pause", default="800")
ap.add_argument("--early", default="400", help="send a finished sentence after this much quiet (ms); 0 = off")
ap.add_argument("--ears", default="", help="another ears build (tests)")
ap.add_argument("--dry", action="store_true", help="no agent: only log what would be sent (tests)")
ap.add_argument("--instant", default="1", help="run simple requests (new tab, open a site, a sum) without the agent; 0 = off")
ap.add_argument("--vd", default="", help="another vd build for instant commands (tests)")
ap.add_argument("--feed", default="")
ap.add_argument("--log", default="")
ap.add_argument("--quiet", action="store_true", help="no terminal chatter (tests)")
a = ap.parse_args()

HERE = os.path.dirname(os.path.abspath(__file__))
if not a.log and not a.feed and os.environ.get("VD_NO_LOG") != "1":
    # Live runs are timed by default: run/hear-live.jsonl, on this Mac only (VD_NO_LOG=1 to skip).
    a.log = os.path.join(HERE, "run", "hear-live.jsonl")
LARYNX = os.environ.get("VD_LARYNX") or next((p for p in (os.path.expanduser("~/Applications/Larynx.app/Contents/MacOS/larynx"),
    "/Applications/Larynx.app/Contents/MacOS/larynx") if os.path.exists(p)), "larynx")
SPOOL = os.path.join(HERE, "run", "ears")
os.makedirs(SPOOL, exist_ok=True)
for f in os.listdir(SPOOL):                      # pieces left by a run that was killed
    if f.endswith(".wav"):
        os.remove(os.path.join(SPOOL, f))

def out(s):
    if not a.quiet:
        print(s, flush=True)

def log(**d):
    if a.log:
        d["t"] = time.time()
        with open(a.log, "a") as fh:
            fh.write(json.dumps(d) + "\n")

def pill(**d):
    if a.overlay_id:
        args = [os.path.join(HERE, "vd"), "show", "--id", a.overlay_id]
        for k, v in d.items():
            args += ["--" + k, v]
        subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

# ---- the agent: one open Claude Code session
claude = None if a.dry else subprocess.Popen(
    ["claude", "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--no-chrome",
     "--mcp-config", a.mcp_config, "--strict-mcp-config", "--tools", "",
     "--allowedTools", "mcp__screen__look,mcp__screen__do,mcp__screen__use_app",
     "--setting-sources", "project", "--settings", a.settings, "--model", a.model, "--system-prompt", a.prompt],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1,
    env={k: v for k, v in os.environ.items() if k != "CLAUDECODE"})
busy = threading.Event()
done_here = []                   # instant commands since the agent last heard from us: told to it with the next message
sent_at = {}
pending = [0]
last_out = [time.time()]

# ---- stop: a spoken "stop" or the pill's stop button ends what the agent is doing, at once
STOP_FILE = os.path.join(tempfile.gettempdir(), "vd-stop-" + a.overlay_id) if a.overlay_id else None
STOP_WORDS = {"stop", "stop it", "stop that", "stop stop", "stop now", "cancel", "cancel that", "never mind", "nevermind",
              "wait stop", "no stop", "abort"}
stop_seen = [False]

def clear_stop():
    stop_seen[0] = False
    if STOP_FILE:
        try:
            os.remove(STOP_FILE)
        except OSError:
            pass

def stop_now(why):
    """Nothing more is pressed (the screen tool checks the stop file before every step) and the agent's turn is
    interrupted, the way Claude Code's own Esc does it."""
    stop_seen[0] = True
    hush()
    if STOP_FILE and not os.path.exists(STOP_FILE):
        open(STOP_FILE, "w").write(why)
    while not words.empty():
        try:
            words.get_nowait()
        except queue.Empty:
            break
    was_busy = busy.is_set()
    if claude is not None and was_busy:
        claude.stdin.write(json.dumps({"type": "control_request", "request_id": "stop-%d" % int(time.time() * 1000),
                                       "request": {"subtype": "interrupt"}}) + "\n")
        claude.stdin.flush()
    log(event="stop", why=why, was_busy=was_busy)
    out("  Stopped.")
    pill(state="ready", status="Stopped")
    speak("Stopped.")

import atexit
atexit.register(clear_stop)          # leave no stop file behind

# ---- speaking (17 Dec): answers, questions and "Stopped" are said out loud, for people who can't see the screen.
# The microphone is muted while it speaks and a moment after (the speakers would otherwise be heard as the person),
# so a spoken "stop" can't cut it short; the pill's stop button can. With VoiceOver on, VoiceOver says it instead, in
# the person's own voice and speed. VD_SPEAK=0 turns it off (the speaker races set that); VD_VOICE / VD_RATE pick the
# voice and words per minute for macOS's say (default: the voice chosen in System Settings, Spoken Content).
SPEAK = os.environ.get("VD_SPEAK", "1") != "0"
speak_q = queue.Queue()
speaking = [None]
speech_on = threading.Event()        # set while it speaks and for the echo's tail after

def voiceover_on():
    return subprocess.run(["pgrep", "-xq", "VoiceOver"]).returncode == 0

def for_speech(text):
    """The words worth saying: no markdown, the first sentence, and the next only while it all stays short (about
    eight seconds of speech); the rest stays on screen."""
    t = re.sub(r"[*_`#>|]+", "", text)
    t = re.sub(r"\s+", " ", t).strip()
    parts = re.split(r"(?<=[.?!])\s+", t)
    said = ""
    for part in parts:
        if said and len(said) + len(part) > 140:
            break
        said = (said + " " + part).strip()
    if len(said) > 200:
        said = said[:200].rsplit(" ", 1)[0] + "."
    return said

def speak(text):
    if SPEAK and text:
        speak_q.put(for_speech(text))

# Sounds: a soft tick when it has your request, a chime when it needs
# you, and a sound as it falls asleep and wakes, so a person who isn't looking at the pill still knows. Quiet, macOS's
# own sounds. VD_SOUNDS=0 turns them off. The tick plays at once (the person may still be talking); the others go
# through the speaker, with the microphone shut, like speech.
SOUNDS = os.environ.get("VD_SOUNDS", "1") != "0"
SOUND_FILES = {"heard": "Tink", "needs": "Glass", "asleep": "Bottle", "awake": "Pop"}

def sound_cmd(name):
    return ["afplay", "-v", "0.3", "/System/Library/Sounds/%s.aiff" % SOUND_FILES[name]]

def earcon(name):
    if not SOUNDS:
        return
    if name == "heard":
        subprocess.Popen(sound_cmd(name), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    else:
        speak_q.put(("sound", name))

def hush():
    while not speak_q.empty():
        try:
            speak_q.get_nowait()
        except queue.Empty:
            break
    p = speaking[0]
    if p is not None and p.poll() is None:
        p.kill()

def ears_say(cmd):
    e = ears
    if e is not None and e.poll() is None:
        try:
            e.stdin.write(cmd + "\n"); e.stdin.flush()
        except Exception:
            pass

def speaker():
    while True:
        text = speak_q.get()
        speech_on.set()
        ears_say("mute")
        if isinstance(text, tuple):                                  # a sound
            speaking[0] = subprocess.Popen(sound_cmd(text[1]), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            speaking[0].wait(); time.sleep(0.2)
            if speak_q.empty():
                speech_on.clear()
                if listening.is_set():
                    ears_say("unmute")
            continue
        vo = voiceover_on()
        t0 = time.time()
        log(event="speak_start", text=text, how="voiceover" if vo else "say")
        if vo:
            pill(json=json.dumps({"announce": text}))
            time.sleep(min(20, 0.6 + len(text.split()) / 2.6))      # VoiceOver gives no "done": a fair guess at its pace
        else:
            cmd = ["say"] + (["-v", os.environ["VD_VOICE"]] if os.environ.get("VD_VOICE") else []) + \
                  (["-r", os.environ["VD_RATE"]] if os.environ.get("VD_RATE") else []) + ["--", text]
            speaking[0] = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            speaking[0].wait()
        time.sleep(0.3)                                             # the room's echo dies away
        log(event="speak_end", ms=round((time.time() - t0) * 1000))
        if speak_q.empty():
            speech_on.clear()
            if listening.is_set():
                ears_say("unmute")

threading.Thread(target=speaker, daemon=True).start()

# ---- asking first (17 Dec): the screen tool waits for the person's yes before anything that can spend, send or
# delete. It writes the question to the confirm file; what the microphone hears next answers it. Only a whole short
# "yes" counts as yes, never a sentence that has "yes" in it; anything that starts with no, don't, stop or cancel is no.
CONFIRM_FILE = os.path.join(tempfile.gettempdir(), "vd-confirm-" + a.overlay_id) if a.overlay_id else None
ANSWER_FILE = os.path.join(tempfile.gettempdir(), "vd-answer-" + a.overlay_id) if a.overlay_id else None
confirm = [None]                     # the question waiting for an answer: {"nonce", "question"}
YES = {"yes", "yeah", "yep", "yup", "yes please", "yes do it", "yes go ahead", "do it", "go ahead", "go for it", "sure",
       "okay", "ok", "yes okay", "confirm", "yes confirm", "press it", "yes press it", "correct", "that's right", "yes yes"}
NO_START = {"no", "nope", "nah", "don't", "dont", "stop", "cancel", "wait", "never", "not"}

YES_NAMED = os.environ.get("VD_YES") == "named"     # the yes must name the action: "yes, delete"

def yes_or_no(text, word=""):
    words = [w for w in re.sub(r"[^\w' ]", " ", text.lower()).split() if w not in ("um", "uh", "erm")]
    if not words:
        return None
    named = word and words[0] in ("yes", "yeah", "yep", "yup", "okay", "ok", "sure") and word in words[1:] and \
        not any(w in NO_START for w in words[1:])
    if named or (not YES_NAMED and " ".join(words) in YES):
        return "yes"
    if words[0] in NO_START or words[:2] == ["do", "not"]:
        return "no"
    return None

def answer_confirm(ans, text):
    c = confirm[0]
    if not c or not ANSWER_FILE:
        return
    tmp = ANSWER_FILE + ".tmp"
    open(tmp, "w").write(c["nonce"] + " " + ans)
    os.replace(tmp, ANSWER_FILE)
    confirm[0] = None
    log(event="confirm_answer", answer=ans, text=text)
    out("> " + text + ("   (yes: doing it)" if ans == "yes" else "   (no: not done)"))

def watch_stop_button():
    while STOP_FILE:
        time.sleep(0.1)
        if not stop_seen[0] and os.path.exists(STOP_FILE):
            if busy.is_set() or confirm[0]:
                stop_now("button")
            else:                                           # nothing running: the button puts the listening to sleep
                clear_stop()
                log(event="stop_button_idle")
                fall_asleep("stop button")
        c = None
        if CONFIRM_FILE and os.path.exists(CONFIRM_FILE):
            try:
                c = json.load(open(CONFIRM_FILE))
            except (OSError, ValueError):
                c = None
        if c and (not confirm[0] or confirm[0]["nonce"] != c.get("nonce")):
            if not asked_nonces or asked_nonces[-1] != c.get("nonce"):
                asked_nonces.append(c.get("nonce"))
                confirm[0] = c
                log(event="confirm_asked", question=c.get("question"))
                earcon("needs")
                out("  " + c.get("question", "") + " (" + (c.get("hint") or "Say yes or no.").lower().rstrip(".") + ")")
                speak(c.get("question", "") + " " + (c.get("hint") or "Say yes or no."))
        elif not c and confirm[0]:
            log(event="confirm_closed")                     # answered on screen, timed out, or stopped
            confirm[0] = None
            hush()                                          # don't go on asking a question that is answered

asked_nonces = []

def ask(text, source):
    clear_stop()
    if done_here and source != "instant-fallback":
        text = "(Already done for the person just now, without you: " + "; ".join(done_here) + ".)\n" + text
        done_here.clear()
    n = len(sent_at) + 1
    sent_at[n] = time.time()
    log(event="sent", n=n, text=text, source=source, busy=busy.is_set())
    if claude is None:
        out("> would send: " + text)
        return
    busy.set()
    pending[0] += 1
    claude.stdin.write(json.dumps({"type": "user", "message": {"role": "user", "content": text}}) + "\n")
    claude.stdin.flush()

def read_claude():
    if claude is None:
        return
    for line in claude.stdout:
        last_out[0] = time.time()
        try:
            m = json.loads(line)
        except ValueError:
            continue
        if m.get("type") == "result":
            # Measured (Claude Code 2.1.351): a message sent while a task runs is folded into that task, which then
            # ends with ONE result. So a result means the agent is idle, however many messages went in.
            pending[0] = 0
            busy.clear()
            said = (m.get("result") or "").strip()
            log(event="result", text=said, turns=m.get("num_turns"), ms=m.get("duration_ms"), pending=pending[0])
            if said in ("-", "…", "...", ""):
                if not stop_seen[0]:
                    ignored_run[0] += 1
                    if ignored_run[0] >= SLEEP_IGNORED:
                        fall_asleep("%d in a row not for it" % ignored_run[0])
            else:
                busy_now()
            if said and said not in ("-", "…", "..."):
                out("  " + said)
                if not stop_seen[0]:
                    speak(said)
            if stop_seen[0]:
                pill(state="ready", status="Stopped")
            elif listening.is_set():
                pill(state="ready", status="Listening")
    out("(the agent stopped)")
    os._exit(0)

# ---- the ears and the words
larynx = subprocess.Popen([LARYNX, "serve"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, text=True, bufsize=1)
ears_cmd = [a.ears or os.path.join(HERE, "ears"), "--pause", a.pause, "--early", a.early, "--out", SPOOL]
if a.feed:
    ears_cmd += ["--feed", a.feed, "--pace"]
OVERLAY_ENV = dict(os.environ, VD_OVERLAY=a.overlay_id) if a.overlay_id else None   # the pill's waveform and pointer
ears = None                      # runs only while listening, so the microphone is closed the rest of the time
listening = threading.Event()
words = queue.Queue()

def start_ears():
    global ears
    ears = subprocess.Popen(ears_cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=OVERLAY_ENV,
                            text=True, bufsize=1)
    threading.Thread(target=read_ears, args=(ears,), daemon=True).start()

def stop_ears():
    global ears
    proc, ears = ears, None
    if proc is not None and proc.poll() is None:
        try:
            proc.stdin.write("quit\n"); proc.stdin.flush()
            proc.wait(2)
        except Exception:
            proc.kill()

def larynx_ready():
    for line in larynx.stdout:
        m = json.loads(line)
        if m.get("event") in ("ready", "error"):
            return m

# Early send: a piece cut after a short quiet goes at once only when it reads as a finished sentence.
UNFINISHED = {"and", "then", "so", "but", "or", "to", "the", "a", "an", "um", "uh", "with", "of", "for", "because",
              "like", "plus", "minus", "times", "divided", "by", "into", "on", "in", "at", "my", "your", "is", "no",
              "what's", "whats", "it's", "and,", "if", "that", "this", "open", "go", "search"}
# A very short piece that opens with a question word ("What?", "How?", "Wait,") is almost always the start of a
# longer sentence cut at a hesitation ("Um, what's, ... sixteen times three?"), not a request: it never goes early.
OPENERS = {"what", "what's", "whats", "how", "how's", "why", "where", "where's", "who", "who's", "which", "when",
           "wait", "huh", "hmm", "hey", "so", "can", "could", "would", "will", "do", "does", "is", "are"}
def finished(text):
    t = text.strip()
    if not t or FILLER.match(t) or t[-1] not in ".?!":
        return False
    ws = [re.sub(r"[^\w']", "", w.lower()) for w in t.split()]
    ws = [w for w in ws if w not in ("um", "uh", "erm", "")]
    if len(ws) <= 2 and (not ws or ws[0] in OPENERS):
        return False
    last = re.sub(r"[^\w']", "", t.split()[-1].lower())
    return last not in UNFINISHED

FILLER = re.compile(r"^(um+|uh+|hmm+|mm+|ah+|oh|okay|ok|so|yeah|and)\W*$", re.I)

larynx_lock = threading.Lock()

def transcribe(path, n):
    with larynx_lock:
        return _transcribe(path, n)

def _transcribe(path, n):
    larynx.stdin.write(json.dumps({"cmd": "transcribe", "path": path, "mode": "ai", "id": n}) + "\n")
    larynx.stdin.flush()
    for line in larynx.stdout:
        m = json.loads(line)
        if m.get("id") == n:
            return (m.get("text") or "").strip()
    return ""

seg_n = [0]
early_sent = [False]          # this piece's early cut was sent, so its final piece carries only the rest

def read_ears(proc):
    for line in proc.stdout:
        m = json.loads(line)
        ev = m.get("event")
        if ev == "ready" and m.get("source") == "microphone":
            out("(microphone: %s)" % m.get("device", "?"))
        elif ev == "asking":
            out("macOS is asking whether this may use the microphone: answer it in the window that just appeared.")
        elif ev == "short":
            log(event="short", loud_ms=m.get("loudMs"))
        elif ev == "speech":
            log(event="speech")
            if not asleep.is_set():
                pill(state="busy", status="Hearing you")
        elif ev == "early":
            seg_n[0] += 1
            t0 = time.time()
            text = transcribe(m["path"], seg_n[0])
            try:
                os.remove(m["path"])
            except OSError:
                pass
            yn = yes_or_no(text, confirm[0].get("word", "")) if confirm[0] is not None else None
            go = finished(text) or yn == "no" or (yn == "yes" and text.rstrip()[-1:] in ".!")
            log(event="early", text=text if not asleep.is_set() else "[asleep, %d chars]" % len(text), sent=go, asr_ms=round((time.time() - t0) * 1000),
                speech_end=m["at"] - m["silenceMs"] / 1000.0, cut_at=m["at"])
            if go:
                early_sent[0] = True
                words.put(text)
        elif ev == "segment":
            seg_n[0] += 1
            t0 = time.time()
            was_early, early_sent[0] = early_sent[0], False
            rest = m.get("restPath")
            if was_early and m.get("early"):
                # The sentence already went: only what was said after it (if anything) is new.
                text = transcribe(rest, seg_n[0]) if rest else ""
            else:
                text = transcribe(m["path"], seg_n[0])
            for f in (m["path"], rest):
                try:
                    f and os.remove(f)
                except OSError:
                    pass
            if was_early and not text:
                log(event="rest_none", cut_at=m["at"])
                continue
            ended = m["at"] - m["silenceMs"] / 1000.0
            log(event="heard", text=text if not asleep.is_set() else "[asleep, %d chars]" % len(text), seconds=m["seconds"], asr_ms=round((time.time() - t0) * 1000),
                speech_end=ended, cut_at=m["at"])
            words.put(text)
        elif ev == "error":
            out("Listening failed: " + m.get("message", "?"))
            pill(state="warn", status="Not listening")
        elif ev == "end" and a.feed:
            log(event="feed_end")

def handle_words():
    while True:
        text = words.get()
        if teach_left[0] > 0:
            heard = wakeword.name_part(text)
            if not heard:
                continue
            taught.append(heard); teach_left[0] -= 1
            log(event="teach", heard=heard)
            if teach_left[0]:
                speak("Again, please."); continue
            kept = save_heard_as(taught)
            out("(learned how you say %s: %s)" % (NAME, ", ".join([NAME] + kept)))
            speak("Thanks. Now I know how you say my name.")
            pill(state="ready", status="Listening")
            continue
        rest = woke(text)
        if asleep.is_set():
            if rest is None:
                log(event="asleep_drop", chars=len(text or ""))
                continue
            wake("phrase")
        if rest is not None:                    # "Hey Wilco, open a new tab": the request is what follows the name
            text = rest
            if not text or FILLER.match(text):
                speak("I'm listening.")
                continue
        low = text.lower().strip(" .!?,")
        if confirm[0] and text:
            ans = yes_or_no(text, confirm[0].get("word", ""))
            if ans:
                answer_confirm(ans, text); busy_now()
                if ans == "no" and (low in STOP_WORDS or low.replace(",", "") in STOP_WORDS):
                    stop_now("voice")
                continue
            log(event="confirm_unclear", text=text)
            out("> " + text + "   (waiting for a yes or no)")
            speak(confirm[0].get("hint") or "Say yes or no.")
            continue
        if not text or FILLER.match(text):
            if not busy.is_set():
                pill(state="ready", status="Listening")
            continue
        if low in STOP_WORDS or low.replace(",", "") in STOP_WORDS:
            out("> " + text)
            stop_now("voice")
            continue
        if low in ("stop listening", "stop listening please", "mute", "pause listening"):
            set_listening(False)
            continue
        if low in ("hang up", "goodbye", "end the call", "hang up now"):
            out("Hanging up.")
            pill(state="ready", status="Ended")
            finish()
        out("> " + text)
        hit = instant.match(text, APPS) if a.instant != "0" and not busy.is_set() else None
        if hit and run_instant(hit, text):
            continue
        pill(state="busy", status=text[:60])
        earcon("heard")
        ask(text, "voice")

# ---- instant commands: the screen tool's own fence, with no AI turn
SCREEN = json.load(open(a.mcp_config))["mcpServers"]["screen"] if os.path.exists(a.mcp_config) else {}
VD_ARGS = []
_args = list(SCREEN.get("args", []))[1:]                      # drop "mcp"
while _args:
    k = _args.pop(0)
    if k == "--log" and _args:
        _args.pop(0)
    else:
        VD_ARGS.append(k)
APPS = [VD_ARGS[i + 1] for i, k in enumerate(VD_ARGS[:-1]) if k == "--app"] + \
       [VD_ARGS[i + 1].split("=", 1)[1] for i, k in enumerate(VD_ARGS[:-1]) if k == "--pid" and "=" in VD_ARGS[i + 1]]

def run_instant(hit, text):
    app, steps, said = hit
    busy_now()
    clear_stop()
    t0 = time.time()
    # A sum's answer goes out first, worked out here (exact, ~1 ms); Calculator, when shared, then shows it too.
    quick = instant.answer(text) if said is None or app is None else None
    if quick is not None:
        log(event="instant_answer", text=text, said="It's " + quick, ms=round((time.time() - t0) * 1000))
        out("  It's " + quick + "  (instant)")
        speak("It's " + quick + ".")
        pill(state="ready", status="It's " + quick)
    if app is None:                                             # nothing shared to show it in: the answer is all
        done_here.append(f'told them {said} ("{text}")')
        return True
    vd = a.vd or os.path.join(HERE, "vd")
    r = subprocess.run([vd, "do"] + VD_ARGS + ["--to", app, "--steps", json.dumps(steps),
                        "--log", os.path.join(HERE, "run", "instant.jsonl")] + (["--no-look"] if said else []),
                       capture_output=True, text=True, timeout=20, env=OVERLAY_ENV)
    ms = round((time.time() - t0) * 1000)
    if r.returncode != 0:
        log(event="instant_failed", text=text, ms=ms, why=r.stdout[-200:])
        return False
    if said is None:                                            # a sum: Calculator now shows it
        m = re.search(r'"Edit field" value "([^"]*)"', r.stdout)
        said = ("It's " + m.group(1)) if m else "Done"
        if quick is not None and m and m.group(1) != quick:      # never expected; say so if it happens
            log(event="instant_mismatch", text=text, mine=quick, calculator=m.group(1))
            out("  (Calculator shows " + m.group(1) + ")")
    done_here.append(f'{said.lower() if said[0].isupper() and not said.startswith("It") else said} in {app} ("{text}")')
    log(event="instant", text=text, app=app, said=said, ms=ms)
    if quick is None:
        out("  " + said + "  (instant)")
        speak(said + ("" if said.endswith(".") else "."))
        pill(state="ready", status=said)
    return True

def set_listening(on):
    if on:
        start_ears()
        listening.set()
        out("(listening: talk, then pause; Enter stops it)")
        pill(state="ready", status="Listening")
        if teach_left[0] > 0:
            out('(teaching: say "Hey %s" three times, pausing after each)' % NAME)
            speak("Say hey %s, three times, with a pause after each." % NAME)
            pill(state="ready", status="Say \u201cHey %s\u201d \u00d7 3" % NAME)
    else:
        listening.clear()
        stop_ears()
        out("(not listening, microphone closed: Enter listens again)")
        pill(state="ready", status="Not listening")

# ---- falling asleep (so it never sits through a meeting sending each sentence to the agent): after a few
# pieces in a row that were not for it, or some minutes with no request, it stops sending anything anywhere. Asleep,
# speech is still turned into words here on the Mac, only to listen for the wake phrase ("Hey Wilco", or "wake up");
# nothing else is sent or kept. Enter wakes it too. Asleep long enough, the microphone closes (Enter opens it).
SLEEP_IGNORED = int(os.environ.get("VD_SLEEP_IGNORED", "3"))
SLEEP_IDLE_S = float(os.environ.get("VD_SLEEP_MIN", "5")) * 60
CLOSE_AFTER_S = float(os.environ.get("VD_CLOSE_MIN", "20")) * 60
# Its name, and so the wake phrase: VD_NAME (default Wilco), heard by sound (wake.py), so "Hey Wilko" counts too.
# VD_WAKE replaces all that with a regular expression of the person's own.
NAME = (os.environ.get("VD_NAME") or "Wilco").strip()
# Teaching (VD_TEACH=1): at start it asks the person to say "Hey <name>" three times and keeps how the speech model
# wrote it ("Will call", "Wilka"), so their own way of saying the name wakes it from then on. Kept on this Mac only.
HEARD_AS_FILE = os.path.expanduser(os.environ.get("VD_HEARD_AS") or "~/.config/wilco/heard-as.json")

def load_heard_as():
    try:
        with open(HEARD_AS_FILE) as f:
            return [wakeword.name_part(v) for v in json.load(f).get(NAME.lower(), []) if isinstance(v, str) and v.strip()][:12]
    except (OSError, ValueError, AttributeError):
        return []

HEARD_AS = load_heard_as()
taught = []
teach_left = [3 if os.environ.get("VD_TEACH") == "1" else 0]

def save_heard_as(new):
    try:
        with open(HEARD_AS_FILE) as f:
            data = json.load(f)
    except (OSError, ValueError):
        data = {}
    keep = list(data.get(NAME.lower(), []))
    for v in new:
        if v and wakeword.similar(v, NAME) < 0.9 and all(wakeword.key(v) != wakeword.key(k) for k in keep):
            keep.append(v)
    data[NAME.lower()] = keep[-12:]
    os.makedirs(os.path.dirname(HEARD_AS_FILE), exist_ok=True)
    with open(HEARD_AS_FILE, "w") as f:
        json.dump(data, f, indent=1)
    HEARD_AS[:] = data[NAME.lower()]
    return keep
WAKE_RE = re.compile(os.environ["VD_WAKE"], re.I) if os.environ.get("VD_WAKE") else None

def woke(text):
    """The rest of what was said after the wake phrase, or None when it is not one."""
    if WAKE_RE:
        m = WAKE_RE.match(text or "")
        return text[m.end():].lstrip(" ,.!?").strip() if m else None
    return wakeword.match(text or "", NAME, also=HEARD_AS)
asleep = threading.Event()
ignored_run = [0]
last_activity = [time.time()]
asleep_since = [0.0]

def fall_asleep(why):
    if asleep.is_set() or not listening.is_set():
        return
    asleep.set(); asleep_since[0] = time.time(); ignored_run[0] = 0
    log(event="asleep", why=why)
    earcon("asleep")
    out('(asleep: nothing is sent until you say "%s, wake up" or "Hey %s" and your request, or press Enter)' % (NAME, NAME))
    pill(state="ready", status="Asleep \u00b7 say \u201c%s, wake up\u201d" % NAME)   # heard 20/20 in our tests

def wake(why):
    asleep.clear(); ignored_run[0] = 0; last_activity[0] = time.time()
    log(event="awake", why=why)
    earcon("awake")
    out("(awake)")
    pill(state="ready", status="Listening")

def busy_now():
    last_activity[0] = time.time(); ignored_run[0] = 0

def watch_sleep():
    while True:
        time.sleep(5)
        if not listening.is_set():
            continue
        if asleep.is_set():
            if time.time() - asleep_since[0] > CLOSE_AFTER_S:
                log(event="mic_closed", why="asleep %d min" % (CLOSE_AFTER_S // 60))
                asleep.clear()
                set_listening(False)
        elif not busy.is_set() and confirm[0] is None and time.time() - last_activity[0] > SLEEP_IDLE_S:
            fall_asleep("quiet")

def finish():
    stop_ears()
    for p in (larynx, claude):
        try:
            p.terminate()
        except Exception:
            pass
    for f in os.listdir(SPOOL):
        if f.endswith(".wav"):
            os.remove(os.path.join(SPOOL, f))
    pill(quit="")
    os._exit(0)

ready = larynx_ready()
if not ready or ready.get("event") != "ready":
    out("Larynx could not start: " + json.dumps(ready))
    finish()
for target in (read_claude, handle_words, watch_stop_button, watch_sleep):
    threading.Thread(target=target, daemon=True).start()
log(event="start", pause=a.pause, feed=a.feed)
if a.feed or os.environ.get("VD_LISTEN_NOW") == "1":
    set_listening(True)
    if not a.feed:
        out("Listening now, on %s: just talk, then pause. Enter in this window stops it (and starts it again)." % a.model)
        out('It falls asleep after %d min with no request, or %d things in a row not meant for it: then say "Hey %s" or press Enter.' % (SLEEP_IDLE_S // 60, SLEEP_IGNORED, NAME))
else:
    # The microphone opens only when the person says so, here.
    pill(state="ready", status="Press Enter to listen")
    out("Ready. Press Enter to start listening (the microphone opens then). Talk, then pause: it is sent.")
    out("Enter again stops listening and closes the microphone. You can also type a request. Ctrl-C ends.")

try:
    if a.feed:
        while ears is not None and ears.poll() is None:
            time.sleep(0.2)
        time.sleep(1)
        # Done when nothing is waiting and the agent has been quiet for 5 s (or 90 s have passed).
        give_up = time.time() + 90
        while time.time() < give_up and (busy.is_set() or not words.empty() or time.time() - last_out[0] < 5):
            time.sleep(0.2)
        log(event="test_end", pending=pending[0])
        finish()
    for line in sys.stdin:
        line = line.strip()
        if not line:
            if asleep.is_set():
                wake("enter")
            else:
                set_listening(not listening.is_set())
                if listening.is_set():
                    busy_now()
        else:
            ask(line, "typed")
except KeyboardInterrupt:
    pass
finish()
