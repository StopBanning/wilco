"""Run with python3 tests/test_codex.py. No network, microphone, UI or model."""
import json
import os
import queue
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import Mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))


def emit(**msg):
    print(json.dumps(msg), flush=True)


def wait_for(path):
    for _ in range(200):
        if path.exists():
            return
        time.sleep(.05)
    raise TimeoutError(path)


def segment(text, **extra):
    Path("clip").write_text(text)
    emit(event="segment", path="clip", at=time.time(), seconds=.01, silenceMs=800, **extra)


def ears():
    for action, reply in zip(["Buy", "Send", "Delete"], ["No.", "Yes.", "Yes."]):
        segment("Please press " + action + ".")
        question = Path("vd-confirm-test")
        wait_for(question)
        wait_for(Path("spoken-" + action))
        if action == "Buy":
            # A stale nonce and a provisional yes must both fail.
            Path("vd-answer-test").write_text("old yes")
            Path("early").write_text("Yes.")
            emit(event="early", path="early", at=time.time(), silenceMs=400)
            time.sleep(.2)
            assert question.exists()
        segment(reply, early=action == "Buy", restSpeechMs=200)
        wait_for(Path(action))
        time.sleep(.2)
    segment("Clear Calculator and enter 7 times 8 equals.")
    emit(event="end")


CALC = 'The window now:\nApp: Calculator. Window: "Calculator".\nfield "Edit field" value "56" at (90, 120)'


def screen(m, params):
    if m == "tools/list":
        return dict(tools=[dict(name=n, description=n, inputSchema={"type": "object"})
                           for n in ("look", "do", "use_app")])
    if m == "tools/call":
        assert "say" not in params["arguments"]
        label = params["arguments"]["steps"][0]["press"]
        if label == "equals":
            return dict(content=[dict(type="text", text=CALC)], isError=False)
        answer = subprocess.check_output(["./gate", label], text=True).strip()
        Path(label).write_text(answer)
        return dict(content=[dict(type="text", text=answer)], isError=answer != "allowed")
    return {}


def server():
    for line in sys.stdin:
        req = json.loads(line)
        method = req.get("method")
        p = req.get("params", {})
        if method == "initialize":
            emit(id=req["id"], result={})
        elif method == "account/read":
            emit(id=req["id"], result=dict(account=dict(type="chatgpt")))
        elif method == "config/read":
            assert not list(Path(p["cwd"]).iterdir())
            emit(id=req["id"], result=dict(config=dict(mcp_servers={"ambient": {}})))
        elif method == "thread/start":
            assert p["modelProvider"] == "openai" and p["serviceTier"] == "default"
            assert p["environments"] == [] and p["ephemeral"]
            names = {t["name"] for t in p["dynamicTools"]}
            if names:
                assert p["isolatedDynamicTools"] and names == {"look", "do", "use_app"}
                for tool in p["dynamicTools"]:
                    schema = tool["inputSchema"]
                    assert ("say" in schema.get("properties", {})) == (tool["name"] == "do")
                    assert "say" not in schema.get("required", [])
            else:
                assert not p.get("isolatedDynamicTools")
                assert p["sandbox"] == "read-only" and p["approvalPolicy"] == "never"
                for key in ("mcp_servers.ambient.enabled", "features.apps", "features.shell_tool",
                            "features.plugins", "features.hooks", "features.computer_use", "agents.enabled"):
                    assert p["config"][key] is False
            emit(id=req["id"], result=dict(thread=dict(id="action" if names else "voice",
                 ephemeral=True, environments=[]), approvalPolicy="never", sandbox=dict(type="readOnly", networkAccess=False),
                 **({"isolatedDynamicTools": True} if names else {})))
        elif method == "mcpServerStatus/list":
            assert p["threadId"] == "voice"
            emit(id=req["id"], result=dict(data=[dict(runtimeStatus="disabled", tools={})]))
        elif method == "turn/interrupt":
            assert p == dict(threadId="voice", turnId="unexpected")
            Path("interrupted").touch()
        elif method and method.startswith("thread/realtime/"):
            assert p["threadId"] == "voice"
            assert method.split("/")[-1] in ("start", "appendSpeech", "stop")
            emit(id=req["id"], result={})
            if method.endswith("/start"):
                assert p["version"] == "v3" and p["outputModality"] == "audio"
                assert p["transport"] == dict(type="webrtc", sdp="offer")
                assert p["clientManagedHandoffs"] and not p["includeStartupContext"]
                assert not p["flushTranscriptTailOnSessionEnd"]
                emit(method="turn/started", params=dict(threadId="voice", turn=dict(id="unexpected")))
                emit(method="thread/realtime/error", params=dict(threadId="other", message="unrelated"))
                emit(method="thread/realtime/sdp", params=dict(threadId="voice", sdp="answer"))
            if method.endswith("/appendSpeech") and p["text"] == "I pressed Send.":
                assert Path("Send").read_text() == "allowed"
                emit(method="item/completed", params=dict(turn, item=dict(type="agentMessage",
                     phase="final_answer", id="sent", text="I pressed Send.")))
                emit(method="turn/completed", params=dict(threadId="action", turn=dict(id=action, status="completed")))
            if method.endswith("/appendSpeech") and p["text"] == "56 is on the display.":
                assert action == "equals"
                said = p["text"] + " Calculation finished."
                emit(method="item/agentMessage/delta", params=dict(turn, itemId="final", delta=" Calculation finished."))
                emit(method="item/completed", params=dict(turn, item=dict(id="final", phase="final_answer",
                                                                         type="agentMessage", text=said)))
                emit(method="turn/completed", params=dict(threadId="action", turn=dict(id=action, status="completed")))
            if method.endswith("/appendSpeech") and p["text"].endswith("Say yes or no."):
                Path("spoken-" + p["text"].split()[0]).touch()
        elif method == "turn/start":
            action = p["input"][0]["text"].split()[-1].strip(".")
            turn = dict(threadId="action", turnId=action)
            emit(id=req["id"], result=dict(turn=dict(id=action)))
            for tag in ("wrong-thread", "real"):
                call = dict(turn, tool="do", arguments=dict(steps=[dict(press=action)], consent="yes"))
                if action in ("Buy", "Send"):
                    call["arguments"]["say"] = "I pressed " + action + "."
                if tag == "wrong-thread":
                    call["threadId"] = "voice"
                emit(id=tag, method="item/tool/call", params=call)
        elif req.get("id") == "wrong-thread":
            assert "error" in req
        elif req.get("id") == "real":
            if action == "Send":
                assert req["result"]["success"]
                continue  # No final text until the tool reply reaches appendSpeech.
            if action == "equals":
                # The same matching Calculator display as round 2. Wait for the
                # actual first sentence to reach appendSpeech before finishing.
                assert req["result"]["contentItems"][0]["text"] == CALC
                item = dict(id="final", phase="final_answer", type="agentMessage", text="")
                emit(method="item/started", params=dict(turn, item=item))
                for delta in ("56", " is on the display", "."):
                    emit(method="item/agentMessage/delta", params=dict(turn, itemId="final", delta=delta))
                continue
            said = req["result"]["contentItems"][0]["text"]
            emit(method="item/completed", params=dict(turn, item=dict(type="agentMessage", text=said)))
            emit(method="turn/completed", params=dict(threadId="action", turn=dict(id=action, status="completed")))


def test_confirmation():
    # Compile the actual decision and nonce loop, without starting Accessibility or the overlay.
    swift = (ROOT / "vd.swift").read_text().replace("NSTemporaryDirectory()", 'ProcessInfo.processInfo.environment["TMPDIR"]!')
    def section(start, end):
        return swift[swift.index(start):swift.index(end, swift.index(start))]
    with tempfile.TemporaryDirectory(dir=ROOT) as temp:
        d = Path(temp)
        env = dict(os.environ, TMPDIR=temp, VD_HOME=temp, VD_ENGINE="codex", VD_REPLY_VOICE="chatgpt",
                   VD_ELECTRON=str(d / "electron"), VD_SPEAK="1",
                   VD_YES="", VD_CONFIRM="1", VD_CONFIRM_S="10", VD_SOUNDS="0", VD_SPEECH="larynx",
                   VD_LARYNX=str(d / "asr"), PATH=temp + ":" + os.environ["PATH"])
        for script in ("hear.py", "codex_engine.py", "codex_voice.py", "instant.py", "wake.py"):
            (d / script).symlink_to(ROOT / script)
        (d / "gate.swift").write_text('''import Foundation
let overlayId = ProcessInfo.processInfo.environment["VD_OVERLAY"] ?? ""
let appName = "Stub"
func tellOverlay(_ d: [String: Any]) {}
func log(_ e: String, _ d: [String: Any]) {}
''' + section("let askFirst =", "let keyCodes:") + section("let stopFile =", "let textScale =")
            + section("    func askOrRefuse(", "    /// The element") + '''
let label = CommandLine.arguments[1]
precondition(needsPerson(label))
print(askOrRefuse(label, at: nil, label: label) ?? "allowed")
''')
        subprocess.run(["swiftc", "-module-cache-path", str(d / "cache"), "gate.swift", "-o", "gate"],
                       cwd=temp, env=env, check=True)
        (d / "pgrep").write_text("#!/bin/sh\nexit 1\n")
        (d / "pgrep").chmod(0o700)
        for name in ("codex", "asr", "screen", "ears", "electron"):
            stub = d / name
            stub.write_text(f'#!/bin/sh\nexec "{sys.executable}" "{Path(__file__).resolve()}" {name}\n')
            stub.chmod(0o700)
        (d / "cfg").write_text(json.dumps(dict(mcpServers=dict(screen=dict(
            command=str(d / "screen"), args=["mcp"], env=dict(VD_OVERLAY="test"))))))
        subprocess.run([sys.executable, "-I", str(d / "hear.py"), "--overlay-id", "test",
                        "--prompt", "test", "--settings", "none", "--mcp-config", "cfg",
                        "--feed", "stub", "--ears", str(d / "ears"), "--instant", "0", "--log", "events"],
                       cwd=temp, env=env, check=True, timeout=45)
        events = [json.loads(line) for line in (d / "events").read_text().splitlines()]
        assert [x["answer"] for x in events if x["event"] == "confirm_answer"] == ["no", "yes", "yes"]
        assert (d / "interrupted").exists()
        assert "said no" in (d / "Buy").read_text()
        assert (d / "Send").read_text() == (d / "Delete").read_text() == "allowed"
        assert sum(x["event"] == "result" for x in events) == 4
        assert sum(x["event"] == "voice_audio" for x in events) == 7
        spoken = [x["text"] for x in events if x["event"] == "speak_start"]
        assert spoken[-1] == "56 is on the display."
        assert "I pressed Buy." not in spoken and "I couldn't complete that action." in spoken
        assert spoken.count("I pressed Send.") == 1
        assert sum(x["event"] == "tool_reply" for x in events) == 1
        assert [x["text"] for x in events if x["event"] == "result"][-1] == "56 is on the display. Calculation finished."
        order = [x["event"] for x in events]
        assert "voice_turn_interrupted" in order
        tail = order[order.index("first_delta"):]
        assert tail.index("sentence_candidate") < tail.index("voice_append") < tail.index("agent_message")
        assert not any(x["event"].endswith("error") for x in events)


def test_sentence():
    from codex_engine import first_sentence
    assert not first_sentence("The distance is 3.")
    assert first_sentence("The distance is 3.5 miles. More") == "The distance is 3.5 miles."
    assert first_sentence("It is 56.", complete=True) == "It is 56."
    assert first_sentence("Dr. Smith called. Try again.") == "Dr. Smith called."
    assert first_sentence("Ready?") == "Ready?"
    assert first_sentence("Finished!") == "Finished!"
    assert first_sentence("No changes", complete=True) == "No changes"
    assert all(not first_sentence(t, complete=True) for t in ("", "-", "...", "…"))


def action_turn():
    from codex_engine import Codex
    agent = Codex.__new__(Codex)
    agent.server, agent.log, agent.voice = Mock(), Mock(), Mock()
    agent.generation, agent.action = 0, "a"
    agent.server.call.return_value = dict(turn=dict(id="t"))
    agent.server.events = queue.Queue()
    agent.requests = queue.Queue()
    agent.server.ids = iter([1])
    return agent


def run_events(agent, *events):
    for method, fields in events:
        params = dict(threadId="a", turnId="t")
        params.update(fields)
        agent.server.events.put(dict(method=method, params=params))
    agent.server.events.put(dict(method="turn/completed", params=dict(threadId="a",
                                 turn=dict(id="t", status="completed"))))
    agent.submit("How far is it?")
    replies = agent.results()
    while True:
        reply = next(replies)
        if reply["type"] == "result":
            yield reply["result"]
            return
        yield reply["text"]


def test_stream():
    agent = action_turn()
    final = dict(id="answer", type="agentMessage", phase="final_answer", text="It is ")
    delta = "item/agentMessage/delta"
    answer = "It is 4.5 miles. Traffic is light."
    replies = run_events(agent,
        ("item/started", dict(item=final)),
        (delta, dict(itemId="answer", threadId="voice", delta="Wrong thread.")),
        (delta, dict(itemId="answer", turnId="old", delta="Old turn.")),
        (delta, dict(itemId="other", delta="Wrong item.")),
        (delta, dict(itemId="answer", delta="4.")),
        (delta, dict(itemId="answer", delta="5 miles. Traffic")),
        (delta, dict(itemId="answer", delta=" is light.")),
        ("item/completed", dict(item=dict(final, text=answer))))
    assert next(replies) == "It is 4.5 miles."
    assert agent.server.events.qsize() == 3
    assert list(replies) == [answer]


def test_phase_fallback():
    for phase in ("commentary", "partial_answer", None):
        item = dict(id="draft", type="agentMessage", phase=phase, text="")
        replies = run_events(action_turn(),
            ("item/started", dict(item=item)),
            ("item/agentMessage/delta", dict(itemId="draft", delta="Working.")),
            ("item/completed", dict(item=dict(item, text="Working.", phase="commentary"))),
            ("item/completed", dict(item=dict(item, id="final", phase="final_answer", text="All done"))))
        assert list(replies) == ["All done", "All done"]  # One speech event and one full display result.


def test_legacy_reply():
    draft = dict(id="draft", type="agentMessage", text="Looking.")
    reply = dict(draft, id="answer", text="Four miles. Traffic is light.")
    events = [("item/completed", dict(item=item)) for item in (draft, reply)]
    assert list(run_events(action_turn(), *events)) == ["Four miles.", reply["text"]]
    agent = action_turn()
    agent.voice = None
    assert list(run_events(agent, *events)) == [reply["text"]]


def test_interrupt():
    agent = action_turn()
    agent.server.call.side_effect = lambda *args, **kwargs: (agent.interrupt() or dict(turn=dict(id="t")))
    item = dict(id="reply", type="agentMessage", phase="final_answer", text="Done.")
    replies = run_events(agent, ("item/started", dict(item=item)), ("item/completed", dict(item=item)))
    assert list(replies) == [""]


def screen_turn(agent, result, line="I pressed Save.", tool="do", **overrides):
    agent.screen = Mock()
    agent.screen.call.return_value = result
    call = dict(threadId="a", turnId="t", tool=tool, arguments=dict(steps=[dict(press="Save")], say=line))
    call.update(overrides)
    agent.server.events.put(dict(id=3, method="item/tool/call", params=call))


def test_tool_reply():
    agent = action_turn()
    screen_turn(agent, dict(content=[dict(type="text", text="pressed Save")], isError=False))
    item = dict(id="final", type="agentMessage", phase="final_answer", text="I pressed Save. Check the folder.")
    replies = run_events(agent, ("item/completed", dict(item=item)))
    assert next(replies) == "I pressed Save."
    agent.server.send.assert_not_called()  # Queued even before the screenshot goes back.
    assert agent.screen.call.call_args.kwargs["arguments"] == dict(steps=[dict(press="Save")])
    assert list(replies) == [item["text"]]
    assert agent.server.send.call_args.kwargs["result"]["success"]


def test_tool_reply_is_final():
    agent = action_turn()
    success = dict(content=[dict(type="text", text="pressed Save")], isError=False)
    screen_turn(agent, success)
    screen_turn(agent, success, line="I pressed Send.")
    agent.server.events.put(dict(method="turn/completed", params=dict(threadId="a",
                                 turn=dict(id="t", status="failed"))))
    assert list(run_events(agent)) == ["I pressed Save.", "Codex couldn't finish. Please check the screen."]
    assert agent.screen.call.call_count == 1
    assert not agent.server.send.call_args.kwargs["result"]["success"]


def test_failed_tool_reply():
    for error in ("Refused.", "Step 2 failed.", "The person said no."):
        agent = action_turn()
        screen_turn(agent, dict(content=[dict(type="text", text=error)], isError=True))
        item = dict(id="final", type="agentMessage", phase="final_answer", text="")
        replies = run_events(agent, ("item/started", dict(item=item)),
            ("item/agentMessage/delta", dict(itemId="final", delta="I pressed Save.")),
            ("item/completed", dict(item=dict(item, text=error))))
        assert list(replies) == ["I couldn't complete that action.", error]
        assert not agent.server.send.call_args.kwargs["result"]["success"]


def test_tool_interrupt():
    agent = action_turn()
    screen_turn(agent, {})
    def stop(*args, **kwargs):
        agent.interrupt()
        return dict(content=[dict(type="text", text="pressed Save")], isError=False)
    agent.screen.call.side_effect = stop
    assert list(run_events(agent)) == [""]


def test_tool_boundaries():
    from codex_engine import action_tools
    tool = dict(name="do", inputSchema=dict(properties=dict(steps={})))
    assert "say" not in next(action_tools([tool], False))["inputSchema"]["properties"]
    for overrides in (dict(threadId="v"), dict(turnId="old"), dict(namespace="other"), dict(tool="shell")):
        agent = action_turn()
        screen_turn(agent, {}, **overrides)
        assert "I pressed Save." not in list(run_events(agent))
        agent.screen.call.assert_not_called()
    for name, voice, explicit in (("look", True, True), ("use_app", True, True),
                                  ("do", False, True), ("do", True, False)):
        agent = action_turn()
        if not voice:
            agent.voice = None
        result = dict(content=[dict(type="text", text="ok")])
        if explicit:
            result["isError"] = False
        screen_turn(agent, result, tool=name)
        assert "I pressed Save." not in list(run_events(agent))


def test_action_sentence():
    from codex_engine import action_sentence
    steps = [dict(press=["Next", "Apply"])]
    items = [dict(text='1. pressed "60"\n\nThe window now:\nApp: Editor. Window: "Audio".\n'
                       'field "Level" [id e7] value "4.5" at (90, 60)\nbutton "8" at (30, 50)')]
    assert action_sentence("Level is 4.5.", steps, items) == "Level is 4.5."
    for line in ("Level is 4.", "Level is 60.", "Level is 8.", "Done. Next?", "-", "", 42, "x"*141):
        assert not action_sentence(line, steps, items)
    for invalid in ([], [dict(press=[])], [dict(press=["Up"] * 61)], steps * 31):
        assert not action_sentence("Done.", invalid, items)


def test_voice_restrictions():
    from codex_voice import voice_thread
    thread = dict(id="v", ephemeral=True, environments=[])
    valid = dict(thread=thread, approvalPolicy="never", sandbox=dict(type="readOnly"))
    for response, page in [
        (dict(valid, isolatedDynamicTools=True), dict(data=[])),
        (dict(valid, thread=dict(thread, environments=[{}])), dict(data=[])),
        (dict(valid, sandbox=dict(type="readOnly", networkAccess=True)), dict(data=[])),
        (dict(valid, approvalPolicy="on-request"), dict(data=[])),
        (valid, dict(data=[dict(runtimeStatus="connected", tools={})])),
        (valid, dict(data=[dict(runtimeStatus="disabled", tools={"do": {}})])),
        (valid, dict(data=[dict(runtimeStatus=None, tools={})])),
        (valid, dict(data=[], nextCursor="next")),
    ]:
        server = Mock()
        server.call.side_effect = [dict(config={}), response, page]
        try:
            voice_thread(server, "test", str(ROOT))
        except RuntimeError as e:
            assert ("MCP" if response == valid else "restrictions") in str(e)
        else:
            raise AssertionError("Unsafe voice startup")


def test_voice_disconnect():
    from codex_voice import Voice
    voice = Voice.__new__(Voice)
    voice.server, voice.log, voice.peer = Mock(), Mock(), Mock()
    voice.server.realtime = queue.Queue()
    voice.server.realtime.put(dict(method="thread/realtime/closed"))
    peer = voice.peer
    voice.say("Hello.")
    voice.say("Another reply.")
    peer.send.assert_not_called()
    peer.close.assert_called_once()
    voice.server.call.assert_not_called()
    assert voice.log.call_args.kwargs["event"] == "voice_error"


if __name__ == "__main__":
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "codex":
        server()
    elif mode == "electron":
        emit(event="offer", sdp="offer")
        for line in sys.stdin:
            msg = json.loads(line)
            if msg.get("answer") == "answer":
                emit(event="ready")
            if msg.get("play"):
                for event in ("armed", "audio", "quiet"):
                    emit(event=event)
    elif mode == "ears":
        ears()
    elif mode == "asr":
        emit(event="ready")
        for line in sys.stdin:
            m = json.loads(line)
            emit(id=m["id"], text=Path(m["path"]).read_text())
    elif mode == "screen":
        for line in sys.stdin:
            m = json.loads(line)
            params = m.get("params", {})
            if "id" in m:
                emit(id=m["id"], result=screen(m["method"], params))
    else:
        tests = [unittest.FunctionTestCase(fn) for name, fn in globals().items() if name.startswith("test_")]
        result = unittest.TextTestRunner(verbosity=2).run(unittest.TestSuite(tests))
        sys.exit(not result.wasSuccessful())
