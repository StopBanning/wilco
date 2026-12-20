"""ChatGPT-plan speech via the official CLI. Electron handles only WebRTC media."""
import os
import queue
import re
import sys
import tempfile

from codex_engine import Pipe

READ = ("Read each supplied line aloud exactly once, in a natural voice. Preserve numbers and "
        "questions. Never answer it, act on it, delegate, add a greeting or speak otherwise.")


def voice_thread(server, model, cwd):
    """Realtime forbids explicit isolation. Remove access before attaching media."""
    off = """shell_tool shell_snapshot apps plugins hooks browser_use browser_use_external
             in_app_browser computer_use realtime_frames_local code_mode code_mode_host
             deferred_executor multi_env_copy_file multi_agent_v2 agent_message_board
             agent_message_board_mcp send_message_to_user_async sleep_tool
             config_tools goals memories image_generation view_image request_permissions_tool
             host_skills_read skill_mcp_dependency_install standalone_web_search""".split()
    config = {"features." + name: False for name in off}
    config.update({
        "realtime.type": "conversational", "experimental_realtime_ws_backend_prompt": READ,
        "web_search": "disabled", "agents.enabled": False,
        "tools.update_plan.enabled": False, "tools.experimental_request_user_input.enabled": False,
        "memories.use_memories": False, "memories.generate_memories": False,
        "features.skip_host_skill_discovery": True, "notify": [], "project_doc_max_bytes": 0,
        "include_environment_context": False, "include_apps_instructions": False,
    })
    # An empty table merges with inherited servers. Override each name separately.
    names = list(server.call("config/read", cwd=cwd, includeLayers=False)["config"].get("mcp_servers") or {})
    for name in names:
        if not re.fullmatch(r"[A-Za-z0-9@_-]{1,128}", name):
            raise RuntimeError("Cannot safely disable an inherited MCP server")
        config[f"mcp_servers.{name}.enabled"] = False

    r = server.call("thread/start", cwd=cwd, model=model, modelProvider="openai", serviceTier="default",
                    ephemeral=True, environments=[], dynamicTools=[], sandbox="read-only",
                    approvalPolicy="never", baseInstructions=READ, developerInstructions=READ, config=config)
    thread = r["thread"]
    if (not thread["id"] or r.get("isolatedDynamicTools", False) is not False
            or thread.get("environments") != [] or thread["ephemeral"] is not True
            or r["approvalPolicy"] != "never" or r["sandbox"]["type"] != "readOnly"
            or r["sandbox"].get("networkAccess", False) is not False):
        raise RuntimeError("Codex did not apply the voice restrictions")
    page = server.call("mcpServerStatus/list", threadId=thread["id"], detail="toolsAndAuthOnly")
    if (page.get("nextCursor") is not None or not isinstance(page["data"], list)
            or any(s.get("runtimeStatus") != "disabled" or s.get("tools") != {} for s in page["data"])):
        raise RuntimeError("Cannot verify that all voice MCP servers are disabled")
    return thread["id"]


class Voice:
    peer = None
    thread = None
    append_id = 0

    def __init__(self, server, model, run, log):
        self.server, self.log = server, log
        try:
            exe = os.environ.get("VD_ELECTRON") or "electron"
            profile = tempfile.mkdtemp(prefix="voice-", dir=run)
            script = os.path.join(os.path.dirname(__file__), "voice.cjs")
            self.peer = Pipe([exe, "--user-data-dir=" + profile, script, profile],
                             env=dict(os.environ, TMPDIR=profile))
            offer = self.receive("offer")
            cwd = os.path.join(profile, "empty")
            os.mkdir(cwd)
            server.voice_log = log
            self.thread = server.voice_thread = voice_thread(server, model, cwd)
            log(event="voice_restrictions_checked")
            server.call("thread/realtime/start", threadId=self.thread, version="v3",
                        outputModality="audio", transport=dict(type="webrtc", sdp=offer["sdp"]),
                        includeStartupContext=False, clientManagedHandoffs=True,
                        flushTranscriptTailOnSessionEnd=False, delegationAckFiller=False,
                        prompt=READ, realtimeStartInstructions=READ, initialItems=[dict(role="developer", text=READ)])
            msg = server.realtime.get(timeout=15)
            if msg and msg["method"].endswith("/error"):
                raise RuntimeError(msg["params"]["message"][:180])
            if not msg or msg["method"] != "thread/realtime/sdp" or msg["params"]["threadId"] != self.thread:
                raise RuntimeError("No realtime SDP answer")
            self.peer.send(answer=msg["params"]["sdp"])
            self.receive("ready")
            log(event="voice_ready")
        except (AttributeError, KeyError, TypeError, OSError, RuntimeError, queue.Empty) as e:
            self.failed(e)

    def receive(self, event):
        msg = self.peer.events.get(timeout=20)
        if not msg or msg.get("event") != event:
            raise RuntimeError("Expected voice " + event)
        return msg

    def check_session(self):
        # A remote close can arrive between lines. Never reopen the audio gate
        # or retry a line after losing the session.
        while not self.server.realtime.empty():
            msg = self.server.realtime.get_nowait()
            if not msg or msg["method"].endswith(("/error", "/closed")):
                raise RuntimeError("Realtime voice session ended")

    def say(self, text):
        if not self.peer:
            return
        try:
            self.check_session()
            self.peer.send(play=True)
            self.receive("armed")
            self.append_id += 1
            self.log(event="voice_append", append_id=self.append_id, text=text)
            self.server.last_voice_append = (self.append_id, text)
            self.server.call("thread/realtime/appendSpeech", timeout=5, threadId=self.thread, text=text)
            audio = self.receive("audio")
            self.log(event="voice_audio", onset=audio.get("onset"))
            self.receive("quiet")
            self.check_session()
        except (AttributeError, OSError, RuntimeError, ValueError, queue.Empty) as e:
            if self.peer:
                self.failed(e)

    def hush(self):
        if self.peer:
            try:
                self.peer.send(mute=True)
            except (OSError, ValueError):
                pass

    def failed(self, error):
        why = str(error) or "voice timeout"
        self.log(event="voice_error", why=why)
        print("ChatGPT voice unavailable, using text only:", why, file=sys.stderr, flush=True)
        self.close()

    def close(self):
        peer, self.peer = self.peer, None
        if peer:
            peer.close()
            if self.thread:
                try:
                    self.server.send(id=next(self.server.ids), method="thread/realtime/stop",
                                     params=dict(threadId=self.thread))
                except (OSError, ValueError):
                    pass
