# Wilco for Windows

**Status (23 Dec 2026): a preview. Nobody at Wilco has a PC.** The first person to open it on one (Windows 11) found
three things, fixed since. On every change, GitHub's Windows machine (Windows Server 2025 with a desktop) runs the whole
program: the tray app, the pill, the safety gates, a spoken "yes" and "stop" (see "What was checked on Windows" below).
Two parts are stand-ins there: the microphone and Claude. Nobody has told us yet how talking to it goes on a real PC, so
expect more to fix. The Mac version does not depend on any of it.

## What there is

| Mac | Windows | Where |
|---|---|---|
| `ears` (Swift, Core Audio) | `ears.exe` (WASAPI): the same JSON lines, stdin commands, `--feed`, `--pace`, `--status` and cut rules, except the Mac's voice filter (no `voice`, `aside` or `leads` in its lines) | `windows/src/cutter.rs`, `ears.rs`, `win/mic.rs` |
| `vd` (Swift, Accessibility) | `vd.exe` (UI Automation): `look` / `do` / `use_app` over MCP, `apps`, `look`, `do`, `show`, `overlay` | `windows/src/session.rs`, `gates.rs`, `mcp.rs`, `win/uia.rs`, `win/vd_main.rs` |
| the pill (`vd overlay`) | a small window at the top of the screen, in front, that never takes the keyboard: state, steps, answer, **Stop** while there is something to stop, and **Yes / No** when it asks. They are real buttons, so Narrator and Tab reach them | `pill.rs`, `win/overlay.rs` |
| the stop key (`vd stopkey`) | the same: Esc, or the one from the settings, and only while there is something to stop. Windows tells Wilco about no other key (RegisterHotKey). Wilco's own keys go through SendInput here and would set it off, so it lets go of that key for a moment before it presses it itself | `stopkey.rs`, `win/stopkey.rs` |
| `say` | `vd say [-v Voice] [-r words-per-minute] [--list] -- text` (SAPI, Windows' own voices) | `win/vd_main.rs` |
| `larynx serve` | `stt.ps1`: the same JSON lines, using Windows' own recognizer (System.Speech). Larynx for Windows has no `serve` yet (its W10). Set `VD_LARYNX` to a Larynx that has it, and hear.py uses that instead | `stt.ps1` |
| menu-bar app | `Wilco.exe` in the notification area (by the clock): the same menu, settings as submenus of choices, Open at login, Start listening when Wilco opens, Check setup, the log | `win/tray.rs` |
| `talk.sh`, `listen.sh` | `talk.ps1`, `listen.ps1` | |
| `hear.py` | the same file. What differs on Windows is in `plat.py`; on a Mac it gives the old commands and paths | `plat.py` |
| `commands.py` | the same file: a person's own commands, made by voice ("New command."). Windows' recognizer hears a short phrase right only when it stands whole in its word list, and `stt.ps1` doesn't have the words of these commands yet; the tray app has no list of them either | `commands.py` |

### Safety gates (all kept)

Each gate has the same rule as on the Mac. The portable ones are covered by tests that run on any machine
(`cargo test`, run on the Mac and on Windows):

- **Only the apps the person allows.** A window shared by its process is never swapped for another window with the
  same name.
- **With `--any`, some apps are never used.** These are terminals (PowerShell, cmd, Windows Terminal, conhost,
  mintty, Git Bash, WSL and more) and password managers (1Password, Bitwarden, KeePass, LastPass, Dashlane, Keeper,
  Enpass, Credential Manager). Wilco's own programs are on the list too. Each is matched three ways: by the program
  file, by the window class (console windows) and by the spoken name. A window title never decides it, because a web
  page can set its title.
- **Spend, send and delete wait for a yes,** and so does a box asking whether a person is there ("I am human",
  "I'm not a robot": vd.swift 14d343b). A question skipped for a new request ("moved") is not done, and the agent is
  told the person did not say no. The question goes through the same confirm files that hear.py answers
  (`vd-confirm-<id>`, `vd-answer-<id>`, `vd-stop-<id>`), in `VD_RUNDIR`. talk.ps1 sets `VD_RUNDIR`, so the screen
  tool and hear.py look in the same folder.
- **Password fields are never touched.** UI Automation's IsPassword marks a password field. Its value is never read,
  set or typed into.
- **Return or Enter in a text box asks first,** unless the box is a search or address box. Windows fails closed: if
  the focused element cannot be read, it asks. Inside a web page the question is the Mac's (0.1.5): "Press Return in
  “Name” to submit the form".
- **Text typed right after a shortcut that opens a box waits for it** (0.1.5): after ctrl+f, ctrl+l, ctrl+k and the
  like, until the app's focused element has changed (UI Automation's runtime id), at most 600 ms.
- **Focus that cannot be read counts against it.** Return asks first, and typing key by key is refused.
- **Keys and raw clicks go only to the shared app.** On Windows a key goes to whatever window is in front, so Wilco
  brings the app to the front first. If the app will not come to the front, the step is refused.
- **Any key, but closing, sending and deleting shortcuts ask first** (vd.swift 07ab7be). The risky list is the
  Windows one: Alt+F4, Ctrl+W, Ctrl+Shift+W, Ctrl+F4, Ctrl+Q, Ctrl+Enter, Alt+S (Outlook's send), Ctrl+D (Outlook's
  delete), Shift+Del, Ctrl+Shift+Del and Alt+Space (the window menu, with Close). Plain Delete asks unless a text box
  has the focus, because in File Explorer it deletes the selected file. The Mac's key words still work: cmd is Ctrl,
  option is Alt, and Mac-only shortcuts become their Windows twins (cmd+[ is Alt+Left, option+left is Ctrl+Left,
  cmd+q is Alt+F4, ctrl+cmd+f is F11).
- **Never pressed:** the Windows key (Win+R is the Run box, Win+X reaches the admin terminal), Ctrl+Shift+Esc (Task
  Manager can run any program), Ctrl+Esc (the Start menu) and Ctrl+Alt+Del.
- **Menu commands that quit, close or exit ask,** as well as those that spend, send or delete. File > Exit is how a
  Windows app quits.
- **A real mouse event (right-click, double-click, drag) goes only onto the app's own window, in front.** A drag
  checks both ends; a password field is never the spot; a double-click or drop on a risky label asks.
- **`text` types only where this app's keyboard focus is,** never into a password field or a field that cannot be
  read, and never with a line break (Return keeps its own gate).
- **`open` opens only websites (http and https), files and folders that are not programs, and apps by name.**
  Programs, scripts and shortcuts (.exe, .bat, .ps1, .lnk, .url and others) are refused as files, and so are
  network paths and other links (ms-settings:, shell:, file:). An app goes through use_app, so the never-list holds.

## What was checked on Windows (GitHub's windows-latest runner)

`.github/workflows/windows.yml`, on every push to `main` and on pull requests that touch the Windows parts. It
builds `windows/` (release), runs `cargo test`, parses every `.ps1` in PowerShell 7 and Windows PowerShell 5.1,
compiles the Python parts, and runs four scripts on the runner's desktop.

`windows/ci/smoke.ps1`, the hands, with no person to answer:

- With `--any`, Command Prompt and PowerShell are refused.
- Notepad: `vd look` reads it; `vd do` types a line where the keyboard is; the line is read back through `vd look`,
  Notepad's own title (the `*`) and the clipboard. Text after ctrl+f waits for the Find box (about 35 ms).
- Edge, a local order form (`windows/ci/form.html`): Return is refused at every stop of the form (text, email, the
  date box, the number box, the many-line note, the list, the checkbox, a radio button and Place order) and the page
  shows it was never submitted; Return in the page's search box goes through; text after ctrl+f waits for Edge's Find
  bar. A control proves Enter sent from outside vd does submit the form.

`windows/ci/app.ps1`, the tray app and the pill:

- The pill's dot and its Stop button in six states, read from the screen: green while it listens, grey without a Stop
  button while paused or asleep, blue while it works, orange without a microphone.
- One Wilco at a time: a second one ends, and the first shows itself. Quit and opened again in the same moment, or after
  a crash, it opens.
- Python: the launcher for everybody or for one person, a python.exe on the PATH, and Windows' own python.exe, which
  only leads to the Store and is not taken for one.

`windows/ci/stopkey.ps1`, the stop key, with a window that counts the keys it gets:

- With nothing to stop, Esc is the app's and Wilco is not told. With something to stop, Wilco is told and the app does not
  get it. An Esc that Wilco presses itself reaches the app and stops nothing.
- Held down, what it repeats does not reach the app; one that never comes up is given back after three seconds.
- When another program has the key, it says so once, and takes it when it is free.

`windows/ci/whole.ps1`, the download itself, from `Wilco.exe` to a key pressed in Notepad. The microphone and Claude are
stand-ins (`stand-ins.py`).

- It opens and listens by itself; "Press return for me" asks first; a spoken "Yes." presses; a spoken "Stop." ends a long
  job, and so does Esc, but not an Esc that Wilco presses itself; Wilco closes, and everything it started ends with it.
- That runs three times: with an ordinary Python; with one that is an app package, as the Microsoft Store's is; and with
  real speech, where Windows' own voice speaks, `ears.exe` cuts it and Windows' own recognizer turns it into words. The
  first time (22 Dec) this found that every word was lost: at the end of each piece the recognizer answers with an error,
  and stt.ps1 threw away what it had understood until then.
- Pause and Listen again, and typing instead of talking.

The transcripts, vd's log and screenshots are kept as the run's `windows-smoke-evidence` artifact. The first run found
a real gap: Edge calls the parts of a date box and a number box spin buttons, not text boxes, so Return there went
through and submitted the form. Inside a web page, spin buttons, checkboxes, radio buttons and anything editable now
ask too.

A runner is not a PC: it has no microphone, and nobody is watching. None of the "Not tested" list below is covered,
apart from what is named here.

## What was checked on the Mac

- **`cargo test`:** the cut rules, WAV files, gates, confirm files, MCP, the session (with a fake screen), the pill's
  rules, which Python, and one Wilco at a time.
- **ears:** `ears.exe --feed` (built for the Mac) and the Swift `ears --feed` give the same events, fields and piece
  lengths on two recordings, with and without `--early`. The pieces of one recording are identical byte for byte.
- **Type-check for Windows:** everything, including all the Windows code, type-checks for `x86_64-pc-windows-msvc`
  (`cargo +nightly check -Zbuild-std`). A planted error was caught, which shows the Windows code really is checked.
  Nothing was linked or run.
- **hear.py on the Mac:** the `--feed --dry` run on the same recording logs the same events before and after the
  change, apart from timestamps.
- **plat.py:** with the Windows branches forced on, it builds the expected commands.
- **The PowerShell scripts:** never run here. This Mac has no PowerShell.

## The full-use steps (vd.swift 07ab7be), on Windows

| Step | How on Windows |
|---|---|
| `menu` | An open right-click or popup menu first (UI Automation). Then a classic menu bar, read through its HMENU without opening it, and chosen by posting its command to the window. Every command gets its menu's "opening" message first (apps work out which commands are on only then) and is chosen only if it is on; nothing is chosen while a dialog is open over the window. Then a menu bar the app draws itself (XAML, as in the new Notepad), opened one menu at a time. Chrome, Edge and Office have no menu bar: the agent presses their menu button and then uses `menu` on the open menu |
| `window` | Left and right halves and center of the display's work area, by SetWindowPos (the invisible border allowed for); fill is maximize; next display keeps a maximized window maximized; full screen is F11 through the key gate, only in browsers, File Explorer and VLC (elsewhere F11 does other things), and only when the window is not already that way; minimize |
| `right_click`, `double_click`, `drag` | SendInput, after the app is brought to the front and the spot is checked to be its own window |
| `text` | Unicode key presses where the keyboard is; never a line break, tab or other control key (the same for `type` when it falls back to keys) |
| `open` | A website in a new tab of the browser in use (Ctrl+T, the address, Return), else ShellExecute; files and folders by ShellExecute; apps by name |
| `volume` | The default output's own volume control (IAudioEndpointVolume): up and down by 12, mute, unmute, a level |

## Not tested, most likely to need fixes first

1. **stt.ps1 needs a desktop speech recognizer.** Windows 11 24H2 retired Windows Speech Recognition, and its
   recognizer may be gone. In that case `Wilco.exe --check` says `speech to text: missing`. The lasting fix is
   `larynx serve` for Windows (Larynx's W10).
2. **System.Speech dictation is much less accurate than Larynx.** Its dictionary doesn't know "Wilco", so stt.ps1 also
   teaches it the few phrases that Wilco itself acts on: its name, "stop", "cancel", "no", "wake up". With Windows' own
   voices most short commands then come out right, against less than half without (22 Dec; `whole.ps1` lists them at
   every run). A person, a real microphone and a noisy room have not been tried. stt.ps1 adds a full stop at the end, because
   hear.py's "does this sound finished?" rule needs one.
3. **The UI Automation walk in big Chrome or Edge pages:** speed and the order of elements. On first contact Chromium
   gets up to 2 s to build its tree.
4. **Getting the app in front for keys.** Windows sometimes refuses to bring a window to the front. When it does, the
   step is refused rather than sent to the wrong window, so this is safe but may need tuning.
5. **Press on Win32 buttons that open a dialog.** The call does not return until the dialog closes, so after 3 s
   (0.35 s for menus) the press counts as made. Check that this feels right.
6. **Claude Code on Windows:** what it does with its command line, which is checked (`--system-prompt-file`, the empty
   `--tools ""`), and running hook commands (`"C:/…/vd.exe" show --id … --hook`).
7. **Windows Calculator:** its buttons are named in words ("One", "Multiply by"). instant.py presses those names on
   Windows, but this has not been tried. If they do not match, the sum goes to the agent and is still answered.
8. **Pictures:** PrintWindow's full-content mode. Some apps that draw with the GPU may come out black.
9. **Sounds:** Windows' own wav files play at full volume. On the Mac they play at 0.3, cut to 0.5 s.
10. **The full-use steps (all untested on a PC):**
    - Finding open menus: right-click menus and Chrome's menus as their own windows.
    - An app-drawn menu bar opening and shutting by UI Automation.
    - WM_INITMENUPOPUP sent to an app whose menu is not on screen.
    - Moving windows onto a display with another scale.
    - F11 detection of full screen.
    - Punctuation keys on non-US keyboards: they are the US keys' codes.

## Not done yet (TODO)

- **Known gaps in the gates:**
  - A double-click (or press) on a program in File Explorer runs it. `open` refuses programs, but Explorer hides
    extensions, so a label cannot tell.
  - A Start-menu shortcut to a terminal whose name is not on the never-list ("Developer Command Prompt", "Anaconda
    Prompt", "Git CMD") opens before the identity check refuses its window. Fix: resolve the `.lnk` target and check
    it against the never-list before opening. This was there before the full-use steps.
  - The keyboard route to File > Exit (Alt+F, then X) does not ask, as `menu` would.
- **Merging `first-version`:** hear.py conflicts (d79ca55 changed its speech-to-text start, where plat.py's
  `stt_cmd` goes). prompt.txt is not changed here; talk.ps1 rewrites the Mac words of both its versions.

- **In the pill:** the pointer that shows where Wilco presses, the glow around the screen's edge (`VD_GLOW`), the
  level meter and `VD_MARK`.
- **Narrator** does not yet say the answers itself (VoiceOver does on the Mac). For now `vd say` speaks them, which
  can talk over Narrator.
- `vd fixture`, the Mac's test window, has no Windows version.
- The JPEG quality setting (`VD_JPEG_Q`) is not used yet.
- There is no installer yet: the download is a folder of exes and scripts (see below). The step after is MSIX.
- `larynx serve` for Windows, in the Larynx repo. Once it exists, stt.ps1 is only a fallback.

## How to try it on a PC (exact steps)

**1. Install, once.**
- **Python 3.9 or newer:** from python.org, or the one you have. Wilco takes the `py` launcher if there is one, else
  `python.exe`.
- **Claude Code:** run `irm https://claude.ai/install.ps1 | iex` in PowerShell, then run `claude` once to sign in.
- **Speech:** in Settings > Time & language > Speech, install your language's speech pack. Windows 11 24H2 may no
  longer have the recognizer this uses; `Wilco.exe --check` says so. Then use Larynx (see "Not done yet").

**2. Get Wilco: the ready-built download (no Rust needed).**
Download **[Wilco-windows-preview.zip](https://github.com/StopBanning/wilco/releases/download/windows-preview/Wilco-windows-preview.zip)**
from the [preview release](https://github.com/StopBanning/wilco/releases/tag/windows-preview) (no sign-in needed).
Unzip it into a folder of your own, such as Documents\Wilco (not Program Files: started from PowerShell, Wilco keeps its
`run` folder next to itself). Then:
- `Wilco.exe` is not signed yet, so the first time Windows says **"Windows protected your PC"**. Choose **More info**,
  then **Run anyway**. You only do this once. (This is the Windows twin of the Mac's "Open Anyway".)
- If PowerShell refuses the scripts as downloaded from the internet, run this once in that folder:
  `Get-ChildItem -Recurse | Unblock-File`.
- `VERSION.txt` says which commit it was built from.
- Want something newer than the preview? GitHub's Windows runner builds and checks Wilco on every change to the Windows
  parts and keeps each result for 30 days: open the newest green run of the
  [Windows workflow](https://github.com/StopBanning/wilco/actions/workflows/windows.yml?query=branch%3Amain+is%3Asuccess),
  scroll to **Artifacts** and download **Wilco-windows-…** (that one needs you to be signed in to GitHub).

**Or build it yourself** (needs Rust: the rustup installer from <https://rustup.rs>, with the MSVC toolchain, and
Visual Studio Build Tools with "Desktop development with C++"). Get the code with
`git clone https://github.com/StopBanning/wilco`, then in Windows PowerShell, from the repo folder:

```
powershell -NoProfile -ExecutionPolicy Bypass -File windows\build.ps1
cargo test --manifest-path windows\Cargo.toml
```

This puts `ears.exe`, `vd.exe` and `Wilco.exe` next to `hear.py`. All the tests should pass.

**3. Check each part on its own,** in the Wilco folder. The safe ones come first, and none of them opens the
microphone.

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

The full-use steps, in Notepad (classic or new) with a second display if there is one:

```
.\vd.exe do --app Notepad --steps '[{\"menu\":\"Format > Word Wrap\"},{\"window\":\"left\"},{\"window\":\"next display\"},{\"volume\":\"down\"}]'
.\vd.exe do --app Notepad --steps '[{\"right_click\":[300,300]},{\"key\":\"escape\"},{\"key\":\"win+r\"},{\"open\":\"C:\\Windows\\System32\\cmd.exe\"}]'
```

- The first turns word wrap on or off by its menu, snaps the window left, moves it to the other display and turns
  the sound down.
- The second lists the right-click menu, closes it, then must stop at `Refused: Wilco never presses the Windows key`.
  Run the open step alone too: it must say `Refused: opening "cmd.exe" would run a program`.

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
- Menu, Show what it heard: the last 200 lines with their words (`%APPDATA%\Wilco\run\what-it-heard.log`). They are
  deleted when Wilco quits. What stays are `%APPDATA%\Wilco\wilco.log`, which only counts words, and the timing of each
  request in the folder `run` beside it.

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
