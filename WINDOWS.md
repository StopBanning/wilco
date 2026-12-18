# Wilco for Windows

**Status (18 Dec 2026): written and type-checked on a Mac, never run on Windows.** Every part exists, but none has
run on a PC yet. Expect a first round of fixes on the first PC test. The Mac version does not depend on any of it.

## What there is

| Mac | Windows | Where |
|---|---|---|
| `ears` (Swift, Core Audio) | `ears.exe` (WASAPI): the same JSON lines, stdin commands, `--feed`, `--pace`, `--status` and cut rules | `windows/src/cutter.rs`, `ears.rs`, `win/mic.rs` |
| `vd` (Swift, Accessibility) | `vd.exe` (UI Automation): `look` / `do` / `use_app` over MCP, `apps`, `look`, `do`, `show`, `overlay` | `windows/src/session.rs`, `gates.rs`, `mcp.rs`, `win/uia.rs`, `win/vd_main.rs` |
| the pill (`vd overlay`) | a small window at the top of the screen, in front, that never takes the keyboard: state, steps, answer, **Stop**, and **Yes / No** when it asks. They are real buttons, so Narrator and Tab reach them | `win/overlay.rs` |
| `say` | `vd say [-v Voice] [-r words-per-minute] [--list] -- text` (SAPI, Windows' own voices) | `win/vd_main.rs` |
| `larynx serve` | `stt.ps1`: the same JSON lines, using Windows' own recognizer (System.Speech). Larynx for Windows has no `serve` yet (its W10). Set `VD_LARYNX` to a Larynx that has it, and hear.py uses that instead | `stt.ps1` |
| menu-bar app | `Wilco.exe` in the notification area (by the clock): the same menu, settings as submenus of choices, Open at login, Check setup, the log | `win/tray.rs` |
| `talk.sh`, `listen.sh` | `talk.ps1`, `listen.ps1` | |
| `hear.py` | the same file. What differs on Windows is in `plat.py`; on a Mac it gives the old commands and paths | `plat.py` |

### Safety gates (all kept)

Each gate has the same rule as on the Mac. The portable ones are covered by tests that run on any machine
(`cargo test`, 36 tests):

- **Only the apps the person allows.** A window shared by its process is never swapped for another window with the
  same name.
- **With `--any`, some apps are never used.** These are terminals (PowerShell, cmd, Windows Terminal, conhost,
  mintty, Git Bash, WSL and more) and password managers (1Password, Bitwarden, KeePass, LastPass, Dashlane, Keeper,
  Enpass, Credential Manager). Wilco's own programs are on the list too. Each is matched three ways: by the program
  file, by the window class (console windows) and by the spoken name. A window title never decides it, because a web
  page can set its title.
- **Spend, send and delete wait for a yes.** The question goes through the same confirm files that hear.py answers
  (`vd-confirm-<id>`, `vd-answer-<id>`, `vd-stop-<id>`), in `VD_RUNDIR`. talk.ps1 sets `VD_RUNDIR`, so the screen
  tool and hear.py look in the same folder.
- **Password fields are never touched.** UI Automation's IsPassword marks a password field. Its value is never read,
  set or typed into.
- **Return or Enter in a text box asks first,** unless the box is a search or address box. Windows fails closed: if
  the focused element cannot be read, it asks.
- **Focus that cannot be read counts against it.** Return asks first, and typing key by key is refused.
- **Keys and raw clicks go only to the shared app.** On Windows a key goes to whatever window is in front, so Wilco
  brings the app to the front first. If the app will not come to the front, the step is refused.
- **Only the Mac's key list is offered.** Keys keep their Mac names: cmd+t is Ctrl+T, and cmd+[ / cmd+] are Alt+Left
  / Alt+Right. The Windows names (ctrl+t, alt+left) are accepted for the same keys and no others.

## What was checked on the Mac

- **`cargo test`:** 36 tests of the cut rules, WAV files, gates, confirm files, MCP and the session (with a fake
  screen) all pass.
- **ears:** `ears.exe --feed` (built for the Mac) and the Swift `ears --feed` give the same events, fields and piece
  lengths on two recordings, with and without `--early`. The pieces of one recording are identical byte for byte.
- **Type-check for Windows:** everything, including all the Windows code, type-checks for `x86_64-pc-windows-msvc`
  (`cargo +nightly check -Zbuild-std`). A planted error was caught, which shows the Windows code really is checked.
  Nothing was linked or run.
- **hear.py on the Mac:** the `--feed --dry` run on the same recording logs the same events before and after the
  change, apart from timestamps.
- **plat.py:** with the Windows branches forced on, it builds the expected commands.
- **The PowerShell scripts:** never run. This Mac has no PowerShell.

## Not tested, most likely to need fixes first

1. **The tray's Pause / Listen again.** The tray writes a line to talk.ps1's input. hear.py only sees it if
   PowerShell passes its input on to `py`. If Pause does nothing, have the tray start `py hear.py` itself.
2. **stt.ps1 needs a desktop speech recognizer.** Windows 11 24H2 retired Windows Speech Recognition, and its
   recognizer may be gone. In that case `Wilco.exe --check` says `speech to text: missing`. The lasting fix is
   `larynx serve` for Windows (Larynx's W10).
3. **System.Speech dictation is much less accurate than Larynx,** and the wake word and "stop" depend on it. stt.ps1
   adds a full stop at the end, because hear.py's "does this sound finished?" rule needs one.
4. **The UI Automation walk in big Chrome or Edge pages:** speed and the order of elements. On first contact Chromium
   gets up to 2 s to build its tree.
5. **Getting the app in front for keys.** Windows sometimes refuses to bring a window to the front. When it does, the
   step is refused rather than sent to the wrong window, so this is safe but may need tuning.
6. **Press on Win32 buttons that open a dialog.** The call does not return until the dialog closes, so after 3 s
   (0.35 s for menus) the press counts as made. Check that this feels right.
7. **Claude Code on Windows:** running hook commands (`"C:/…/vd.exe" show --id … --hook`), `--system-prompt-file`,
   and the empty `--tools ""` from PowerShell 5.1.
8. **Windows Calculator:** its buttons are named in words ("One", "Multiply by"). instant.py presses those names on
   Windows, but this has not been tried. If they do not match, the sum goes to the agent and is still answered.
9. **Pictures:** PrintWindow's full-content mode. Some apps that draw with the GPU may come out black.
10. **Sounds:** Windows' own wav files play at full volume. On the Mac they play at 0.3, cut to 0.5 s.

## Not done yet (TODO)

- **In the pill:** the pointer that shows where Wilco presses, the glow around the screen's edge (`VD_GLOW`), the
  level meter and `VD_MARK`.
- **Narrator** does not yet say the answers itself (VoiceOver does on the Mac). For now `vd say` speaks them, which
  can talk over Narrator.
- `vd fixture`, the Mac's test window, has no Windows version.
- The JPEG quality setting (`VD_JPEG_Q`) is not used yet.
- There is no installer. For now the exes and scripts sit in one folder; the step after is a zip or MSIX.
- `larynx serve` for Windows, in the Larynx repo. Once it exists, stt.ps1 is only a fallback.

## How to try it on a PC (exact steps)

The `windows` branch is only on the Mac mini so far, in `~/work/locust-wt/wilco-windows`. To get it onto the PC,
push the branch (Colin's call) or copy the folder.

**1. Install, once.**
- **Rust:** the rustup installer from <https://rustup.rs>, with the MSVC toolchain. If asked, also install Visual
  Studio Build Tools with "Desktop development with C++".
- **Python 3:** from python.org, with "py launcher" ticked.
- **Claude Code:** run `irm https://claude.ai/install.ps1 | iex` in PowerShell, then run `claude` once to sign in.
- **Speech:** in Settings > Time & language > Speech, install your language's speech pack.

**2. Build** (in Windows PowerShell, from the repo folder):

```
powershell -NoProfile -ExecutionPolicy Bypass -File windows\build.ps1
cargo test --manifest-path windows\Cargo.toml
```

This puts `ears.exe`, `vd.exe` and `Wilco.exe` next to `hear.py`. All 36 tests should pass on Windows too.

**3. Check each part on its own.** The safe ones come first, and none of them opens the microphone.

```
.\Wilco.exe --check | Out-Host           # what is missing, in words (Out-Host makes PowerShell wait for it)
.\ears.exe --status                      # "authorized <microphone>" (it opens the device and closes it at once)
.\ears.exe --feed C:\path\talk.wav --out $env:TEMP\ears-test
.\vd.exe apps
```

`ears.exe --feed` should print the same JSON lines as on the Mac. To make a test recording on a Mac:
`say -o talk.wav --data-format=LEI16@16000 "Open a new tab."`

Open Notepad, then (backslash-quotes as written: this is Windows PowerShell 5.1):

```
.\vd.exe look --app Notepad --out $env:TEMP\np.jpg
.\vd.exe do --app Notepad --steps '[{\"type\":\"Text editor\",\"text\":\"hello\"}]'
.\vd.exe do --any --to "Windows Terminal" --steps '[{\"key\":\"return\"}]'
```

- The first lists Notepad's elements and writes a picture of only its window. Open the picture to check it.
- The second types into Notepad. Use the editor's label as `look` shows it.
- The third must say `Refused: Wilco never uses …`.

The pill, and the confirm protocol:

```
Start-Process .\vd.exe 'overlay --id t1'
.\vd.exe show --id t1 --state busy --status "Testing the pill"
$env:VD_OVERLAY = 't1'; .\vd.exe do --app Notepad --steps '[{\"key\":\"return\"}]'
.\vd.exe show --id t1 --quit
```

- The pill appears at the top of the screen and shows "Testing the pill".
- The `do` must ask "Press Return in …? It may send it" in the pill. Click No: nothing is pressed.

Speech, both ways:

```
.\vd.exe say --list
.\vd.exe say -r 180 -- "Hello, this is Wilco."
powershell -NoProfile -ExecutionPolicy Bypass -File stt.ps1
```

stt.ps1 should print `{"event":"ready",...}`. Then type
`{"cmd":"transcribe","path":"C:\\path\\talk.wav","id":1}` and press Enter. One line with the words comes back.
Ctrl-C ends it.

**4. hear.py with a recording,** not the microphone and without the agent:

```
$env:VD_HOME = "$env:TEMP\wilco-test"
py -3 -I -X utf8 hear.py --mcp-config none --settings none --prompt x --dry --feed C:\path\talk.wav --log $env:TEMP\hear.jsonl
```

`hear.jsonl` should have `sent` events with the words, as on the Mac.

**5. The whole thing, with a person at the PC.** This opens the live microphone, so never leave it running
unattended.
- Run `.\Wilco.exe`. Its tick-w appears by the clock.
- Choose Apps Wilco may use > Notepad (or keep Any app), then Start listening.
- Say "Hey Wilco, type hello in Notepad."
- Stop Wilco ends everything. Wilco.exe puts everything it starts in one job object, so quitting it ends all of it.
- The log is in `%APPDATA%\Wilco\wilco.log` (menu: Show what it heard).

Typing instead of talking: `powershell -ExecutionPolicy Bypass -File talk.ps1 Notepad`

## Layout

All in the `windows` folder:

- `Cargo.toml`: the crate (`windows` 0.62, `serde_json`, `regex`). Its three programs are `ears`, `vd` and `wilco`.
- `src/`:
  - `cutter.rs`, `ears.rs`, `wav.rs`: ears without the microphone (portable, tested).
  - `gates.rs`, `signals.rs`, `session.rs`, `mcp.rs`, `words.rs`, `notify.rs`: vd without the screen (portable,
    tested with a fake screen).
  - `win/`: the Windows-only code. `mic.rs` is WASAPI, `uia.rs` is UI Automation, `apps.rs` finds windows and sends
    keys, `picture.rs` takes the picture, `overlay.rs` is the pill, `vd_main.rs` is vd's commands and `vd say`,
    and `tray.rs` is Wilco.exe.
- `build.ps1`: builds the programs and puts them next to `hear.py`.

On a Mac, run the portable tests with `cargo test` in `windows/`, using a target folder outside the repo, for example
`CARGO_TARGET_DIR=~/work/scratch/wilco-win-target`. To type-check the Windows code, add
`cargo +nightly check -Zbuild-std --target x86_64-pc-windows-msvc` (this needs the nightly toolchain's rust-src).
