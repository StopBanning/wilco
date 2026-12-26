"""gemini.py: lets Google's Gemini do the work in place of Claude Code. hear.py starts it when the person chose Gemini.

It speaks to hear.py as Claude Code does (as_claude.py), and hands the work to Google's own program, agy (Antigravity), over the
Agent Client Protocol. Measured with agy 1.6.3 on 22 and 23 Dec 2026. agy uses the person's own sign-in with Google.

Gemini gets Wilco's three screen tools and nothing else. agy has tools of its own (commands, files, the web). Four things
keep them out:
  1. an agent of Wilco's own, without Google's tools (.agents/agents/wilco.md);
  2. a rules file that allows the three screen tools and forbids commands, files and web pages (settings.json);
  3. if agy asks whether a tool may run, the answer is yes, once, for those three, and no for anything else;
  4. if any other tool shows up after all, agy is ended on the spot, and the person is told.
The questions Wilco asks before it buys, sends or deletes something are in the screen tool, where no AI can answer them.

agy keeps what it is told and shown: the talk, and the pictures of the screen. All of it goes into a folder of Wilco's own,
which is deleted when Wilco closes. Only two questions go to the agy the person uses, and nothing that was said or seen goes with
them: may this account use Gemini (once), and until when is its plan used up.

For tests: VD_AGY is another agy, VD_GEMINI_UNTIL the seconds for that last question; the rest is in as_claude.py.
"""
import calendar, json, os, re, shutil, signal, subprocess, sys, threading, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.dont_write_bytecode = True                   # nothing may be written into Wilco.app (see hear.py)
from as_claude import (BASE, CARE, FIRST, L, SCREEN, START, TOOLS, Engine, Screen, Trouble, a, joined, note, seconds, serve, sign,
                       signed_out, step_done, talk, tidy, trouble_of, unreached, used_up, went_wrong, where)

MODEL = "gemini-4-hydrogen-low"                  # the quickest that got all of our 33 test recordings right (19 Dec)
SERVER = "wilco"
OURS = ["mcp_%s_%s" % (SERVER, t) for t in TOOLS]     # how agy names Wilco's tools for Gemini
HARMLESS = ("list_resources", "read_resource", "manage_task")    # agy gives them to every agent; here there is nothing for them
KEPT_ID = os.path.join(BASE, "installation_id")  # to Google it stays one installation, not a new one each day
USED = os.path.join(BASE, "used")                # the same, and it stays when something goes wrong: hear.py's way out goes by it
ADMITTED = os.path.join(BASE, "admitted")        # empty: Google has let in the account that is signed in (menubar.swift looks there too)
UNTIL = seconds("UNTIL", 4)                      # for the question until when the plan is used up; it takes 1.5 to 2 s

def instructions(screen):
    return "\n\n".join((a.system_prompt, screen.told, CARE,
        'Your screen tools are the functions %s: "look", "do" and "use_app" mean these. For toolSummary two words are enough.' % ", ".join(OURS)))

RULES = {"permissions": {"allow": ["mcp(%s/%s)" % (SERVER, t) for t in TOOLS],
                         "deny": ["command(*)", "write_file(*)", "read_file(*)", "read_url(*)", "execute_url(*)"]}}
AGENT = '---\nname: "wilco"\ndescription: "Does on the screen what the person asks."\nexcludeDefaultComponents: true\nmainAgent: true\nsubagent: false\n---\n\n'

def allowed(call):
    """Is it one of Wilco's three? None: that can't be told yet."""
    name, args = call.get("name"), call.get("rawInput") or call.get("args") or {}
    if name in HARMLESS or name in OURS:
        return True
    if name == "call_mcp_tool" and args.get("ToolName"):
        return args.get("ServerName") == SERVER and args["ToolName"] in TOOLS
    return None if name in ("call_mcp_tool", None) else False

def pick(ids, want):
    """The model that was asked for. When Google has none of that name any more: the newest of its kind, or of its quick ones,
    at its lowest setting. Never one of another company, though agy may offer those too."""
    if want in ids:
        return want
    own = [i for i in ids if i.startswith("gemini")]
    kind = re.sub(r"^gemini-([\d.]+-)?|-(low|medium|high|xhigh)$", "", want)
    for name in (kind, "hydrogen", "helium", ""):
        for i in own:
            if name in i and i.endswith("-low"):
                return i
    return own[0] if own else None

def agy_command():
    return os.environ.get("VD_AGY") or shutil.which("agy") or os.path.expanduser("~/.local/bin/agy")

class Agy(Engine):
    # Only the person's own sign-in with Google counts, and only Google's own address.
    OTHERS = Engine.OTHERS + ("GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL", "GOOGLE_GENAI", "AGY_ADC_AUTH")

    helper = None                                # one of agy's other commands, while it runs

    def fresh(self):
        super().fresh()                          # said: [message, its text, how many of the model's answers had ended before it]
        self.answers = 0                         # how many of the model's answers have ended: a usage note comes after each
        self.past = getattr(self, "past", set()) | set(getattr(self, "calls", ()))        # steps of turns that are over
        self.calls = {}
        self.ours = True                         # is it Wilco's agent that answers?

    def start(self):
        command = agy_command()
        if not shutil.which(command):
            raise Trouble("Google's program for Gemini isn't on this Mac yet. Open Setup in Wilco's menu to add it.", "no agy")
        if not os.path.exists(ADMITTED):
            self.admit()
        screen = Screen(log=False)               # only to hear what it can do: agy starts its own
        screen.close()
        data, work = os.path.join(self.folder, "google", "wilco"), os.path.join(self.folder, "work")
        os.makedirs(data)
        os.makedirs(os.path.join(work, ".agents", "agents"))
        with open(os.path.join(data, "settings.json"), "w", encoding="utf-8") as f:
            json.dump(RULES, f)
        with open(os.path.join(work, ".agents", "agents", "wilco.md"), "w", encoding="utf-8") as f:
            f.write(AGENT + instructions(screen) + "\n")
        # vd finds hear.py's question and stop files through the temp folder, so it has to get the same one. agy 1.6.3 hands on
        # its whole environment anyway; this does not count on it.
        env = {k: v for k, v in os.environ.items() if k in ("HOME", "PATH", "TMPDIR") or k.startswith("VD_")}
        env.update(SCREEN.get("env") or {}); env["VD_MAX_BYTES"] = "9700"      # Google's server lets 10,240 bytes of one answer through, and agy adds a line with the picture's file (some 220 bytes); vd shortens its list to fit
        if os.path.exists(KEPT_ID):
            shutil.copy(KEPT_ID, data)
        # Not --disable-telemetry: in agy 1.6.3 that also switches "Enable Telemetry" off in the person's Google account, for
        # everything they use it for and for good. That choice is theirs; the README says where it is.
        self.spawn([command, "acp", "--agent", "wilco", "--include-default-customizations=false",
                    "--gemini-dir", os.path.dirname(data), "--app-data-dir", "wilco"], work)
        made = self.call("initialize", protocolVersion=1, clientInfo=dict(name="wilco", version="1"),
                         clientCapabilities=dict(fs=dict(readTextFile=False, writeTextFile=False), terminal=False))
        if made.get("protocolVersion") != 1:
            raise went_wrong("it speaks ACP %r" % made.get("protocolVersion"))
        # "eagerMcpServers" (agy's change log names it): Wilco's tools are functions of their own. Of a window over 10,240 bytes
        # Gemini then gets the beginning and the end (that limit comes from Google's server). Without it agy hides them behind one
        # of its own (call_mcp_tool). Not through .agents/mcp_config.json: with Google's server, Gemini then has no tools at all.
        s = self.call("session/new", cwd=work, _meta=dict(antigravity=dict(eagerMcpServers=[SERVER])),
                      mcpServers=[dict(name=SERVER, command=SCREEN["command"], args=list(SCREEN.get("args") or []),
                                       env=[dict(name=k, value=str(v)) for k, v in env.items()])])
        self.session = s["sessionId"]
        ids = [m.get("modelId") or "" for m in (s.get("models") or {}).get("availableModels") or []]
        if not ids:                              # measured: with its address refused, a session starts all the same, but has no models
            raise unreached("no models")
        if (s.get("modes") or {}).get("currentModeId", "default") != "default":
            self.call("session/set_mode", sessionId=self.session, modeId="default")
        model = pick(ids, a.model or MODEL)
        if not model:
            raise went_wrong("no Gemini among %s" % ids)
        self.call("session/set_config_option", sessionId=self.session, configId="model", value=model)
        made_id = os.path.join(data, "installation_id")
        if os.path.exists(made_id) and not os.path.exists(KEPT_ID):
            shutil.copy(made_id, KEPT_ID)
        return model

    def other(self, *words, limit):
        """One of agy's other commands: what it says, or the Trouble it tells of."""
        p = self.helper = subprocess.Popen([agy_command(), *words], cwd=os.path.dirname(self.folder), env=self.surroundings(agy_command()), start_new_session=True,
                                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, encoding="utf-8", errors="replace")
        try:
            said, why = p.communicate(timeout=limit)
        except subprocess.TimeoutExpired:
            self.end_other()
            raise unreached("no answer to %s in %g s" % (words[0], limit))
        if p.returncode:
            raise trouble_of(why)
        return said

    def end_other(self):
        if self.helper and self.helper.poll() is None:
            try:
                os.killpg(self.helper.pid, signal.SIGKILL)
            except OSError:
                pass

    def close(self, now=False):
        self.gone = True
        self.end_other()
        super().close(now)

    def admit(self):
        """An account that never used agy has to be registered with Google first, and Google may not let it in: too young, not offered
        there, to be verified first. agy does that, and says so, in its other commands but not while it is spoken to as here (1.6.3): the
        first request would end in an error nobody understands. "models" is the quickest of them (1.4 s) and uses nothing of the plan."""
        t = time.monotonic()
        try:
            self.other("models", limit=max(FIRST, START))
        except Trouble as e:
            if e.fields.get("api_error") != "connection_failed":
                raise
            return note("not_admitted", why=str(e))      # no answer is not a no: the talk may work all the same, and the next start asks again
        for f in (ADMITTED, USED):
            open(f, "w").close()
        note("admitted", s=round(time.monotonic() - t, 2))

    def forget(self):
        try:
            os.remove(ADMITTED)
        except OSError:
            pass

    def until(self):
        """The plan is used up, and agy's error doesn't say until when (1.6.3). Its usage command does. Or is it only too much at once?"""
        trouble = self.trouble
        try:
            groups = json.loads(self.other("usage", "--json", limit=UNTIL))["command"]["data"]["groups"]
            limits = [(g["name"].lower(), b.get("remaining_fraction"), b.get("reset_time")) for g in groups for b in g["buckets"]]
            if all(left is None for _, left, _ in limits):
                raise Trouble("", "no numbers")
            # A limit with a time but without a number, beside others that have one, is used up: a zero can get left out on its way.
            full = [at for name, left, at in limits if "gemini" in name and (at if left is None else left < 0.01)]
            ends = [calendar.timegm(time.strptime(at[:19], "%Y-%m-%dT%H:%M:%S")) for at in full if at]
            trouble = used_up(str(trouble), max(ends) - time.time() if ends else 0) if full else went_wrong("too much at once")
        except Exception as e:                   # then it is said without
            note("until_when", why=str(e) if isinstance(e, Trouble) else where(e))
        with L:
            self.open.discard("until")
            self.trouble = trouble
            if not self.open and not self.gone:
                talk.finish(self)

    def trouble_of(self, error):
        return signed_out("error -32000") if error.get("code") == -32000 else trouble_of(str(error.get("message")))

    def ask(self, text):
        """While it works, the request before is answered at once, and the turn goes on under this one."""
        if text.startswith("/"):                 # one of agy's own commands otherwise
            text = "\u201c" + text + "\u201d"
        self.ids += 1
        self.open.add(self.ids)
        self.send(id=self.ids, method="session/prompt", params=dict(sessionId=self.session, prompt=[dict(type="text", text=text)]))

    def cancel(self):
        if "until" in self.open:
            self.end_other()
        else:
            self.send(method="session/cancel", params=dict(sessionId=self.session))

    def heard(self, m):
        if m.get("method"):
            if "id" in m:
                self.asked(m)
            elif m["method"] == "session/update":
                self.update((m.get("params") or {}).get("update") or {})
        elif m.get("id") in self.open:
            self.ended_turn(m)
        else:
            self.box.put(m)

    def asked(self, m):
        """agy's own questions. Only "may this tool run?" gets a yes, once, and only for Wilco's three."""
        p = m.get("params") or {}
        if m["method"] != "session/request_permission":
            return self.send(id=m["id"], error=dict(code=-32601, message="Not available"))
        call = p.get("toolCall") or {}
        yes = allowed(call) is True and call.get("name") not in HARMLESS and not self.stopping
        option = next((o.get("optionId") for o in p.get("options") or [] if o.get("kind") == ("allow_once" if yes else "reject_once")), None)
        if not yes:
            self.refused = True
            note("refused", tool=call.get("name"))
        self.send(id=m["id"], result=dict(outcome=dict(outcome="selected", optionId=option) if option else dict(outcome="cancelled")))

    def update(self, u):
        kind = u.get("sessionUpdate")
        if kind == "agent_message_chunk":
            if not self.said or self.said[-1][0] != u.get("messageId"):
                self.said.append([u.get("messageId"), "", self.answers])
                sign(u.get("messageId"), talk.model)
            self.said[-1][1] += (u.get("content") or {}).get("text") or ""
        elif kind == "usage_update":
            self.answers += bool(((u.get("_meta") or {}).get("antigravity") or {}).get("turnUsage"))
        elif kind in ("tool_call", "tool_call_update"):
            self.tool(u)
        elif kind == "available_commands_update" and self.ours and any(c.get("name") == "goal" for c in u.get("availableCommands") or []):
            # Google's server can switch agents like Wilco's off (seen with a server of ours only). agy doesn't say so: it goes on
            # as its own coding assistant, without Wilco's instructions and hands. That it offers its own commands gives it away.
            self.ours = False
            note("not_ours")

    def tool(self, u):
        if u.get("toolCallId") in self.past:     # the end of a step that was stopped comes late, and without the tool's name
            return
        call = self.calls.setdefault(u.get("toolCallId"), {})
        call.update({k: u[k] for k in ("name", "args", "rawInput") if u.get(k)})
        call["status"], ok = u.get("status"), allowed(call)
        done = call["status"] in ("completed", "failed")
        if ok is False or (done and not ok):     # each tool is "in progress" at first, one that is refused or asked about too
            if call["status"] == "completed":
                talk.foreign(call)
            elif not done and not call.get("watched"):
                call["watched"] = True
                t = threading.Timer(1, talk.foreign, (call,))
                t.daemon = True
                t.start()
            return
        if not call.get("begun"):
            call["begun"] = True
            self.steps += 1
            # Words in the same answer as the tool are said before a step ("Let me look first."): not the answer. Words from an
            # answer before that one are: something more was asked while it finished them.
            if self.said and self.said[-1][2] >= self.answers - 1:
                self.said.pop()
            sign(u.get("toolCallId"), talk.model, (call.get("rawInput") or call.get("args") or {}).get("ToolName") or call.get("name"))
        # The screen tool crashed. agy starts it again, but too late for the request at hand, which would end in "I can't".
        crash = call["status"] == "failed" and re.match('connection closed|unknown tool: "mcp_', str(u.get("rawOutput")))
        if crash:
            note("no_hands", why=crash.group(0))
            tidy(1)
        if done and not call.get("ended"):
            call["ended"] = True
            step_done(u.get("toolCallId"), u["status"] == "failed")

    def ended_turn(self, m):
        self.open.discard(m["id"])
        if m.get("error"):
            self.trouble = self.trouble_of(m["error"])
        else:
            r = m.get("result") or {}
            use = r.get("usage")
            if use:
                self.usage = {name: use[k] for name, k in (("input_tokens", "inputTokens"), ("output_tokens", "outputTokens"), ("cache_read_input_tokens", "cachedReadTokens")) if k in use}
            if r.get("stopReason") == "refusal":
                self.trouble = Trouble("Gemini wouldn't do that.", "refusal")
            elif r.get("stopReason") != "end_turn" and not self.stopping and not self.open:       # else it goes on under the next request
                self.trouble = Trouble("Gemini stopped before it was finished.", str(r.get("stopReason")))
        if self.open:
            return
        # Measured: some of agy's own errors come as if Gemini had said them, with a warning sign in front. Gemini may begin with
        # one too, but after everything the model says comes a usage note.
        if self.said and self.said[-1][1].lstrip().startswith("\u26a0") and self.said[-1][2] == self.answers:
            self.trouble = self.trouble or trouble_of(self.said.pop()[1])
        if not self.ours and not self.stopping:
            self.trouble = self.trouble or Trouble("Google has switched off what Wilco needs, for this account. Pick another AI in Wilco's Settings.", "not_ours", account=True)
        if self.trouble and self.trouble.until and not self.stopping:
            self.open.add("until")               # it isn't over yet, so what comes in meanwhile, a stop too, is taken as always
            threading.Thread(target=self.until, daemon=True).start()
        else:
            talk.finish(self)

    def answer(self):
        return joined([s[1] for s in self.said])

serve(Agy)
