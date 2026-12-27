"""chatgpt_voice.py: ChatGPT's own voice says what Wilco has to say. hear.py starts it when the person picked that voice.

It goes through OpenAI's own program, codex, with the person's own codex sign-in and on their ChatGPT plan; nothing here reads that
sign-in. (The one chatgpt_account.py makes doesn't cover voices.) Measured with codex 0.180.0 on 23 Dec 2026: 12 of 12 lines word for
word, the first sound 1.1 to 1.5 s after a line is sent, and 1.4 s to open the line.

codex hands the sound over by WebRTC, which `chatvoice` beside this file plays. Neither has a microphone: OpenAI gets the words to be
said, and silence.

In, a line of JSON each:    {"soon": 1}               there will be something to say: open the line
                            {"say": "words", "n": 1}  say this
                            {"hush": 1}               be quiet, now
Out:                        {"begun": 1}  {"done": 1}  {"failed": 1, "why": "...", "off": false, "mild": false}
Whoever gets a "failed" says it another way. off: it is no use to ask again for a while (nobody is signed in, or this codex can't do
it). mild: nothing is wrong, these words just aren't for this voice, such as when no line is open: opening one takes 1.5 to 3 s, and
nobody should sit in silence for that.

The line is open only while there is something to say: KEEP seconds after the last word it is closed.

The voice is an AI that is told to read. So it gets no tools, no files, no memory and none of the person's own settings of codex, all of
which is checked before it hears a word, and what it says is compared with what it was given while it speaks: it is cut off when it says
something else, and the line fails. A wrong dose, a lost "not" or a missing question is something else, too.

For tests: VD_CODEX another codex, VD_CHATVOICE another helper, VD_VOICE_KEEP and VD_VOICE_OFF seconds, VD_VOICE_SHUT=1 no sound.
"""
import difflib, json, os, queue, re, shutil, signal, subprocess, sys, tempfile, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
RUN = os.path.join(os.environ["VD_HOME"], "run") if os.environ.get("VD_HOME") else os.path.join(HERE, "run")
KEEP = float(os.environ.get("VD_VOICE_KEEP", "120"))
OFF_FOR = float(os.environ.get("VD_VOICE_OFF", "600"))      # not for good: somebody may sign in, or the internet come back
MODEL = "gpt-6.2-sol"                            # the talk it belongs to needs one; it is never asked anything
READ = ("Read each supplied line aloud exactly once, in a natural voice. Preserve numbers and questions. Never answer it, act on it, "
        "delegate, add a greeting or speak otherwise.")
OFF = """shell_tool shell_snapshot apps plugins hooks browser_use browser_use_external in_app_browser computer_use realtime_frames_local
         code_mode code_mode_host deferred_executor multi_env_copy_file multi_agent_v2 agent_message_board agent_message_board_mcp
         send_message_to_user_async sleep_tool config_tools goals memories image_generation view_image request_permissions_tool
         host_skills_read skill_mcp_dependency_install standalone_web_search""".split()
# What is said goes to OpenAI and nowhere else, whatever the person's own codex is set to use.
ELSEWHERE = ("openai_base_url", "experimental_realtime_ws_base_url", "experimental_realtime_webrtc_call_base_url")
OPENAI = "https://chatgpt.com/"

out_lock = threading.Lock()

def out(**m):
    with out_lock:
        try:
            sys.stdout.write(json.dumps(m) + "\n")
            sys.stdout.flush()
        except (OSError, ValueError):
            pass

def note(event, **d):
    """How it went, never what was said."""
    if os.environ.get("VD_NO_LOG") != "1":
        try:
            with open(os.path.join(RUN, "chatgpt.log"), "a", encoding="utf-8") as f:
                f.write(json.dumps(dict(event=event, t=round(time.time(), 2), **d)) + "\n")
        except OSError:
            pass

class Broken(Exception):
    """why: for the log, in words of ours. off: asking again won't help. mild: nothing is wrong."""
    def __init__(self, why, off=False, mild=False):
        super().__init__(why)
        self.off, self.mild = off, mild

def codex_command():
    if os.environ.get("VD_CODEX"):
        return shutil.which(os.environ["VD_CODEX"])
    places = [shutil.which("codex")] + [os.path.expanduser(d) + "/codex" for d in ("~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin")]
    return next((p for p in places if p and shutil.which(p)), None)

# How numbers, prices, dates, times and addresses are said.
SPELLED = set("""zero oh one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen
    twenty thirty forty fifty sixty seventy eighty ninety hundred thousand million billion first second third fourth fifth sixth seventh eighth ninth
    tenth eleventh twelfth thirteenth fourteenth fifteenth sixteenth seventeenth eighteenth nineteenth twentieth thirtieth point and a dollar dollars
    cent cents euro euros pound pounds percent dot at slash dash hyphen underscore minus plus times equals divided by over to o'clock am pm a.m p.m
    degrees degree half quarter hash number colon com www january february march april may june july august september october november december
    milligrams grams kilograms kilometers miles meters feet inches gigabytes megabytes kilobytes minutes seconds hours""".split())

def words(text):
    return re.findall(r"[^\W_]+(?:['.][^\W_]+)*", re.sub(r"\bokay\b", "ok", text.lower().replace("\u2019", "'")))

UNITS = dict(zip("zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split(), range(20)))
UNITS.update(zip("first second third fourth fifth sixth seventh eighth ninth tenth eleventh twelfth thirteenth fourteenth fifteenth sixteenth seventeenth eighteenth nineteenth".split(), range(1, 20)))
TENS = dict(zip("twenty thirty forty fifty sixty seventy eighty ninety".split(), range(20, 100, 10)))
TENS.update(zip("twentieth thirtieth fortieth fiftieth sixtieth seventieth eightieth ninetieth".split(), range(20, 100, 10)))
SCALES = dict(thousand=10 ** 3, million=10 ** 6, billion=10 ** 9)
BESIDE = set("dollar dollars euro euros pound pounds cent cents degree degrees percent o'clock st nd rd th".split())      # said with a number, and no end of it
MONTHS = dict(zip("january february march april may june july august september october november december".split(), map(str, range(1, 13))))

def numbers(text, dates=False):
    """The numbers in it, in order, and whether the last one may go on: "2026" and "twenty twenty-six" are both 2026, "1:05" and "one oh
    five" both 105, and "5" and "fifty" are not the same. dates: a month is a number, for 12/24."""
    t = re.sub(r"(?<=\d),(?=\d{3}(?!\d))", "", text.lower().replace("\u2019", "'")).replace("a.m", "am").replace("p.m", "pm")
    t = re.sub(r"(\d):00(?!\d)", r"\1", t)
    t = re.sub(r"([$\u20ac\u00a3]\s?\d+)\.(\d\d)(?!\d)", lambda m: m[1] + ("" if m[2] == "00" else " " + m[2]), t)
    t = re.sub(r"(?<![\w-])(\d+)[-\u2013](\d+)(?![\w-])", lambda m: m[0] if (len(m[1]), len(m[2])) == (3, 4) else m[1] + " to " + m[2], t)
    t = re.sub(r"(?<![\w)-])[-\u2212](?=[$\u20ac\u00a3]?\d)", " minus ", t)
    tokens = re.findall(r"\d+(?:\.\d+)*|[^\W\d_]+(?:'[^\W\d_]+)?|[.](?=\d)", t)
    found, run, total, part, kind = [], "", 0, None, ""      # part: the one being put together, from pieces such as "two hundred" and "five"

    def put():
        nonlocal run, total, part, kind
        if part is not None or total:
            run += str(total + (part or 0))
        total, part, kind = 0, None, ""

    for i, w in enumerate(tokens):
        after = tokens[i + 1] if i + 1 < len(tokens) else ""
        number = after[:1].isdigit() or after in UNITS or after in TENS or after in ("oh", "o", "hundred")
        if dates and w in MONTHS:
            w = MONTHS[w]
        if w[0].isdigit():
            put()
            if after in SCALES or after == "hundred":
                if "." in w:
                    run += w
                else:
                    part, kind = int(w), "unit"
            else:
                run += w
        elif w in UNITS or w in TENS:
            v = UNITS.get(w, TENS.get(w))
            if kind == "scale" or kind == "hundred" or (kind == "tens" and 0 < v < 10):
                part = (part or 0) + v
            else:
                put()
                part = v
            kind = "tens" if w in TENS else "unit"
        elif w in ("oh", "o") and (run or part is not None) and number:
            put()
            part, kind = 0, "unit"
        elif w == "a" and (after in SCALES or after == "hundred") and part is None:
            part, kind = 1, "unit"
        elif w == "hundred" and part is not None:
            part, kind = part * 100, "hundred"
        elif w in SCALES and part is not None and run.endswith("."):      # one point five million
            put()
            run += w[0]
        elif w in SCALES and part is not None:
            total, part, kind = total + part * SCALES[w], None, "scale"
        elif w in SCALES and run:                # 1.5 million
            run += w[0]
        elif w in ("point", "dot", ".") and number:
            put()
            run += "."
        elif w in ("minus", "negative") and number:
            put()
            found += [run] if run else []
            run = "-"
        elif w == "and" and number and (kind in ("hundred", "scale") or tokens[i - 1] in BESIDE):
            pass
        elif w in BESIDE and (run or part is not None or total):
            put()
        else:
            put()
            found += [run] if run else []
            run = ""
    put()
    return found + ([run] if run else []), bool(run) or tokens[-1:] in (["point"], ["dot"], ["and"], ["oh"], ["o"])

def nots(text):
    return len(re.findall(r"n't\b|\b(?:not|no|never|none|nothing|nobody|cannot|without)\b", text.lower().replace("\u2019", "'")))

def near(word, others):
    """The same word, or another spelling of it: "canceled" for "cancelled"."""
    return word in others or (len(word) >= 5 and any(len(o) >= 5 and difflib.SequenceMatcher(None, word, o).ratio() >= 0.85 for o in others))

def pieces(text):
    return [p for w in words(text) for p in w.split(".") if p]

ENGLISH = set("the a an is are was be it its it's i you your my this that to of and in on at for from with not no do don't has have can there will he she we they what how or if as by".split())

def comparable(given):
    """Numbers are compared the way English says them. In another language, the Mac's voice says them."""
    return not re.search(r"\d", given) or len(re.findall(r"[^\W\d_]{2,}", given)) < 3 or any(w in ENGLISH for w in words(given))

def strays(given, said, whole=False):
    """Is it saying something else? It reads what it gets nearly always. Now and then it makes something up, most often when it is given
    just a number or a word (measured). Too much: a few words that aren't in the line (in a short one, a single one: "Yes." is not "No."),
    many more words than it has, another number, a "not" more. At its end also a number, a "not" or its last word missing, or a few others."""
    ended = whole or re.search(r"\w\w[.!?]\s*$", said)               # else the last word may not be complete yet
    got = words(said) if ended else words(said)[:-1]
    spelled = bool(re.search(r"[\d$\u20ac\u00a3%&@/+=\u00b0]", given))
    ours = set(words(given)) | set(pieces(given)) | set(words(re.sub(r"(\d)([^\W\d])", r"\1 \2", given)))
    ours |= {part for w in words(given) for part in w.split("'")}
    foreign = [w for w in got if not near(w, ours) and w not in ("cannot", "not") and not (spelled and (w in SPELLED or re.fullmatch(r"[\d.]+", w) or len(w) == 1))]
    room = len(words(given)) + (6 * len(re.findall(r"\d+", given)) + 2 * len(re.findall(r"\d", given)) + 6 if spelled else 2)
    if len(foreign) > (0 if len(ours) <= 3 and not spelled else 1 + len(words(given)) // 8) or len(got) > room:
        return True
    dates = bool(re.search(r"\d/\d", given))
    wanted, (found, goes_on) = numbers(given, dates)[0], numbers(said if ended else re.sub(r"\S+\s*$", "", said), dates)
    if whole:
        left = [w for w in pieces(given) if not re.search(r"\d", w) and w not in SPELLED]
        got = pieces(said)
        lost = sum(not near(w, got) and not (w in ("can", "cannot", "not") or "'" in w) for w in left)
        last = [] if re.search(r"\d\s?[^\W\d_]{1,3}\W*$", given) else pieces(given)[-1:]      # "3.4 GB" ends with "gigabytes"
        return (found != wanted or nots(said) != nots(given) or lost > 1 + len(left) // 8
                or bool(last and last == left[-1:] and "'" not in last[0] and not near(last[0], got[-4:])))
    found = found[:-1] if goes_on else found
    return found != wanted[:len(found)] or nots(" ".join(got)) > nots(given)

class Pipe:
    """A program that is spoken to in lines of JSON. In a group of its own, so that nothing it started outlives it."""
    def __init__(self, command, heard, folder):
        env = {k: v for k, v in os.environ.items() if not k.startswith(("CLAUDE", "ANTHROPIC", "OPENAI", "CODEX_API", "CODEX_ACCESS"))}
        env["PATH"] = os.pathsep.join(filter(None, (os.path.dirname(command[0]), env.get("PATH"))))      # npm's codex needs the node beside it
        self.proc = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, cwd=folder,
                                     encoding="utf-8", errors="replace", bufsize=1, start_new_session=True, env=env)
        self.lock = threading.Lock()
        threading.Thread(target=self.read, args=(heard,), daemon=True).start()

    def read(self, heard):
        for line in self.proc.stdout:
            try:
                m = json.loads(line)
            except ValueError:
                continue
            if isinstance(m, dict):
                heard(m)
        heard(None)

    def send(self, **m):
        with self.lock:
            try:
                self.proc.stdin.write(json.dumps(m) + "\n")
                self.proc.stdin.flush()
            except (OSError, ValueError):        # it has ended: read() says so
                pass

    def end(self):
        try:
            os.killpg(self.proc.pid, signal.SIGKILL)
        except OSError:
            pass
        self.proc.wait()

NEEDED = ("initialize", "account/read", "config/read", "thread/start", "mcpServerStatus/list", "thread/realtime/start")      # a codex that refuses these can't do it

class Line:
    """One open line to the voice."""
    def __init__(self):
        self.folder = tempfile.mkdtemp(prefix="voice-%d-" % os.getpid(), dir=RUN)
        self.talking = False
        self.codex = self.player = self.thread = None
        self.answers = queue.Queue()             # codex's, to what it was asked
        self.events = queue.Queue()              # what happens on the line; ("broken", why) ends it
        self.ids = 0
        self.given, self.heard = "", ""          # what it was told to say, and what it has said of it so far
        self.closed = False

    def open(self):
        command = codex_command()
        if not command:
            raise Broken("no codex", off=True)
        own = ['model_provider="openai"', "analytics.enabled=false"]
        self.player = Pipe([os.environ.get("VD_CHATVOICE") or os.path.join(HERE, "chatvoice")], self.played, self.folder)
        self.codex = Pipe([command, "app-server"] + [x for o in own for x in ("-c", o)] + ["--log-dir", os.path.join(self.folder, "log")],
                          self.told, self.folder)
        if self.closed:                          # hushed while they started
            raise Broken("closed")
        self.call("initialize", clientInfo=dict(name="wilco", title="Wilco", version="1"), capabilities=dict(experimentalApi=True))
        self.codex.send(jsonrpc="2.0", method="initialized", params={})
        who = self.call("account/read", refreshToken=False).get("account")
        if not who:
            raise Broken("signed out", off=True)
        if who.get("type") != "chatgpt":         # a key would be billed by the word. Whose account it is, nobody asks
            raise Broken("codex isn't signed in with ChatGPT", off=True)
        self.talk()
        offer = self.wait("offer", 10)["sdp"]
        self.call("thread/realtime/start", threadId=self.thread, version="v3", outputModality="audio", transport=dict(type="webrtc", sdp=offer),
                  includeStartupContext=False, clientManagedHandoffs=True, flushTranscriptTailOnSessionEnd=False, delegationAckFiller=False,
                  prompt=READ, realtimeStartInstructions=READ, initialItems=[dict(role="developer", text=READ)])
        self.player.send(answer=self.wait("sdp", 15)["sdp"])
        self.wait("ready", 10)

    def talk(self):
        """The talk the voice belongs to, with nothing in it but the voice. It isn't kept (ephemeral)."""
        work = os.path.join(self.folder, "empty")
        os.mkdir(work)
        theirs = self.call("config/read", cwd=work, includeLayers=False)["config"]
        for key in ELSEWHERE:
            if theirs.get(key):
                raise Broken("codex is set to another address: " + key, off=True)
        if not (theirs.get("chatgpt_base_url") or OPENAI).startswith(OPENAI):
            raise Broken("codex is set to another address: chatgpt_base_url", off=True)
        config = {"features." + name: False for name in OFF}
        config.update({
            "realtime.type": "conversational", "experimental_realtime_ws_backend_prompt": READ, "web_search": "disabled", "agents.enabled": False,
            "tools.update_plan.enabled": False, "tools.experimental_request_user_input.enabled": False, "memories.use_memories": False,
            "memories.generate_memories": False, "features.skip_host_skill_discovery": True, "notify": [], "project_doc_max_bytes": 0,
            "include_environment_context": False, "include_apps_instructions": False})
        for name in theirs.get("mcp_servers") or {}:                 # an empty table would only be added to theirs
            if not re.fullmatch(r"[A-Za-z0-9@_-]{1,128}", name):
                raise Broken("a tool server that can't be turned off", off=True)
            config["mcp_servers.%s.enabled" % name] = False
        r = self.call("thread/start", cwd=work, model=MODEL, modelProvider="openai", serviceTier="default", ephemeral=True, environments=[],
                      dynamicTools=[], sandbox="read-only", approvalPolicy="never", baseInstructions=READ, developerInstructions=READ, config=config)
        t, box = r["thread"], r["sandbox"]
        if (r.get("modelProvider") != "openai" or t.get("environments") != [] or t["ephemeral"] is not True or r["approvalPolicy"] != "never"
                or box["type"] != "readOnly" or box.get("networkAccess", False) is not False):
            raise Broken("codex didn't take the limits", off=True)
        servers = self.call("mcpServerStatus/list", threadId=t["id"], detail="toolsAndAuthOnly")
        if servers.get("nextCursor") is not None or any(s.get("runtimeStatus") != "disabled" or s.get("tools") for s in servers["data"]):
            raise Broken("a tool server is still there", off=True)
        self.thread = t["id"]

    # ---- what comes in
    def told(self, m):
        if m is None:
            self.answers.put(None)
            return self.events.put(("broken", "codex ended"))
        method, p = m.get("method") or "", m.get("params") or {}
        if method and "id" in m:                 # it wants something: the voice has nothing to give
            self.codex.send(jsonrpc="2.0", id=m["id"], error=dict(code=-32601, message="The voice has no tools"))
        elif not method:
            self.answers.put(m)
        elif p.get("threadId") in (None, self.thread):
            if method in ("turn/started", "item/started", "item/completed", "rawResponseItem/completed") and self.thread:
                self.events.put(("broken", "it began to do something"))
            elif method == "thread/realtime/sdp":
                self.events.put(("sdp", p))
            elif method == "thread/realtime/transcript/delta" and p.get("role") == "assistant":
                self.heard += p.get("delta") or ""       # it comes a moment before the sound
                if self.talking and strays(self.given, self.heard):
                    self.player.send(mute=1)
                    self.events.put(("broken", "it said something else"))
            elif method == "thread/realtime/error":
                self.events.put(("broken", "refused: " + (reason(p.get("message") or "") or "an error")))
            elif method == "thread/realtime/closed":
                self.events.put(("broken", "closed by OpenAI"))

    def played(self, m):
        if m is None:
            self.events.put(("broken", "the player ended"))
        elif m.get("event") in ("lost", "error"):
            self.events.put(("broken", "the player: " + m["event"]))
        elif m.get("event") == "loose":
            note("voice_loose")                  # nobody hears it. But it speaks unasked, or the last words had not come to their end
            self.events.put(("broken", "it spoke unasked"))
        else:
            self.events.put((m.get("event"), m))

    # ---- what goes out
    def call(self, method, **params):
        self.ids += 1
        self.codex.send(jsonrpc="2.0", id=self.ids, method=method, params=params)
        end = time.monotonic() + (30 if self.ids == 1 else 12)       # after an update macOS looks through all of codex first
        while True:
            try:
                m = self.answers.get(timeout=max(0.01, end - time.monotonic()))
            except queue.Empty:
                raise Broken("no answer to " + method)
            if m is None:
                raise Broken("closed" if self.closed else "codex ended at " + method)
            if m.get("id") == self.ids:
                if m.get("error"):
                    why = reason(str(m["error"].get("message")))
                    raise Broken("%s: %s" % (method, why or "refused"), off=why == "signed out" or (method in NEEDED and m["error"].get("code") in (-32601, -32600)))
                return m.get("result") or {}

    def wait(self, *wanted):
        *names, most = wanted
        end = time.monotonic() + most
        while True:
            try:
                event, m = self.events.get(timeout=max(0.01, end - time.monotonic()))
            except queue.Empty:
                raise Broken("no " + names[0])
            if event == "broken":
                raise Broken("closed" if self.closed else m, off=m.endswith("signed out"))
            if event in names:
                return m

    def look(self):
        """Did the line break while nobody spoke?"""
        while not self.events.empty():
            event, m = self.events.get_nowait()
            if event == "broken":
                raise Broken(m, off=m.endswith("signed out"))

    def say(self, text, n, known):
        self.look()
        with lock:                               # a hush comes before this, or finds it talking
            if hushes[0] != known:
                raise Broken("hushed")
            self.given, self.heard = text, ""
            self.talking = True
        size = max(len(text), 5 * len(re.findall(r"\d", text)))
        self.player.send(play=size / 24, most=8 + size / 6)          # it speaks 15 to 19 letters a second
        self.wait("armed", 5)
        self.call("thread/realtime/appendSpeech", threadId=self.thread, text=text)
        heard = self.wait("audio", "timeout", 10)
        if heard["event"] == "timeout":
            raise Broken("no sound came")
        out(begun=n)
        end = self.wait("quiet", 15 + size / 6)
        self.look()
        if end.get("cut") or end.get("ms", 0) < 700 * size / 24:     # the sound broke off, whatever the words say
            raise Broken("it was cut short")
        if strays(text, self.heard, whole=True):
            raise Broken("it said something else")
        self.talking = False
        out(done=n)

    def close(self):
        self.closed = True
        for p in (self.player, self.codex):      # the sound goes first
            if p:
                p.end()
        self.answers.put(None)
        self.events.put(("broken", "closed"))
        shutil.rmtree(self.folder, ignore_errors=True)

def reason(text):
    """What OpenAI or codex says is wrong, in words of ours: nothing of theirs goes into the log."""
    low = text.lower()
    for words, ours in ((r"timed? ?out|connect|network|dns|resolve|unreachable", "not reached"),       # first: a sign-in can't be renewed without internet
                        (r"\b401\b|unauthori|not (logged|signed) in|log ?in|sign in|authenticat", "signed out"),
                        (r"\b429\b|limit|quota", "used up"), (r"\b403\b|not (allowed|available|enabled|eligible)", "not for this account")):
        if re.search(words, low):
            return ours

todo = queue.Queue()
line = [None]
hushes = [0]
waiting = [0]                                    # what is in todo or being done
off = ["", 0.0]                                  # why it is no use to ask, and until when
lock = threading.Lock()                          # line, hushes, waiting, and a line's talking

def hush():
    """In the middle of words the line goes, and the next words open another one: else the rest of these would be heard with those."""
    with lock:
        hushes[0] += 1
        l = line[0]
        if l is None or not l.talking:
            return
        line[0] = None
    l.close()

def shut():
    with lock:
        l, line[0] = line[0], None
    if l:
        l.close()

def opened(known):
    with lock:
        if line[0] or hushes[0] != known:
            return line[0]
        l = line[0] = Line()
    began = time.monotonic()
    try:
        l.open()
    except Exception:
        with lock:
            if line[0] is l:
                line[0] = None
        l.close()
        raise
    note("voice_open", ms=round((time.monotonic() - began) * 1000))
    return l

def work():
    while True:
        try:
            m, known = todo.get(timeout=KEEP if line[0] else None)
        except queue.Empty:
            shut()
            note("voice_closed")
            continue
        try:
            do(m, known)
        finally:
            with lock:
                waiting[0] -= 1

def do(m, known):
    n, began = m.get("n"), time.monotonic()
    try:
        if time.monotonic() < off[1]:
            raise Broken(off[0], off=True)
        l = opened(known)
        if n is None:
            try:
                if l:
                    l.look()
            except Broken:                       # it broke while nobody spoke, and there is time for another one
                shut()
                opened(known)
            return
        if l is None:                            # hushed while it opened. Later than that, say() looks
            raise Broken("hushed")
        if not comparable(m["say"]):
            raise Broken("numbers in another language", mild=True)
        l.say(m["say"], n, known)
    except Exception as e:
        why = str(e) if isinstance(e, Broken) else type(e).__name__
        mild = getattr(e, "mild", False)
        if known != hushes[0]:
            why = "hushed"
        elif getattr(e, "off", False) and time.monotonic() >= off[1]:
            off[:] = why, time.monotonic() + OFF_FOR
        if why != "hushed" and not mild:
            note("voice_failed", why=why, ms=round((time.monotonic() - began) * 1000))
            shut()
        if n is not None or time.monotonic() < off[1]:
            out(failed=n, why=why, off=time.monotonic() < off[1], mild=mild)

def take(m):
    """Words to be said while no line is open, nor opening: somebody else says them, at once."""
    with lock:
        idle = "say" in m and line[0] is None and not waiting[0] and time.monotonic() >= off[1]
        if not idle:
            waiting[0] += 1
            todo.put((m, hushes[0]))
    if idle:
        out(failed=m.get("n"), why="not open", off=False, mild=True)

ending = threading.Lock()

def leave():
    """Not in the signal itself: it may come while the lock is held. The first who comes here clears up, any other one waits for that."""
    ending.acquire()
    shut()
    os._exit(0)

def sweep():
    """What one that was ended by force has left behind."""
    for name in os.listdir(RUN):
        m = re.match(r"voice-(\d+)-", name)
        if m:
            try:
                os.kill(int(m.group(1)), 0)
            except ProcessLookupError:
                shutil.rmtree(os.path.join(RUN, name), ignore_errors=True)
            except OSError:
                pass

def main():
    os.makedirs(RUN, exist_ok=True)
    sweep()
    threading.Thread(target=work, daemon=True).start()
    for text in sys.stdin:
        try:
            m = json.loads(text)
        except ValueError:
            continue
        if m.get("hush"):
            hush()
        else:
            take(m)
    leave()                                      # hear.py is gone

if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: (threading.Thread(target=leave).start()))
    main()
