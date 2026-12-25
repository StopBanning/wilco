"""plat.py: the few things hear.py does differently on Windows. On a Mac every function here gives exactly what
hear.py used before: the same commands and the same paths.

Windows: the helpers are ears.exe and vd.exe; speech is `vd say` (SAPI) and the sounds are Windows' own; speech to
text is Larynx's `serve` when VD_LARYNX names a Larynx that has it, else stt.ps1 (Windows' own recognizer); the
system prompt goes to Claude Code in a file (a long argument does not survive cmd.exe when claude is an npm shim)."""
import os
import shutil
import subprocess
import sys
import tempfile
import time

WINDOWS = os.name == "nt"


def exe(here, name):
    """A helper program next to the scripts: ears, vd."""
    return os.path.join(here, name + ".exe" if WINDOWS else name)


def run_dir():
    """Where the screen tool's stop, confirm and answer files are: VD_RUNDIR when set (talk.ps1 sets it), else the
    temp folder. On a Mac that's the one macOS gives, because the screen tool never goes by TMPDIR. 23 Dec: started from
    a Terminal with a TMPDIR of its own, "stop" and a yes never reached the tool, and it typed on."""
    return os.environ.get("VD_RUNDIR") or mac_temp_folder() or tempfile.gettempdir()


def mac_temp_folder():
    try:
        return "" if WINDOWS else (os.confstr(65537) or "").rstrip("/")      # _CS_DARWIN_USER_TEMP_DIR
    except (OSError, ValueError):
        return ""


def stt_cmd(here, larynx):
    if not WINDOWS:
        return [larynx, "serve"]
    if os.environ.get("VD_LARYNX"):
        return [os.environ["VD_LARYNX"], "serve"]
    return ["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File",
            os.path.join(here, "stt.ps1")]


def claude():
    """Claude Code's command. On Windows the native claude.exe is preferred to an npm claude.cmd."""
    if not WINDOWS:
        return "claude"
    local = os.path.join(os.path.expanduser("~"), ".local", "bin", "claude.exe")
    if os.path.exists(local):
        return local
    return shutil.which("claude.exe") or shutil.which("claude") or "claude"


def prompt_args(prompt, run):
    if not WINDOWS:
        return ["--system-prompt", prompt]
    path = os.path.join(run, "prompt-%d.txt" % os.getpid())
    with open(path, "w", encoding="utf-8") as f:
        f.write(prompt)
    return ["--system-prompt-file", path]


def say_cmd(here, text):
    """macOS's say, or `vd say` with the same flags."""
    return (["say"] if not WINDOWS else [exe(here, "vd"), "say"]) + voice_flags("-v", "-r") + ["--", text]


def voice_flags(voice, rate):
    """VD_VOICE / VD_RATE: the voice, and words per minute."""
    return ([voice, os.environ["VD_VOICE"]] if os.environ.get("VD_VOICE") else []) + ([rate, os.environ["VD_RATE"]] if os.environ.get("VD_RATE") else [])


# Windows' own quiet sounds, from C:\Windows\Media, for macOS's Tink, Morse, Glass, Bottle and Pop.
WIN_SOUNDS = {"heard": "Windows Navigation Start.wav", "done": "Windows Navigation Start.wav", "needs": "Windows Notify System Generic.wav",
              "asleep": "Speech Sleep.wav", "awake": "Speech On.wav"}


def sound_cmd(name, mac_sound):
    # 18 Dec: Glass and Pop ring for 1.6 s, and the microphone is shut while they play, so a question waited 1.85 s
    # behind its chime and words said just after a wake were lost. 0.5 s is enough to know the sound.
    if not WINDOWS:
        return ["afplay", "-v", "0.3"] + ([] if name == "heard" else ["-t", "0.5"]) + \
               ["/System/Library/Sounds/%s.aiff" % mac_sound]
    path = os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "Media", WIN_SOUNDS[name])
    return [sys.executable, "-I", "-c",
            "import sys, winsound; winsound.PlaySound(sys.argv[1], winsound.SND_FILENAME | winsound.SND_NODEFAULT)", path]


def screen_reader_on():
    """VoiceOver on a Mac. On Windows, False for now: Narrator does not yet say Wilco's answers itself (the pill's
    announcements are a TODO), so `vd say` speaks them."""
    if not WINDOWS:
        return subprocess.run(["pgrep", "-xq", "VoiceOver"], timeout=5).returncode == 0
    return False


def replace(tmp, dst):
    """os.replace; on Windows it fails while another program has the file open, so it tries again for 200 ms."""
    for i in range(10):
        try:
            os.replace(tmp, dst)
            return
        except PermissionError:
            if not WINDOWS or i == 9:
                raise
            time.sleep(0.02)
