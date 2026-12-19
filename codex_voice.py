"""ChatGPT-plan speech via the official CLI. Electron handles only WebRTC media."""
import os
import queue
import sys
import tempfile

from codex_engine import Pipe, isolated

READ = ("Read each supplied line aloud exactly once, in a natural voice. Preserve numbers and "
        "questions. Never answer it, act on it, delegate, add a greeting or speak otherwise.")


class Voice:
    peer = None
    thread = None

    def __init__(self, server, model, run, log):
        self.server, self.log = server, log
        try:
            exe = os.environ.get("VD_ELECTRON") or "electron"
            profile = tempfile.mkdtemp(prefix="voice-", dir=run)
            script = os.path.join(os.path.dirname(__file__), "voice.cjs")
            self.peer = Pipe([exe, "--user-data-dir=" + profile, script, profile],
                             env=dict(os.environ, TMPDIR=profile))
            offer = self.receive("offer")
            self.thread = isolated(server, model, READ, READ, [])
            server.call("thread/realtime/start", threadId=self.thread, version="v3",
                        outputModality="audio", transport=dict(type="webrtc", sdp=offer["sdp"]),
                        includeStartupContext=False, clientManagedHandoffs=True,
                        delegationAckFiller=False, initialItems=[dict(role="developer", text=READ)])
            msg = server.realtime.get(timeout=15)
            if msg and msg["method"].endswith("/error"):
                raise RuntimeError(msg["params"]["message"][:180])
            if not msg or msg["method"] != "thread/realtime/sdp" or msg["params"]["threadId"] != self.thread:
                raise RuntimeError("No realtime SDP answer")
            self.peer.send(answer=msg["params"]["sdp"])
            self.receive("ready")
            log(event="voice_ready")
        except (OSError, RuntimeError, queue.Empty) as e:
            self.failed(e)

    def receive(self, event):
        msg = self.peer.events.get(timeout=20)
        if not msg or msg.get("event") != event:
            raise RuntimeError("Expected voice " + event)
        return msg

    def say(self, text):
        if not self.peer:
            return
        try:
            self.peer.send(play=True)
            self.receive("armed")
            self.server.call("thread/realtime/appendSpeech", timeout=5, threadId=self.thread, text=text)
            audio = self.receive("audio")
            self.log(event="voice_audio", onset=audio.get("onset"))
            self.receive("quiet")
            while not self.server.realtime.empty():
                m = self.server.realtime.get_nowait()
                if m and m["method"].endswith("/transcript/done"):
                    self.log(event="voice_transcript", text=m["params"]["text"])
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
