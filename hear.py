"""hear.py: the voice drive with nothing to press. Started by listen.sh (or `VD_LISTEN=1 talk.sh ...`).

Talk; when you pause, what you said goes to the agent on its own, and the pill at the top of the screen shows what was
heard and what is being done. Nothing is spoken back. In the terminal:
  Enter on an empty line   stop listening / listen again
  type words + Enter       send them instead of speaking
  Ctrl-C                   end
Saying "stop listening" stops listening (Enter starts it again); "hang up" ends the session.

Pieces: ./ears cuts the microphone at pauses into short WAV files; Larynx's own engine (`larynx serve`, from the
installed app, read-only: no history, no dictionary changes) turns each into text; one open Claude Code session
(stream-json) gets the text, or gemini.py, which speaks the same lines, when the person chose Gemini (--ai); the pill (`vd overlay`) shows the state. Each WAV is deleted as soon as it is read.

Test mode: --feed file.wav plays a recording in real time instead of the microphone, and --log f.jsonl records timings.
"""
import argparse, json, os, re, select, shutil, signal, socket, subprocess, sys, tempfile, threading, time, queue, wave
from urllib.parse import urlsplit
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
# Python would leave a __pycache__ next to these files, which is inside Wilco.app: one run and the app's signature no
# longer matched what is in it (every version up to 0.1.7).
sys.dont_write_bytecode = True
import commands
import instant
import plat
import wake as wakeword

ap = argparse.ArgumentParser()
ap.add_argument("--mcp-config", required=True)
ap.add_argument("--settings", required=True)
ap.add_argument("--ai", default="claude", choices=("claude", "gemini", "chatgpt"), help="who does the work; only ever what the person chose")
ap.add_argument("--model", default="", help="of that AI; its usual one when left out")
ap.add_argument("--prompt", default="", help="the system prompt, as text")
ap.add_argument("--prompt-file", default="", help="the system prompt, in a file (talk.ps1)")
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
if not a.prompt and a.prompt_file:
    with open(a.prompt_file, encoding="utf-8") as fh:
        a.prompt = fh.read()
if not a.prompt:
    ap.error("--prompt or --prompt-file is needed")
if a.ai != "claude" and not os.path.exists(os.path.join(os.path.dirname(os.path.abspath(__file__)), a.ai + ".py")):
    ap.error("this Wilco can't use %s yet: %s.py isn't here" % (a.ai, a.ai))
AI = {"claude": "Claude", "gemini": "Gemini", "chatgpt": "ChatGPT"}[a.ai]        # its name, aloud and on the pill. In this file "claude" is the program that runs, whichever it is
if a.ai == "claude" and not a.model:
    a.model = "sonnet"                           # gemini.py has its own

HERE = os.path.dirname(os.path.abspath(__file__))
# Where a run leaves its logs and sound pieces: next to the scripts, or VD_HOME (the Mac app sets it, since an app's
# own folder is not for writing).
RUN = os.path.join(os.environ["VD_HOME"], "run") if os.environ.get("VD_HOME") else os.path.join(HERE, "run")
# Live runs are timed by default, on this Mac only: run/hear-live.jsonl, and what the hands did in talk.jsonl and instant.jsonl
# (VD_NO_LOG=1: none of them). Times and numbers, no words. A test names its own log and gets the words too; VD_LOG_WORDS=1
# keeps them in a live run, for looking into a problem.
LIVE = not a.log and not a.feed
KEEP_WORDS = not LIVE or os.environ.get("VD_LOG_WORDS") == "1"
NO_LOG = os.environ.get("VD_NO_LOG") == "1"
if LIVE and not NO_LOG:
    a.log = os.path.join(RUN, "hear-live.jsonl")
HANDS_LOG = [] if NO_LOG else ["--log", os.path.join(RUN, "instant.jsonl")]
LARYNX = os.environ.get("VD_LARYNX") or next((p for p in (os.path.expanduser("~/Applications/Larynx.app/Contents/MacOS/larynx"),
    "/Applications/Larynx.app/Contents/MacOS/larynx") if os.path.exists(p)), "larynx")
SPOOL = os.path.join(RUN, "ears")
os.makedirs(SPOOL, exist_ok=True)
for f in os.listdir(SPOOL):                      # pieces left by a run that was killed
    try:
        f.endswith(".wav") and os.remove(os.path.join(SPOOL, f))
    except OSError:                              # one that can't be deleted keeps nobody from starting
        pass

# What is printed is for somebody who looks at a Terminal. The app writes it into wilco.log, which stays: there the words are only
# counted. With their words the last 200 lines are in VD_HEARD, "Show what it heard" in the app's menu; the app deletes that file
# when it opens and when it quits.
SHOWS_WORDS = KEEP_WORDS or sys.stdout.isatty()
HEARD = None if NO_LOG else os.environ.get("VD_HEARD")
NO_WORDS_HERE = "(this log counts words, it doesn't keep them)"
out_lock = threading.Lock()

def out(s, words="", end=""):
    """A line to read. `words` is what somebody said, what the AI answered or what is on the screen; the rest is Wilco's own."""
    if a.quiet:
        return
    with out_lock:
        try:
            print(s + (words if SHOWS_WORDS or not words else "(%d words)" % len(words.split())) + end, flush=True)
        except OSError:                                      # a full disk
            pass
        to_the_menu(s + words + end)

def to_the_menu(line):
    if HEARD:
        try:
            with open(HEARD, "r+", encoding="utf-8", errors="replace") as fh:      # it never makes one: the app has deleted it when it quits
                lines = (fh.read() + line + "\n").splitlines(True)[-200:]
                fh.seek(0)
                fh.writelines(lines)
                fh.truncate()
        except OSError:
            pass

OWN_WORDS = {"event", "source", "how", "by", "where", "was", "answer", "means", "ai", "ready", "code", "usage", "tool", "dir", "role", "pause", "fault"}
OWN_REASONS = {"stop", "quiet", "asleep", "awake", "mic_closed", "mic_reopened", "leads"}
ERRORS = {"error", "speech_failed", "stop_key_gone"}         # of these the kind of error stays: "ValueError"
ASLEEP_LINE = re.compile(r"\[asleep(, \d+ chars)?\]")         # Wilco's own words for what it heard while it slept

def wordless(d):
    """A line for the log without what somebody said, what the AI answered or what is on the screen: how long it was instead."""
    own = OWN_WORDS | ({"why"} if d.get("event") in OWN_REASONS | ERRORS else set())
    if d.get("event") in ERRORS and isinstance(d.get("why"), str):
        d = dict(d, why=d["why"].split("(")[0][:40])
    return {k: len(v) if isinstance(v, (str, list, dict)) and k not in own and not ASLEEP_LINE.fullmatch(str(v)) else v for k, v in d.items()}

def log(**d):
    if a.log:
        if not KEEP_WORDS:
            d = wordless(d)
        d["t"] = time.time()
        try:
            with open(a.log, "a") as fh:
                fh.write(json.dumps(d) + "\n")
        except OSError:                                      # a full disk: that is no reason to stop listening
            pass

def rewrite(p, cleaned):
    """A log as `cleaned` leaves it, in its place: the app and this program may have it open. When the disk is too full for that,
    it goes altogether: rather no times than the words."""
    try:
        with open(p, "r+", encoding="utf-8", errors="replace") as fh:
            s = cleaned(fh.read())
            fh.seek(0)
            fh.write(s)
            fh.truncate()
    except OSError:
        try:
            os.remove(p)
        except OSError:                                      # there is none
            pass

def tidy_logs():
    """What earlier runs left. Up to 0.1.9 the words were in there too: they come out. And a few weeks are enough."""
    def times(s):
        kept = []
        for line in s.splitlines()[-20000:]:
            try:
                kept.append(json.dumps(wordless(json.loads(line)), separators=(",", ":")) + "\n")
            except (ValueError, AttributeError, TypeError):  # half a line, from a run that was killed
                pass
        return "".join(kept)
    for name in ("hear-live.jsonl", "talk.jsonl", "instant.jsonl"):
        rewrite(os.path.join(RUN, name), times)

def tidy_app_log():
    """wilco.log, too: up to 0.1.9 all that was said and answered stayed in there. Of those runs only the line with the start is
    kept."""
    p, mine = os.path.join(os.path.dirname(RUN), "wilco.log"), False
    def starts(s):
        runs = re.split(r"(?m)^(?=--- (?:\d{4}-\d\d-\d\d \d\d:\d\d:\d\d \+0000|\d{9,}) start)", s)[1:]
        kept = "".join(r if NO_WORDS_HERE in r else r.split("\n")[0] + "\n\n" for r in runs).splitlines(True)[-5000:]
        return "\n" + "".join(kept).rstrip("\n") + "\n"      # the last one is this very run, if the disk had room for its line
    try:
        mine = os.path.samestat(os.fstat(1), os.stat(p))
    except OSError:                                          # there is none
        pass
    rewrite(p, starts)
    if mine:                                                 # what is printed from here on goes to its new end
        os.lseek(1, 0, os.SEEK_END)

def tidy_talks():
    """While a talk with Gemini or ChatGPT lasts, their programs keep it in a folder of its own (as_claude.py), which goes at the
    end. After a power cut it is still there, and would stay for good, if the person went back to Claude."""
    for ai in ("gemini", "chatgpt"):
        base = os.path.join(RUN, ai)
        for name in os.listdir(base) if os.path.isdir(base) else []:
            pid = re.match(r"(\d+)-", name)
            try:
                if pid:
                    os.kill(int(pid.group(1)), 0)            # does it still run?
            except ProcessLookupError:
                shutil.rmtree(os.path.join(base, name), ignore_errors=True)
            except OSError:                                  # somebody else's program by now: at another start, then
                pass

if LIVE and not KEEP_WORDS:
    tidy_logs()
    tidy_app_log()
    if not plat.WINDOWS:                                     # (os.kill would end it there; and Windows has only Claude so far)
        tidy_talks()
if not SHOWS_WORDS:
    try:
        print(NO_WORDS_HERE, flush=True)
    except OSError:
        pass
if HEARD:
    try:
        open(HEARD, "a").close()
    except OSError:
        pass
    to_the_menu(time.strftime("--- %Y-%m-%d %H:%M"))

pill_q = queue.Queue()

ears_failed = threading.Event()  # the microphone would not start; it is tried again every so often (watch_ears)
away = threading.Event()         # Claude can't be reached, and the person was promised to hear when it can again
CANT_REACH = "Can't reach " + AI

def pill(**d):
    """18 Dec: was a vd launch the caller waited for (about 40 ms each, several per request, one just before the
    request went to the agent). Now in order, on its own thread."""
    if a.overlay_id:
        if ears_failed.is_set() and str(d.get("status", "")).startswith(("Listening", "Asleep")):
            d.update(state="warn", status="Not listening")       # never "say Wilco, wake up" while it can't hear
        elif away.is_set() and d.get("status") == "Listening":
            d.update(state="warn", status=CANT_REACH)
        args = [plat.exe(HERE, "vd"), "show", "--id", a.overlay_id]
        for k, v in d.items():
            args += ["--" + k, v]
        pill_q.put(args)

def pill_worker():
    while True:
        args = pill_q.get()
        try:
            subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10)
        except (subprocess.SubprocessError, OSError):
            pass

threading.Thread(target=pill_worker, daemon=True).start()

# ---- the agent: one open Claude Code session, or gemini.py, which takes the same arguments and speaks the same lines
# Its two settings files are temporary, macOS clears those after 3 days, and without them no new program starts.
KEPT = {} if a.dry else {f: open(f, "rb").read() for f in (a.mcp_config, a.settings)}

def start_claude():
    for f, text in KEPT.items():
        if not os.path.exists(f):
            os.makedirs(os.path.dirname(f) or ".", exist_ok=True)
            with open(f, "wb") as o:
                o.write(text)
    program = [plat.claude()] if a.ai == "claude" else [sys.executable, "-I", os.path.join(HERE, a.ai + ".py")]
    return subprocess.Popen(program +
        ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--no-chrome",
         "--mcp-config", a.mcp_config, "--strict-mcp-config", "--tools", "",
         "--allowedTools", "mcp__screen__look,mcp__screen__do,mcp__screen__use_app",
         "--setting-sources", "project", "--settings", a.settings, "--model", a.model] + plat.prompt_args(a.prompt, RUN),
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1,
        # By itself Claude Code keeps the whole talk on this computer, with a picture of every window it saw. And what a window
        # shows may be longer than it hands on (25,000 tokens with the picture); the rest was missing.
        env=dict({k: v for k, v in os.environ.items() if k != "CLAUDECODE"},
                 CLAUDE_CODE_SKIP_PROMPT_HISTORY="1", MAX_MCP_OUTPUT_TOKENS="60000"))

claude = None if a.dry else start_claude()
claude_at = [time.time()]        # when it was started
claude_lock = threading.RLock()  # a request goes to the program that runs now, or waits for the next one
open_asks = []                   # what the program that runs now was told and has not answered yet, in the person's words
unsent = []                      # (request, the person's words): it had just ended, so nobody has read these
cut_off = [None]                 # for a new program, with its first request: what the old one was doing ("": nothing)
dropped = [""]                   # for the next request: what was dropped because Claude could not be reached
down = threading.Event()         # no program runs, and the next start is some seconds away
ending = threading.Event()       # Wilco itself is closing: nothing is started again

def tell_claude(**d):
    """One line to the agent. False when its program is gone; read_claude sees that too, and starts another."""
    try:
        with claude_lock:
            claude.stdin.write(json.dumps(d) + "\n")
            claude.stdin.flush()
        return True
    except (OSError, ValueError):            # the pipe is broken or closed
        return False

def send_ask(text, words):
    with claude_lock:
        if down.is_set():
            return False
        if not busy.is_set():
            stepped[0] = False
        busy.set()
        ai_voice_soon()
        pending[0] += 1
        if swapping.is_set() and claude is swapped[0]:       # that one is being ended, and they have taken the change back: it is for the next one
            unsent.append((text, words))
        elif tell_claude(type="user", message={"role": "user", "content": new_start_note() + dropped_note() + unheard_note() + text}):
            open_asks.append(words)
            cut_off[0], dropped[0] = None, ""
        else:
            unsent.append((text, words))
        return True

busy = threading.Event()
done_here = []                   # instant commands since the agent last heard from us: told to it with the next message
sent_at = {}
pending = [0]
last_out = [time.time()]
last_step = [time.time()]      # the agent's last message or tool result (not status lines)

# ---- stop: a spoken "stop", the stop key or the pill's stop button ends what the agent is doing, at once
STOP_FILE = os.path.join(plat.run_dir(), "vd-stop-" + a.overlay_id) if a.overlay_id else None
# When it was last stopped. The next request takes the stop file away, and the hands may still be busy with a step of the
# old one (typing a page, waiting): they go by this too, so what was begun before a stop stays stopped (22 Dec).
STOP_MARK = os.path.join(plat.run_dir(), "vd-stopped-" + a.overlay_id) if a.overlay_id else None
stop_seen = [False]
said_stop = [False]              # the person has said it. stop_seen is also set by Wilco's own stops: Claude ended, or can't be reached
stop_count, quiet_count = [0], [0]       # how often they have said stop, and how often they ended its voice, with or without the rest

# 22 Dec: only "stop" and a few like it counted. "Please stop." and "Stop, stop, stop." went to the agent as something
# said, and it worked on for seconds. Now the small words and repeats that people put around it don't matter. It is still
# the whole of what was said, never a part of it: "Stop the video" and "Don't stop" are requests. "So" is not among the
# small words: a "Don't stop." may be written "So stop.".
STOP_LEAD = (r"(?:(?:please|okay|ok|oh|hey|no|wait|hold on|hang on|just|now|well|actually|sorry|right|all ?right|you know what"
             r"|um+|uh+|er+m?|ah+|hm+|mm+|i said|you can|(?:can|could|would|will) you|i (?:want|need) you to) )*")
STOP_TAIL = r"(?: (?:please|now|right now|right away|at once|already|okay|ok|no|thanks|thank you|um+|uh+))*"
STOP_CORE = (r"(?:stop(?: (?:it|that|this|everything|(?:right )?t?here|doing (?:it|that|this)|what you(?:'re| are) doing))?"
             r"|cancel(?: that)?|never ?mind(?: (?:about )?(?:it|that))?|forget (?:about )?(?:it|that)|abort)")
STOP_SAID = re.compile("(?:%s%s%s(?: |$))+" % (STOP_LEAD, STOP_CORE, STOP_TAIL))
# These stop it only while it works: at any other time they are said to somebody, or about what is on the screen.
STOP_HOLD = re.compile("(?:%s(?:(?:wait|hold on|hang on)(?: (?:just )?(?:a|one) (?:second|2nd|sec|minute|moment|bit))?|cancel (?:it|this))%s(?: |$))+"
                       % (STOP_LEAD, STOP_TAIL))
STOP_OWN = re.compile(r"stop|cancel|never|mind|forget|abort|wait|hold|hang|not|.*n't")       # never taken for the name

def nameless(ws):
    """The words without the assistant's name ("Wilco, stop.", "Stop, Wilco."), which may be written as two ("will co").
    "No, Claude." is a no and a name, not a name that sounds like "noclaude"."""
    def close(w):
        return max(wakeword.similar(w, n) for n in [NAME, *HEARD_AS])
    keep, i = [], 0
    while i < len(ws):
        k = next((k for k in (2, 1) if len(ws[i:i + k]) == k and not any(STOP_OWN.match(w) for w in ws[i:i + k])
                  and close("".join(ws[i:i + k])) >= 0.75
                  and (k == 1 or close("".join(ws[i:i + k])) > max(map(close, ws[i:i + k])))), 0)
        if not k:
            keep.append(ws[i])
        i += k or 1
    return keep

UMS = re.compile(r"u+m+|u+h+|er+m?|a+h+|h+m+|mm+")

def fluent(ws):
    """The words as they were meant: without ums, without the start of a word that was cut off ("Ch- change"), and what was
    said twice in a row, a word or the whole sentence, only once ("Change the, change the AI")."""
    ws, was = [w for w in ws if not UMS.fullmatch(w)], None
    while ws != was:
        was = ws                             # "No, now." and "Do that, that's fine." have no cut-off word in them
        ws = [w for w, then in zip(ws, ws[1:] + [""])
              if w in (then, "no") or not then.startswith(w) or (w != "i" and then.startswith(w + "'"))]
        for k in range(len(ws) // 2, 0, -1):
            i = next((i for i in range(len(ws) - 2 * k + 1) if ws[i:i + k] == ws[i + k:i + 2 * k]), None)
            if i is not None:
                ws = ws[:i] + ws[i + k:]
                break
    return ws

def plain_words(text):
    """A sentence as words: small letters, without ums, without the name."""
    return nameless(fluent(re.findall(r"[^\W_]+(?:'[^\W_]+)?", text.lower().replace("\u2019", "'"))))

def stop_said(text):
    """"stop" when that is all it says, "wait" for the ones that only count while it works, "" for anything else."""
    ws = re.findall(r"[^\W_]+(?:'[^\W_]+)?", text.lower().replace("\u2019", "'"))
    if not 0 < len(ws) <= 14:
        return ""
    # "St- stop.": the start of a word, cut off, and then the word.
    ws = [w for w, then in zip(ws, ws[1:] + [""]) if not (len(w) < 4 and w != then and then.startswith(w))]
    said = " ".join(nameless(ws))
    return "stop" if STOP_SAID.fullmatch(said) else "wait" if STOP_HOLD.fullmatch(said) else ""

def stop_phrase(text):
    """The same, and their own word for it counts, too."""
    return stop_said(mine.find(text) or text)

def means_stop(text):
    """Said or typed now, it stops what is going on."""
    kind = stop_phrase(text)
    return kind == "stop" or (kind == "wait" and busy.is_set())

def anything_to_stop():
    return busy.is_set() or at_hand.is_set() or confirm[0] is not None or wishing[0] or talks()

def remove(f):
    try:
        f and os.remove(f)
    except OSError:
        pass

at_hand = threading.Event()      # Wilco does something itself, without the AI. Mostly that takes no time, but a slow page's search box is waited for
stop_lock = threading.RLock()    # looked at half cleared, Wilco's own stop was taken for the button (24 Dec): it fell asleep

def clear_stop():
    with stop_lock:
        stop_seen[0] = said_stop[0] = False
        remove(STOP_FILE)

def forget_stop():
    """Nothing is left behind, and nothing of an earlier Wilco counts."""
    clear_stop()
    remove(STOP_MARK)
    remove(STOP_FILE and STOP_FILE.replace("vd-stop-", "vd-all-"))      # vd's note that all of a text is selected

def halt(why):
    """The screen tool looks for these files before every step, and while it types: nothing more is pressed."""
    stop_seen[0] = True
    if STOP_MARK:
        open(STOP_MARK, "w").write(why)
    if STOP_FILE and not os.path.exists(STOP_FILE):
        open(STOP_FILE, "w").write(why)

def hands_off():
    """"Stop." was heard while Wilco's own hands are at something: they look for this before every step. The one who waits for them says "Stopped.".
    What was said before it and hasn't been begun is off, too: "Go back." ... "Stop."."""
    if at_hand.is_set():
        halt("voice"); nothing_waits()

def nothing_waits():
    while not words.empty():
        try:
            words.get_nowait()
        except queue.Empty:
            break

def stopped_at_hand():
    """Did they stop what Wilco's own hands were at? The hands see the button's file first, and watch_stop within 0.1 s: it says "Stopped.".
    An earlier stop is nothing to this: its file is there until the next request begins."""
    if not at_hand.is_set():
        return False
    there, end = bool(STOP_FILE) and os.path.exists(STOP_FILE), time.time() + 1
    while there and not stop_seen[0] and time.time() < end:
        time.sleep(0.02)
    return there or stop_seen[0]

def interrupt():
    """The way Claude Code's own Esc does it. A program that says nothing at all after this hangs."""
    later(STOP_WAIT, end_hung, claude, time.time())
    tell_claude(type="control_request", request_id="stop-%d" % int(time.time() * 1000), request={"subtype": "interrupt"})

def stop_now(why, say="Stopped."):
    """Nothing more is pressed (the screen tool checks the stop file before every step) and the agent's turn is
    interrupted, the way Claude Code's own Esc does it."""
    said_stop[0] = True
    stop_count[0] += 1; quiet_count[0] += 1
    leaving[0] = 0.0                        # the AI in use stays, and what comes next is for it
    with claude_lock:                       # what nobody has read yet is off, too
        unsent.clear()
    halt(why)
    hush()
    let_go(drop=True)
    agent_asked[0] = 0.0                    # an "Okay." to somebody in the room is no answer to what it had asked before
    nothing_waits()
    was_busy = busy.is_set()
    making[0] = None
    if claude is not None and was_busy:
        interrupt()
    confirm[0] = None                       # stopping answers the question; closing it must not hush "Stopped."
    log(event="stop", why=why, was_busy=was_busy)
    out("  Stopped.")
    pill(state="ready", status="Stopped")
    speak(say) if say == "Stopped." else tell(say)

def be_quiet(why):
    """Nothing runs, it only talks: its voice ends, and nothing else does. No "Stopped.", the silence says it. 22 Dec: the
    pill's stop button put it to sleep then, and the voice read on to the end of the letter."""
    quiet_count[0] += 1
    hush()
    agent_asked[0] = 0.0                    # a "Yeah." from the room is no answer to "Go on?" when nobody heard that
    if making[0] is not None:               # it was asking for a new command: what they say next is no answer to that
        nobody_yet()
        talk_over()
    log(event="quiet", why=why)
    pill_idle()

import atexit
atexit.register(forget_stop)         # leave no stop file behind

# ---- speaking (17 Dec): answers, questions and "Stopped" are said out loud, for people who can't see the screen.
# The microphone is muted while it speaks and a moment after (the speakers would otherwise be heard as the person),
# so a spoken "stop" can't cut it short; the stop key and the pill's stop button can. With VoiceOver on, VoiceOver says it instead, in
# the person's own voice and speed. VD_SPEAK=0 turns it off (the speaker races set that); VD_VOICE / VD_RATE pick the
# voice and words per minute for macOS's say (default: the voice chosen in System Settings, Spoken Content).
SPEAK = os.environ.get("VD_SPEAK", "1") != "0"
# VD_VOICE=chatgpt: ChatGPT's own voice (chatgpt_voice.py). Only while ChatGPT does the work: the words of another company's AI are
# none of OpenAI's business. Whatever goes wrong with it, the Mac's own voice says the words.
AI_VOICE = os.environ.get("VD_VOICE") == "chatgpt"
if AI_VOICE:
    del os.environ["VD_VOICE"]
    AI_VOICE = a.ai == "chatgpt" and SPEAK and os.path.exists(os.path.join(os.path.dirname(os.path.abspath(__file__)), "chatgpt_voice.py"))
speak_q = queue.Queue()              # (how often it had been hushed by then, what to say)
speaking = [None]
saying = [False]                     # it says some words, or has them and waits for the person to finish talking
hushed = [0]
voice_lock = threading.Lock()        # a voice is never started just after it was told to be quiet
speech_on = threading.Event()        # set while it speaks and for the echo's tail after

def voiceover_on():
    return plat.screen_reader_on()

# "Read it back to me", "What does it say?": they asked for the words themselves, so they get them whole.
READ_ME = re.compile(r"\b(read|reads|reading|spell)\b|\bwhat (does|do|did) (it|that|this|he|she|they)\b.* say\b"
                     r"|\bsay (it|that|this) (again|back)\b|\b(go|keep|carry) (on|going|reading)\b", re.I)
reading = [False]                    # the request being answered asked for something to be read out
more_to_read = [False]               # what was read out ended with a question: "Go on?"

def for_speech(text, whole=False):
    """The words worth saying: no markdown, and a short pause between the lines of a list. The first sentence, and the
    next ones only while it all stays short (about eight seconds), because the person can't speak until it ends. The
    rest stays on screen. A question at the end is always said, since what they say next answers it.
    What they asked to have read (whole) is said whole: the prompt keeps it to four sentences, and four sentences of a
    clinic letter pass fifty seconds. 21 Dec: a limit of forty dropped the new dose and "do not stop suddenly", and then
    asked "Go on?" as if that were all of it. Past two minutes it stops, and says so."""
    lines = []
    for line in re.sub(r"[*_`#>|]+", "", text).splitlines():
        line = re.sub(r"\s+", " ", line).strip()
        # 21 Dec: "1. Tens of thousands ..." lost everything after "1.", taken for a sentence of its own.
        line = re.sub(r"^(\d{1,2})[.)] ", r"\1, ", re.sub(r"^[-\u2022] ", "", line))
        if line:
            lines.append(line if line[-1] in ".?!,:;" else line + ",")
    t = " ".join(lines).rstrip(",")
    parts = re.split(r"(?<=[.?!])[\"'\u201d\u2019)]*\s+", t)
    room, most = (2000, 2000) if whole else (140, 200)
    question = parts.pop() if len(parts) > 1 and parts[-1].endswith("?") else ""
    said, cut = "", False
    for part in parts:
        if said and len(said) + len(part) > room:
            cut = True
            break
        said = (said + " " + part).strip()
    if len(said) > most:
        said, cut = said[:most].rsplit(" ", 1)[0].rstrip(",;:") + ".", True
    if cut and whole:
        said += " There is more on the screen."
    return (said + " " + question).strip()

def speak(text, whole=False, answer=False, now=False):
    """`answer`: it is what the agent has answered. `now`: it belongs to the question that is open."""
    if not text:
        return
    with keep_lock:
        if (own_open[0] and not now) or (answer and making[0] is not None):      # or it would answer the one that makes a command
            unsaid.append((text, whole, answer))
            return
    if SPEAK:
        speak_q.put((hushed[0], for_speech(text, whole)))

def tell(text, now=False, whole=False):
    """Something of Wilco's own that the person has to know. With its voice switched off the pill shows it (23 Dec: nothing did)."""
    if SPEAK:
        speak(text, now=now, whole=whole)
    else:
        pill(answer=text)

# While a question of Wilco's own waits for its answer (ask_person), all else there is to say waits too. The agent goes on
# meanwhile, and its answer was said over the question: "I found three flights. Shall I book the first one?" The "yes" to that
# changed the AI (23 Dec).
own_open = [False]
unsaid = []
keep_lock = threading.Lock()

unheard = [False]                    # what they have just said was said before they heard the agent's last answer

def answer_waits():
    with keep_lock:
        return (own_open[0] or making[0] is not None) and any(answer for _, _, answer in unsaid)

def unheard_note():
    """Said now, "Do the second one." is no reply to what the agent has just asked: nobody has heard that yet."""
    return "(The person hasn't heard your last answer yet, so this is no reply to it.)\n" if unheard[0] or answer_waits() else ""

def let_go(answers_only=False, drop=False, closed=True):
    """The question is answered: now the rest is said. True when there was something. `closed`: Wilco's own question is. An
    answer of the agent waits on while a command is made."""
    with keep_lock:
        if own_open[0] and not closed:
            return False
        own_open[0] = False
        waits = [k for k in unsaid if not drop and k[2] and making[0] is not None]
        left = [k for k in unsaid if not drop and (k[2] or not answers_only) and k not in waits]
        unsaid[:] = waits
    for text, whole, answer in left:
        speak(text, whole)
        if answer:                               # the time for a "Yeah." to it begins now, unless the one who asked goes
            agent_asked[0] = time.time() if text.rstrip().endswith("?") and not answers_only else 0.0
    return bool(left)

def until_silent(known, most=900):
    """What is being said is said to its end. False: the person has said stop."""
    end, still = time.time() + most, 0
    while still < 2 and stop_count[0] == known and time.time() < end:
        still = 0 if talks() else still + 1          # between two pieces it is silent for a moment
        time.sleep(0.05)
    return stop_count[0] == known

# Sounds: a soft tick when it has your request, a chime when it needs
# you, and a sound as it falls asleep and wakes, so a person who isn't looking at the pill still knows. Quiet, macOS's
# own sounds. VD_SOUNDS=0 turns them off. The tick plays at once (the person may still be talking); the others go
# through the speaker, with the microphone shut, like speech.
SOUNDS = os.environ.get("VD_SOUNDS", "1") != "0"
SOUND_FILES = {"heard": "Tink", "done": "Morse", "needs": "Glass", "asleep": "Bottle", "awake": "Pop"}

def sound_cmd(name):
    return plat.sound_cmd(name, SOUND_FILES[name])

def earcon(name):
    if not SOUNDS:
        return
    if name in ("heard", "done"):
        subprocess.Popen(sound_cmd(name), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    else:
        speak_q.put((hushed[0], ("sound", name)))

def hush():
    """Whatever it says or was going to say is not said. 22 Dec: words already taken from the queue, waiting for the person
    to finish talking, were said all the same after a "stop"."""
    with voice_lock:
        hushed[0] += 1
        while not speak_q.empty():
            try:
                speak_q.get_nowait()
            except queue.Empty:
                break
        p = speaking[0]
        if p is not None and p.poll() is None:
            p.kill()
        ai_voice_send(hush=1)

def talks():
    """It is saying something, or about to. Its sounds don't count."""
    with speak_q.mutex:
        return saying[0] or any(isinstance(t, str) for _, t in speak_q.queue)

def ears_say(cmd):
    e = ears
    if e is not None and e.poll() is None:
        try:
            e.stdin.write(cmd + "\n"); e.stdin.flush()
        except Exception:
            pass

talking = threading.Event()         # ears has heard speech start and the piece is still open

def keep_going(fn):
    """One bad moment (an odd line, a timeout) used to end a listening thread for good, silently, while the pill
    still said Listening. Now it is logged and the thread carries on."""
    def run(*args):
        while True:
            try:
                fn(*args)
                return
            except Exception as e:
                log(event="error", where=fn.__name__, why=repr(e)[:300])
                out("  (%s: %s: " % (fn.__name__, type(e).__name__), str(e)[:120], "; carrying on)")
                time.sleep(0.2)
    return run

# How long its voice may take over some words before it counts as stuck: more than twice what they need at a slow pace,
# and VD_SAY_LIMIT seconds to start. Writing without spaces, such as Japanese, is counted by its length.
SAY_LIMIT = float(os.environ.get("VD_SAY_LIMIT", "15"))

def say_limit(text):
    try:
        pace = float(os.environ.get("VD_RATE") or 130)
    except ValueError:
        pace = 130
    return SAY_LIMIT + max(len(text.split()), len(text) / 4) * 120 / max(pace, 30)

class NextVoice:
    """A voice that is ready. The Mac's own `say` loads its voice at every start: 0.6 to 0.8 s until the first sound of even "Bold now." (25 Dec). `vd voice` is
    the same voice and has done that already. It says one thing and ends, like `say`, and while it talks the next one gets ready. Only in place of the Mac's
    own `say`: when another one comes first in the PATH, as in the checks, that one talks (VD_SAY_INTO: they want this one, into a file). And only when it
    is the same voice: at the start and every ten minutes both write a sentence into a file, which nobody hears, and it must be the very same sound."""
    OLD = 600                             # seconds. Older than that it may not know of a voice chosen since in System Settings
    LOADS = 8                             # about 1 s; on a very busy Mac 3 s, and `say` as long

    def __init__(self):
        self.p, self.since, self.proof, self.proven, self.lock = None, 0.0, False, 0.0, threading.Lock()
        self.say = shutil.which("say") or ""
        self.tries = 3 if SPEAK and not plat.WINDOWS and (os.environ.get("VD_SAY_INTO") or self.say == "/usr/bin/say") else 0

    def warm(self):
        """They begin to talk, or it does: one is there, or on its way. Gone, or old: another one."""
        with self.lock:
            if self.tries < 1 or a.dry or ending.is_set() or (self.p is not None and self.p.poll() is None and time.time() - self.since < self.OLD):
                return
            old, self.p, self.since = self.p, None, time.time()
            if old is not None and old.poll():                   # it can't, three times: `say` it is
                self.tries -= 1
            self.proof = time.time() - self.proven > self.OLD
            try:
                self.p = subprocess.Popen([a.vd or plat.exe(HERE, "vd"), "voice"] + plat.voice_flags("--voice", "--rate") + (["--proof", self.say] if self.proof else []),
                                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            except OSError:
                self.tries = 0
        self.end(old)

    def end(self, p):
        if p is not None and p.poll() is None:
            p.kill()

    def take(self, n):
        """The program that will say it, or None: then `say` does. One that is still loading is waited for: `say` would have to load as well, and hasn't begun."""
        with self.lock:
            p, self.p, proof, end = self.p, None, self.proof, max(time.time() + 0.2, self.since + self.LOADS)
        if p is None:
            return None
        try:
            while n == hushed[0] and time.time() < end:
                if select.select([p.stdout], [], [], 0.05)[0]:
                    if p.stdout.readline() == b"ready\n":
                        self.proven = time.time() if proof else self.proven
                        return p
                    break
        except (OSError, ValueError):
            pass
        self.tries -= n == hushed[0]                                 # a stop is no fault of its
        self.end(p)
        return None

    def tell(self, p, text):
        try:
            p.stdin.write((json.dumps({"say": text}) + "\n").encode())
            p.stdin.close()
            return True
        except (OSError, ValueError):
            self.end(p)
            return False

next_voice = NextVoice()

def run_voice(cmd, limit, n, words=""):
    """`words`: what `cmd` says. A voice that is ready says them sooner. True: that one has."""
    ready = next_voice.take(n) if words else None
    with voice_lock:
        if n != hushed[0]:
            next_voice.end(ready)
            return False
        if ready is not None and not next_voice.tell(ready, words):
            ready = None
        p = speaking[0] = ready or subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if words:
        next_voice.warm()
    try:
        code = p.wait(limit)
    except subprocess.TimeoutExpired:
        log(event="voice_stuck", after=round(limit))
        next_voice.tries -= ready is not None
        p.kill()
        code = None
    if ready is not None and code and n == hushed[0]:                # it couldn't, or fell over: `say` says it, so that nothing is lost
        next_voice.tries -= 1
        return run_voice(cmd, limit, n)
    return ready is not None

ai_voice = [None]                    # chatgpt_voice.py, once it runs
ai_voice_says = queue.Queue()
ai_voice_rest = [0.0, 0]             # not before then is it tried again; and how often it has failed in a row
ai_voice_n = [0]
ai_voice_lock = threading.Lock()     # two want it at once: one program is enough
ai_voice_told = [False]              # that it doesn't work is said once
# Measured: 0.9 to 1.6 s once the line is open. The first words over a new one can take 6 s: nobody waits that long for an answer, so
# the Mac's voice says those, and the line is there for the next ones.
BEGIN_LIMIT = float(os.environ.get("VD_VOICE_BEGIN", "3"))

def ai_voice_send(**m):
    p = ai_voice[0]
    if p is not None and p.poll() is None:
        try:
            p.stdin.write(json.dumps(m) + "\n"); p.stdin.flush()
        except (OSError, ValueError):
            pass

def ai_voice_ready():
    if not AI_VOICE or time.time() < ai_voice_rest[0] or ending.is_set():
        return False
    with ai_voice_lock:
        p = ai_voice[0]
        if p is None or p.poll() is not None:
            try:
                p = ai_voice[0] = subprocess.Popen([sys.executable, os.path.join(HERE, "chatgpt_voice.py")], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                                   stderr=subprocess.DEVNULL, encoding="utf-8", bufsize=1)
            except OSError:
                return False
            def read():
                for line in p.stdout:
                    try:
                        ai_voice_says.put((p, json.loads(line)))
                    except ValueError:
                        pass
                ai_voice_says.put((p, {"over": 1}))
            threading.Thread(target=read, daemon=True).start()
    return True

def ai_voice_soon():
    """A request has come in, so there will be an answer to say: the line to the voice takes 1.5 to 2.2 s to open."""
    if AI_VOICE and not voiceover_on() and ai_voice_ready():
        ai_voice_send(soon=1)

def ai_voice_failed(why, off=False):
    ai_voice_rest[1] += 1
    log(event="ai_voice_failed", why=why, off=off)
    if off or ai_voice_rest[1] >= 3:             # every try is a wait before the Mac's voice begins
        ai_voice_rest[0] = time.time() + (600 if off else 300)      # not for good: somebody may sign in
        if off and not ai_voice_told[0] and not ending.is_set():
            ai_voice_told[0] = True
            speak_q.put((hushed[0], "ChatGPT's voice doesn't work right now, so you hear the Mac's. Settings can tell you more."))

def say_with_ai(text, n):
    """True: it is said, or was told to be quiet. False: somebody else has to say it."""
    if not ai_voice_ready():
        return False
    with voice_lock:
        if n != hushed[0]:
            return True
        ai_voice_n[0] += 1
        mine, p = ai_voice_n[0], ai_voice[0]
        ai_voice_send(say=text, n=mine)
    end, begun = time.time() + BEGIN_LIMIT, False
    while n == hushed[0]:
        try:
            who, m = ai_voice_says.get(timeout=0.05)
        except queue.Empty:
            if time.time() > end:
                ai_voice_send(hush=1)
                ai_voice_send(soon=1)
                ai_voice_failed("stuck" if begun else "slow")
                return False
            continue
        if who is not p:
            continue
        if n != hushed[0]:                       # its "failed" is the answer to "be quiet": that is no failure
            break
        if m.get("begun") == mine:
            end, begun = time.time() + say_limit(text), True
        elif m.get("done") == mine:
            ai_voice_rest[1] = 0
            return True
        elif m.get("failed") == mine and m.get("mild"):
            # Nothing is wrong. No line is open, such as for "Stopped." or after a long task, and the Mac's voice needn't wait for one.
            if busy.is_set() or not speak_q.empty():
                ai_voice_send(soon=1)
            return False
        elif m.get("failed") == mine or m.get("over"):
            ai_voice_failed(m.get("why") or "it ended", bool(m.get("off")))
            return False
    return True

def say_one(text, n):
    if isinstance(text, tuple):                                      # a sound
        run_voice(sound_cmd(text[1]), 5, n)
        time.sleep(0.2)
        return
    vo = voiceover_on()
    by = None
    t0 = time.time()
    log(event="speak_start", text=text, how="voiceover" if vo else "chatgpt" if AI_VOICE else "say")
    if vo:
        pill(json=json.dumps({"announce": text}))
        until = t0 + min(20, 0.6 + len(text.split()) / 2.6)          # VoiceOver gives no "done": a fair guess at its pace
        while time.time() < until and n == hushed[0]:
            time.sleep(0.05)
    elif not say_with_ai(text, n):
        by = run_voice(plat.say_cmd(HERE, text), say_limit(text), n, text)
    time.sleep(0.3)                                                  # the room's echo dies away
    log(event="speak_end", ms=round((time.time() - t0) * 1000), ready=by)

silent_from = [0.0]                  # when it last stopped talking

def speaker():
    while True:
        n, text = speak_q.get()
        saying[0] = isinstance(text, str)
        try:
            # 18 Dec: muting the microphone closes the piece being said, so speaking over the person cut their words
            # short and lost the rest. Wait for their pause first (at most 6 s).
            waited = time.time()
            while talking.is_set() and time.time() - waited < 6 and n == hushed[0]:
                time.sleep(0.05)
            if n == hushed[0]:                       # not stopped while it waited
                speech_on.set()
                ears_say("mute")
                say_one(text, n)
        finally:
            saying[0] = False
            # 22 Dec: always, whatever went wrong while it spoke. A voice that hung or could not start left the
            # microphone muted for good, with "Listening" still on the pill: nothing said could bring it back.
            if speak_q.empty() and speech_on.is_set():
                speech_on.clear()
                silent_from[0] = time.time()
                if listening.is_set():
                    ears_say("unmute")

threading.Thread(target=keep_going(speaker), daemon=True).start()

# ---- the stop key (22 Dec): Esc, or the one chosen in the settings (VD_STOP_KEY; "off" for none). `vd stopkey` asks macOS
# or Windows for that one key, and only while there is something to stop: it works, asks or talks. The rest of the time the
# key is the front app's, as ever, and Wilco is told about no other key. Without that helper all else works as before.
STOP_KEY = (os.environ.get("VD_STOP_KEY") or "esc").strip().lower()
key_helper = [None]
key_on = [False]

def start_stop_key():
    if STOP_KEY in ("off", "none", "no", "0", "-") or a.dry or a.feed:       # a recording: a test
        return
    try:
        p = key_helper[0] = subprocess.Popen([a.vd or plat.exe(HERE, "vd"), "stopkey", "--key", STOP_KEY], stdin=subprocess.PIPE,
                                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)
    except OSError as e:
        log(event="stop_key_gone", why=repr(e)[:200])
        return
    threading.Thread(target=read_stop_key, args=(p,), daemon=True).start()

def read_stop_key(p):
    for line in p.stdout:
        if line.strip() == "pressed":
            key_pressed()
        elif line.strip():
            log(event="stop_key", says=line.strip()[:200])
    key_helper[0] = None
    if not ending.is_set():
        log(event="stop_key_gone", code=p.wait())

def key_pressed():
    """It may come just as the work ends: then there is nothing to do, and it does nothing."""
    if busy.is_set() or at_hand.is_set() or confirm[0] is not None or wishing[0]:
        if not said_stop[0] or unsent:          # else: pressed again while it is stopping
            stop_now("key")
    elif talks():
        be_quiet("key")

def arm_stop_key():
    p, want = key_helper[0], anything_to_stop()
    if p is not None and want != key_on[0]:
        key_on[0] = want
        try:
            p.stdin.write("on\n" if want else "off\n")
            p.stdin.flush()
        except (OSError, ValueError):
            pass

# ---- asking first (17 Dec): the screen tool waits for the person's yes before anything that can spend, send or
# delete. It writes the question to the confirm file; what the microphone hears next answers it. A yes counts when the
# sentence says nothing else. The same goes for a no: "No, send it to Bob instead." is a new request, and nothing is pressed.
CONFIRM_FILE = os.path.join(plat.run_dir(), "vd-confirm-" + a.overlay_id) if a.overlay_id else None
ANSWER_FILE = os.path.join(plat.run_dir(), "vd-answer-" + a.overlay_id) if a.overlay_id else None
SAID_FILE = os.path.join(plat.run_dir(), "vd-said-" + a.overlay_id) if a.overlay_id else None
confirm = [None]                     # the question waiting for an answer: {"nonce", "question"}
making = [None]                      # a new command: (what it has asked for: "say", "do" or "sure", the words, what to do, when, the question, what they had said)
YES = {"yes", "yeah", "yep", "yup", "yes please", "yes do it", "yes go ahead", "do it", "go ahead", "go for it", "sure",
       "okay", "ok", "yes okay", "confirm", "yes confirm", "press it", "yes press it", "correct", "that's right", "sure thing",
       "yes yes"}
NO_START = {"no", "nope", "nah", "don't", "dont", "stop", "cancel", "wait", "never", "not"}

YES_NAMED = os.environ.get("VD_YES") == "named"     # the yes must name the action: "yes, delete"

# What a yes that names the action may say besides: "Yes, please go ahead and send it now.", "Yes, place the order."
ALSO_YES = re.compile(r"(?<![\w'])(?:yes|yeah|yep|yup|sure|okay|ok|please|then|and|just|right now|now|definitely|absolutely|of course|"
                      r"correct|that's right|i'm sure|i am sure|i said|do it|do|go ahead|go for it|let's|you can|you may|"
                      r"i want (?:you )?to|i'd like (?:you )?to|press|click|push|tap|it|this|that one|that|them|the|my|"
                      r"thanks|thank you(?: (?:so|very) much)?|button|message|mail|email|letter|text|note|reply|answer|comment|"
                      r"post|order|payment|form|files?|folder|document|photos?|pictures?|event|app|(?:to (?:the )?)?trash)(?![\w'])")
SMALL = {"to", "in", "on", "for", "from", "with", "and", "or", "of", "by", "at", "as", "all"}

# A yes in other words, and what may stand beside a yes or a no without saying more (23 Dec: "Yes, please do it." and "Go
# ahead, please." were taken for new requests, and Wilco asked the same thing once more). "Okay" and "sure" alone count, see
# YES. "Of course", "absolutely" and "please do" alone don't: a slow speaker's "not" may still come.
CLEAR_YES = re.compile(r"(?<![\w'])(?:yes|yeah|yep|yup|(?:(?:that's|that is) )?correct|confirm(?:ed)?|(?:that's|that is) right|go for it|press it|"
                       r"(?:let's )?do (?:it|that|so)|go (?:right )?ahead)(?![\w'])")
BESIDE = re.compile(r"(?<![\w'])(?:absolutely|definitely|certainly|exactly|indeed|of course|please do|actually|by all means|be my guest|"
                    r"very (?:well|much(?: so)?)|sir|ma'am|hell|(?:(?:that|it) )?works(?: for me)?|(?:that's|that is) (?:it|the one|what i (?:want|mean|meant|said))|"
                    r"(?:(?:that's|that is|it's|it is|(?:that|it) would be|(?:(?:that|it|all|everything) )?(?:sounds|looks)(?: like)?|all|very) )?(?:an? )?"
                    r"(?:fine|okay|ok|good|great|right|correct|al(?:l ?)?right|perfect|excellent|wonderful|lovely|nice|cool)(?: idea)?(?: (?:by|to|with) me)?|"
                    r"i(?:'m| am) (?:fine|okay|ok|good|happy) with (?:it|that|this)|i(?:'d| would) (?:appreciate (?:it|that)|love to)|"
                    r"i(?:'m| am) sure|i(?: want| would like|'d like)(?: you)?(?: (?:it|that|to))?|i (?:agree|do|would)|you (?:can|may)|"
                    r"okay|ok|sure|al(?:l ?)?right|right now|right|please|just|well|oh|so|then|and|now|i mean|i said|let's go|continue|proceed|"
                    r"carry on|make it so|thanks|thank you(?: (?:so|very) much)?)(?![\w'])")
# "Yes, and": there is more to come. And "Okay, now" is how a request begins.
GOES_ON = re.compile(r".*\b(?:and(?: then| now)?|(?<!do )(?<!much )so|just|(?<!very )well|oh|let's|(?<!what )i (?:mean|said)|actually|(?:want|like)(?: you)? to)|(?:(?:yes|yeah|yep|yup|okay|ok|sure|correct|oh|well) )+(?:now|then)")
UNSURE = re.compile(r"(?<![\w'])(?:i(?:'m| am) not sure|not sure|i don't know|(?:i have )?no idea|i (?:guess|think|suppose)(?: so)?)(?![\w'])")
NO_SAID = re.compile(r"(?:(?:oh|well|please|of course|absolutely|definitely|certainly|god|hell|sorry|so|and|but|okay|ok|right|al(?:l ?)?right|i said|"
                     r"i mean|i'd|i would|i|better|rather|probably|maybe|sounds good) )*(no|nope|nah|don't|dont|do not|stop|cancel|wait|never|not)(?= |$)")
NO_REST = re.compile(r"(?<![\w'])(?:no|nope|nah|stop|cancel|wait|never|not|yet|today|way|at all|leave it|forget it|rather|better|maybe|probably|"
                     r"i|i'd|sorry|god|hell|it|that|this|them|one)(?![\w'])")
SAY_AGAIN = re.compile(r"(?:(?:sorry|wait|okay|please|can you|could you|would you) )*(?:say (?:(?:that|it|this) )?(?:again|once more|one more time)|"
                       r"repeat(?: (?:that|it|this|the question))?|ask(?: me)?(?: (?:that|it))? again|(?:once|one) more(?: time)?|again|pardon(?: me)?|"
                       r"sorry|come again|huh|what|what (?:was|is) (?:that|it|the question)|what did you (?:say|ask)|"
                       r"i (?:didn't|did not|couldn't|can't) (?:hear|get|catch|understand)(?: (?:that|it|you|the question))?)(?: (?:please|again|thanks))*")
LET_ME_THINK = re.compile(r"(?:(?:okay|please|wait|just) )*(?:let me (?:think|see|check|look)(?: (?:about|at) (?:it|that|this))?|i(?:'m| am) thinking|"
                          r"(?:give me |i need )?(?:a|one) (?:second|2nd|sec|moment|minute))(?: please)?")

def yes_or_no(text, word="", question="", so_far=False, named=False):
    """The answer: "yes", "no", "again" (they didn't get the question), "wait" (they think about it), "moved" (it is about
    something else, so it is a new request), or None: not clear, so Wilco asks for a yes or no once more. `so_far`: the
    person may not be done, so a no counts only when nothing follows it yet. `named`: it does name the action."""
    if stop_said(text):                         # "Please stop.", "Okay, stop.", "Hold on.": it asked again after these (22 Dec)
        return "no"
    text = text.lower().replace("\u2019", "'")
    ws = re.sub(r"[^\w' ]", " ", text).split()
    hesitates = bool(ws) and UMS.fullmatch(ws[-1]) is not None      # "Okay, hmm ..."
    # "Y-yes.", "Yes, yes, yes.", "Yep, yep.": a stutter's letter and a repeated word are not more words.
    ws = fluent([w for w in ws if len(w) > 1 or w in ("i", "a")])
    k = ws.index(word) + 1 if word in ws else 0        # "Yes, send Bob." to an assistant called Bob is not "Yes, send."
    words = nameless(ws[:k]) + ws[k:k + 1] + nameless(ws[k + 1:]) if k else nameless(ws)
    said = " ".join(words)
    if not words or re.search(r"\buh\W?huh\b", text):
        return None
    if SAY_AGAIN.fullmatch(said):
        return "again"
    if LET_ME_THINK.fullmatch(said):
        return "wait"
    said = " ".join(re.sub(r"\b(?:no (?:problem|worries)|why not|i (?:don't|do not) (?:mind|care)|if you (?:like|want))\b", " ", said).split())     # "No problem, go ahead."
    doubts = hesitates or UNSURE.search(said) is not None
    said = " ".join(UNSURE.sub(" ", said).split())
    denied = re.compile(r"(?<![\w'])(?:(?:of course|absolutely|definitely|certainly) )?(?:don't|dont|do not|not|never)(?: (?:please|just|you|dare|want|like|think|so|to|do|press|go ahead|it|that|this|them%s)(?![\w']))*"
                        % ("|" + re.escape(word) if word else ""))
    left = denied.sub(" ", said)                 # "Don't do it." has no "do it" in it
    clear, small = CLEAR_YES.search(left), words[0] in ("yes", "yeah", "yep", "yup", "okay", "ok", "sure")
    # It names the action and says nothing more. 23 Dec: "Yes, but send it to Bob instead." pressed Send, and so did "Okay, who
    # do I send it to?". Those are new requests now: the question is closed, nothing is pressed, and the agent gets the sentence.
    asked = {word} | set(re.sub(r"[^\w' ]", " ", question.lower()).split()) - SMALL
    if word in ("call", "huddle", "facetime", "dial", "redial"):        # "Yes, call her.", and "Yes, start it." names it too
        asked |= {"her", "him", "them", "start", "call"}
        word = next((w for w in (word, "call", "start") if w in words), word)
    elif word in ("mark", "marks"):
        asked |= {"mark", "all", "everything", "as", "read"}
        word = "mark"
    if not doubts and not any(w in NO_START for w in said.split()):
        asks = text.rstrip().endswith("?")
        if word and word in words and (small or (clear and not asks)) and set(ALSO_YES.sub(" ", said).split()) <= asked:
            return "yes"
        if (named or not YES_NAMED) and (said in YES or (small and " ".join(words[1:]) in YES) or
                              (clear and not asks and not GOES_ON.fullmatch(said) and
                               not BESIDE.sub(" ", CLEAR_YES.sub(" ", said)).split())):
            return "yes"
    no = NO_SAID.match(said)
    rest = denied.sub(" ", said[no.start(1):] if no else said)                  # "Okay, but not now.": what counts comes after the "but"
    more = set(ALSO_YES.sub(" ", NO_REST.sub(" ", BESIDE.sub(" ", CLEAR_YES.sub(" ", rest)))).split()) - asked
    if more and (so_far or len(words) >= 3):
        return "moved"
    return "no" if no and not clear else None

def answer_confirm(ans, text):
    c = confirm[0]
    if not c or not ANSWER_FILE:
        return
    tmp = ANSWER_FILE + ".tmp"
    open(tmp, "w").write(c["nonce"] + " " + ans)
    plat.replace(tmp, ANSWER_FILE)
    confirm[0] = None
    log(event="confirm_answer", answer=ans, text=text)
    out("> ", text, {"yes": "   (yes: doing it)", "moved": "   (a new request: not done)"}.get(ans, "   (no: not done)"))

def button_pressed():
    """The pill's stop button writes "button" into the stop file, also when a stop of Wilco's own is in there already."""
    if not STOP_FILE or (said_stop[0] and not unsent):       # unsent: a request said since then, which waits for the program
        return False
    try:
        with stop_lock, open(STOP_FILE) as f:
            return f.read() == "button" or not stop_seen[0]
    except OSError:
        return False

def button_done():
    """Seen. A stop of Wilco's own stands until the next request."""
    if stop_seen[0]:
        open(STOP_FILE, "w").write("Wilco")
    else:
        clear_stop()

def watch_stop():
    while True:
        time.sleep(0.1)
        arm_stop_key()
        if button_pressed():
            if busy.is_set() or at_hand.is_set() or confirm[0] or wishing[0]:
                stop_now("button")
            elif talks():
                button_done()
                be_quiet("button")
            else:                                           # nothing running: the button puts the listening to sleep
                button_done()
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
                confirm_at[0] = time.time()
                log(event="confirm_asked", question=c.get("question"))
                earcon("needs")
                if not has_filter[0] and noise_lately(60) >= 2:
                    name_the_action(c, aloud=False)             # a small "yes" won't do: said and shown from the start
                out("  ", c.get("question", "") + " (" + (c.get("hint") or "Say yes or no.").lower().rstrip(".") + ")")
                speak(c.get("question", "") + " " + (c.get("hint") or "Say yes or no."), now=True)
        elif not c and confirm[0]:
            log(event="confirm_closed")                     # answered on screen, timed out, or stopped
            confirm[0] = None
            hush()                                          # don't go on asking a question that is answered

asked_nonces = []
confirm_at = [0.0]

def ask(text, source):
    if not (swapping.is_set() and claude is swapped[0]):     # the hands of the one that is being ended stay stopped until it is gone (claude_ended)
        clear_stop()
    agent_asked[0] = 0.0                    # whatever it asked has its answer now
    told_early.clear()                      # and the next answer is one to this
    # "Go on?" is answered in many ways: "Yes, please.", "Continue.", "More." Miss one and the next part of a letter is
    # cut short without a word (21 Dec), so after that question anything counts. An answer that isn't a reading is
    # short anyway. A request made while one is being worked on joins it: a reading stays a reading.
    reading[0] = READ_ME.search(text) is not None or more_to_read[0] or (reading[0] and busy.is_set())
    words = text
    if done_here and source != "instant-fallback":
        text = "(Already done for the person just now, without you: " + "; ".join(done_here) + ".)\n" + text
        done_here.clear()
    n = len(sent_at) + 1
    sent_at[n] = time.time()
    log(event="sent", n=n, text=text, source=source, busy=busy.is_set())
    if claude is None:
        out("> would send: ", text)
        return
    if not send_ask(text, words):
        told_down[0] = True
        pill(state="warn", status=KEEPS_STOPPING)
        speak(AI + " isn't running right now. I'll tell you when it's back.")
    elif away.is_set() and seen_at[0] <= away_at[0]:
        told_at[0] = time.time()
        speak("I still can't reach " + AI + ". I'll keep trying.")

def read_claude():
    while claude is not None:
        read_answers(claude)
        ours = claude is swapped[0]
        while swapping.is_set() and not ending.is_set():     # change_ai has ended it. Another one only starts when that is taken back
            time.sleep(0.05)
        if ending.wait(0.5):                 # Ctrl-C, for one, ends Wilco and Claude's program together
            return
        claude_ended(ours)

# With VD_SAY=1 (talk.sh, with Claude) its closing words come with its last step, and are said as soon as that has worked: waiting until
# it had looked at the result took 0.6 s more (25 Dec). It looks all the same: "-" then means "yes, so it is", and anything else is said, too.
HEARD_LINE = "The person has heard: "        # vd.swift, heardLine: only then has it worked
with_step = {}                   # the closing words that came with a step which is being done: by the call's id
told_early = []                  # the sentences of the answer that is still to come which they have heard already

def words_of(text):
    return re.findall(r"[^\W_]+", text.lower())

def not_yet(text):
    """The sentences of it that they haven't heard: "Bold now. The title is, too." after "Bold now." is only the second one."""
    return " ".join(s for s in re.split(r"(?<=[.!?])\s+", text) if words_of(s) and words_of(s) not in told_early)

def said_with_step(m):
    """From the agent's stream: a step with closing words begins, or has ended. Were they said?"""
    for b in (m.get("message") or {}).get("content") or []:
        if not isinstance(b, dict):
            continue
        if b.get("type") == "tool_use" and isinstance(b.get("input"), dict) and b["input"].get("say"):
            with_step[b.get("id")] = " ".join(str(b["input"]["say"]).split())
            if SAID_FILE:
                threading.Thread(target=wait_for_said, args=(b.get("id"), with_step[b.get("id")]), daemon=True).start()
        elif b.get("type") == "tool_result" and b.get("tool_use_id"):
            said, c = with_step.pop(b["tool_use_id"], None), b.get("content")
            text = c if isinstance(c, str) else next((x.get("text") or "" for x in c or [] if isinstance(x, dict) and x.get("type") == "text"), "")
            if said and text.startswith(HEARD_LINE):
                say_it_now(said)

def say_it_now(said):
    said = not_yet(said)
    if stop_seen[0] or not said:
        return
    told_early.extend(words_of(s) for s in re.split(r"(?<=[.!?])\s+", said))
    busy_now()
    log(event="said", text=said)
    out("  ", said)
    speak(said, answer=True)

def wait_for_said(id, said):
    """The page they asked for is there, but the AI's answer waits until all of it has come: vd leaves a file as soon as the page has
    its name (25 Dec: on Wikipedia 1.5 s sooner). Who takes the words out of with_step says them, here or when the answer comes."""
    while id in with_step:
        try:
            with open(SAID_FILE, encoding="utf-8") as f:
                there = " ".join(str(json.load(f).get("say")).split()) == said
        except (OSError, ValueError, AttributeError):
            there = False
        if there and with_step.pop(id, None):
            try:
                os.remove(SAID_FILE)
            except OSError:
                pass
            say_it_now(said)
            return
        time.sleep(0.03)
    try:
        os.remove(SAID_FILE)                     # its answer came first
    except OSError:
        pass

def still_to_say(said):
    """Of its last words, what they haven't heard yet. A bare "-" stays one."""
    return not_yet(said) if told_early else said

def read_answers(proc):
    signed_out = False
    with_step.clear()
    for line in proc.stdout:
        last_out[0] = time.time()
        try:
            m = json.loads(line)
        except ValueError:
            continue
        if m.get("type") in ("assistant", "user"):
            last_step[0] = time.time()
            said_with_step(m)
        if m.get("type") == "user":              # a tool has answered: something was looked at, or done
            stepped[0] = True
        if m.get("error") == "authentication_failed":        # nobody signed in, or expired, or taken back: each has its own words
            signed_out = True
        if m.get("subtype") == "api_retry":      # no status: it got no answer at all; a status: the service has a problem
            once = m.get("attempt") == 1 and line_known[0]       # a hiccup, unless the look finds nobody there either
            retry_at[0] = 0.0 if m.get("error_status") or once else time.time()
        if m.get("type") == "result":
            # Measured (Claude Code 2.1.351): a message sent while a task runs is folded into that task, which then
            # ends with ONE result. So a result means the agent is idle, however many messages went in.
            asked = " ".join(open_asks)
            pending[0] = 0
            busy.clear()
            open_asks.clear()
            said = (m.get("result") or "").strip()
            log(event="result", text=said, error=bool(m.get("is_error")), status=m.get("api_error_status"), fault=m.get("api_error"),
                turns=m.get("num_turns"), ms=m.get("duration_ms"), pending=pending[0],
                cost=m.get("total_cost_usd"), usage={k: v for k, v in (m.get("usage") or {}).items() if k.endswith("tokens")})
            if m.get("is_error") and not stop_seen[0]:
                said = plain_error(m, said, asked, signed_out, early=bool(told_early))
            elif not m.get("is_error"):
                answered_once[0] = True
                goes_on(True)
                if away.is_set():
                    claude_is_back(answered=True)
            signed_out = False
            early, said = bool(told_early), said if m.get("is_error") else still_to_say(said)
            told_early.clear(); with_step.clear()
            if said in ("-", "…", "...", ""):
                more_to_read[0] = False                  # "Go on?" has had its answer
                if not stop_seen[0] and not early:
                    # "-": not for it. "...": maybe the start of a request ("Rent is 1,450." ... "What's the total?"), so it
                    # listens on. Those don't count as not for it, but many of them with no request do put it to sleep.
                    silent_run[0] += 1
                    if said in ("-", ""):
                        ignored_run[0] += 1
                    if ignored_run[0] >= SLEEP_IGNORED:
                        fall_asleep("%d not for it" % ignored_run[0])
                    elif silent_run[0] >= SLEEP_SILENT:
                        fall_asleep("%d with nothing to do" % silent_run[0])
            else:
                busy_now()
            if said and said not in ("-", "…", "..."):
                agent_asked[0] = time.time() if said.rstrip().endswith("?") else 0.0
                out("  ", said)
                more_to_read[0] = reading[0] and said.rstrip().endswith("?")
                if not stop_seen[0]:
                    speak(said, whole=reading[0], answer=not m.get("is_error"))
                    if m.get("is_error") and not SPEAK:      # its answers are on the pill anyway (vd show --hook)
                        pill(answer=said)
                    if m.get("is_error") and NO_USE.search(said):
                        goes_on(False)
                        way_out()
            if away.is_set():
                pill_idle()
            elif stop_seen[0]:
                pill(state="ready", status="Stopped")
            elif listening.is_set() and not asleep.is_set():     # it may just have fallen asleep, and the pill says so
                pill(state="ready", status="Listening")

# ---- when Claude's program ends by itself (21 Dec): it crashed, or the Mac ran out of memory. Wilco used to end with it,
# without a word, and only the menu could start it again: a lock-out for anyone who can't use their hands. Now another
# one is started, at once, or a little later each time while they keep ending, and the person is told when something of
# theirs was cut off. What was being done is never done again by itself: some of its steps may already have been taken.
STOP_WAIT = float(os.environ.get("VD_STOP_WAIT", "20"))      # it answers a "stop" in 0.01 s, offline and in mid-action too: silent this long, it hangs
SHORT_LIFE = float(os.environ.get("VD_SHORT_LIFE", "60"))    # seconds: one that ended sooner may well end again
RETRY = float(os.environ.get("VD_RETRY", "5"))               # then the next ones start after 5, 15, 45, and every 60 s
KEEPS_STOPPING = AI + " keeps stopping"
short_lives = [0]                # how many in a row ended that soon
told_down = [False]              # the person knows it isn't running, so they are told when it is again

def later(seconds, fn, *args):
    t = threading.Timer(seconds, fn, args)
    t.daemon = True
    t.start()

def end_hung(proc, since):
    """"Stop" was said and not a line came back: its program hangs. End it, and another one starts."""
    if proc is claude and last_out[0] < since and not ending.is_set():
        log(event="claude_hung")
        proc.kill()

def claude_ended(ours=False):
    global claude
    lived, told_to_stop = time.time() - claude_at[0], stop_seen[0]
    try:
        code = claude.wait(2)
    except subprocess.TimeoutExpired:            # it closed its output and goes on: two at once would get in each other's way
        claude.kill()
        code = "killed"
    try:
        claude.stdin.close()
    except OSError:                              # it never read the last line
        pass
    with claude_lock:
        # Said after they had taken the change of AI back (ours): that is for the next program, and nothing of it was cut off.
        cut = " ".join(open_asks + ([] if ours else [words for text, words in unsent])) if open_asks else ""
        cut_off[0] = cut or cut_off[0] or ""
        open_asks.clear(); pending[0] = 0; busy.clear()
        if cut and not ours:
            unsent.clear()
    reading[0] = more_to_read[0] = False; agent_asked[0] = 0.0
    short_lives[0] = 0 if ours or lived >= SHORT_LIFE else short_lives[0] + 1
    log(event="claude_ended", lived_s=round(lived, 1), code=code, short_lives=short_lives[0], cut=bool(cut))
    out("(" + AI + "'s program " + ("was ended" if ours else "ended by itself") + ": starting it again)")
    close_question()
    if cut:
        halt("claude ended")                     # its screen tool may still be in the middle of something
        if not told_to_stop and not ours and short_lives[0] < 2:
            speak(AI + " stopped in the middle of that, so I'm starting it again. Please say it once more.")
    fresh = None
    while fresh is None:
        if short_lives[0] >= 2:
            down.set()
            pill(state="warn", status=KEEPS_STOPPING)
            if not told_down[0] and not asleep.is_set():
                told_down[0] = True
                speak(KEEPS_STOPPING + ". I'll keep trying, and tell you when it's back.")
                goes_on(False)
                way_out()
            ending.wait(min(RETRY * 3 ** min(short_lives[0] - 2, 3), 60))
        if ending.is_set():
            return
        try:
            fresh = start_claude()
        except OSError as e:                     # it is being updated at this moment, or gone
            log(event="error", where="start_claude", why=repr(e)[:300])
            short_lives[0] += 1
    with claude_lock:
        claude, claude_at[0] = fresh, time.time()
        last_out[0] = last_step[0] = time.time()
        # Said when it had just ended, with nothing cut off: nobody has read it, so it goes out now.
        waiting = [] if down.is_set() else unsent[:]
        unsent.clear(); pending[0] = 0; busy.clear(); down.clear()
        if waiting and ours:
            clear_stop()
        for text, words in waiting:
            send_ask(text, words)
    log(event="claude_started", waiting=len(waiting))
    if short_lives[0] >= 2:
        later(10, claude_stays, fresh)
    elif not waiting:
        pill_idle()

def claude_stays(proc):
    """It has run for 10 s: the ones before it ended sooner."""
    if proc is not claude or proc.poll() is not None or ending.is_set():
        return
    if told_down[0] and not asleep.is_set():
        speak(AI + " is running again.")
    told_down[0] = False
    if not busy.is_set():
        pill_idle()

def pill_idle():
    if asleep.is_set():
        pill(state="ready", status=ASLEEP)
    elif not ears_failed.is_set():
        pill(state="ready", status="Listening" if listening.is_set() else "Not listening")

def pill_busy():
    pill(state="busy", status=(open_asks[-1] if open_asks else "Working")[:60])

def new_start_note():
    """A new program knows nothing of the talk so far. It is told so, once, in front of its first request."""
    if cut_off[0] is None:
        return ""
    was, came_back = cut_off[0][-300:], CAME_BACK and not answered_once[0]
    note = ("The person has just chosen you in place of another AI, so you" if came_back and CAME_BACK == "changed" else
            "Wilco ended by itself and was started again just now, so you" if came_back else "You were started again just now and")
    note += " don't remember what was said before."
    if was:
        note += " The person's last request, \u201c" + was + "\u201d, was cut off, and may be done already, or half done."
    elif came_back:
        note += " What they asked for last may be done already, or half done."
    if was or came_back:                         # a message must not go out twice, nor six clicks become eight
        note += (" If they ask for it again, look first and do only what is still missing. If it looks done already, say so "
                 "and ask before you do it a second time.")
    return "(" + note + ")\n"

# ---- when Wilco's own program ends by itself (22 Dec): the app starts it again and tells it how it was: "listening",
# "quiet" (the same, but it keeps ending: not a word until it has stayed a while), "asleep" or "paused" (the microphone
# was turned off, and stays off). The app only has the pill's words for that, and those are often about the work instead
# ("Working", or a step's name). So how it really is gets kept in a file, and there "asleep" and "paused" count for more.
# After change_ai it is "changed", or "kept" when the other AI could not be started.
CAME_BACK = os.environ.get("VD_CAME_BACK", "")
STAYS = float(os.environ.get("VD_STAYS", "15"))
STATE_FILE = os.path.join(plat.run_dir(), "wilco-state-" + a.overlay_id) if a.overlay_id else None

state_lock = threading.Lock()

def keep_state(gone=False):
    if not STATE_FILE:
        return
    with state_lock:
        try:
            if gone:
                os.remove(STATE_FILE)
                return
            with open(STATE_FILE + ".new", "w") as f:
                f.write("paused" if not listening.is_set() else "asleep" if asleep.is_set() else "listening")
            plat.replace(STATE_FILE + ".new", STATE_FILE)
        except OSError:
            pass

if CAME_BACK:
    try:
        with open(STATE_FILE or os.devnull) as f:
            kept = f.read()
        CAME_BACK = kept if kept in ("asleep", "paused") else CAME_BACK
    except OSError:
        pass
else:
    keep_state(gone=True)                        # started by a person: how the last one was no longer counts

def come_back():
    log(event="came_back", was=CAME_BACK)
    cut_off[0] = ""
    if CAME_BACK == "asleep":                    # in silence: it may be the middle of the night
        pill_idle()
    elif CAME_BACK == "listening":
        speak("I stopped for a moment, but I'm back. If you just asked me for something, please say it again.")
    elif CAME_BACK == "changed":
        tell(AI + " does the thinking now. If you just asked me for something, please say it again.")
    elif CAME_BACK == "kept":
        tell("I couldn't change to another AI, so " + AI + " goes on.")
    elif CAME_BACK == "quiet":
        later(STAYS, lambda: listening.is_set() and not asleep.is_set() and speak("I'm back, and I'm listening."))

def close_question():
    """The screen tool that asked it belonged to the program that ended: a yes said now must not answer it."""
    if confirm[0] is None or confirm[0].get("own"):          # Wilco's own question (ask_person) has nothing to do with it
        return
    confirm[0] = None
    forget_question()
    pill(json=json.dumps({"confirm": ""}))

def forget_question():
    for f in filter(None, (CONFIRM_FILE, ANSWER_FILE, SAID_FILE)):
        try:
            os.remove(f)
        except OSError:
            pass

# ---- when Claude can't be reached (21 Dec). Five times in three days its address stopped answering for some minutes, while
# the rest of the internet worked. Measured with Claude Code 2.1.351: when nothing comes back at all, it reports that after
# 78 s for the first time, and tries on for many minutes; when it is refused, for three. The person heard "Still working on
# it", and a request could be carried out minutes later, when they had long moved on. So Wilco looks for itself: it opens a
# connection to the same address and closes it again, sending nothing. It says so, and a request that can't get through is
# dropped, out loud, never done late.
UNREACHED = float(os.environ.get("VD_UNREACHED", "8"))   # seconds without a word before it looks
GIVE_UP = float(os.environ.get("VD_GIVE_UP", "45"))      # seconds after it said so, whether the line came back or not
LOOK_AGAIN = float(os.environ.get("VD_LOOK_AGAIN", "5"))
BACK_NEWS = float(os.environ.get("VD_BACK_NEWS", "900")) # asleep, and gone for longer than this: it comes back without a word
kept = [None]                    # the address that answered: names can't be looked up while the internet is down
line_known = [False]             # a look got through once
seen_at = [0.0]                  # when a look last got through
answered_once = [False]          # Claude answered once
noes = [0]                       # tries in a row that found nobody there
last_no = [0.0]
look_began = [0.0]               # 0: no look is going on
dead_at = [0.0]                  # when nobody was there twice in a row, last
retry_at = [0.0]                 # when Claude Code itself last said that a connection failed
told_at = [0.0]                  # when the person was told, for the request at hand
stepped = [False]                # something was already done for the request at hand
away_at = [0.0]

def claude_address(ai=None):
    """Where the AI's program connects to. None when that can't be told: through a proxy, or in another company's cloud."""
    env, ai = os.environ.get, ai or a.ai
    if any(env(k) or env(k.lower()) for k in ("HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY")):
        return None
    if ai != "claude":                           # agy 1.6.3's own default (agy acp --help), and the one in chatgpt.py
        return {"gemini": "daily-cloudcode-pa.googleapis.com", "chatgpt": "api.openai.com"}[ai], 443
    if any(env("CLAUDE_CODE_USE_" + k) for k in ("BEDROCK", "VERTEX", "FOUNDRY")):
        return None
    try:
        u = urlsplit(env("ANTHROPIC_BASE_URL") or "https://api.anthropic.com")
        return (u.hostname, u.port or (80 if u.scheme == "http" else 443)) if u.hostname else None
    except ValueError:
        return None

def look_for_claude():
    look_began[0] = time.time()
    for to in (kept[0], claude_address()):
        if to is None:
            continue
        try:
            with socket.create_connection(to, 4) as c:
                kept[0] = c.getpeername()[:2]
            line_known[0], noes[0], seen_at[0] = True, 0, time.time()
            break
        except (OSError, ValueError):
            if time.time() - last_no[0] > 0.9:   # two refusals in the same blink are one
                last_no[0] = time.time()
                noes[0] += 1
    look_began[0] = 0.0

def watch_line():
    began, looked, waiting = time.time(), 0.0, False
    while True:
        now, was = time.time(), waiting
        waiting = away.is_set() or waited() >= UNREACHED
        if waiting:                              # gently: a second time at once after one "no", half a minute apart in a long outage
            gap = 0 if not was else 1 if noes[0] == 1 else 30 if away.is_set() and now - away_at[0] > 300 else LOOK_AGAIN
        else:                                    # after the start, until it got through once
            noes[0], gap = 0, 30 if not line_known[0] and now - began < 300 else None
        if gap is not None and now - looked >= gap:
            look_for_claude()
            looked = time.time()
        time.sleep(1)

def line_is_dead():
    """Nobody there twice in a row. A look that takes long counts too: finding the name's address can take half a minute.
    When Claude has answered but no look ever got through, a firewall stops this program only: then a "no" means nothing."""
    looking = time.time() - look_began[0] if look_began[0] else 0
    dead = (line_known[0] or not answered_once[0]) and (noes[0] >= 2 or looking > (6 if noes[0] else 10))
    if dead:
        dead_at[0] = time.time()
    return dead

def cant_reach():
    """Claude Code's own word counts too: it may go another way than the look does (a proxy in its settings)."""
    return line_is_dead() or retry_at[0] > max(last_step[0], sent_at.get(len(sent_at), 0))

def give_up():
    """Nothing is done late: what can't get through is dropped, and the person knows it."""
    dead = line_is_dead()
    back = line_known[0] and not dead and dead_at[0] >= told_at[0] - 5       # it was gone, and that request hangs on
    log(event="gave_up", dead=dead, back=back, stepped=stepped[0])
    dropped[0] = " ".join(open_asks)
    reading[0] = more_to_read[0] = False
    told_at[0] = 0.0
    if dead:
        away_at[0] = time.time()
        away.set()
    halt("can't reach Claude")
    interrupt()
    later(0.5, lambda: busy.is_set() or pill_idle())       # not "Stopped": that is for the person's own stop
    did = "stopped in the middle of that." if stepped[0] else "dropped that."
    if back:
        speak(AI + " is back, but I " + did + " Please say it again.")
    else:                                        # never promised where Wilco can't see for itself that it is back
        speak("I still can't reach " + AI + ", so I " + did + (" I'll tell you when it's back." if dead else
              " Please say it again in a minute."))
        if dead:
            way_out()

def claude_is_back(answered=False):
    away.clear()
    log(event="claude_is_back", away_s=round(time.time() - away_at[0], 1), answered=answered)
    if busy.is_set():                            # they asked for something meanwhile, and it goes through now
        pill_busy()
    elif not answered:
        if asleep.is_set() and time.time() - away_at[0] < BACK_NEWS:
            wake(AI + " is back")                # it asks them to say it again, so it has to listen
        pill_idle()
        if not asleep.is_set():
            speak(AI + " is back. Please say that again.")

def dropped_note():
    if not dropped[0]:
        return ""
    return ("(You could not be reached just before this, and the person was told that \u201c" + dropped[0][-300:] + "\u201d was "
            "dropped. Some of it may already be done, so look first, and only do it if they ask for it again.)\n")

def plain_error(m, said, asked, signed_out, early=False):
    """An error in words that can be said aloud. What Claude Code says in words of its own (the plan's limit is reached)
    stays as it is, but not its words for a sign-in, which go on about OAuth, /login and a terminal (23 Dec).
    `early`: they have already heard that its last step worked ("Added apples."). Asked to say it again, they would have the apples twice."""
    if "abort" in str(m.get("terminal_reason")):      # stopped: whoever stopped it has said so
        return ""
    signed_out = signed_out or "/login" in said
    if said and "API Error" not in said and not signed_out:
        return said
    dropped[0] = "" if early else asked
    if signed_out or m.get("api_error_status") in (401, 403):
        return AI + " wants you to sign in again" + (". That last step did work." if early else ", so that isn't finished.")
    if early:
        return ("After that I couldn't reach " + AI if m.get("api_error") == "connection_failed" else "After that " + AI + " had a problem") + ". If anything is missing, ask for just that in a minute."
    if m.get("api_error") == "connection_failed":
        return "I couldn't reach " + AI + ", so that isn't finished. Please say it again in a minute."
    return AI + " had a problem just now, so that may not be finished. Please say it again in a minute."

# ---- the ears and the words
# Speech to text: Larynx when it is installed (VD_SPEECH=larynx), else the Mac's own recognizer inside ears
# (VD_SPEECH=apple): nothing else to install.
def start_speech():
    global larynx
    speech = os.environ.get("VD_SPEECH") or ("larynx" if os.path.exists(LARYNX) else "apple")
    cmd = [LARYNX, "serve"] if speech == "larynx" else [a.ears or os.path.join(HERE, "ears"), "--serve"]
    if plat.WINDOWS:             # Windows: Larynx's serve when VD_LARYNX names one, else stt.ps1 (see plat.py)
        cmd = plat.stt_cmd(HERE, LARYNX)
    larynx = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)

start_speech()
ears_cmd = [a.ears or plat.exe(HERE, "ears"), "--pause", a.pause, "--early", a.early, "--out", SPOOL]
if a.feed:
    ears_cmd += ["--feed-dir", a.feed] if os.path.isdir(a.feed) else ["--feed", a.feed, "--pace"]
OVERLAY_ENV = dict(os.environ, VD_OVERLAY=a.overlay_id) if a.overlay_id else None   # the pill's waveform and pointer
ears = None                      # runs only while listening, so the microphone is closed the rest of the time
ears_lock = threading.RLock()    # turning it off and opening it again (watch_ears) never cross: off stays off
listening = threading.Event()
words = queue.Queue()

def start_ears():
    global ears
    ears = subprocess.Popen(ears_cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=OVERLAY_ENV,
                            text=True, bufsize=1)
    threading.Thread(target=keep_going(read_ears), args=(ears,), daemon=True).start()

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
              "like", "about", "plus", "minus", "times", "divided", "by", "into", "on", "in", "at", "my", "your", "is", "no",
              "what's", "whats", "it's", "and,", "if", "that", "this", "open", "go", "search",
              "says", "say", "called", "named", "labeled", "labelled", "titled"}   # "the button that says ... Place order"
# They do end a sentence after some words: "How much flour is that?", "Square root of that.", "Everything you filled in." These waited 2 s for
# nothing (25 Dec: of 3,076 requests in the recorded tests 52; of those that did go on not one ended like this). Only with an end mark, and
# "Write to Anna and say that." isn't one of them: what she is told comes next.
ENDS_SO = re.compile(r"\b(?:(?:is|was|are|were|of|about|like|than|after|before|with|without|from|do|did|does|undo|redo|read|click|press|open|close|delete|remove|change"
                     r"|keep|save|send|copy|paste|move|fix|play|pause|stop|skip|minimi[sz]e|see|use|need|want) (?:that|this)"
                     r"|(?:fill|filled|filling|type|typed|paste|pasted|log|logged|sign|signed|zoom|zoomed|turn|turned|switch|switched)(?: (?:it|that|this|them|me|you))? (?:in|on)"
                     r"|(?:it|that|this|all|is|talk|talking|ask|asking|story|book|video|article|page|film|movie|song|email|letter) about)$")

# A very short piece that opens with a question word ("What?", "How?", "Wait,") is almost always the start of a
# longer sentence cut at a hesitation ("Um, what's, ... sixteen times three?"), not a request: it never goes early.
OPENERS = {"what", "what's", "whats", "how", "how's", "why", "where", "where's", "who", "who's", "which", "when",
           "wait", "huh", "hmm", "hey", "so", "can", "could", "would", "will", "do", "does", "is", "are"}
# "First name Sam. Last name." | "Rivera": a field's name said alone is followed by what goes in it (18 Dec: the
# form got "Sam", then a question, because "Last name." was sent before "Rivera" came).
FIELD_NAME = re.compile(r"(?:(?:first|last|full|middle|user) ?name|e-?mail(?: address)?|(?:home |street |current )?address"
                        r"|(?:phone|mobile|cell)(?: number)?|city|state|county|country|zip(?: code)?|post ?code"
                        r"|date of birth|birthday|subject|title|company|message)\W*$", re.I)
def names_a_field(text):
    last = re.split(r"(?<=[.?!])\s+", text.strip())[-1]
    return word_count(last) <= 3 and FIELD_NAME.fullmatch(last.strip()) is not None

# "What does it say?", "How many tabs are open?": whole questions, though they end on such a word (25 Dec: they waited 2 s more). Not "Can you go to?",
# nor "Is there a button that says?".
ASKS_SO = re.compile(r"^(?:what|what's|whats|how|how's|where|where's|who|who's|which|when|why|is|are|was|were|does|did)\b(?!.*\bthat says$).*\b(?:say|says|open|about|for|on|in|at|with|to|like|called|named|titled|of|by|that|this)$")

def last_words(text):
    return [w for w in re.findall(r"[\w']+", text.lower()) if w not in ("um", "uh", "erm")]

def ends_so(text):
    """Whole, though its last word is one that more usually comes after. Windows' recognizer has no such marks: there every piece gets a full stop."""
    ws = last_words(text)
    return not plat.WINDOWS and (ENDS_SO.search(" ".join(ws)) is not None
                                 or (text.rstrip().endswith("?") and len(ws) >= 4 and ASKS_SO.search(" ".join(ws)) is not None))

def leads_on(text):
    """Its last word is one that more usually comes after: "Search for a", but not "Square root of that."."""
    ws = last_words(text)
    return bool(ws) and ws[-1] in UNFINISHED and not ends_so(text)

def finished(text):
    if names_no_ai(text):                         # "Change the AI ..." "to Gemini."
        return False
    t = text.strip()
    if not t or FILLER.match(t) or t[-1] not in ".?!" or names_a_field(t):
        return False
    ws = [re.sub(r"[^\w']", "", w.lower()) for w in t.split()]
    ws = [w for w in ws if w not in ("um", "uh", "erm", "")]
    if len(ws) <= 2 and (not ws or ws[0] in OPENERS):
        return False
    return not leads_on(t)

FILLER = re.compile(r"^(um+|uh+|hmm+|mm+|ah+|oh|okay|ok|so|yeah|and)\W*$", re.I)

larynx_lock = threading.Lock()
SPEECH_WAIT = float(os.environ.get("VD_SPEECH_WAIT") or 60)      # seconds for one piece: only an engine that hangs takes that long

def at_most(seconds, proc, fn, *args):
    """fn(*args), which reads from proc: proc is ended when that takes longer, so nothing waits on it for ever."""
    t = threading.Timer(seconds, proc.kill)
    t.daemon = True
    t.start()
    try:
        return fn(*args)
    finally:
        t.cancel()

def transcribe(path, n):
    """The words in a piece of sound, "" when there are none; it never raises. An engine that ended or hung used to leave
    Wilco deaf with its microphone open, and every later piece of sound lying on the disk (21 Dec: found when the
    microphone began to stay on all night). Now it is started again and asked once more."""
    with larynx_lock:
        for again in (False, True):
            try:
                if again and ending.is_set():            # it was told to end, and so is Wilco
                    return ""
                if again:
                    log(event="speech_restarted", code=larynx.poll())
                    larynx.kill()
                    start_speech()
                    if (at_most(SPEECH_WAIT, larynx, larynx_ready) or {}).get("event") != "ready":
                        break
                text = at_most(SPEECH_WAIT, larynx, _transcribe, path, n)
                if text is not None:
                    return text
            except (OSError, ValueError) as e:
                log(event="speech_failed", why=repr(e)[:200])
    return ""

def _transcribe(path, n):
    larynx.stdin.write(json.dumps({"cmd": "transcribe", "path": path, "mode": "ai", "id": n}) + "\n")
    larynx.stdin.flush()
    for line in larynx.stdout:
        m = json.loads(line)
        if m.get("id") == n:
            return (m.get("text") or "").strip()
    return None                  # it ended without an answer

seg_n = [0]
early_sent = [False]          # this piece's early cut was sent, so its final piece carries only the rest
early_text = [None]           # the early cut's words when it was not sent: reused when nothing was said after it
early_stop = [False]          # what was sent early was a stop

# ---- waiting for the rest (18 Dec). People pause in the middle of what they say: to find a word, to breathe, or
# because speaking takes effort. A pause used to end the request, so "open Wikipedia and search for ... red pandas"
# went as two requests and slow speech went a word at a time (0 of 21 whole at 0.9 s pauses, 0 of 9 at 0.6 s gaps
# between words). Now a piece that does not sound finished is held, the next piece is joined to it, and the joined
# sound is turned into words in one go (whole sentences come out far better than single words). It goes when it
# sounds finished, or when the person has been quiet for VD_PATIENCE seconds (default 2) after an unfinished piece.
PATIENCE = float(os.environ.get("VD_PATIENCE", "2"))
GRACE = float(os.environ.get("VD_GRACE", "0.7"))     # after a short piece that sounds finished ("Scroll down.")
held = []                     # [(wav path, words)] of the request being said
held_lock = threading.Lock()
held_timer = [None]
held_due = [0.0]              # when what is held goes (time.monotonic()) if nothing more is said
held_moment = [False]         # a sound without words already gave the person a moment more
held_from = [0.0]             # when the first piece of it was begun

class Said(str):
    """Words, and when the person began to say them: a yes said before the question is no answer to it."""
    began = None

def spoken(text, began):
    s = Said(text)
    s.began = began
    return s

def word_count(text):
    return len([w for w in re.findall(r"[\w']+", text.lower()) if w not in ("um", "uh", "erm")])

def choppy(text):
    """Words said one at a time, with pauses between them: the speech model then ends almost every word with a full
    stop ("Search. Wikipedia. 4."). That is someone speaking slowly, not several finished sentences."""
    parts = [p for p in re.split(r"[.!?]+", text) if p.strip()]
    if len(parts) >= 2 and word_count(text) / len(parts) < 2:
        return True
    # The Mac's own recognizer marks slow speech with commas instead ("Search, Wikipedia, four, red, pandas.").
    bits = [p for p in re.split(r"[.,!?]+", text) if p.strip()]
    return len(bits) >= 4 and word_count(text) / len(bits) < 1.5

# A whole command in a word or two is finished, whether or not the speech model put a full stop after it: "Undo." went
# after 0.7 s more, "Undo" after 2 s more (21 Dec). It still waits that 0.7 s, because people who speak slowly go on
# ("Close that ... tab"), and half a command sent early would run twice.
WHOLE = re.compile(r"(?:undo|redo|pause)(?: it| that)?|zoom (?:in|out)|bigger|smaller|close (?:it|that)"
                   r"|submit(?: it| that)?|(?:next|previous) page|(?:press|hit) (?:enter|return)|select all", re.I)
def whole_command(text):
    return WHOLE.fullmatch(text.strip(" .!?,")) is not None or mine.find(text) is not None

agent_asked = [0.0]           # when the agent last ended what it said with a question

def tells_what(text=""):
    """They are saying what a new command does. It may be long, and "Pause the music" ... "and close every window." must
    not be cut in two: it waits as after an unfinished sentence. After "When I say lights out." too: the rest is for later."""
    return (making[0] is not None and making[0][0] == "do") or (text != "" and commands.begins(woke(text) or text, plain_words))

def sure_done(text):
    """Finished, and long enough (or a known instant command) that more is unlikely to follow."""
    if choppy(text) or names_a_field(text) or names_no_ai(text) or tells_what(text):
        return False
    # Just after the agent asked something, a short answer is the whole answer: "Yes.", "Do it.", "The second one."
    if time.time() - agent_asked[0] < 60 and text.rstrip()[-1:] in ".!?" and not FILLER.match(text):
        return True
    if not finished(text):
        return False
    # What Wilco does itself is done at once and for good: "Close the tab." ... "with the recipe." had closed the wrong one (25 Dec). The AI can still
    # hear the rest while it thinks.
    try:
        parts = plain_parts(text)
        if parts:
            return all(goes_at_once(hit, words) for words, hit in parts)
    except Exception as e:
        log(event="plain_failed", why=type(e).__name__)
        return False
    n = word_count(text)                                                 # "Read this." ... "letter to me.", "What is this?" ... "button for?"
    return n >= 3 and (not ends_so(text) or (n >= 4 and text.rstrip().endswith("?")))

def _cancel_held_timer():
    if held_timer[0] is not None:
        held_timer[0].cancel()
        held_timer[0] = None

def _arm_held_timer():
    """With the lock held: when to send what is held if nothing more is said."""
    _cancel_held_timer()
    if not held:
        return
    joined = " ".join(t for _, t in held if t)
    # A reply of one or two words with an end mark ("No.", "Do it.") is short, not cut off: the grace, not the
    # 2 s wait (18 Dec: those words are on the unfinished and opener lists, which are for longer sentences).
    short_reply = word_count(joined) <= 2 and joined.rstrip()[-1:] in ".!?" and not names_a_field(joined)
    done = not tells_what(joined) and (finished(joined) or short_reply or whole_command(joined))
    wait = 0.0 if sure_done(joined) else GRACE if done and not choppy(joined) else PATIENCE
    held_due[0], held_moment[0] = time.monotonic() + wait, False
    _start_held_timer(wait)

def _start_held_timer(wait):
    if wait <= 0:
        threading.Thread(target=flush_held, daemon=True).start()
    else:
        held_timer[0] = threading.Timer(wait, flush_held)
        held_timer[0].daemon = True
        held_timer[0].start()

def resume_held():
    """The sound that stopped the wait had no words in it (a cough, a door, a machine): the wait goes on where it was. It
    used to start again each time, and after a knock it never went on, so beside a machine that breathes a half-said
    request could wait for ever (22 Dec). After the first such sound the person has a moment to go on."""
    with held_lock:
        if not held or held_timer[0] is not None:
            return
        if not held_moment[0]:
            held_moment[0] = True
            held_due[0] = max(held_due[0], time.monotonic() + GRACE)
        _start_held_timer(held_due[0] - time.monotonic())

def join_wavs(paths, out_path):
    gap = b"\0\0" * 4000                        # 0.25 s of quiet between pieces
    frames, params = [], None
    for p in paths:
        with wave.open(p) as w:
            params = params or w.getparams()
            frames.append(w.readframes(w.getnframes()))
    with wave.open(out_path, "wb") as w:
        w.setparams(params)
        w.writeframes(gap.join(frames))

def flush_held():
    with held_lock:
        pieces = held[:]
        held.clear()
        _cancel_held_timer()
    if not pieces:
        return
    text = " ".join(t for _, t in pieces if t).strip()
    for p, _ in pieces:
        try:
            os.remove(p)
        except OSError:
            pass
    if text:
        words.put(spoken(text, held_from[0]))

# ---- machines (22 Dec). A ventilator, an oxygen machine or a dishwasher beside the microphone is cut into pieces like
# speech, and the speech engine makes a word of some of them: 20 of 147 pieces of made-up machine noise came back as
# "Yeah." or "Okay.", which is how people say yes. So the machine could have answered "Press Send?".
NOISE_WORDS = {"yeah", "yep", "yup", "yes", "okay", "ok", "sure", "oh", "ah", "um", "uh", "hm", "hmm", "mm", "ha", "so", "and"}
noises = []                   # when a piece of sound had no words in it, in the last ten minutes

def noise_lately(seconds):
    now = time.time()
    noises[:] = [t for t in noises if now - t < 600]
    return sum(now - t < seconds for t in noises)

def only_noise(text):
    return all(w in NOISE_WORDS for w in re.findall(r"[a-z']+", text.lower())) and not re.search(r"\d", text)

# ears asks the Mac's voice filter whether somebody speaks in a piece of sound ("voice"). It misses some hoarse and
# whispered voices, so its "nobody" is never the last word: a piece with real words in it counts, and when that keeps
# happening ears is told to go by loudness alone.
with_voice, without_voice, trusted = [0], [0], [True]

def judge_filter(voice, text):
    if voice is None or not text or only_noise(text):
        return
    count = with_voice if voice else without_voice
    count[0] += 1
    trust = without_voice[0] * 4 <= with_voice[0]
    if trust != trusted[0]:
        trusted[0] = trust
        log(event="voice_filter", trusted=trust, heard=with_voice[0], missed=without_voice[0])
        ears_say("trust" if trust else "distrust")

def machine(voice, text):
    """A piece of sound that is no more than a machine's noise, whatever word the speech engine made of it."""
    return not text or (voice is False and only_noise(text) and noise_lately(600) > 0)

has_filter = [False]          # whether ears has a voice filter (macOS 15 and later) that hears this person

def unsure_yes(voice, text, word):
    """A small yes that nobody may have said: the voice filter heard nobody in it, or there is no filter (Windows,
    macOS 14) and there is noise around. Saying one word more costs little; a wrong yes can't be taken back."""
    return only_noise(text) and yes_or_no(text, word) == "yes" and (voice is False or (voice is None and noise_lately(60) >= 2))

def name_the_action(c, aloud=True):
    """From now on the yes to this question has to be more than one small word: "yes, send"."""
    hint = "Say \u201cyes, %s\u201d or no." % (c.get("word") or "do it")
    if c.get("hint") != hint:
        c["hint"] = hint
        pill(json=json.dumps({"confirm": c.get("question", ""), "nonce": c.get("nonce", ""), "hint": hint}))
    elif not aloud:
        return
    if aloud:
        speak(hint, now=True)

def back_to_listening():
    """The pill said "Hearing you" for a sound that was nothing: back to what it said before."""
    if asleep.is_set() or not listening.is_set() or teach_left[0] > 0:
        return
    if confirm[0] is not None:
        pill(state="busy", status="Waiting for your OK")
    else:
        pill_busy() if busy.is_set() else pill_idle()

def drop_held():
    """"Stop" drops what was being said too."""
    with held_lock:
        dropped = held[:]; held.clear(); _cancel_held_timer()
    for p, _ in dropped:
        remove(p)

def take_piece(path, text, began=None):
    """A finished piece of sound and its words: held for the rest, or handed on at once."""
    if not text:                                  # a cough, a click, a machine: nothing new, so any wait goes on
        try:
            os.remove(path)
        except OSError:
            pass
        resume_held()
        return
    # Asleep, only a piece that wakes it is worth waiting on ("Hey Wilco, open Wikipedia and search for ... red
    # pandas"); anything else is dropped at once, as before.
    with held_lock:
        holding = bool(held)
    asleep_other = asleep.is_set() and not holding and woke(text) is None
    # As what a new command should do, "Stop." may go on: "... the music and close every window."
    stops = means_stop(text) and (anything_to_stop() or not tells_what())
    if asleep_other or teach_left[0] > 0 or confirm[0] is not None or stops or time.time() < leaving[0]:
        if stops:
            drop_held(); hands_off()
        else:
            flush_held()
        try:
            os.remove(path)
        except OSError:
            pass
        words.put(spoken(text, began))
        return
    with held_lock:
        before = held[:]
        if not before:
            held_from[0] = began
        held.append((path, text))
        _cancel_held_timer()
    if before:
        # Join the sound and hear it again as one: whole sentences come out far better than their pieces, and the
        # joined words decide whether to wait on.
        merged = os.path.join(SPOOL, "joined-%d-%d.wav" % (os.getpid(), int(time.time() * 1000)))
        t0 = time.time()
        joined_text = " ".join(t for _, t in before + [(path, text)] if t)
        try:
            join_wavs([p for p, _ in before] + [path], merged)
            seg_n[0] += 1
            joined_text = transcribe(merged, seg_n[0]) or joined_text
        except (OSError, wave.Error, EOFError):
            merged = None
        log(event="joined", pieces=len(before) + 1, text=joined_text if not asleep.is_set() else "[asleep]",
            asr_ms=round((time.time() - t0) * 1000))
        with held_lock:
            if held[:len(before) + 1] == before + [(path, text)] and merged:
                for p, _ in held[:len(before) + 1]:
                    try:
                        os.remove(p)
                    except OSError:
                        pass
                held[:len(before) + 1] = [(merged, joined_text)]
    with held_lock:
        _arm_held_timer()

def read_ears(proc):
    for line in proc.stdout:
        m = json.loads(line)
        ev = m.get("event")
        if ev == "ready" and m.get("source") == "microphone":
            out("(microphone: ", m.get("device", "?"), ")")          # often somebody's name: "Colin's AirPods"
            if ears_failed.is_set() and proc is ears:
                ears_failed.clear()
                pill(state="ready", status=ASLEEP if asleep.is_set() else "Listening")
        elif ev == "asking":
            out("macOS is asking whether this may use the microphone: answer it in the window that just appeared.")
        elif ev == "muted" or (ev == "end" and not a.feed):
            talking.clear()
        elif ev == "short":
            # A knock, or a machine that was switched on: whatever was sent of it early belongs to it, not to what comes next.
            talking.clear()
            early_sent[0] = False; early_text[0] = None
            log(event="short", loud_ms=m.get("loudMs"))
            resume_held()
            back_to_listening()
        elif ev == "leads":
            log(event="leads", by=m.get("by"), why=m.get("why"))
        elif ev == "speech":
            talking.set()
            heard_at[0] = time.time()
            log(event="speech")
            with held_lock:
                if held:
                    _cancel_held_timer()
            if not asleep.is_set():
                pill(state="busy", status="Hearing you")
                hands.warm(); next_voice.warm()
        elif ev == "early":
            seg_n[0] += 1
            t0 = time.time()
            text = transcribe(m["path"], seg_n[0])
            try:
                os.remove(m["path"])
            except OSError:
                pass
            c = confirm[0]
            # Without the action's name: "No, send" is no answer yet, "it to Bob instead" may follow. Wilco's own: "No ... ChatGPT."
            yn = yes_or_no(text, so_far=True) if c is not None and not c.get("own") else None
            with held_lock:
                holding = bool(held)
            # "Stop" at the first pause, while there is something to stop: half a second sooner (22 Dec). With nothing to
            # stop it waits for the whole pause, for people who say "Stop ... the video".
            stops = stop_phrase(text) == "stop" and anything_to_stop() and not asleep.is_set()
            # A yes is never taken early: "Yes, ... no, wait!" must not place the order (18 Dec). A no can be.
            back = time.time() < leaving[0] and takes_back(text, leaving_to[0], so_far=True)
            go = (sure_done(text) and not holding and not asleep.is_set() and c is None) or yn == "no" or stops or back
            early_text[0] = None if go else text
            early_stop[0] = stops
            if stops:
                drop_held(); hands_off()
            log(event="early", text=text if not asleep.is_set() else "[asleep, %d chars]" % len(text), sent=go, asr_ms=round((time.time() - t0) * 1000),
                speech_end=m["at"] - m["silenceMs"] / 1000.0, cut_at=m["at"])
            if go:
                early_sent[0] = True
                words.put(spoken(text, m["at"] - m.get("seconds", 0)))
        elif ev == "segment":
            voice = m.get("voice")                       # whether the voice filter heard somebody in it; None: no filter
            aside = m.get("aside") is True               # nobody was heard in it, but there may be words in it all the same
            if not aside:
                talking.clear()
                heard_at[0] = time.time()
            started = m.get("at", time.time()) - m.get("seconds", 0)
            c = confirm[0]
            if c is not None and started < confirm_at[0]:
                # Begun before the question was asked: not an answer to it ("Okay" said to someone else).
                # Unless it is "stop", which is meant for whatever is going on (22 Dec: it was dropped too).
                said = ""
                if not aside and not early_sent[0] and m.get("path") and (m.get("seconds") or 0) < 5:
                    seg_n[0] += 1
                    said = transcribe(m["path"], seg_n[0])
                stops = stop_phrase(said) == "stop"
                log(event="before_question", seconds=m.get("seconds"), stops=stops)
                for f in (m.get("path"), m.get("restPath")):
                    remove(f)
                if not aside:
                    early_sent[0] = False; early_text[0] = None
                    back_to_listening()
                if stops:
                    words.put(spoken(said, started))
                continue
            seg_n[0] += 1
            t0 = time.time()
            rest = m.get("restPath")
            was_early, reuse = False, None
            if not aside:
                was_early, early_sent[0] = early_sent[0], False
                reuse, early_text[0] = early_text[0], None
            keep = None                                  # the sound this piece's words came from, for joining
            if was_early and m.get("early"):
                # The sentence already went: only what was said after it (if anything) is new.
                text = transcribe(rest, seg_n[0]) if rest else ""
                keep = rest
                if text and early_stop[0]:               # "Stop ... the video.": it has stopped, and all of it is the request
                    seg_n[0] += 1
                    text, keep = transcribe(m["path"], seg_n[0]) or text, m["path"]
            elif m.get("early") and reuse is not None and not m.get("restSpeechMs"):
                text = reuse                             # nothing was said after the early cut: same words
                keep = m["path"]
            else:
                text = transcribe(m["path"], seg_n[0])
                keep = m["path"]
            for f in (m["path"], rest):
                try:
                    f and f != keep and os.remove(f)
                except OSError:
                    pass
            if was_early and not text:
                log(event="rest_none", cut_at=m["at"])
                if keep:
                    try:
                        os.remove(keep)
                    except OSError:
                        pass
                continue
            judge_filter(voice, text)
            if voice is False and not trusted[0]:
                voice = None                             # it misses this person's voice: its "nobody" says nothing
            has_filter[0] = voice is not None
            meant = text
            if machine(voice, text):
                noises.append(time.time()); text = ""
            if c is not None and meant and answer_to(c, meant)[0] == "yes" and (not text or unsure_yes(voice, meant, c.get("word", ""))):
                log(event="confirm_unsure", text=meant, voice=voice)
                name_the_action(c, aloud=bool(text) or c.get("hint", "").count("\u201c") == 0)
                text = ""
            if not text:
                if not aside:
                    log(event="noise", word=meant, seconds=m["seconds"], voice=voice)
                    back_to_listening()
                take_piece(keep, "")
                continue
            ended = m["at"] - m["silenceMs"] / 1000.0
            log(event="heard", text=text if not asleep.is_set() else "[asleep, %d chars]" % len(text), seconds=m["seconds"], asr_ms=round((time.time() - t0) * 1000),
                speech_end=ended, cut_at=m["at"])
            take_piece(keep, text, started)
        elif ev == "error":
            if proc is ears and not ears_failed.is_set():        # tried again every so often (watch_ears): said once
                ears_failed.set()
                log(event="mic_failed", why=m.get("message", "?"))
                out("Listening failed: " + m.get("message", "?"))
                pill(state="warn", status="Not listening: no microphone")        # "Not listening" alone: turned off
        elif ev == "end" and a.feed:
            talking.clear()
            log(event="feed_end")

in_hand = threading.Event()      # words taken from the queue and not yet dealt with: a test waits for them before it ends

LISTEN_OFF = re.compile(r"(?:(?:please|okay|ok|now|just|and) )*(?:(?:stop|pause) listening|mute)(?: (?:please|now|to me|for now|thanks|thank you))*")
HANG_UP = ("hang up", "goodbye", "end the call", "hang up now")

def ends_listening(text):
    """"Stop listening, please.", "Wilco, stop listening." """
    return LISTEN_OFF.fullmatch(" ".join(nameless(fluent(re.findall(r"[^\W_]+(?:'[^\W_]+)?", text.lower()))))) is not None

# ---- the person's own commands (commands.py): "New command.", the words, what to do. Wilco asks for one thing at a time, for
# people who speak slowly, and says back what it heard. Nothing of this talk reaches the AI.
OWN_WAIT = float(os.environ.get("VD_OWN_WAIT", "60"))
OWN_ASKS = {"say": "Say the words for it", "do": "Say what I should do", "sure": "Remember that?"}
JUST_STOP = re.compile(r"(?:please )?stop(?: please)?")

def ends_it(text):
    """These switch it off, for somebody who may have no hands to switch it on again."""
    return ends_listening(text) or " ".join(plain_words(text)) in HANG_UP

def needed(text):
    """Words Wilco has a use for itself: they can't stand for anything else."""
    ws = plain_words(text)
    return (not ws or FILLER.match(text) is not None or stop_said(text) != "" or yes_or_no(text, so_far=True) in ("yes", "no", "wait", "again")
            or ends_it(text) or woke(" ".join(ws)) == "" or commands.new(ws) or commands.which(ws)
            or (bool(APP) and wants_ai(text) is not None))         # "Change the AI to Gemini." is the way out when the AI in use can't go on

mine = commands.Commands(os.path.join(os.path.dirname(RUN), "commands.json"), plain_words, needed)

made = [None]                        # the last one that was made: (the words, what to do, when)
refused = ["", 0.0]                  # what they said when they didn't want a command made of it, and how long that counts
SPEAK_LATER = re.compile(r"(?:(?:okay|please|just|oh|no) )*(?:(?:hold|hang) on|wait)(?: (?:(?:just )?(?:a|one) )?(?:second|2nd|sec|moment|minute|bit))?(?: please)?")
KEEP_IT = set("yes yeah yep sure okay ok please do go ahead and save keep remember that that's it this command the my a new one right correct good perfect exactly thanks thank you".split())
AND_ALSO = re.compile(r"\W*(?:(?:yes|yeah|yep|sure|okay|ok)\b\W*)?(?:and|also|then)\b\W*", re.I)
NOT_THAT = re.compile(r"\W*(?:(?:no|nope|nah|sorry|wait|actually|i said|i meant|i mean)\b\W*)+(?=\w)", re.I)

def ask_for(step, say="", do="", asked="", of=""):
    making[0] = now = (step, say, do, time.time(), asked, of)
    pill(state="ready", status=OWN_ASKS[step])
    threading.Thread(target=stop_waiting, args=(now,), daemon=True).start()

def stop_waiting(now):
    """Nobody goes on with it. The time begins when Wilco has asked, and never ends in the middle of what they say."""
    until_silent(stop_count[0])
    end = time.time() + OWN_WAIT
    while making[0] is now and (time.time() < end or (time.time() < end + 30 and (talking.is_set() or held or not words.empty() or time.time() - heard_at[0] < 2))):
        time.sleep(0.1)
    if making[0] is now:
        nobody_yet()
        tell("I've stopped waiting for the new command.")
        talk_over()
        back_to_listening()

def talk_over():
    """No command is being made any more: what the AI has answered meanwhile is said now."""
    making[0] = None
    let_go(closed=False)

def nobody_yet():
    """A "Yes." that comes now is an answer to Wilco, and for nobody any more, unless the AI asks something."""
    agent_asked[0] = 0.0
    if not wishing[0]:
        yes_from[0] = float("inf")
        threading.Thread(target=settle, args=(wishes[0],), daemon=True).start()

def too_early(text, since):
    """They had begun to say it before Wilco asked or told them that: its voice waits for them to finish, so it was still to come."""
    return (getattr(text, "began", None) or since + 1) < since + 0.1

def own_command_talk(own, text):
    """True: it was about their own commands, and has been dealt with. `text`: what an own command stands for ("Help." may be
    "What are my commands?"). While one is being made, their very words count."""
    was = making[0]
    done = about_commands(text if was is None else own, was)
    if done:
        busy_now()                               # or it fell asleep in the middle of it
    if making[0] is was:
        if done or was:
            nobody_yet()
        talk_over()
    return done

def about_commands(text, was):
    step, say, do, since, asked, of = was or ("", "", "", 0, "", "")
    ws = plain_words(text)
    said = " ".join(ws)
    # "Stop." stops the work first of all, and what ends the listening ends it. Asked for any words they like, "Goodbye." is an
    # answer: only "Stop listening." is not.
    if (busy.is_set() and stop_phrase(text)) or (ends_it(text) and (step not in ("say", "do") or "listening" in ws)):
        return False
    def asks(what, step, say="", do="", of=of):
        tell(what, whole=True)
        ask_for(step, say, do, what, of)
        return True
    def says(what, how=""):
        if how:
            log(event="own_command", how=how)
        tell(what, whole=True)
        back_to_listening()
        return True
    def sure(say, do, of=of):
        return asks("Shall I remember that? When you say " + say + ": " + do, "sure", say, do, of)
    def what_to_do(say, of=of):
        return asks("And what should I do when you say: " + say + "?", "do", say, of=of)
    def other_words(do="", of=of):
        return asks("I need those words myself. Say other ones.", "say", do=do, of=of)
    def keep(say, do):
        try:
            mine.keep(say, do)
        except OSError as e:
            log(event="error", where="own_command", why=repr(e)[:300])
            return says("I couldn't save that. Is the disk full?")
        made[0] = (say, do, time.time())
        return says("Done. When you say " + say + (", I'll stop." if stop_said(do) == "stop" else ": " + do), "made")
    both = commands.in_one(text)
    if step:
        # "Stop recording." is something to do, and "No lights" a name: a no only when it says nothing else.
        meant = yes_or_no(text, "remember", asked) if step == "sure" else yes_or_no(text, so_far=True)
        if SPEAK_LATER.fullmatch(said):
            meant = "wait"
        elif step == "sure" and ws and ws[0] in ("yes", "yeah", "yep", "sure", "okay", "ok", "please", "save", "keep", "remember") and set(ws) <= KEEP_IT:      # "Yes, save it."
            meant = "yes"
        early = step == "sure" and too_early(text, since)
        if early and meant == "yes":                         # whatever that was to, it wasn't to this: the question stays open
            ask_for(step, say, do, asked, of)
            return True
        if meant in ("again", "wait") or (FILLER.match(text) and (step != "sure" or meant != "yes")):      # "Um.": they think about it
            if meant == "again":
                tell(asked, whole=True)
            ask_for(step, say, do, asked, of)
            return True
        if step != "sure" and UNSURE.fullmatch(said):
            tell("Take your time. To leave it, say never mind.")
            ask_for(step, say, do, asked, of)
            return True
        if not both and meant == "no" and not (step == "do" and JUST_STOP.fullmatch(said)):
            refused[:] = [commands.letters(plain_words(of)), time.time() + 120]
            return says("All right, no new command.")
        if step == "sure" and not both:
            if meant == "yes":
                return keep(say, mine.find(do) or do)
            if early:                                        # "Pause the music." ... "And close every window."
                return sure(say, do + " " + str(text))
            more = AND_ALSO.match(text)
            more = commands.does(text[more.end():]) if more else ""
            if more:                                         # "Yes, and close every window."
                return sure(say, do + " " + more)
            if meant is None:
                return asks("Shall I remember it? Say yes or no.", "sure", say, do)
            other = NOT_THAT.match(text)
            if other and ws[0] in ("no", "nope", "nah"):     # "No, pause the video.": that is what it should do. "No, lights off.": once more
                other = commands.does(text[other.end():])
                return sure(say, other) if other else asks("Let's do it again. Say the words you want to use.", "say")
            tell("I didn't keep the command.")
        if step == "sure":                                   # they say it again, or something else: then it isn't kept, and what they said happens
            step = ""
    if step:
        if both:                                             # asked for one of the two, they say everything
            say, do = both
        if step == "say" and not both:
            say = commands.words_for_it(text)
        if step == "say" or both:
            if needed(say):
                return other_words(do)
            if len(plain_words(say)) > 8:
                return asks("That's long. Say it in a few words.", "say", do=do)
            if not do:
                return what_to_do(say)
        elif step == "do":
            if yes_or_no(text) == "yes":
                return asks("Say what I should do then. For example: Open my mail.", "do", say)
            do = str(text)
        return keep(say, mine.find(do) or do)                # "The same as good night": what that one does
    last, made[0] = made[0], None
    if last and ws and not both and too_early(text, last[2]) and not (stop_said(text) or FILLER.match(text) or commands.new(ws) or yes_or_no(text, so_far=True) in ("yes", "no")):
        return keep(last[0], last[1] + " " + str(text))      # the rest of what it should do came while it was being kept
    if commands.new(ws):
        return asks("Say the words you want to use.", "say", of="")
    called = commands.new_called(text, plain_words)          # "New command, lights out.", "New command: when I say lights out, ..."
    no, refused[0] = refused[0], ""
    if no and not called and commands.letters(ws) == no and time.time() < refused[1]:      # they have just said no to a command, so it is for the AI
        return False
    if called and yes_or_no(called, so_far=True) == "no":    # "New command. No, wait."
        return says("All right, no new command.")
    both = both or (called and commands.in_one(called, called=True))
    of = str(text)
    if both and ends_it(both[0]):
        return other_words(both[1], of)
    if both and not needed(both[0]):
        return sure(*both, of=of)
    say = commands.words_for_it(called) if called else commands.only_words(text)
    if say and called and needed(say):
        return other_words(of=of)
    if say and len(plain_words(say)) > 8:
        return asks("That's long. Say it in a few words.", "say", of=of)
    if say and not needed(say):
        return what_to_do(say, of)
    if commands.which(ws):
        have = [r["say"] for r in mine.all()]
        return says("None yet. To make one, say: New command." if not have else "You have one: " + have[0] + "." if len(have) == 1
                    else "You have " + str(len(have)) + ": " + ", ".join(have[:-1]) + ", and " + have[-1] + ".")
    say = mine.change(text)
    if say:
        return asks("What should I do now when you say: " + say + "?", "do", say)
    try:
        gone = mine.forget(text)
    except OSError as e:
        log(event="error", where="own_command", why=repr(e)[:300])
        return says("I couldn't save that. Is the disk full?")
    return says("Forgotten: " + gone + ".", "forgotten") if gone else False

def stands_for(text):
    """Their own command is the longer request behind it. It is never the yes to a question: that one they always say."""
    do, c = mine.find(text), confirm[0]
    if do is None or (c and (answer_to(c, do)[0] == "yes" or answer_to(c, text)[0] in ("yes", "no", "again", "wait"))):
        return text                                          # and with a command "Send it", "Okay, send it." is still the yes
    if time.time() < leaving[0] and takes_back(text, leaving_to[0]):         # "Enough!"
        return text
    if ((c and c.get("own")) or time.time() < max(naming[0], leaving[0])) and named_ai(text):         # "Which one?" "Gemini."
        return text
    return spoken(do, getattr(text, "began", None))

def used(own, text):
    if text is not own:
        log(event="own_command", how="used")
        out("  (your command: ", text, ")")
    return text

def handle_words():
    while True:
        in_hand.clear()
        text = words.get()
        in_hand.set()
        unheard[0] = False
        if teach_left[0] > 0:
            heard = wakeword.name_part(text)
            if not heard:
                continue
            taught.append(heard); teach_left[0] -= 1
            log(event="teach", heard=heard)
            if teach_left[0]:
                speak("Again, please."); continue
            kept = save_heard_as(taught)
            out("(learned how you say %s: " % NAME, ", ".join([NAME] + kept), ")")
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
            text = spoken(rest, getattr(text, "began", None))        # "Wilco, yes.": still older than the question that came after it
            if confirm[0] is None and (not text or FILLER.match(text)):      # else it may be the answer: "Hey Wilco, okay."
                speak("I'm listening.")
                continue
        own, text = text, stands_for(text)
        low = text.lower().strip(" .!?,")
        stops = means_stop(text)
        c = confirm[0]
        if c and (ends_listening(text) or low in HANG_UP):        # a no to the question, and what they said happens all the same
            answer_confirm("no", text); busy_now()
            c = None
        if c:
            answers[0] += 1
            ans, ai = answer_to(c, text)
            # Held for the rest, and the question came meanwhile. To Wilco's own question only a no counts then.
            if (getattr(text, "began", None) or confirm_at[0]) < confirm_at[0] and (ans == "yes" or (c.get("own") and ans != "no")):
                log(event="before_question", text=text)
                continue
            if ans in ("yes", "no"):
                if ans == "yes" and c.get("own"):
                    leaving_to[0], leaving[0] = c["to"], time.time() + 2     # change_ai has it from here
                answer_confirm(ans, text); busy_now()
                if stop_phrase(text) == "stop":
                    stop_now("voice")
                continue
            log(event="confirm_unclear", text=text, means=ans)
            if ai == c.get("to") if ai else ans != "moved":
                out("> ", text, "   (waiting for a yes or no)")
                if c.get("own"):
                    more_time()
                if ans == "more":                        # "Yes, let's": they go on, or they think they have said it
                    later(3, no_more_came, c["nonce"], answers[0])
                elif ans != "wait":                      # "Let me think.": it waits in silence
                    speak((c.get("question", "") + " " if ans == "again" else "") + (c.get("hint") or "Say yes or no."), now=True)
                continue
            # Not an answer but a new request ("Actually, change Thursday to Friday"): the question is closed (nothing
            # is done) as "moved", not as a no, and the request goes on, instead of being lost while the question waits.
            unheard[0] = answer_waits()                      # it is read out as soon as the question is closed
            answer_confirm("moved", text); busy_now()
            log(event="confirm_superseded", text=text)
            if ai:                                           # "No, ChatGPT."
                out("> ", text)
                wish_for(ai)
                continue
        if making[0] is not None:
            unheard[0] = answer_waits()
        if time.time() >= leaving[0] and own_command_talk(own, text):          # while the AI changes, nothing new begins
            continue
        used(own, text)
        # "Yeah." and "Okay." are filler, except as the answer to a question the agent just asked.
        if not text or (FILLER.match(text) and not (time.time() - agent_asked[0] < 60 and low in ("yeah", "okay", "ok"))):
            if not busy.is_set():
                pill(state="ready", status="Listening")
            continue
        if stops:
            out("> ", text)
            stop_now("voice")
            continue
        if ends_listening(text):
            set_listening(False)
            continue
        if low in HANG_UP:
            out("Hanging up.")
            pill(state="ready", status="Ended")
            wishes[0] += 1; going[0] = None          # another AI is not wanted any more either
            finish()
        if time.time() < leaving[0]:                 # after the yes the old one gets nothing more: the new one asks for it again
            other = named_ai(text)
            if other and other not in (a.ai, leaving_to[0]):         # "No, ChatGPT!"
                out("> ", text)
                wish_for(other)
            elif takes_back(text, leaving_to[0]):
                out("> ", text)
                stop_now("taken back", "Okay, %s goes on.%s" % (AI, " Please say again what it was doing." if busy.is_set() else ""))
                naming[0] = time.time() + 10             # "No ... ChatGPT!"
            else:
                log(event="too_late", text=text)
            continue
        began = getattr(text, "began", None) or time.time()
        if began < yes_from[0] and (only_yes(text) or only_no(text)) and not to_the_ai(began):
            log(event="yes_to_nobody", text=text)
            back_to_listening()
            continue
        out("> ", text)
        to = wants_ai(text) if APP else None
        if to is None and time.time() < naming[0]:   # "Which one?" "Gemini.", or "No." ... "ChatGPT."
            to = named_ai(text)
        if to is not None:
            wish_for(to)
            continue
        own = OWN_CLICK.fullmatch(low)
        if own and HUMAN_CHECK.search(own.group(1)):
            run_own_click(own.group(1), text)
            continue
        left = text if busy.is_set() else plain_ones(text)
        if not left:
            continue
        pill(state="busy", status=left[:60])
        earcon("heard")
        ask(left, "voice")

def one_plain(text, hit=None, more=False):
    """One plain command, done without the AI: True. None: it isn't one, or it can't be done and nothing was. False: it stopped partway."""
    low = text.lower().strip(" .!?,")
    # "Scroll down." ... "A little more." / "Again." / "Keep scrolling.": said after a pause, the second part is about the scroll
    # just done (18 Dec: it went to the AI as a new request, 6 to 9 s, and often did nothing).
    if a.instant != "0" and last_instant[0] and time.time() - last_instant[0][0] < 15 and time.time() - agent_asked[0] > 60 \
            and AGAIN.fullmatch(low) and instant.goes_on(last_instant[0][1], low):
        hit = last_instant[0][1]
    hit = hit or plain_command(text)
    # "Go to openstreetmap.org." ... "Search for the Golden Gate Bridge.": that site's own search, not a Google search in a new
    # tab (18 Dec: the map site was left behind). The hands look for its box, also when the page is still on its way (25 Dec); if it
    # has none, the AI sees how that site is searched. Without those hands the AI does it all.
    li = last_instant[0]
    # A sum with Calculator open has no words yet (None: Calculator shows the answer), so read them as "".
    if hit and (hit[2] or "").startswith("Searched Google") and not re.search(r"\bgoogle\b", low) and li \
            and time.time() - li[0] < 600 and (li[1][2] or "").startswith("Opened ") and li[1][2] != "Opened a new tab" \
            and "google." not in (li[1][2] or ""):
        hit = None
    # The same after "Open Notes.": a word for in there is never sent to the web.
    elif hit and "search" in (hit[1] or [{}])[0] and li and time.time() - li[0] < 600 and (re.match(r"Opened (?!a new tab|google\.)", li[1][2] or "")
                                                                                          or not instant.browser_of([(li[1][1] or [{}])[0].get("open") or "Safari"])):
        hit = (None, [{"search": hit[1][0]["search"], "wait": round(max(0, 5 - (time.time() - li[0])), 1)}], *hit[2:])
    return run_instant(hit, text, more) if hit else None

def plain_ones(text):
    """Done without the AI? What is left for it: nothing, all of it, or the rest of "Open Notes and make a new note." when that part couldn't be done.
    Nothing either when they have stopped it (25 Dec: the AI did it then)."""
    try:
        done = one_plain(text)                                  # "Click Save and close.": first as the name of one button
        if done or (done is False and not stopped_at_hand()):
            return "" if done else text
        several = instant.one_by_one(wakeword.called(text, NAME, also=HEARD_AS) or text, plain_command) if a.instant != "0" and hands.p is not None and not stopped_at_hand() else None
        app = None
        for i, (words, hit, rest) in enumerate(several or []):
            hit = plain_command(words) or hit                   # Calculator is open by now, and shows the sum
            if not (i and stopped_at_hand()) and one_plain(words, instant.in_app(hit, app) if app else hit, more=i < len(several) - 1):
                app = (hit[1] or [{}])[0].get("open") or app
                app = app if app in can_open() else None
                continue
            return "" if stopped_at_hand() else rest
        return "" if several or stopped_at_hand() else text
    finally:
        at_hand.clear()

# ---- another AI, by voice (23 Dec). When the AI in use can't go on (its plan is used up, nobody is signed in, its program
# hangs), it can't help with that either, and somebody who can't use their hands can't open Wilco's Settings. So this needs no
# AI. Only sentences that say "AI": "Switch to ChatGPT" and "Open Claude" are about those apps. The Mac app (VD_APP is its own
# program) knows which ones are set up here. When the person has said yes, it gets the name in a file, and once this Wilco has
# ended, it starts one with the other AI.
APP = os.environ.get("VD_APP", "") if a.overlay_id else ""
WISH_FILE = os.path.join(plat.run_dir(), "wilco-ai-" + a.overlay_id) if a.overlay_id else None
AIS = {"claude": ("Claude", "Anthropic"), "gemini": ("Gemini", "Google"), "chatgpt": ("ChatGPT", "OpenAI")}
HAVE = [ai for ai in AIS if ai == "claude" or os.path.exists(os.path.join(HERE, ai + ".py"))]       # the ones a person can pick: its own script is here
AI_SOUNDS = {"claude": r"(?:anthropic'?s? )?(?:claude|claud|cloud|clawed|clod|clot)|anthropic",
             "gemini": r"(?:google'?s? )?(?:geminis?|jiminy|(?:jim|gem) (?:and|in) i)|google",
             "chatgpt": r"(?:open ?ai'?s? )?(?:(?:chat ?)?(?:gpt|gbt|gtp|g p t|g b t|g t p)|chachi ?p ?t)|open ?ai"}
# What the Mac wrote for "the AI" when six voices said it: also "VAI", "DI", "the I", "the R", "the uh", or "the" alone, and "2"
# for "to". A question comes before anything changes, so a loose ear costs one question.
_LEAD = (r"(?:(?:please|okay|ok|hey|now|so|and|then|just|yes|yeah|yep|sure|no|oh|well|actually|right|al(?:l ?)?right|sorry|let's|go ahead and"
         r"|(?:can|could|shall|may|would|will) (?:you|we|i)|i (?:want|need)(?: you)? to|(?:i'd|i would) like(?: you)? to) )*")
_TAIL = (r"(?: (?:please|(?:right )?now|(?:right|straight) away|immediately|already|instead|again|for now|from now on|for me|thanks|thank you|okay|ok|al(?:l ?)?right|yes|yeah"
         r"|(?:would|will|could|can) you|if you (?:can|could|would)))*")
# "Claude isn't working, change the AI to Gemini."
_WHY = (r"(?:(?:%s|it|this|that|the ai|you) (?:(?:isn't|is not|doesn't|does not|won't|can't|cannot|has stopped|stopped|aren't|don't) (?:work|answer|respond|help|listen|go)(?:ing)?(?: (?:any ?more|again|on|at all))?"
        r"|(?:is|are) (?:broken|down|stuck|dead|used up|too slow|slow)) (?:so )?"
        r"|(?:it's|that's|this is) (?:not (?:work|answer|respond|help|listen)ing|broken|down|stuck|dead|used up|too slow|slow) (?:so )?)?" % "|".join(AI_SOUNDS.values()))
_THE_AI = r"(?:(?:the |your |my |its )?(?:ais?|a i|vai|brain)|the(?: (?:i|r|uh|eye))?)"
_ONE = r"(?:%s)(?: (?:ai|pro|code|plus))?" % "|".join(r"(?P<%s>%s)" % kv for kv in AI_SOUNDS.items())
_OTHER = (r"(?:(?:change|switch|swap)(?: (?:the|my|your))? ais?(?: back)?|(?:use|try|take|pick|choose|i want|(?:i'd|i would) like|(?:change|switch) to)"
          r" (?:another|a different|some other|the other) ai)")
AI_WISH = [re.compile(_WHY + _LEAD + form + _TAIL) for form in (
    r"(?:changed?|switch(?:ed)?|set|swap|move|turn)(?: over)? %s(?: from \S+(?: gpt)?)?(?: back| over)? (?:to|2|two|too|into) %s" % (_THE_AI, _ONE),
    r"(?:use|make|have|take|pick|choose|he is|let) %s (?:as |for |do )?(?:the |my |your )?(?:ai|a i|di|vai|brain|thinking)" % _ONE,
    _OTHER + r" (?:to |with |like )?" + _ONE)]
AI_OTHER = re.compile(_LEAD + _OTHER + _TAIL)

# "Change the AI to Claude, no, to Gemini.": the last one counts.
_NAMES = "|".join(AI_SOUNDS.values())
AI_MENDED = re.compile(r"\b(?:%s)(?: (?:no|sorry|wait|actually|i mean|or rather|rather))+(?: (?:to|make (?:it|that)|change (?:it|that) to))? (?=(?:%s)\b)" % (_NAMES, _NAMES))
# "Not Gemini, ChatGPT." and "ChatGPT, not Gemini."
AI_BUT = re.compile(r"\bnot (?:to |with |on )?(?:%s) (?:but )?(?=(?:(?:to|with|on) )?(?:%s)\b)" % (_NAMES, _NAMES))
AI_NOT = re.compile(r"\b(%s)(?: and| but)? not (?:to |with |on )?(?:%s)\b" % (_NAMES, _NAMES))
# While Wilco's own question is open, "it" is the AI: "Yes, change it to ChatGPT.", "No, ChatGPT."
AI_NAMED = re.compile(_LEAD + r"(?:but )?(?:i (?:want|need|prefer|mean|meant|said) )?(?:(?:change|switch|set|swap|move|turn|use|try|take|pick|choose|keep|stay|stick|leave|back|go (?:back|on|with))"
                      r"(?: (?:it|that|this|over|back|on|with|to|2|two|too|into|%s))* )?(?:(?:to|with|on) )?%s" % (_THE_AI, _ONE) + _TAIL)       # not "Go to Google."

MAKER = re.compile(r"google|anthropic|open ?ai")

def ai_words(text, called=False):
    """The words of it, without the assistant's name. `called`: with it, for one that is called Claude."""
    said = re.sub(r"\ba\. ?i\b\.?", "ai", text.lower().replace("\u2019", "'"))
    said = re.sub(r"\bg\. ?(?:p\. ?t|t\. ?p)\b\.?", "gpt", said)
    ws = re.findall(r"[^\W_]+(?:'[^\W_]+)?", said)
    ws = fluent(ws) if len(ws) <= 40 else []                  # "We'll go, change VAI to Claude."
    return AI_MENDED.sub("", AI_NOT.sub(r"\1", AI_BUT.sub("", " ".join(ws if called else nameless(ws)))))

def wants_ai(text):
    """The AI that is asked for: its id, "" when they only say "another one", None when it is about something else."""
    for said in (ai_words(text, called=True), ai_words(text)):
        if re.search(r"\b(?:jim|gem) (?:and|in) i\b", said) and not re.search(r"\b(?:ais?|a i|vai|brain)\b", said):
            return None                          # "Change the I to Jim and I.": that is about a text
        for form in AI_WISH:
            m = form.fullmatch(said)
            if m:
                return next(k for k in AIS if m.group(k))
        if AI_OTHER.fullmatch(said):
            return ""
    return None

def names_no_ai(text):
    """"Change the AI ...": which one is still to come."""
    return bool(APP) and wants_ai(text) == ""

def named_ai(text, called=False):
    """The AI that is named, while it is clear that one is meant: "No, ChatGPT.", "Use Gemini." Not its maker alone: "Okay,
    Google." is said to a phone."""
    m = AI_NAMED.fullmatch(ai_words(text, called))
    ai = next(k for k in AIS if m.group(k)) if m else None
    if ai and MAKER.fullmatch(m.group(ai)) and not re.search(r"\b(?:to|2|two|too|into|use|with|on|take|pick|choose|want)\b", m.string[:m.start(ai)]):
        return None
    return ai

YES_FIRST = re.compile(r"(?:(?:oh|well|so|and|okay|ok|al(?:l ?)?right|right|fine|i said|i mean) )*(?:yes|yeah|yep|yup|sure|correct|confirm(?:ed)?|go ahead|go for it|do it|absolutely|definitely|certainly|of course)\b")
YES_LAST = re.compile(r".*\b(?:yes|yeah|yep|yup)")
# "Okay, change it." is a yes. "Change that right now." and "Change that, okay?" may be for a carer.
AGREED = re.compile(r"(?:(?:oh|well|so) )*(?:okay|ok|al(?:l ?)?right|fine)\b|.*\b(?:yes|yeah|yep|yup|sure|correct|confirm(?:ed)?|go ahead|go for it|please do|of course|absolutely|definitely|certainly|(?:make|do) (?:the|that|this) (?:change|switch))\b")
# Words that name nothing: "Okay, let's try it.", "Switch me over.", and to a carer "Move it, please." No request for the AI in use.
VAGUE = re.compile(r"(?:(?:oh|well|so|and|but|then|now|just|please|yes|yeah|yep|yup|sure|okay|ok|all|al(?:l ?)?right|right|fine|good|great|perfect|cool|nice|sounds?|works?|why not|let's|let|i|i'd|i'll|me|my|we|we'll|us|you|your|he|she|it|it's|its|that|that's|this|them|those"
                   r"|one|ones|the|a|other|new|to|2|two|too|into|on|over|with|for|around|by|at|is|be|do|go|make|have|give|get|got|try|see|look|help|use|take|pick|choose|say|said|told|ask|asked|mean|means|change|switch|swap|turn|move|start|want|need|like|love|would|will|can|could|should|shot"
                   r"|way|what|time|idea|mind|again|later|alone|away|ahead|already|immediately|soon|quick|quickly|fast|snappy|sir|ma'am|hell|exactly|indeed|correct|very)(?: |$))+")
# "Change it to": the name is still to come. (Not "I'd love to.", and "The one I want" is all there is.)
UNDONE = re.compile(r"(?!.*\b(?:(?:want|like|love|have) to(?: try)?|(?:what|one) i (?:want|mean|say)|me too|it try|a try)$).*\b(?:to|2|two|too|into|with|the|let's|use|try|want|take|pick|choose|say|mean)")

# To Wilco's own question, and right after the yes to it: what begins like this is a request or a question of its own. All else
# is about the change. The AI in use never gets that: it would be the answer to what it had asked ("Good idea.", 23 Dec).
_VERBS = ("open close read write show tell send call phone ring text message email mail reply respond answer forward play resume search find google(?!\\s(?:is|was|has|had|can|will|would|gets|knows|does|sucks)\\b) book order buy pay add remove delete erase create save print copy paste cut select click tap press push "
          "type enter scroll zoom minimize maximize hide remind schedule join record translate summarize summarise explain describe check compare calculate count sort rename fill sign log shut restart reboot wake lock unlock navigate draw paint compose finish "
          "edit fix correct clear empty mute unmute attach share post draft dictate spell watch listen download upload install uninstall update connect disconnect launch run plan gather collect list name convert follow unfollow subscribe unsubscribe comment rate review "
          "submit request invite archive refresh reload mark flag highlight underline insert replace combine merge split crop rotate resize shrink enlarge increase decrease raise lower reduce adjust arrange organize organise test teach learn note jot measure "
          "track visit browse scan analyze analyse fetch grab pull drag dial speak guess look")
_WEAK = "do change switch swap make use take start begin move turn go get give put set bring pick choose keep leave let have try see say help ask stay think"
ASKS = re.compile(r"(?:(?:please|okay|ok|hey|hi|now|so|and|then|just|no|nope|oh|well|actually|right|al(?:l ?)?right|fine|good|great|perfect|cool|thanks|thank you|sorry|but|also|first|next|quickly|maybe|let's|let me|go ahead and"
                  r"|(?:can|could|would|will|may) (?:you|we|i)|i (?:want|need|have)(?: you)? to|(?:i'd|i would) like(?: you)? to|you (?:can|could|should|may)|help me(?: to)?) )*"
                  r"(?:(?P<verb>%s)(?= |$)|(?P<weak>%s)(?= |$)(?P<what>.*)|(?P<asks>(?!\w+ (?:you|we|i) not\b)(?:what|who|whom|whose|where|when(?='s| (?:is|are|was|were|do|does|did|will|can|would|should|has|have)\b)|why|which|how|(?:is|are|was|were|does|did|has|had|would|will|should)(?:n't)?|am|can|could|shall|may|might)(?= |'|$).*))"
                  % (_VERBS.replace(" ", "|"), _WEAK.replace(" ", "|")))

def asks_for(said):
    """"Change the appointment.", "What time is it?" Not "Change it.", "Do that one." or "Why not?": they name nothing."""
    m = ASKS.match(said)
    if not m or len(re.split(r"[ ']", said)) < 3:
        return False
    if m.group("asks"):
        return len(re.split(r"[ ']", m.group("asks"))) >= 3
    return bool(m.group("verb") or (m.group("what").strip() and not VAGUE.fullmatch(m.group("what").strip())))

# A no in other words. A long list, because the short ones never did: each time somebody else looked, a dozen ordinary ones
# were missing (23 Dec). What isn't in it: before the yes Wilco asks once more, and after it the change goes on.
NO_HARM = re.compile(r"(?<![\w'])(?:why not|(?:can't|cannot|can not) wait|no (?:problem|worries|doubt|rush|hurry)|(?:don't|do not) (?:worry|mind me|forget|stop|be long|take (?:too )?long|give up)|not (?:bad|a problem)|i (?:don't|do not) (?:mind|care))(?![\w'])")
AGAINST = re.compile(r"(?<![\w'])(?:no|nope|nah|nein|not|never|cannot|dont|wait|stop|\w+n't|wrong|mistakes?|misspoke|misheard|misunderst\w+|by accident|regret|negative|over my dead body|shut up|be quiet|shush|knock it off|cut it out|changed? my mind|second thoughts?|(?<!\bi )(?<!\byou )said (?:that|it|so|yes)(?=$)|(?:talking|speaking|talked|spoke) (?:to|with)|(?:somebody|someone) else"
                     r"|as (?:it|that|things|they) (?:is|are|was|were)|the way (?:it|things) (?:is|are|was|were)|(?:like|as) before|the old (?:one|ai)|go away|leave me|(?:leave|let) (?:it|me) (?:be|alone)"
                     r"|(?:undo|revert|reverse|scratch|skip|drop|forget|quit|end|lose|ditch|cancel|abort) (?:about )?(?:(?:the|that|this|my) (?:change|switch|swap)|it|that|this|(?:what )?i said))(?![\w'])")
# "That was the TV.", "It was my wife.", "That was Anna." Not "That was easy."
IT_WAS = re.compile(r"(?:(?:no|oh|well|hey|sorry|but|i think) )*(?:that|this|it) was (?!(?:(?:a|an|very|really|so|pretty|quite|all|not) )*(?:easy|quick|fast|good|great|nice|fun|funny|cool|perfect|lovely|wonderful|amazing|awesome|brilliant|excellent|it|all|close|loud|hard|right|fine|okay|ok|smooth|simple|painless)\b)"
                    r"(?:(?:(?:just|only|probably) )*(?:the|my|your|his|her|our|their|a|an|somebody|someone|me|him|them|us)\b|\S+$)")
_SMALL = r"(?: (?:to|the|old|one|ai|please|now|again|then|how|way|it|that|was|is|%s))*" % AI_SOUNDS[a.ai]
TAKE_BACK = re.compile(r"(?:(?:please|okay|ok|hey|now|so|and|then|just|no|oh|well|actually|sorry|wait|but|let's|let me|(?:can|could|may) (?:you|we|i)|i (?:want|need)(?: you)? to|(?:i'd|i would) like(?: you)? to) )*"
                       r"(?:i )?(?:go|come|change|switch|swap|turn|take|put|bring|set|move|roll)(?: (?:it|that|this|things|everything|me|us|over))* back" + _SMALL)
# Right after the yes a second thought is enough. (To the question these are none: "Actually, yes.")
SECOND_THOUGHTS = re.compile(r"(?:(?:oh|no|well|okay|ok|please|and|but|so|yes|yeah|now) )*(?:(?:actually|hey|sorry|i'm sorry|(?:that's )?enough(?: of)?|my bad|back|(?:maybe |perhaps )?(?:later|tomorrow)|in a (?:minute|moment|second|bit|while)|seriously|(?:are you |you're )?(?:kidding|joking)(?: me)?|pause|halt|freeze|quit|revert|reverse|undo|cancel|hold|abort|(?:i (?:meant?|said|want(?:ed)?) )?the other (?:one|ai))(?: (?:please|now|sorry|hey|you|it|that|this))*$"
                             r"|(?:oops|whoops|whoa|woah|stay|stick|hold (?:it|on|up|your|still|that)|hang on|keep (?!going\b|on\b|\S+ing\b)|leave (?:it|that|this|things|everything)|did i(?: just)? say|who said|what did i(?: just)? say|what are you doing|what did you(?: just)? do|what have you done|what(?:'s| is) (?:happening|going on))\b)")
BACK_NOW = re.compile(r"(?!.*\b(?:later|tomorrow|any ?time|whenever)\b).*\bback\b")        # "Give me Claude back." Not "Can I go back to Claude later?"
WHAT_DO_YOU_MEAN = re.compile(r"(?:(?:sorry|wait|but|and|oh|well|okay|ok|hey|i) )*(?:what do you mean(?: by (?:it|that))?|what does (?:it|that) mean|(?:don't|do not) (?:understand|get it|get that)(?: (?:it|that|you|the question))?|what are you talking about|what's (?:it|that)(?: about)?|(?:which|what) (?:change|question))")
UH_UH = re.compile(r"\b(?:n?uh|mm|nah?)[- ]uh\b|\bmm[- ]mm\b|\buh[- ]uh\b")

def by_name(ai, said):
    """It is named, and not only its maker: "Google" is a search, too."""
    return re.search(r"\b(?:%s)(?= |$)" % AI_SOUNDS[ai], MAKER.sub(" ", said))

def of_the_one_in_use(said):
    """"Claude is fine.", "Give me Claude back.": True. "Thanks, Claude.", "Anything but Claude.", "Claude is too slow.": False.
    None: it isn't named."""
    m = by_name(a.ai, said)
    if not m:
        return None
    named, before, after = MAKER.sub(" ", said), "", ""
    before, after = named[:m.start()], named[m.end():]
    return not (re.match(r"(?:(?:okay|ok|oh|well|so) )*(?:thanks|thank you|(?:bye )?bye|goodbye|good bye|hello|hi|hey|sorry|poor|i'll miss|i will miss|farewell)\b", said)
                or re.search(r"(?:\bnot|n't|\bno more|\bwithout|\benough of|\bof|\bdone with|\bfrom|\bbut|\bthan|\bhate|\bdislike|\blose|\bdrop|\bditch)(?: \S+){0,2} $", before)
                or re.match(r" (?:(?:is|was|seems|looks|gets|has|and|just|always|so|very|really|too|got|be|been) )*(?:too|slow|bad|worse|stupid|dumb|awful|terrible|wrong|broken|dead|stuck|useless|gone|down|sucks|hangs|\w+n't|not|never|no longer)\b", after))

def says_no(said):
    said = " ".join(NO_HARM.sub(" ", said).split())
    return bool(AGAINST.search(said) or IT_WAS.match(said))

def own_words(said, to):
    """What "do it" is to any other question, "change it" is to Wilco's own, and "it" is the new AI, too."""
    new = r"(?:%s)" % AI_SOUNDS[to]
    said = re.sub(r"\b(?:make|do) (?:the|that|this) (?:change|switch)\b|\b(?:change|switch|swap)(?: (?:it|that|over|(?:the |your |my )?(?:ais?|a i|vai|brain)))*"
                  r"(?: from \S+)?(?: (?:to|2|two|too|into) (?:%s|it|that(?: one)?|the other(?: one)?))?(?= |$)|\b(?:turn|move)(?: (?:it|that|over))* (?:to|2|two|too|into) %s(?= |$)" % (new, new), "do it", said)
    said = re.sub(r"\b%s (?:is|sounds|would be|will be)(?= (?:fine|okay|ok|good|great|right|al(?:l ?)?right)\b)" % new, "that's", said)
    said = re.sub(r"\b(not|want|like|need|use) %s(?= |$)" % new, r"\1 it", said)
    return re.sub(r"\b(?:leave|keep) (?:it|that|this|things|everything)(?: (?:as|like|the way) (?:it|that|they) (?:is|are|was)| that way| the same| as is)?(?= |$)"
                  r"|\bi(?:'ve| have)? changed my mind\b", "no", said)

def just_it(said, to):
    """"it" for the new AI. Its maker alone stays: "Search Google." is a request."""
    return re.sub(r"\b(?:%s|(?:the |your |my )?(?:ais?|a i|vai|brain))(?= |$)" % AI_SOUNDS[to], lambda m: m.group() if MAKER.fullmatch(m.group()) else "it", said)

def answer_to(c, text):
    """What it says to the question that is open (yes_or_no). And to Wilco's own question the AI that it names. A yes that isn't
    understood is asked about once more there, and never handed on: the AI in use may have asked something that nobody has
    heard yet, and would take it for the answer to that. "more": half a sentence, the rest is still to come."""
    if not c.get("own"):
        return yes_or_no(text, c.get("word", ""), c.get("question", "")), None
    ai, said = named_ai(text) or wants_ai(text) or None, ai_words(text)
    if ai == c["to"] and re.match(r"(?:\w+\W+)?no (?:to |on )?(?:%s)\b" % AI_SOUNDS[ai], text.lower()):      # "No Gemini." ("No, Gemini." is asked about once more)
        return "no", None
    if ai is None:
        ans = yes_or_no(text)
        if said and not stop_phrase(text) and not re.search(r"\buh\W?huh\b", text.lower()):
            own = own_words(said, c["to"])
            ums, change = re.findall(r"[^\W_]+", text.lower())[-1:], "do it" in own and "do it" not in said
            ans = yes_or_no(own + (" um" if ums and UMS.fullmatch(ums[0]) else "") + ("?" if text.rstrip().endswith("?") else "."), named=change)
            if ans == "yes" and change and not AGREED.match(said):       # "Change that." alone may be for a carer. "Send it." is no yes either
                ans = None
            if ans == "no" and of_the_one_in_use(said) is False:         # "Not Claude."
                ans = None
        if ans in ("yes", "no", "again", "wait"):
            return ans, None
        ai = named_ai(text, called=True)         # the assistant is called Claude, and Claude is asked about
        if ai is None:
            return in_other_words(said, c["to"])
        said = ai_words(text, called=True)
    agreed = re.match(r"(?:yes|yeah|yep|yup|sure)\b", said) or re.search(r" (?:yes|yeah|yep|yup)$", said) or (
        by_name(ai, said) and re.match(r"(?:okay|ok|al(?:l ?)?right|fine)\b", said))         # "Okay, use Google.": a search, or the AI?
    return "yes" if agreed and ai == c["to"] and not any(w in NO_START for w in said.split()) else None, ai

def in_other_words(said, to):
    """Neither a plain yes nor a plain no."""
    it = " ".join(NO_HARM.sub(" ", just_it(said, to)).split())
    if not (YES_FIRST.match(said) or YES_LAST.fullmatch(said)):
        mine = of_the_one_in_use(said)
        if TAKE_BACK.fullmatch(it):
            return "no", None
        if WHAT_DO_YOU_MEAN.fullmatch(said):
            return "again", None
        if asks_for(it) and not (mine and BACK_NOW.search(said)):
            return "moved", None
        if mine:
            return None, a.ai
        if mine is None and says_no(UNSURE.sub(" ", it)):
            return "no", None
    return "more" if VAGUE.fullmatch(it) and UNDONE.fullmatch(it) else None, None

def takes_back(text, to, so_far=False):
    """Said right after the yes: no, after all. "No, wait!", "Whoa.", "Keep Claude.", "That was the TV." A wide ear: what was no
    no costs one more yes. A request or a "Thanks." isn't taken for one. `so_far`: "Actually ..." may still end in a yes."""
    if stop_phrase(text) != "" or UH_UH.search(text.lower()) or named_ai(text) == a.ai:
        return True
    called = re.search(r"\b(?:use|want|need|prefer|like|leave|keep|stay|stick|back|take|pick|choose|with|to|on)\b(?: \S+){0,2}? (?:%s)(?= |$)" % AI_SOUNDS[a.ai], ai_words(text, called=True))
    if called and called.group() not in ai_words(text):      # the assistant has the same name: "Keep Claude."
        return True
    said = just_it(ai_words(text), to)
    calm = " ".join(NO_HARM.sub(" ", said).split())
    mine = of_the_one_in_use(said)
    if NO_SAID.match(calm) or LET_ME_THINK.fullmatch(said) or TAKE_BACK.fullmatch(said) or (mine and BACK_NOW.search(said)):
        return True
    if not so_far and SECOND_THOUGHTS.match(said):
        return True
    return not asks_for(said) and bool(mine or (mine is None and says_no(said)))

def only_yes(text):
    """No more than a yes, and what goes with it."""
    said = " ".join(plain_words(text))
    return said != "" and not re.search(r"\b(?:continue|proceed|carry on|let's go)\b", said) and not BESIDE.sub(" ", CLEAR_YES.sub(" ", said)).split()

def only_no(text):
    """No more than a no, however it is said."""
    said = " ".join(plain_words(text))
    return yes_or_no(text, so_far=True) == "no" or (says_no(said) and VAGUE.fullmatch(" ".join(AGAINST.sub("it", said).split())) is not None)

def used_here(ai):
    """Never used here: a full look would sign the account up with Google (gemini.py, ADMITTED)."""
    return ai != "gemini" or any(os.path.exists(os.path.join(RUN, "gemini", f)) for f in ("used", "admitted"))

def is_ready(ai, *look):
    """What the app says: "yes", "no" (nobody is signed in, or its maker says no), "missing". "" when it can't tell.
    "--look": only whether somebody is signed in, without signing the account up for anything."""
    try:
        return subprocess.run([APP, "--ready", ai, *look], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=20).stdout.strip()
    except (subprocess.SubprocessError, OSError):
        return ""

def reaches(ai):
    to = claude_address(ai)
    try:
        if to:                                       # else it goes through a proxy, and that can't be told
            socket.create_connection(to, 4).close()
        return True
    except (OSError, ValueError):
        return False

SPENT_FILE = os.path.join(RUN, "cant-go-on.json")     # when each AI last couldn't go on: their names and times, nothing else

def spent():
    try:
        with open(SPENT_FILE) as f:
            return {ai: float(at) for ai, at in json.load(f).items() if ai in AIS}
    except (OSError, ValueError, TypeError, AttributeError):
        return {}

def goes_on(well):
    """Remembers that the AI in use can't go on, or that it can again."""
    was = spent() if APP else {}
    if not APP or (well and a.ai not in was):
        return
    was.pop(a.ai, None)
    if not well:
        was[a.ai] = time.time()
    try:
        with open(SPENT_FILE + "~", "w") as f:
            json.dump(was, f)
        plat.replace(SPENT_FILE + "~", SPENT_FILE)
    except OSError:
        pass

def way_out():
    """The AI in use can't go on, and asking again won't help. Another one that is set up here can. Not one that couldn't go
    on either within the last hour: with two plans used up, they sent the person back and forth, and the third was never named."""
    known = quiet_count[0]
    def look():
        was, now = spent(), time.time()
        for ai in sorted(HAVE, key=lambda ai: was.get(ai, 0)):      # one that always could comes first, then the longest ago
            if not used_here(ai):                    # and nobody asked for that
                continue
            if ai != a.ai and now - was.get(ai, 0) > 3600 and is_ready(ai) == "yes" and reaches(ai):
                if known != quiet_count[0] or wishing[0]:       # "Stop.", or they have asked for another one by now
                    return
                log(event="way_out", ai=ai)
                name = AIS[ai][0]
                tell("To go on with %s, say: change the AI to %s." % (name, name))
                return
    if APP:
        threading.Thread(target=look, daemon=True).start()

# In an error that is said aloud: the plan is used up, or nobody is signed in with an account that may use it.
NO_USE = re.compile(r"\b(?:limit|used up|quota|credits?|account|sign(?:ed)? in|log(?:ged)? ?in)\b", re.I)

own_time = [0.0, 0.0]                                # until when it waits for the answer, and the longest that can become

answers = [0]                                        # how many things have been said to questions

def no_more_came(nonce, known):
    """Half a sentence was the answer, and it stayed that way. A noise puts this off, it doesn't end it."""
    c = confirm[0]
    if c and c["nonce"] == nonce and answers[0] == known:
        if talking.is_set() or time.time() - heard_at[0] < 2:
            later(1, no_more_came, nonce, known)
        else:
            speak(c.get("hint") or "Say yes or no.", now=True)

def more_time():
    """They have said something, and it was no answer yet: it waits as long again. Not for good, there may be a television."""
    own_time[0] = min(time.time() + CONFIRM_WAIT, own_time[1])

def ask_person(question, word, to, over):
    """A question of Wilco's own, asked and answered like those of the screen tool (vd.swift, askPerson): by voice or with the
    pill's buttons, with the same doubts about a yes that nobody may have said. True, False, or None: they moved on. Whatever
    else there is to say waits from now on: let_go() has to follow. `over`: is it still wanted?"""
    c = {"nonce": "own-%d" % time.time_ns(), "question": question, "word": word, "own": True, "to": to,
         "hint": "Say \u201cyes, %s\u201d or no." % word if YES_NAMED else "Say yes or no."}
    def answer():
        try:
            with open(ANSWER_FILE) as f:
                said = f.read().split()
            return said[1] if len(said) == 2 and said[0] == c["nonce"] else ""
        except OSError:
            return ""
    with keep_lock:
        own_open[0] = True
    until_silent(stop_count[0])                      # the time to answer begins with the question, not in the middle of a letter
    wait = time.time() + CONFIRM_WAIT + 5            # the screen tool asks something right now: one question after the other
    while os.path.exists(CONFIRM_FILE) and not over() and time.time() < wait:
        time.sleep(0.05)
    if over():
        return None
    clear_stop()                                     # Claude's program ended meanwhile: the stop button is for this question now
    remove(ANSWER_FILE)
    with open(CONFIRM_FILE + ".new", "w") as f:
        json.dump(c, f)
    plat.replace(CONFIRM_FILE + ".new", CONFIRM_FILE)
    pill(json=json.dumps({"confirm": question, "nonce": c["nonce"], "hint": c["hint"]}))
    asked, said = False, ""
    own_time[:] = [time.time() + CONFIRM_WAIT, time.time() + 4 * CONFIRM_WAIT]
    # An answer begun before the time ran out still counts. A noise that never ends doesn't keep the question open.
    while not said and (time.time() < own_time[0] or (time.time() < own_time[0] + 15 and (talking.is_set() or time.time() - heard_at[0] < 2))):
        time.sleep(0.05)
        now = confirm[0]
        asked = asked or (now is not None and now["nonce"] == c["nonce"])        # watch_stop has seen it, and asks it aloud
        said = answer() or ("moved" if asked and (now is None or now["nonce"] != c["nonce"]) else "")
        said = answer() or said                      # answered between the two looks
    try:
        with open(CONFIRM_FILE) as f:
            still = json.load(f).get("nonce") == c["nonce"]
    except (OSError, ValueError):
        still = False
    if still:                                        # else the screen tool has asked something meanwhile: that one stays
        if confirm[0] and confirm[0]["nonce"] == c["nonce"]:
            confirm[0] = None                        # answered on the pill. watch_stop would hush what is said next with it
            hush()                                   # and it may still be reading the question
        forget_question()
        pill(json=json.dumps({"confirm": ""}))
    return {"yes": True, "moved": None}.get(said, False)

CONFIRM_WAIT = float(os.environ.get("VD_CONFIRM_S") or 25)
changing = threading.Lock()                          # one question at a time
wishes = [0]                                         # how many there were: only the newest counts
wishing = [False]                                    # from the wish until it goes or stays: "stop" is for that, too
leaving, leaving_to = [0.0], [""]                    # until then nothing that is said is handed on: the person has said yes, to this one
naming = [0.0]                                       # until then the name alone is a wish: "Which one?" "Gemini."
swapping = threading.Event()                         # the old one's program is being ended, and no other one of it starts
swapped = [None]                                     # that program
going = [None]                                       # it is gone. The name is left for the app unless this says that they want it back
# A small yes or no right around the question is for the question, or for nobody. The old AI took it for the answer to something it had
# asked before: "Shall I book the first one?" (23 Dec). So only one that was begun after this is handed on, or to_the_ai().
yes_from = [0.0]
NOT_READY = {"no": "Somebody has to sign in to %s first, so %s goes on. You can do that in Wilco's Settings.",
             "": "I couldn't find out whether %s is ready, so %s goes on. Please try again in a minute."}

def wish_for(to):
    clear_stop(); busy_now()
    agent_asked[0] = 0.0                             # what it had asked before is no longer what they answer
    yes_from[0] = float("inf")
    wishes[0] += 1
    threading.Thread(target=change_ai, args=(to, stop_count[0], wishes[0]), daemon=True).start()

def settle(mine):
    until_silent(stop_count[0])
    if wishes[0] == mine:
        yes_from[0] = time.time() + 5

def to_the_ai(began):
    """The AI in use has asked something since the wish (wish_for forgets what it had asked before), and they began to talk
    when that had been said. Half a second less: what the microphone keeps from just before a sound makes it look older."""
    return not own_open[0] and (0 < agent_asked[0] < silent_from[0] < began + 0.5 if SPEAK else 0 < agent_asked[0] < began)

def heard_out(over, most=6):
    """What they are saying right now may take the yes back. A noise that never ends holds nothing up for long. False: it does."""
    end, still = time.time() + most, 0
    while still < 2 and not over() and time.time() < end:
        being_heard = talking.is_set() or larynx_lock.locked() or bool(held) or not words.empty() or in_hand.is_set()
        still = 0 if being_heard else still + 1
        time.sleep(0.05)
    return not over()

def end_program(over):
    """The old AI's program, gone in 4 s at the latest: one that hangs doesn't hear that it should end. In 2 s when they have
    taken the change back, because then they wait for the next one. (gemini.py needs 1 s to end Google's program, if that hangs.)"""
    p, began = claude, time.time()
    swapped[0] = p
    p.terminate()
    while p.poll() is None and time.time() - began < (2 if over() else 4):
        time.sleep(0.02)
    if p.poll() is None:
        p.kill()
        p.wait(2)

def change_ai(to, known, mine):
    """`known`: how often the person had said stop when they asked for it. `mine`: which wish this is."""
    def over():                                      # "Stop.", or they want another one by now
        return stop_count[0] != known or wishes[0] != mine
    with changing:
        wishing[0] = True
        try:
            if over():                               # it waited for the one before it
                return
            if not to:
                tell("Which one? Say: change the AI to %s." % ", or to ".join(AIS[ai][0] for ai in HAVE if ai != a.ai))
                naming[0] = time.time() + 25
                return
            name, maker = AIS[to]
            if to == a.ai:
                tell(name + " does the thinking already.")
                if APP:                              # another one was picked in Settings and still waits to be set up: not any more
                    try:
                        subprocess.run([APP, "--stay"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20)
                    except (subprocess.SubprocessError, OSError):
                        pass
                return
            if to not in HAVE:
                tell("%s doesn't work in Wilco yet, so %s goes on." % (name, AI))
                return
            found = []
            later(2.5, lambda: found or over() or tell("One moment."))         # a program's very first start can take long
            new = not used_here(to)
            found.append(is_ready(to, *["--look"] * new))
            log(event="change_ai", ai=to, ready=found[0])
            if over():                               # while it looked
                return
            if found[0] != "yes":
                tell(NOT_READY.get(found[0], "%s isn't set up on this Mac yet, so %s goes on. You can do that in Wilco's Settings.") % (name, AI))
                return
            yes = ask_person("Change from %s to %s? What you say and what I see then go to %s." % (AI, name, maker), "change", to, over)
            log(event="change_ai", ai=to, yes=yes)
            if not yes:
                naming[0] = time.time() + 10 if yes is False else 0.0          # "No." ... "ChatGPT."
                time.sleep(0.2)
                if not over() and yes is False:      # "Stop." is a no, too, and has its own word
                    tell("Okay, %s goes on." % AI, now=True)
                return
            if new:                                  # they want it, so now Google may be asked whether it lets the account in
                later(2.5, lambda: len(found) > 1 or over() or tell("One moment."))
                found.append(is_ready(to))
                log(event="change_ai", ai=to, ready=found[1])
                if over():
                    return
                if found[1] != "yes":
                    tell(NOT_READY.get(found[1], "%s isn't set up on this Mac yet, so %s goes on. You can do that in Wilco's Settings.") % (name, AI))
                    return
            leaving_to[0], leaving[0] = to, float("inf")
            hush()
            with open(WISH_FILE + "~", "w") as f:    # a full disk shows here, before anything has been stopped for it
                f.write(to)
            halted = busy.is_set() and time.time()
            if halted:                               # its hands stop between two steps, with no key or button left down
                halt("another AI")
            # What it has answered meanwhile is said before it goes, or nobody would know what it did.
            if let_go(answers_only=True) and not until_silent(known):
                return
            time.sleep(max(0, halted + 0.5 - time.time()) if halted else 0)
            if not heard_out(over):
                return
            # Its program ends while "No, wait!", the stop key and the button still count. Then it is started again.
            swapping.set()
            end_program(over)
            log(event="change_ai", ai=to, ended=True)
            if not heard_out(over):
                return
            going[0] = over
            out("(changing to " + AIS[to][0] + ")")
            finish()
        except Exception as e:                       # never silence after a yes
            log(event="error", where="change_ai", why=repr(e)[:300])
            tell("I couldn't change to another AI, so " + AI + " goes on.", now=True)
        finally:
            wishing[0] = False; leaving[0] = 0.0; going[0] = None; swapping.clear()
            remove(WISH_FILE + "~")
            let_go()
            if not over():
                pill_busy() if busy.is_set() else pill_idle()          # it said "Hearing you"
            threading.Thread(target=settle, args=(mine,), daemon=True).start()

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
ANY = "--any" in VD_ARGS                 # any app on this Mac (vd refuses terminals and password managers)
_apps_cache = [0.0, []]

def apps_now():
    """The apps instant commands may use: the shared ones, or with --any the apps running now (read at most every 5 s)."""
    if not ANY:
        return APPS
    if time.time() - _apps_cache[0] > 5 and not (_apps_cache[1] and hands.lock.locked()):      # they are at work: the list from before will do, a "Stop." mustn't wait for them
        r = hands.ask(1, apps=True) if hands.p is not None else None
        try:
            if not r:
                r = subprocess.run([a.vd or plat.exe(HERE, "vd"), "apps"], capture_output=True, text=True, timeout=5)
                r = {"apps": [l.split("\t")[2] for l in r.stdout.splitlines() if l.count("\t") >= 2]}
            _apps_cache[1] = r["apps"]
        except (subprocess.SubprocessError, OSError, KeyError):
            pass
        _apps_cache[0] = time.time()
    return _apps_cache[1]

HANDS_AGAIN = float(os.environ.get("VD_HANDS_AGAIN", "60"))      # seconds until hands that didn't come up are tried again

class Hands:
    """`vd hands`, kept running for the instant commands (25 Dec): a program started for each one took 0.9 s. Not on Windows, and an
    older vd doesn't know it: then each command starts its own, as before, and what needs these hands goes to the AI."""
    def __init__(self):
        self.p, self.n, self.got, self.starts, self.lock = None, 0, None, [], threading.Lock()
        self.coming = None                               # started, but not ready yet

    def up(self, wait):
        """With the lock held: is it there? One that ended is started again, three times in a minute at most. It takes 0.1 s, but up to 8 on a Mac that has just
        started, or is busy: nobody waits longer than they have time for. It goes on coming up, and whoever asks next finds it ready."""
        if self.p is not None and self.p.poll() is None:
            return True
        self.p, now = None, time.time()
        if self.coming is None:
            self.starts = [t for t in self.starts if now - t < 60]
            if a.instant == "0" or a.dry or plat.WINDOWS or not VD_ARGS or ending.is_set() or len(self.starts) >= 3:
                return False
            self.starts.append(now)
            try:
                p = subprocess.Popen([a.vd or plat.exe(HERE, "vd"), "hands"] + VD_ARGS + HANDS_LOG, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.DEVNULL, env=OVERLAY_ENV, text=True, bufsize=1)
            except OSError:
                return False
            got = self.got = queue.Queue()
            threading.Thread(target=self.read, args=(p, got), daemon=True).start()
            self.coming = p
        left = self.starts[-1] + 8 - now
        try:
            first = self.got.get(timeout=max(0.01, min(wait, left)))
        except queue.Empty:
            if wait < left:
                return False
            first = None
        p, self.coming = self.coming, None
        if not first or not first.get("ready"):
            p.kill()
            return False
        self.p = p
        return True

    def read(self, p, got):
        for line in p.stdout:
            try:
                m = json.loads(line)
            except ValueError:
                continue
            if isinstance(m, dict):
                got.put(m)
        got.put(None)

    def next(self, wait):
        try:
            return self.got.get(timeout=max(0.01, wait))
        except queue.Empty:
            return None

    def tell(self, m):
        self.n += 1
        try:
            self.p.stdin.write(json.dumps(dict(m, n=self.n)) + "\n"); self.p.stdin.flush()
            return True
        except (OSError, ValueError):
            return False

    def ask(self, wait, **m):
        """What it answers, or None: it isn't there, or has no answer yet. With steps in it, one that doesn't answer is ended, and the
        answer is "lost": nobody knows what it has done."""
        if not self.lock.acquire(timeout=3 if "steps" in m else wait):       # still at the last thing, or just being started
            return None
        try:
            if not self.up(3 if "steps" in m else wait) or not self.tell(m):
                return None
            end = time.time() + wait
            while time.time() < end:
                r = self.next(end - time.time())
                if r is None:
                    break
                if r.get("n") == self.n:
                    return r
            if "steps" not in m:
                return None
            self.p.kill()
            return {"ok": False, "lost": True, "report": "no answer"}
        finally:
            self.lock.release()

    def warm(self):
        """They begin to talk: meanwhile a browser gets ready to describe its page (up to 3 s, the first time). Hands that didn't come up get
        another try, once a minute: before, one slow start and they were off until Wilco was started again."""
        if self.p is None and self.coming is None and (not self.starts or time.time() - self.starts[-1] > HANDS_AGAIN):
            threading.Thread(target=keep_going(lambda: self.ask(1, warm=True)), daemon=True).start()
        elif self.lock.acquire(blocking=False):
            try:
                if self.coming is not None and self.up(0) or self.p is not None and self.p.poll() is None:
                    self.tell({"warm": True})
            finally:
                self.lock.release()

hands = Hands()
_can_open = [0.0, []]

def can_open():
    """The apps that "Open ..." opens here, by the names people see: the shared ones, or with --any every app on this Mac (read once a minute). By the name of
    its file Voice Memos is "VoiceMemos" and Pages may be "Pages Creator Studio"."""
    if not ANY:
        return APPS
    if time.time() - _can_open[0] > 60 and not (_can_open[1] and hands.lock.locked()):
        r = hands.ask(2, installed=True) if hands.p is not None else None
        names = list(r.get("apps") or []) if r else []
        for d in () if names else ("/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", os.path.expanduser("~/Applications")):
            try:
                names += [f[:-4] for f in os.listdir(d) if f.endswith(".app")]
            except OSError:
                pass
        _can_open[:] = [time.time(), names + ["Finder"]]
    return list(dict.fromkeys(_can_open[1] + apps_now()))

def plain_command(text):
    """What Wilco does itself, without the AI, or None. Just after the AI has asked something, "Select the blue one." is the answer to that."""
    if a.instant == "0":
        return None
    text = wakeword.called(text, NAME, also=HEARD_AS) or text       # "Wilco. Go back.", "Scroll down, Wilco."
    hit = instant.match(text, apps_now(), can_open() if hands.p is not None else None)
    if hit and time.time() - agent_asked[0] < 60 and instant.may_answer(hit, text):
        return None
    return hit

def plain_parts(text):
    """[(the words, what to do)] when all of it is plain: one command, or two or three in one sentence. Else None."""
    hit = plain_command(text)
    if hit is not None:
        return [(text, hit)]
    if a.instant == "0" or hands.p is None:
        return None
    return [(words, hit) for words, hit, _ in instant.one_by_one(wakeword.called(text, NAME, also=HEARD_AS) or text, plain_command) or []] or None

def is_said(hit):
    """Will they be told? Else the soft sound says it's done, and they see it. With VoiceOver, without sounds and on Windows (it plays none) they are told."""
    return voiceover_on() or not SOUNDS or plat.WINDOWS or not instant.shows(hit)

def goes_at_once(hit, text):
    """At the first pause already? "Paste" ... "it in the subject line" and "Press enter" ... "twice" get a moment more, "Click save" too, unless there is a
    Save in the window and nothing like "Save as", and so does all that is answered aloud: while Wilco talks the microphone is shut."""
    st = (hit[1] or [{}])[0]
    if not plat.WINDOWS and is_said(hit) and instant.answer(text) is None:       # a sum may: what comes after it is another one
        return False
    if len(hit) > 3 and "tap" in st and word_count(text) > 1:
        r = hands.ask(0.4, has=st["tap"])
        return bool(r and r["ok"])
    return instant.can_go_early(hit, text)

last_instant = [None]          # (when, hit) of the last instant command that worked
AGAIN = re.compile(r"(?:and |now |okay |ok |just )*(?:a (?:little|tiny)(?: bit)?(?: more| further)?|a bit(?: more| further)?|more|some more|even more|again|and again|further|once more|one more time|do (?:it|that) again|"
                   r"keep going|carry on|go on|keep (?:scrolling|zooming)|(?:scroll|zoom) (?:some |a bit |a little )?(?:more|again|further|on))(?: please| again)?")

# "Click I am human": the person's own click on a check that asks whether a person is there. The agent is never
# allowed to tick one, so the person says it and Wilco presses exactly that box, as Voice Control would. Only from
# what was heard here; the agent has no way to start it.
OWN_CLICK = re.compile(r"(?:(?:please|okay|ok|now) )?(?:click|tick|check|press|hit|select)(?: on)?(?: the)?"
                       r"(?: box| checkbox)?(?: that says| for)? (.+?)(?: box| checkbox| button)?(?: please)?")
HUMAN_CHECK = re.compile(r"\b(human|robot|captcha|not a bot|real person|a person)\b")

def run_own_click(label, text):
    vd = a.vd or os.path.join(HERE, "vd")
    t0 = time.time()
    try:
        r = subprocess.run([vd, "own-click"] + VD_ARGS + ["--label", label] + HANDS_LOG,
                           capture_output=True, text=True, timeout=20, env=OVERLAY_ENV)
        ok, said, closed = r.returncode == 0, r.stdout.strip()[-200:], r.returncode == 4
    except (subprocess.SubprocessError, OSError) as e:
        ok, said, closed = False, repr(e)[:200], False
    log(event="own_click", text=text, ok=ok, said=said, ms=round((time.time() - t0) * 1000))
    if ok:
        done_without_ai(f'the person ticked the box "{label}" themselves, by saying "{text}"; carry on from there')
        out("  Clicked it for you.  (your click)")
        speak("Clicked it.")
        pill(state="ready", status="Clicked it")
    else:
        out("  ", said)
        # 4: macOS doesn't let Wilco click there (27.3 and later, only some apps allowed), and vd says so in words for the person.
        speak(said if closed else "I couldn't find that box. Say the words on it, like: click I am human.")
        pill(state="ready", status="Not allowed by macOS" if closed else "Box not found")

def done_without_ai(what):
    """For the AI, with the next request. Thirty times "Scroll down." is one line of it, and only the last few things count."""
    m = re.fullmatch(re.escape(what) + r"(?: \((\d+) times\))?", done_here[-1]) if done_here else None
    if m:
        done_here[-1] = "%s (%d times)" % (what, int(m.group(1) or 1) + 1)
    else:
        done_here.append(what)
    del done_here[:-12]

def with_hands(hit, more=False):
    """Done with the hands that are kept ready: their answer, or None when they aren't there and nothing was done. `more`: the next one follows at once."""
    return hands.ask(20, **instant.order(hit), **({"more": True} if more else {})) if hands.p is not None and hit[1] else None

def with_a_program(hit):
    """As before 25 Dec, and on Windows: a program of its own does the steps."""
    app, steps, said = hit[:3]
    if app is None or len(hit) > 3:
        return {"ok": False, "did": 0, "report": "needs the hands"}
    try:
        r = subprocess.run([a.vd or plat.exe(HERE, "vd"), "do"] + VD_ARGS + ["--to", app, "--steps", json.dumps(steps)] + HANDS_LOG
                           + (["--no-look"] if said else []),
                           capture_output=True, text=True, timeout=20, env=OVERLAY_ENV)
        return {"ok": r.returncode == 0, "lost": True, "report": r.stdout[-200:], "text": r.stdout, "app": app}
    except (subprocess.SubprocessError, OSError) as e:
        return {"ok": False, "lost": True, "report": repr(e)[:200]}

def run_instant(hit, text, more=False):
    app, steps, said = hit[:3]
    busy_now()
    if not at_hand.is_set():                                    # the second one of a sentence: a stop during the first is for it, too
        clear_stop(); at_hand.set()
    if steps and "wait" in steps[0]:
        pill(state="busy", status=text[:60])
    t0 = time.time()
    # A sum's answer goes out first, worked out here (exact, ~1 ms); Calculator, when shared, then shows it too.
    quick = instant.answer(text) if said is None or not steps else None
    if not steps and quick is None:                             # the time, or the date
        quick = said[5:]
    if quick is not None:
        log(event="instant_answer", text=text, said="It's " + quick, ms=round((time.time() - t0) * 1000))
        out("  ", "It's " + quick, "  (instant)")
        speak("It's " + quick + ".")
        pill(state="ready", status="It's " + quick)
    if not steps:                                               # nothing to show it in: the answer is all
        done_without_ai(f'told them {said} ("{text}")')
        return True
    r = with_hands(hit, more) or with_a_program(hit)
    ms = round((time.time() - t0) * 1000)
    app = r.get("app") or app
    if not r["ok"]:
        started = r.get("lost") or r.get("did")
        log(event="instant_failed" if started else "instant_left", text=text, ms=ms, why=str(r.get("report"))[-200:])
        # The agent takes it from here; when some steps have run, it looks before it acts.
        if started:
            done_without_ai(f'a quick attempt at "{text}"{f" in {app}" if app else ""} stopped partway: look at the window before doing anything, '
                            f'so no step is done twice' + (f" (the answer {quick} was already said out loud)" if quick else ""))
        elif quick:
            done_without_ai(f'the answer {quick} to "{text}" was already said out loud')
        return False if started else None
    report = str(r.get("report"))
    stays = "nothing moved" in report and next((s["scroll"] for s in reversed(steps) if "scroll" in s), None)
    if stays:                                                   # they see nothing happen, and the soft tick would say it was done
        said = "Nothing moved" if "can't be told" in report else "That's the top" if stays in ("up", "top") else "That's the end"
    elif "the page is busy" in report:                          # it hasn't seen to the key yet
        stays = said = "The page is still busy"
    if said is None:                                            # a sum: Calculator now shows it
        m = re.search(r'"Edit field" value "([^"]*)"', r.get("text") or "")
        said = ("It's " + m.group(1)) if m else "Done"
        if quick is not None and m and m.group(1) != quick:      # never expected; say so if it happens
            log(event="instant_mismatch", text=text, mine=quick, calculator=m.group(1))
            out("  (Calculator shows ", m.group(1), ")")
    if "{label}" in said:                                       # the button's own name, or theirs for it when that is a whole sentence
        theirs = steps[0]["tap"][0] if "tap" in steps[0] else "the page"
        name = r.get("label") or theirs
        said = said.replace("{label}", name if len(name) <= 40 else theirs)
    where = "" if "open" in steps[0] or "volume" in steps[0] else f" in {app}"
    done_without_ai(f'{said.lower() if said[0].isupper() and not said.startswith("It") else said}{where} ("{text}")')
    log(event="instant", text=text, app=app, said=said, ms=ms, by="hands" if "ms" in r else "program")
    last_instant[0] = (time.time(), hit)
    if "open" in steps[0]:
        _apps_cache[0] = 0                                      # there is one more now
    if quick is None:
        out("  ", said, "  (instant)")
        pill(state="ready", status=said)
        # What they can see for themselves gets the soft tick, not a sentence: the microphone is shut while Wilco talks, so "Scrolled
        # down." took longer than the scrolling, and the next "Scroll down." wasn't heard (25 Dec). With VoiceOver it is said.
        if not is_said(hit) and not stays:
            more or earcon("done")                              # one for the whole sentence
        else:
            speak(said + ("" if said.endswith(".") else "."))
    return True

def set_listening(on):
    if on:
        with ears_lock:
            ears_failed.clear()
            start_ears()
            listening.set()
            keep_state()
        next_voice.warm()
        out("(listening: talk, then pause; Enter stops it)")
        pill(state="ready", status="Listening")
        if teach_left[0] > 0:
            out('(teaching: say "Hey %s" three times, pausing after each)' % NAME)
            speak("Say hey %s, three times, with a pause after each." % NAME)
            pill(state="ready", status="Say \u201cHey %s\u201d \u00d7 3" % NAME)
    else:
        talk_over()
        with ears_lock:
            listening.clear()
            keep_state()
            stop_ears()
        out("(not listening, microphone closed: Enter listens again)")
        pill(state="ready", status="Not listening")

# ---- falling asleep (so it never sits through a meeting sending each sentence to the agent): after a few
# pieces in a row that were not for it, or some minutes with no request, it stops sending anything anywhere. Asleep,
# speech is still turned into words here on the Mac, only to listen for the wake phrase ("Hey Wilco", or "wake up");
# nothing else is sent or kept. Enter wakes it too. The microphone stays open however long it sleeps (21 Dec): it used
# to close after 20 minutes, and then only Enter or the menu opened it, a lock-out for anyone who can't use their hands.
# VD_CLOSE_MIN (in Settings: "Microphone while asleep") closes it after that many minutes for people who want that.
SLEEP_IGNORED = int(os.environ.get("VD_SLEEP_IGNORED", "3"))
SLEEP_SILENT = max(8, SLEEP_IGNORED)     # not for it, or told to it for later ("..."), with no request in between
SLEEP_IDLE_S = float(os.environ.get("VD_SLEEP_MIN", "5")) * 60
CLOSE_AFTER_S = float(os.environ.get("VD_CLOSE_MIN") or 0) * 60          # 0: never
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
ASLEEP = "Asleep \u00b7 say \u201c%s, wake up\u201d" % NAME        # heard 20/20 in our tests
# Since the last request it did something for:
ignored_run = [0]        # how many answers were "-"
silent_run = [0]         # how many were "-" or "..."
last_activity = [time.time()]
asleep_since = [0.0]

def fall_asleep(why):
    if asleep.is_set() or not listening.is_set():
        return
    asleep.set(); asleep_since[0] = time.time(); ignored_run[0] = silent_run[0] = 0
    talk_over()
    keep_state()
    log(event="asleep", why=why)
    earcon("asleep")
    out('(asleep: nothing is sent until you say "%s, wake up" or "Hey %s" and your request, or press Enter)' % (NAME, NAME))
    pill(state="ready", status=ASLEEP)

def wake(why):
    asleep.clear(); ignored_run[0] = silent_run[0] = 0; last_activity[0] = time.time()
    keep_state()
    log(event="awake", why=why)
    earcon("awake")
    out("(awake)")
    pill(state="ready", status="Listening")

def busy_now():
    last_activity[0] = time.time(); ignored_run[0] = silent_run[0] = 0

heard_at = [0.0]                 # when somebody last began or ended a piece of talking

def mid_sentence():
    """Somebody is talking, or what they said is still on its way to the agent."""
    return talking.is_set() or bool(held) or time.time() - heard_at[0] < 3

def watch_sleep():
    while True:
        time.sleep(5)
        if not listening.is_set():
            continue
        if asleep.is_set():
            if CLOSE_AFTER_S and time.time() - asleep_since[0] > CLOSE_AFTER_S:
                log(event="mic_closed", why="asleep %d min" % (CLOSE_AFTER_S // 60))
                asleep.clear()
                set_listening(False)
        elif not busy.is_set() and confirm[0] is None:
            # Begun just before the time was up, a request was dropped half said (21 Dec). A noisy room can put it off
            # for a minute, no more.
            over = time.time() - last_activity[0] - SLEEP_IDLE_S
            if over > 60 or (over > 0 and not mid_sentence()):
                fall_asleep("quiet")

# ---- a microphone that is open for hours (21 Dec) meets what the first minutes seldom did: the Mac was put to sleep, a
# Bluetooth microphone went away and came back, its helper ended. Wilco was then deaf while the pill still said "say Wilco,
# wake up". So every few seconds: did it fail, end, or did the Mac sleep? Then it is opened again; when that fails, a
# little later each time, at most a minute apart.
def reopen_ears(why):
    with ears_lock:
        if a.feed or ears is None:                           # a recording, or turned off: nothing to keep open
            return
        log(event="mic_reopened", why=why)
        stop_ears()
        talking.clear()                                      # it ended in the middle of a word: nobody is talking now
        start_ears()
        if speech_on.is_set():
            ears_say("mute")

def watch_ears():
    wall, mono, wait, due = time.time(), time.monotonic(), 5, 0.0
    while True:
        time.sleep(5)
        now, up = time.time(), time.monotonic()
        slept = (now - wall) - (up - mono) > 20              # the clock went on while the Mac stood still
        wall, mono = now, up
        with ears_lock:
            if a.feed or ears is None:
                continue
            why = "the Mac slept" if slept else "it failed" if ears_failed.is_set() else "it ended" if ears.poll() is not None else ""
            if not why:
                wait = 5
            elif slept or up >= due:
                reopen_ears(why)
                due, wait = up + wait, min(wait * 2, 60)

# ---- a long wait (19 Dec). Now and then the AI service takes a minute or more to answer (measured: 71, 87 and 175 s,
# with 114 to 263 tokens written, so the time went to waiting on the service, not to work). The pill keeps saying
# "Working", but a person who can't see the pill heard nothing and could not tell whether Wilco had heard them. When the
# agent has sent nothing for VD_SLOW_NOTICE seconds (default 20; 0 is off), Wilco says so, once, and once more at 60 s.
SLOW_NOTICE = float(os.environ.get("VD_SLOW_NOTICE", "20"))

def waited():
    """Seconds since the agent's last word on a request. 0 when it has none, or waits for the person."""
    if not busy.is_set() or confirm[0] is not None or stop_seen[0] or not sent_at:
        return 0.0
    return time.time() - max(last_step[0], sent_at[len(sent_at)])

def watch_slow():
    told_for, told = None, 0
    while True:
        time.sleep(1)
        if away.is_set() and seen_at[0] > away_at[0]:
            claude_is_back()
        if told_at[0] and (not busy.is_set() or last_step[0] > told_at[0]):     # it got through after all
            told_at[0] = 0.0
            if busy.is_set() and not away.is_set():
                pill_busy()
        quiet = waited()
        if told_at[0]:
            if quiet and time.time() - told_at[0] >= GIVE_UP:
                give_up()
            continue
        if quiet >= UNREACHED and cant_reach():
            told_at[0] = time.time()
            log(event="cant_reach", quiet_s=round(quiet, 1))
            pill(state="warn", status=CANT_REACH)
            speak("I can't reach " + AI + " right now. I'll keep trying.")
            continue
        if not quiet or SLOW_NOTICE <= 0 or (line_known[0] and noes[0]):       # one "no": the second try comes at once
            continue
        n = len(sent_at)
        if n != told_for:
            told_for, told = n, 0
        if told == 0 and quiet >= SLOW_NOTICE:
            told = 1
            log(event="slow_notice", quiet_s=round(quiet, 1))
            speak("Still working on it.")
        elif told == 1 and quiet >= max(60.0, SLOW_NOTICE * 2):
            told = 2
            log(event="slow_notice", quiet_s=round(quiet, 1))
            speak("The AI is slow to answer right now. I'm still waiting for it. Say stop if you don't want to wait.")

hand_lock, handed = threading.Lock(), threading.Event()

def finish(code=0):
    """It ends, whatever goes wrong on the way: one that stays, without ears, is a Wilco that nobody can call."""
    ending.set()
    codes = [code]
    def end_programs():
        next_voice.tries = 0; next_voice.end(next_voice.p)
        for p in (claude, larynx, ai_voice[0]):
            try:
                p.terminate()
            except Exception:
                pass
    def hands_off():                             # they are told to stop: that stands until the agent's program is gone
        try:
            claude.wait(4 if busy.is_set() else 2)
        except subprocess.TimeoutExpired:        # it hangs while it ends. Nobody would ever end it
            claude.kill()
    def hand_over():
        """Another AI: its name is left for the app. The very last thing, because the stop key and the button still take the yes
        back. Then, or when the name can't be left, it ends as after a crash: the app starts it again, with the AI it had."""
        with hand_lock:
            if codes[0] or going[0] is None or handed.is_set():
                return
            codes[0] = 1
            if not going[0]() and not button_pressed():
                plat.replace(WISH_FILE + "~", WISH_FILE)
                handed.set(); codes[0] = 0
    def empty_spool():
        for f in os.listdir(SPOOL):
            if f.endswith(".wav"):
                remove(os.path.join(SPOOL, f))
    try:
        # The sound goes first: the app gives this three seconds, and one that hangs may take them all. The question goes with it:
        # its program may have been ended while it asked.
        for step in (end_programs, stop_ears, empty_spool, hands_off, empty_spool, forget_question, lambda: pill(quit=""), hand_over, forget_stop,
                     # "Yes. Stop listening.": the other one starts, and doesn't listen
                     lambda: codes[0] == 0 and (listening.is_set() or not handed.is_set()) and keep_state(gone=True), forget_heard):
            try:
                step()
            except Exception as e:
                log(event="error", where="finish", why=repr(e)[:300])
    finally:
        os._exit(codes[0])

def forget_heard():
    """The app deletes "Show what it heard" when it quits. After a force quit or a crash nobody would."""
    if HEARD and os.getppid() == 1:
        try:
            os.remove(HEARD)
        except OSError:
            pass

def ended_from_outside(*_):
    """The app ends all of it at once: at log out, and when closing took too long. No piece of a voice stays, and no question."""
    forget_question()
    for f in os.listdir(SPOOL):
        if f.endswith(".wav"):
            try:
                os.remove(os.path.join(SPOOL, f))
            except OSError:
                pass
    os._exit(143)

signal.signal(signal.SIGTERM, ended_from_outside)

ready = larynx_ready()
if not ready or ready.get("event") != "ready":
    out("Larynx could not start: " + json.dumps(ready))
    finish(1)                                    # not what anybody asked for: the app tries again
forget_stop()                                    # left by a Wilco that ended before it could tidy up: the app gives every
forget_question()                                # one the same id, and an old question must not be asked again
remove(WISH_FILE); remove(WISH_FILE and WISH_FILE + "~")
for target in (read_claude, handle_words, watch_stop, watch_sleep, watch_ears, watch_slow, watch_line):
    threading.Thread(target=keep_going(target), daemon=True).start()
log(event="start", pause=a.pause, feed=a.feed)
start_stop_key()
threading.Thread(target=keep_going(lambda: hands.ask(1, warm=True)), daemon=True).start()
if CAME_BACK == "asleep":
    asleep.set(); asleep_since[0] = time.time()
if a.feed or (os.environ.get("VD_LISTEN_NOW") == "1" and CAME_BACK != "paused"):
    set_listening(True)
    if not a.feed:
        out("Listening now, on %s: just talk, then pause. Enter in this window stops it (and starts it again)." % (a.model or AI))
        out('It falls asleep after %d min with no request, or %d things in a row not meant for it: then say "Hey %s" or press Enter.' % (SLEEP_IDLE_S // 60, SLEEP_IGNORED, NAME))
    if CAME_BACK:
        come_back()
elif CAME_BACK:
    come_back()
    pill_idle()
    out("(not listening, microphone closed: Enter listens again)")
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
        # Three looks in a row: on their way from `held` to the agent the words are in neither for a moment (22 Dec).
        give_up, still = time.time() + 90, 0
        while time.time() < give_up and still < 3:
            waiting = busy.is_set() or in_hand.is_set() or not words.empty() or held or time.time() - last_out[0] < 5
            still = 0 if waiting else still + 1
            time.sleep(0.2)
        log(event="test_end", pending=pending[0])
        finish()
    for line in sys.stdin:
        line = line.strip()
        if not line:
            if ears_failed.is_set():             # "Listen again" in the menu: try now, never switch off what is off already
                if asleep.is_set():
                    wake("enter")
                reopen_ears("asked")
            elif asleep.is_set():
                wake("enter")
            else:
                set_listening(not listening.is_set())
                if listening.is_set():
                    busy_now()
        elif means_stop(line):
            stop_now("typed")
        else:
            ask(used(line, stands_for(line)), "typed")
except KeyboardInterrupt:
    pass
finish()
