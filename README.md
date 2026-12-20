<p align="center"><picture>
<source media="(prefers-color-scheme: dark)" srcset="brand/logo-dark.svg">
<img src="brand/logo.svg" alt="Wilco" height="84">
</picture></p>

<p align="center"><b>Use your Mac by voice.</b><br>Say what you want done, and Wilco clicks, types and scrolls for you.</p>

<p align="center">
<a href="https://github.com/StopBanning/wilco/releases/latest"><img src="https://img.shields.io/github/v/release/StopBanning/wilco?label=download&color=2ea043" alt="Latest release"></a>
<img src="https://img.shields.io/badge/macOS-15%2B-blue" alt="macOS 15 or later">
<a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-lightgrey" alt="MIT licence"></a>
</p>

<p align="center">
<a href="#install">Install</a> ·
<a href="#what-it-can-do">What it can do</a> ·
<a href="#safety">Safety</a> ·
<a href="#privacy">Privacy</a> ·
<a href="#settings">Settings</a> ·
<a href="#how-it-works">How it works</a>
</p>

<p align="center"><img src="docs/images/demo.gif" alt="Spoken: &quot;Show me the Golden Gate Bridge on Google Maps, in satellite view&quot;: Google Maps opens on the bridge. &quot;Now give me walking directions there from Union Square&quot;: the walking route appears, 1 hour 54 minutes. &quot;Go to my pizza order, and place it&quot;: Wilco opens the order and asks &quot;Press Place order, $27.49? Say yes or no.&quot; After &quot;Yes&quot; the page says Order placed." width="760"><br>
<sub>One real run, start to finish, on real websites and a practice order page (nothing is really ordered). The waits while Wilco works are sped up and marked.
<a href="https://github.com/StopBanning/wilco/releases/download/v0.1.3/wilco-demo.mp4">Watch the whole minute with sound</a> (MP4), with the NASA launch it finds and plays. Voice: elevenlabs.io.</sub></p>

Wilco is made for people who can't use a mouse or keyboard, or can't use them for long. You talk; it looks at the app
the way a screen reader does, and presses, types, scrolls and uses menus for you, the way a person at the keyboard
would. Anyone else is welcome too.

It is free and open source (MIT). It runs on your Mac and needs no account with us. **For anyone with a disability,
Wilco is free, all of it, always.** The one cost is the AI plan it uses (a Claude plan or an API key), which is
between you and that company.

**Help us test it.** If you have a disability and use a computer by voice, or would like to, we'd love to hear how
Wilco works for you: what it got right, what it got wrong, what it should do. [Tell us how it went](https://github.com/StopBanning/wilco/issues/new/choose)
or reply where you found it.

## What it can do

> "Open a new tab and search Wikipedia for red pandas."<br>
> "What's 23 times 17?"<br>
> "Move this tab to a new window and put it on my other screen."<br>
> "Make it full screen."<br>
> "Scroll down and click Place order." *(it asks before anything is bought)*

- **Any app**, opened by name when you ask, except terminals and password managers. Or limit it to the apps you choose.
- **Everything a keyboard and mouse can do:** buttons, typing, menu commands, right-click menus, keyboard shortcuts,
  double-click, drag, scrolling, opening websites, files and folders, volume.
- **Windows:** left or right half, fill the screen, full screen, minimize, or move to another display.
- **Hands-free:** it waits through pauses ("open Wikipedia and search for... red pandas" arrives as one request), falls
  asleep when the talk in the room isn't for it, and wakes when you say its name. Enter, or any switch that sends
  Enter, also wakes it.
- **Simple things at once:** sums, new tabs, searches and scrolling run on your Mac in under a second, with no model.

A small pill at the top of the screen shows what Wilco heard, what it is doing, and its answer, which is also read
aloud.

<table>
<tr>
<td align="center" width="50%"><img src="docs/images/pill-hearing.png" alt="Pill: Listening" width="232"><br><sub><b>Listening</b></sub></td>
<td align="center" width="50%"><img src="docs/images/pill-busy.png" alt="Pill: working, with its steps listed" width="340"><br><sub><b>Working</b>, step by step</sub></td>
</tr>
<tr>
<td align="center"><img src="docs/images/pill-needs.png" alt="Pill: Waiting for your OK" width="277"><br><sub><b>Waiting for your yes</b></sub></td>
<td align="center"><img src="docs/images/pill-asleep.png" alt="Pill: Asleep, say Wilco, wake up" width="286"><br><sub><b>Asleep</b>, until you say its name</sub></td>
</tr>
</table>

## Install

**You need** a Mac with macOS 26 or later (or macOS 15 on Apple silicon, with
[Larynx](https://github.com/StopBanning/larynx) for the speech) and a Claude plan that includes Claude Code (Pro or
higher).

> [!TIP]
> **Setting it up for someone, or comfortable with Terminal?** This one line downloads Wilco, puts it in Applications
> and opens it, without the macOS warning in step 3. It only does what [install.sh](install.sh) shows.
>
> ```bash
> curl -fsSL https://raw.githubusercontent.com/StopBanning/wilco/main/install.sh | bash
> ```
>
> Then carry on from step 4.

1. Download **Wilco.zip** from the [latest release](https://github.com/StopBanning/wilco/releases/latest) and open it.
2. Drag **Wilco** into your Applications folder, then open it.
3. Wilco isn't signed by Apple yet, so the first time macOS shows **"Wilco.app" Not Opened** ("Apple could not verify
   ... is free of malware"). That is expected: press **Done** (not Move to Trash). Then open **System Settings >
   Privacy & Security**, scroll down to Security, choose **Open Anyway** next to Wilco, and confirm. You only do this
   once. If you would rather build it yourself, see [From the source](#from-the-source).
4. The setup window lists everything Wilco needs. Press **Set up everything**: each step opens by itself as soon as
   the one before is done, is read aloud, and turns green. For each permission macOS shows its own box: choose
   **Open System Settings** and turn on the switch next to Wilco (for Screen Recording, then choose **Quit & Reopen**;
   setup carries on by itself). When they are all green, Wilco starts.

   Can't use a mouse or trackpad yet? These few switches are the only clicks. Someone can press them for you, or
   Apple's Voice Control can ("Click Open System Settings").

<p align="center"><picture>
<source media="(prefers-color-scheme: dark)" srcset="docs/images/setup-dark.png">
<img src="docs/images/setup-light.png" alt="The Set up Wilco window: Apple's command line tools, Claude Code, sign in to Claude, Microphone, Accessibility and Screen Recording, each turning green when done" width="560">
</picture></p>

Wilco then lives in the menu bar. Its menu starts, pauses and stops listening; **Setup…** brings the setup window back,
for example after a macOS update asks for permissions again. Updating Wilco keeps your permissions: every release is
signed with the same key, so macOS knows it is still Wilco.

## Safety

- **Your yes first.** Anything that buys, sends, deletes, quits or closes waits for you: Wilco asks out loud and on
  screen, and nothing happens until you say "yes" or press Yes. Silence, "no" or "stop" means it isn't done.
- **Never:** terminals (where one misheard word could run a command), password managers, or password fields. It never
  opens a program or script.
- **Stop any time:** say "stop" (or "cancel", "never mind"), or press the stop button on the pill.
- **Only what it sees:** it refuses to press something that changed since it last looked, and a mouse click only lands
  on the app it is working in.

## Privacy

- **Your voice stays on your Mac.** Each piece of sound is turned into text on the Mac (by Larynx, or macOS's own
  recognizer) and deleted at once.
- **Only while awake.** What you say goes to Claude, through your own Claude Code, only while Wilco is awake. Asleep,
  nothing is sent anywhere.
- **No account, no analytics.** There is no Wilco server. A timing log of each request stays on your Mac
  (`VD_NO_LOG=1` turns it off).

## What it costs

Wilco itself costs nothing. The thinking is done by Claude Code on your own Claude plan; Claude Code needs a paid plan
(Pro or higher). One request is usually a few seconds of the model's time, and Wilco sleeps through conversations that
aren't for it, so it doesn't spend your plan on them.

## Settings

**Settings…** in the menu changes which apps Wilco may use, how it asks before acting, the Claude model, its name and
voice, how patiently it listens, and the pill's look.

<p align="center"><picture>
<source media="(prefers-color-scheme: dark)" srcset="docs/images/settings-dark.png">
<img src="docs/images/settings-light.png" alt="Wilco Settings: apps, asking before it buys, sends or deletes, the Claude model, its name and voice" width="520">
</picture></p>

Its name is up to you: call it anything, and it wakes to "Hey" and that name. Names of two or three syllables that
are not everyday words work best. In our tests with 20 voices, "Wilco, wake up" was heard 20 times out of 20.

<details>
<summary><b>Running from the terminal, and every setting</b></summary>

```bash
VD_ANY=1 ./listen.sh                       # hands-free, any app
./listen.sh "Google Chrome" "Calculator"   # only these apps
./talk.sh "Calculator"                     # typing instead of talking
```

Set any of these before the command, for example `VD_THEME=white ./listen.sh "Notes"`.

| Setting | What it does |
|---|---|
| `VD_TEACH=1` | Once: say "Hey" and its name three times, and it learns how it hears *your* voice say it (kept on your Mac). Helps with accents and speech that is hard for speech-to-text. |
| `VD_NAME` | Its name, and so its wake phrase. Heard by how it sounds, so near spellings count. |
| `VD_MODEL` | The Claude model (default `sonnet`, the fastest in our tests; `haiku` also works). |
| `VD_THEME` | The pill's look: `glass` (default), `white` or `black`. |
| `VD_TEXT_SCALE` | Bigger words on the pill, for example `1.5`. |
| `VD_MARK` | The status mark: `top` (default), `badge`, `pill` or `none`. |
| `VD_GLOW=0` | No glow around the screen while it works. |
| `VD_SOUNDS=0` | No sounds. |
| `VD_SLOW_NOTICE` | Seconds of waiting on the AI before Wilco says "Still working on it" (default 20; again, more plainly, at 60). 0 turns it off. |
| `VD_SPEAK=0` | Nothing read aloud. `VD_VOICE` and `VD_RATE` pick the voice and speed. |
| `VD_YES=named` | Say the action to approve it ("yes, delete") instead of a plain "yes". |
| `VD_CONFIRM_S` | How long it waits for your yes (default 25 seconds). |
| `VD_SLEEP_MIN` | Minutes with no request before it falls asleep (default 5). |
| `VD_SLEEP_IGNORED` | Things in a row not meant for it before it falls asleep (default 3). |
| `VD_CLOSE_MIN` | Minutes asleep before the microphone closes (default 20). |
| `VD_WAKE` | Your own wake phrase, as a regular expression. |
| `VD_PAUSE` | Milliseconds of quiet that end what you said (default 800). |
| `VD_PATIENCE` | Seconds it waits for the rest when what you said sounds unfinished (default 2). Raise it if you need longer pauses. |
| `VD_MIN_LEVEL` | How loud a sound must be to count as speech (default 0.004). Raise it if a TV gets picked up; lower it if a soft voice is missed. |
| `VD_SPEECH` | `larynx` or `apple`: which on-device speech-to-text to use (default: Larynx when installed). |
| `VD_LARYNX` | Where Larynx's `larynx` program is, if it isn't in Applications. |

With VoiceOver on, Wilco's words go through VoiceOver instead of its own voice (built, not yet tested with VoiceOver
users).
</details>

## How it works

```
microphone → ears (cuts speech at your pauses) → speech to text, on the Mac → hear.py (wake, sleep, yes/no)
           → Claude Code, whose only tools are vd's look and do → the app you asked about
```

| File | What it is |
|---|---|
| `menubar.swift` | The Wilco app: menu bar, setup window and Settings. |
| `ears.swift` | Listens to the microphone and cuts what you say at your pauses; also macOS's own speech-to-text. |
| `hear.py` | Turns each piece into text, wakes and sleeps, asks for your yes, and sends requests to Claude Code. |
| `wake.py` | Hears its name at the start of what you say, by sound, for any name. |
| `instant.py` | Runs simple requests itself, with no model, in under a second. |
| `vd.swift` | The eyes and hands: a small tool server Claude uses to look at an app and act in it. It also draws the pill. |
| `prompt.txt` | Wilco's instructions to Claude. |
| `talk.sh`, `listen.sh` | Start it from the terminal: typing, or hands-free. |

### From the source

```bash
git clone https://github.com/StopBanning/wilco.git && cd wilco
./build.sh       # the helpers
./make-app.sh    # dist/Wilco.app and dist/Wilco.zip
```

### Trying Codex from the terminal

Claude remains the default. After building, with Codex CLI 0.179.0 signed in to ChatGPT, try
`VD_ENGINE=codex ./listen.sh Calculator`. Press Enter to listen. The prototype uses a warm
`gpt-6.2-sol` thread at low effort on the standard tier. Set `VD_CODEX_MODEL` to change the model.
The menu bar setup still targets Claude.

Codex replies default to text (`VD_REPLY_VOICE=off`). To hear ChatGPT speak, point `VD_ELECTRON`
at an existing Electron executable and run
`VD_ENGINE=codex VD_REPLY_VOICE=chatgpt ./listen.sh Calculator`. VoiceOver takes priority.
With speech enabled, Codex can propose a short `say` reply in the final `do` call. Wilco strips
it before calling the screen tool. Early speech requires a successful batch and evidence in
the returned window. For typing, the named field (or Find after Cmd+F) must contain exactly
the requested text. A bare number must match the only distinct numeric value shown by a
field or text element. For a press alone, an ambiguous result or an unsupported phrase,
Wilco waits for the first sentence of the final answer. Once a reply is queued, no more
tools can run in that turn. A failed or refused action gets a fixed spoken failure message.
The full Codex reply stays on screen even if the experimental voice connection fails.
Verify numbers and questions before relying on speech. Run `python3 tests/test_codex.py` offline
to test streaming, voice restrictions and confirmation.

In this mode Codex receives the transcript and shared app content, including screenshots.
Speech sends short replies, including instant answers and confirmation questions, to a separate
Codex voice session. Realtime cannot use Codex's explicit isolation. Wilco disables shell, apps,
plugins and configured MCP servers there, checks for a read-only thread without environments,
interrupts unexpected voice turns and rejects all voice tool requests. Codex can still expose
built-ins such as its clock. Electron handles the audio connection with a silent input.
The microphone stays local. Timing logs can include transcripts under `run/`.

## Status

Early. Tested by us on Calculator, Chrome and web pages, not yet by the people it is made for. If you rely on voice
control, we would love to hear where it struggles: [open an issue](https://github.com/StopBanning/wilco/issues).

## Credits

Some ideas, no code, from [freefall](https://github.com/walidboulanouar/freefall) (MIT): the on-screen pointer and the
quick local commands. The pill's waveform follows Larynx's.

## License

[MIT](LICENSE).
