"""chatgpt.py: lets OpenAI's ChatGPT do the work in place of Claude Code. hear.py starts it when the person chose ChatGPT.

It speaks to hear.py as Claude Code does (as_claude.py), and hands the work to OpenAI's own program, codex, through its app
server. Measured with codex 0.179.0 and 0.180.0 on 23 Dec 2026. The requests run on the person's ChatGPT plan, with the sign-in OpenAI
offers to open-source apps (chatgpt_account.py), not with codex's own one, which stays as it is.

ChatGPT gets Wilco's three screen tools and nothing else. codex has tools of its own (commands, files, the web). Four things
keep them out:
  1. the talk is started without them, and without the person's MCP servers and instructions (isolatedDynamicTools). A codex
     that doesn't say it did so is not used;
  2. it has no place to work in, may write nothing, and nobody it could ask for more (environments, sandbox, approvalPolicy);
  3. whatever else it asks for gets a no;
  4. if any other tool shows up after all, codex is ended on the spot, and the person is told.
The questions Wilco asks before it buys, sends or deletes something are in the screen tool, where no AI can answer them.

The talk goes to OpenAI, whatever the person's own codex is set to use. It is not kept (ephemeral), and codex's log goes into a
folder of Wilco's own, which is deleted when Wilco closes.

For tests: VD_CODEX is another codex, VD_CHATGPT_ACCOUNT another chatgpt_account.py; the rest is in as_claude.py.
"""
import json, os, queue, re, shutil, subprocess, sys, threading, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.dont_write_bytecode = True                   # nothing may be written into Wilco.app (see hear.py)
from as_claude import (CARE, L, TOOLS, Engine, Screen, Trouble, a, joined, note, out, serve, sign, signed_out, step_done, talk, tidy,
                       not_let_in, trouble_of, unreached, used_up, went_wrong, where)

MODEL = "gpt-6.2-sol"
EFFORT = "low"
KNOWN = ("userMessage", "agentMessage", "reasoning", "dynamicToolCall", "contextCompaction")      # all that a talk of Wilco's is made of
# The person's own codex may be set to work with another company, or by way of another address. What Wilco hears and sees goes to
# OpenAI and nowhere else, and without codex's statistics about its use. The names are the ones on OpenAI's page. The key isn't
# in codex's surroundings: it asks chatgpt_account.py for one when it starts, every 45 minutes, and when OpenAI turns one away. So a
# talk can go on for hours (a key lives for one).
# Of what a tool answers codex keeps 48,000 letters and takes the rest out of the middle. A full window may have more.
PLAN = "openai_chatgpt_plan"
ACCOUNT = os.environ.get("VD_CHATGPT_ACCOUNT") or os.path.join(os.path.dirname(os.path.abspath(__file__)), "chatgpt_account.py")
OPENAI = (os.environ.get("VD_OPENAI") or "https://api.openai.com") + "/v1"        # chatgpt_account.py takes no other than one on this Mac
OWN = ['model_provider="%s"' % PLAN] + ["model_providers.%s.%s" % (PLAN, x) for x in (
    'name="ChatGPT plan"', "base_url=" + json.dumps(OPENAI), 'wire_api="responses"', "requires_openai_auth=false", "supports_websockets=false",
    "auth={command=%s, args=[%s, \"token\"], timeout_ms=25000, refresh_interval_ms=2700000}" % (json.dumps(sys.executable), json.dumps(ACCOUNT)))
    ] + ["analytics.enabled=false", "tool_output_token_limit=50000"]
MORE = ("When the person says more before you have answered, do and answer all of it. If they say that you needn't use an app or the "
        "screen for something, answer it without.")      # measured: "no need for the calculator", and it opened the calculator

def codex_command():
    if os.environ.get("VD_CODEX"):
        return shutil.which(os.environ["VD_CODEX"])
    places = [shutil.which("codex")] + [os.path.expanduser(d) + "/codex" for d in ("~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin")]
    return next((p for p in places if p and shutil.which(p)), None)

def allowed():
    """The models this plan may use, newest first. It is also the look whether somebody is signed in, and whether OpenAI is there."""
    try:
        r = subprocess.run([sys.executable, ACCOUNT, "models"], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=45)
    except (OSError, subprocess.SubprocessError) as e:
        raise unreached("models: " + type(e).__name__)
    why = r.stderr.strip()[-200:]
    if r.returncode:
        raise refusal(why) or (signed_out(why) if r.returncode == 1 else unreached(why) if r.returncode == 2 else went_wrong(why))
    return r.stdout.split()

may_not = lambda why: Trouble("OpenAI doesn't let Wilco use this ChatGPT plan. Sign in with another one, or pick another AI in Wilco's Settings.", why, account=True)

def refusal(text):
    """OpenAI's names for what can be wrong with using a plan in an app (its page about errors, 23 Dec 2026)."""
    word = next(iter(re.findall(r"subscription_sharing_\w+", text)), "")
    if word.endswith("invalid_user"):
        return signed_out(word)
    if word.endswith("usage_limit_exceeded"):
        return used_up(word)
    if word.endswith("usage_unavailable"):
        return went_wrong(word)
    if word.endswith("not_eligible"):
        return may_not(word)
    said = re.search(r"auth command .*exit status: (\d)", text)         # chatgpt_account.py had no key for codex
    if said:
        return {"1": signed_out, "2": unreached}.get(said.group(1), went_wrong)("no key, %s" % said.group(1))
    if word.endswith("route_not_supported") or "serving region" in text:
        return not_let_in(word or "serving region", "region")
    return None

def pick(names, want):
    """The model that was asked for. When there is none of that name any more: the newest of its kind (they come newest first)."""
    kind = [n for n in names if n.endswith("-" + want.rsplit("-", 1)[-1])]
    return want if want in names else next(iter(kind + names), None)

def shown(part):
    """A part of the screen tool's answer, in codex's words."""
    if part.get("type") == "image":
        return dict(type="inputImage", imageUrl="data:%s;base64,%s" % (part.get("mimeType"), part.get("data")))
    return dict(type="inputText", text=part.get("text") or "")

class Codex(Engine):
    OTHERS = Engine.OTHERS + ("CODEX_API_KEY", "CODEX_ACCESS_TOKEN", "ACCESS_TOKEN")      # only the person's own sign-in counts

    def __init__(self):
        super().__init__()
        self.screen = self.thread = self.turn = None
        self.todo = queue.Queue()                # the steps it asks for
        self.starts, self.steers = set(), {}     # requests to codex that have no answer yet
        self.tries = 0                           # how often it has tried to reach OpenAI again

    def fresh(self):
        super().fresh()                          # said: its answers, more than one when something was asked in the middle
        self.loose = ""                          # words not marked as an answer: they are one if no step follows
        self.unread = {}                         # what was said and ChatGPT has not read yet
        self.first = None                        # the one the turn began with
        self.handed, self.taken = set(), set()   # which of them codex has been given, and has said yes to
        self.used = getattr(self, "total", {})   # by the requests before

    def start(self):
        command = codex_command()
        if not command:
            raise Trouble("OpenAI's program for ChatGPT isn't on this Mac yet. Open Setup in Wilco's menu to add it.", "no codex")
        model = pick(allowed(), a.model or MODEL)
        if not model:
            raise unreached("no models")
        self.screen = Screen()
        work = os.path.join(self.folder, "work")
        os.makedirs(work)
        self.spawn([command, "app-server"] + [x for own in OWN for x in ("-c", own)] + ["--log-dir", os.path.join(self.folder, "log")], work)
        self.call("initialize", clientInfo=dict(name="wilco", title="Wilco", version="1"), capabilities=dict(experimentalApi=True))
        self.send(method="initialized", params={})
        r = self.call("thread/start", model=model, modelProvider=PLAN, ephemeral=True, cwd=work,
                      isolatedDynamicTools=True, environments=[], sandbox="read-only", approvalPolicy="never",
                      baseInstructions=a.system_prompt, developerInstructions="\n\n".join(filter(None, (self.screen.told, CARE, MORE))),
                      dynamicTools=[dict(type="function", name=t["name"], description=t.get("description") or "", inputSchema=t["inputSchema"]) for t in self.screen.tools])
        if r.get("isolatedDynamicTools") is not True:
            raise Trouble("OpenAI's program on this Mac is too old for Wilco. Open Setup in Wilco's menu to update it.", "no isolatedDynamicTools")
        if r.get("modelProvider") != PLAN:   # see OWN
            raise Trouble("OpenAI's program on this Mac would send what it gets to another company, so I'm not using it.", "another modelProvider")
        self.thread = r["thread"]["id"]
        threading.Thread(target=self.hands, daemon=True).start()
        return model

    def close(self, now=False):
        """The screen tool first: nothing may be pressed any more."""
        self.gone = True
        if self.screen:
            self.screen.close()
        super().close(now)

    def trouble_of(self, error):
        named = refusal(json.dumps(error))
        if named:
            return named
        info = error.get("codexErrorInfo")
        kind = info if isinstance(info, str) else next(iter(info or {}), "")
        status = (info[kind] or {}).get("httpStatusCode") if isinstance(info, dict) and kind else None
        why = ("%s %s" % (kind, status or "")).strip()
        # codex tells the number and OpenAI's sentence, not OpenAI's name for the error (0.180.0).
        if kind == "unauthorized" or status == 401:
            return signed_out(why)
        if status == 403:
            return may_not(why)
        if kind == "usageLimitExceeded" or status == 429:
            return used_up(why)
        if kind.startswith(("http", "response")) and not status:         # it never got an answer
            return unreached(why)
        if "Policy" in kind:
            return Trouble("ChatGPT wouldn't do that.", why)
        return went_wrong(why) if kind and kind != "other" else trouble_of(str(error.get("message")))

    # ---- requests
    def request(self, method, **params):
        self.ids += 1
        self.send(id=self.ids, method=method, params=params)
        return self.ids

    def ask(self, text):
        """While it works, this joins what it is doing: ChatGPT reads it after the step at hand."""
        self.ids += 1
        key = "wilco-%d" % self.ids
        self.unread[key] = text
        if not self.open:
            self.open.add("turn")
            self.first = key
            self.starts.add(self.hand("turn/start", key, effort=EFFORT, serviceTier="default"))
        elif self.turn:                          # else as soon as the turn has its number
            self.steer(key)

    def steer(self, key):
        self.steers[self.hand("turn/steer", key, expectedTurnId=self.turn)] = key

    def hand(self, method, key, **params):
        self.handed.add(key)
        return self.request(method, threadId=self.thread, clientUserMessageId=key, input=[dict(type="text", text=self.unread[key])], **params)

    def cancel(self):
        self.unread.clear()
        if self.turn:                            # else as soon as it has its number
            self.request("turn/interrupt", threadId=self.thread, turnId=self.turn)

    # ---- what comes from it
    def heard(self, m):
        method, p = m.get("method"), m.get("params") or {}
        if method and "id" in m:
            self.asked(m["id"], method, p)
        elif method:
            if p.get("threadId") in (None, self.thread):
                self.told(method, p)
        elif not self.ready:
            self.box.put(m)
        elif m.get("id") in self.starts:
            self.starts.discard(m["id"])
            if m.get("error"):
                self.over(self.trouble_of(m["error"]))
            else:
                self.began(m["result"]["turn"]["id"])
        elif m.get("id") in self.steers and not m.get("error"):          # one that was refused came too late: over() asks again
            self.taken.add(self.steers.pop(m["id"]))

    def began(self, turn):
        """Its answer and its note both tell the number."""
        if turn == self.turn or not self.open:
            return
        self.turn = turn
        if self.stopping:                        # stopped before it had one
            return self.cancel()
        for key in [k for k in self.unread if k not in self.handed]:
            self.steer(key)

    def told(self, method, p):
        if method == "turn/started":
            self.began(p["turn"]["id"])
        elif method in ("item/started", "item/completed"):
            self.item(p["item"], method == "item/completed")
        elif method == "thread/tokenUsage/updated":
            self.total = p["tokenUsage"]["total"]
            for name, k in (("input_tokens", "inputTokens"), ("output_tokens", "outputTokens"), ("cache_read_input_tokens", "cachedInputTokens")):
                self.usage[name] = self.total.get(k, 0) - self.used.get(k, 0)
        elif method == "error":
            trouble = self.trouble_of(p["error"])
            note("codex_error", why=str(trouble), again=p.get("willRetry"))
            if not p.get("willRetry"):
                self.trouble = trouble
            elif trouble.account:                # trying again for half a minute won't change who is signed in
                self.trouble = self.trouble or trouble
                self.cancel()
            else:                                # as Claude Code says it; without a status hear.py tells the person that it can't get through
                self.tries += 1
                out(type="system", subtype="api_retry", attempt=self.tries, error_status=None if trouble.fields.get("api_error") else 500)
        elif method == "turn/completed" and p["turn"]["id"] == self.turn:
            error = p["turn"].get("error")
            self.over(self.trouble_of(error) if error else None if p["turn"]["status"] == "completed" or self.stopping or self.trouble
                      else Trouble("ChatGPT stopped before it was finished.", p["turn"]["status"]))

    def item(self, it, done):
        kind, id = it["type"], it.get("id")
        if kind not in KNOWN:
            return talk.foreign(dict(name=kind, status="there"))
        self.tries = 0
        if kind == "userMessage":
            self.unread.pop(it.get("clientId"), None)
        elif kind == "dynamicToolCall":
            if done:
                return step_done(id, not it.get("success"))
            self.steps += 1
            self.loose = ""
            sign(id, talk.model, it.get("tool"))
        elif not done:
            sign(id, talk.model)
        elif kind == "agentMessage" and it.get("phase") in ("final_answer", "partial_answer"):
            self.said.append(it.get("text") or "")
        elif kind == "agentMessage" and it.get("phase") is None:         # "commentary" is said between steps
            self.loose = it.get("text") or ""

    def over(self, trouble):
        """The turn has ended. What it did not read any more begins another one."""
        self.turn, self.trouble = None, trouble or self.trouble
        self.open.clear()
        if trouble and str(trouble).startswith("contextWindowExceeded"):
            note("talk_full")                    # measured: never, because codex shortens a long talk by itself (2 to 3 s) and goes on
            tidy(1)
        if self.first in self.unread:            # measured: never. Without a word about what was read, nothing may be done twice
            self.unread = {k: text for k, text in self.unread.items() if k != self.first and k not in self.taken}
        if self.unread and not self.trouble and not self.stopping:
            text = "\n".join(self.unread.values())
            self.unread.clear()
            return self.ask(text)
        talk.finish(self)

    def answer(self):
        return joined(self.said + [self.loose])

    # ---- its steps on the screen
    def asked(self, id, method, p):
        """codex's own questions. Only Wilco's three tools get done; anything else gets a no."""
        if method == "item/tool/call" and p.get("tool") in TOOLS and not p.get("namespace"):
            return self.todo.put((id, p))
        self.refused = True
        note("refused", what=method, tool=p.get("tool"))
        self.send(id=id, error=dict(code=-32601, message="Not available"))

    def hands(self):
        """The screen tool does one thing at a time, and nothing that was stopped before it began."""
        while True:
            id, p = self.todo.get()
            with L:
                on = p.get("turnId") == self.turn and not self.stopping and not self.gone
            r = dict(isError=True)
            if on:
                try:
                    r = self.screen.call("tools/call", name=p["tool"], arguments=p.get("arguments") or {})
                except (OSError, ValueError, KeyError) as e:
                    r = e
            with L:
                if self.gone:                    # ended on purpose, and whoever did that tells the person
                    return
                if isinstance(r, Exception):     # the screen tool crashed: a new start brings a new one
                    note("no_hands", why=where(r))
                    tidy(1)
                self.send(id=id, result=dict(success=not r.get("isError"), contentItems=[shown(c) for c in r.get("content") or [dict(text="Stopped.")]]))

serve(Codex)
