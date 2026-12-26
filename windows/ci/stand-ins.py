"""For whole.ps1: a microphone with somebody in front of it, a speech recognizer that never mishears, and Claude Code
with an account. hear.py starts them as it starts the real ones:

  stand-ins.py ears|larynx|claude <folder of this test> <the arguments the real one gets>

What the "person" says is what whole.ps1 puts into say\\: <n>.txt is a piece of "sound" that holds its own words, so the
"recognizer" only reads it. <n>.wav is real speech: the real ears.exe cuts it, as it cuts what a microphone hears, and
Windows' own recognizer turns it into words. "Claude" works with the real vd.exe, the way its server file says.
Each of them writes what it saw to notes-<its name>.txt, for whole.ps1 to check: one file each, because two programs that
add to one file at the same moment write over each other on Windows.
"""
import json
import os
import shutil
import subprocess
import sys
import threading
import time

ROLE, TEST, ARGS = sys.argv[1], sys.argv[2], sys.argv[3:]
one = threading.Lock()


def note(text):
    with one, open(os.path.join(TEST, "notes-%s.txt" % ROLE), "a", encoding="utf-8") as f:
        f.write(text + "\n")


def put(**m):
    with one:
        print(json.dumps(m), flush=True)


def arg(name):
    return ARGS[ARGS.index(name) + 1] if name in ARGS else ""


def ears():
    out = arg("--out")
    note("ears: the folder for sound is " + ("there" if os.path.isdir(out) else "not there"))
    os.makedirs(out, exist_ok=True)                        # as the real one
    put(event="ready", source="microphone", device="stand-in")

    def orders():
        for line in sys.stdin:
            note("ears is told: " + line.strip())
            if line.strip() == "quit":
                break
        os._exit(0)
    threading.Thread(target=orders, daemon=True).start()
    say = os.path.join(TEST, "say")
    while True:
        time.sleep(0.05)
        for f in sorted(x for x in os.listdir(say) if x.endswith((".txt", ".wav"))):
            if f.endswith(".wav"):
                sound = os.path.join(TEST, f)
                shutil.move(os.path.join(say, f), sound)
                p = subprocess.Popen([os.environ["REAL_EARS"], "--feed", sound, "--pace", "--pause", arg("--pause"), "--early",
                                      arg("--early"), "--out", out], stdout=subprocess.PIPE, encoding="utf-8")
                for line in p.stdout:
                    if json.loads(line)["event"] not in ("ready", "end"):
                        put(**json.loads(line))
                continue
            sound = os.path.join(out, "piece-%d.wav" % time.time_ns())
            shutil.move(os.path.join(say, f), sound)
            put(event="speech")
            time.sleep(0.2)
            put(event="segment", path=sound, at=time.time(), seconds=0.9, silenceMs=800)


def larynx():
    put(event="ready")
    for line in sys.stdin:
        m = json.loads(line)
        if m.get("cmd") != "transcribe":
            continue
        try:
            with open(m["path"], encoding="utf-8-sig") as f:
                words = f.read().strip()
        except OSError:
            words = ""
            note("larynx: a piece of sound is not there")
        put(id=m["id"], text=words)


def claude():
    note("claude's arguments: " + json.dumps(ARGS))
    prompt = arg("--system-prompt-file")
    try:
        with open(prompt, encoding="utf-8") as f:
            note("claude: its instructions are there, %d letters" % len(f.read()))
    except OSError:
        note("claude: its instructions are not there: " + prompt)
        sys.exit(1)                                        # as the real one
    with open(arg("--mcp-config"), encoding="utf-8") as f:
        server = json.load(f)["mcpServers"]["screen"]
    env = dict(os.environ, **server["env"])
    note("claude: the hands' folder is " + env["VD_RUNDIR"])

    def work(text):
        steps = [{"wait": 250}] * 60                       # those take 15 s and more
        if "return" in text.lower():
            steps = [{"key": "return"}]
        elif "escape" in text.lower():
            steps = [{"key": "escape"}] + steps[:6]
        p = subprocess.run([server["command"], "do", "--pid", os.environ["WHOLE_APP"], "--no-look", "--steps",
                            json.dumps(steps)], env=env, stdin=subprocess.DEVNULL, capture_output=True, encoding="utf-8")
        said = (p.stdout + p.stderr).split("\n")
        note("hands: " + " / ".join(x.strip() for x in said if x.strip())[-300:])
        put(type="result", subtype="success", is_error=False, num_turns=1, result="Done.")

    for line in sys.stdin:
        m = json.loads(line)
        if m["type"] == "control_request":
            note("claude: interrupted")
            put(type="control_response", response={"subtype": "success", "request_id": m["request_id"]})
        elif m["type"] == "user":
            note("claude is asked: %s" % m["message"]["content"])
            threading.Thread(target=work, args=(m["message"]["content"],), daemon=True).start()


note("%s starts: %d" % (ROLE, os.getpid()))
{"ears": ears, "larynx": larynx, "claude": claude}[ROLE]()
