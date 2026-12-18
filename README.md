<p align="center"><picture>
<source media="(prefers-color-scheme: dark)" srcset="brand/logo-dark.svg">
<img src="brand/logo.svg" alt="Wilco" height="84">
</picture></p>

# Wilco

Use your Mac by voice. Say what you want done ("open a new tab and go to the BBC", "what's 23 times 17", "search
Wikipedia for red pandas"), and Wilco looks at the app and clicks, types and scrolls for you, the way a person at the keyboard would.

It is for people who can't use a mouse or keyboard, or can't use them for long. Anyone else is welcome too.

Wilco is free and open source (MIT). Take it, change it, build on it. It runs on your Mac; it needs no account with us,
because there is no "us" to have an account with.

## What it costs

Wilco itself costs nothing. Your words are turned into text on your Mac, by Larynx (free, offline). The thinking is
done by Claude Code on your own Claude plan. Claude Code needs a paid plan (Pro or higher); the Free plan does not
include it. One request is usually a few seconds of the model's time. Wilco falls asleep when it hears speech that
isn't meant for it, such as a meeting, so it doesn't spend your plan on that.

## What you need

- A Mac with macOS 26 or later (older versions work but get a plain dark pill instead of the glass one).
- [Larynx](https://github.com/StopBanning/larynx), installed in Applications. Wilco uses its speech engine.
- [Claude Code](https://claude.com/claude-code), signed in on a paid plan, with `claude` on your PATH.
- Xcode's command line tools, to build the two small helpers: `xcode-select --install`.

## Set up

```bash
git clone https://github.com/StopBanning/wilco.git && cd wilco && ./build.sh
```

The first time it runs, macOS asks for three permissions for the app you start it from (Terminal, for example):
Microphone, Accessibility (to press and type) and Screen Recording (to see the app's window). Grant them in System
Settings > Privacy & Security.

## Use it

```bash
./listen.sh "Google Chrome" "Calculator"
```

Name the apps Wilco may use. It cannot touch any other app, and it cannot add one itself.

Then talk. When you pause, what you said is sent. If it sounds unfinished ("open Wikipedia and search for..."), it waits
a moment for the rest, so you can stop to find a word or take a breath. A small pill at the top of the screen shows that it heard you, what
it is doing, and its answer. Answers are also read out loud.

- **Stop:** say "stop" (or "cancel", "never mind"), or press the stop button on the pill.
- **No voice needed to wake it:** Enter always wakes it, so a switch or any button that sends Enter works too.
- **Its name:** call it anything you like with `VD_NAME`, and teach it your voice with `VD_TEACH=1` (see Settings). Names of two or three syllables that are not
  everyday words wake it most reliably.
- **Asleep:** after a few minutes with no request, or a few things in a row that weren't meant for it, Wilco falls
  asleep and sends nothing. Say **"Wilco, wake up"** (or press Enter) to wake it, or say your request in the same
  breath: "Hey Wilco, open a new tab." (In our tests with 20 voices, "Wilco, wake up" was heard 20 times out of 20;
  a bare "Hey Wilco" is easier to mishear.)
- **Stop listening:** press Enter, or say "stop listening". Press Enter again to listen again. Say "hang up" to end.
- **Typing instead:** `./talk.sh "Calculator"` opens the same assistant in the terminal, without the microphone.

## Safety

- It only uses the apps you named when you started it.
- Anything that spends, sends or deletes waits for your yes: it asks out loud and on screen, and nothing happens
  until you say "yes" or press Yes. Silence, "no" or "stop" means it isn't done. `VD_YES=named` makes you name the
  action ("yes, delete") instead of a plain "yes".
- It never reads or types into password fields.
- It refuses to press something that changed since it last looked.
- It knows only a few safe shortcuts (new tab, address bar, find, select all, reload, back and forward, switching tabs): nothing that closes, quits or sends.

## Privacy

- Your voice never leaves your Mac. Each piece of sound is turned into text by Larynx and deleted at once.
- What you say goes to Claude, through Claude Code, only while Wilco is awake. Asleep, nothing is sent anywhere: it
  only listens on your Mac for "Hey Wilco".
- It keeps a timing log of each request on your Mac (`run/hear-live.jsonl`). `VD_NO_LOG=1` turns it off.

## Settings

Set any of these before the command, for example `VD_THEME=white ./listen.sh "Notes"`.

| Setting | What it does |
|---|---|
| `VD_TEACH` | `VD_TEACH=1` once: it asks you to say "Hey <name>" three times and remembers how it hears *your* voice say it (kept in `~/.config/wilco/heard-as.json`, on your Mac only). Do this if it often misses its name; it helps with accents and speech that is hard for speech-to-text. |
| `VD_NAME` | Its name, and so its wake phrase: `VD_NAME=Juniper` and it wakes to "Hey Juniper". The name is heard by how it sounds, so near spellings count. |
| `VD_MODEL` | The Claude model (default `sonnet`, the fastest in our tests; `haiku` also works). |
| `VD_THEME` | The pill's look: `glass` (default), `white` or `black`. |
| `VD_TEXT_SCALE` | Bigger words on the pill, for example `1.5`. |
| `VD_MARK` | The status mark: `top` (default), `badge`, `pill` or `none`. |
| `VD_GLOW=0` | No glow around the screen while it works. |
| `VD_SOUNDS=0` | No sounds. |
| `VD_SPEAK=0` | Nothing read out loud. `VD_VOICE` and `VD_RATE` pick the voice and speed (default: your Mac's spoken-content voice). |
| `VD_YES=named` | Say the action to approve it ("yes, delete"). |
| `VD_CONFIRM_S` | How long it waits for your yes (default 25 seconds). |
| `VD_SLEEP_MIN` | Minutes with no request before it falls asleep (default 5). |
| `VD_SLEEP_IGNORED` | Things in a row not meant for it before it falls asleep (default 3). |
| `VD_CLOSE_MIN` | Minutes asleep before the microphone closes (default 20). |
| `VD_WAKE` | Your own wake phrase, as a regular expression. |
| `VD_PAUSE` | Milliseconds of quiet that end what you said (default 800). |
| `VD_MIN_LEVEL` | How loud a sound must be to count as speech (default 0.004). Raise it to 0.006 if a TV or radio in the room gets picked up; lower it if a soft voice is missed. |
| `VD_PATIENCE` | Seconds it waits for the rest when what you said sounds unfinished ("search for..."), default 2. Raise it if you need longer pauses to find words. |
| `VD_LARYNX` | Where Larynx's `larynx` program is, if it isn't in Applications. |

With VoiceOver on, Wilco's words go through VoiceOver instead of its own voice (built, not yet tested with VoiceOver users).

## How it works

| File | What it is |
|---|---|
| `ears.swift` | Listens to the microphone and cuts what you say into pieces at your pauses. |
| `hear.py` | Turns each piece into text with Larynx, wakes and sleeps, asks for your yes, and sends requests to Claude Code. |
| `wake.py` | Hears its name at the start of what you say, by sound, for any name. |
| `instant.py` | Runs a few simple requests itself, with no model, in under a second: a sum, a new tab, opening a site, a search, scrolling, the next or previous tab. |
| `vd.swift` | The eyes and hands: a small tool server Claude uses to look at the apps you named and press, type and scroll in them. It also draws the pill. |
| `talk.sh`, `listen.sh` | Start it: typing, or hands-free. |
| `prompt.txt` | Wilco's instructions to Claude. |

## Credits

Some ideas, no code, from [freefall](https://github.com/walidboulanouar/freefall) (MIT): the on-screen pointer and the
quick local commands. The pill's waveform follows Larynx's.

## Status

Early. It works well on Calculator, Chrome and simple web pages in our own tests; please tell us where it struggles.
