<p align="center"><picture>
<source media="(prefers-color-scheme: dark)" srcset="brand/logo-dark.svg">
<img src="brand/logo.svg" alt="Wilco" height="84">
</picture></p>

<p align="center"><b>A free, open source Skydive alternative for people who can't use a mouse or keyboard.</b><br>Say what you want done, and Wilco clicks, types and scrolls for you.<br>
<sub>Wilco is its own project and isn't connected to OpenAI, who make Skydive.</sub></p>

<p align="center">
<a href="https://github.com/StopBanning/wilco/releases/latest"><img src="https://img.shields.io/github/v/release/StopBanning/wilco?label=download&color=2ea043" alt="Latest release"></a>
<img src="https://img.shields.io/badge/macOS-15%2B-blue" alt="macOS 15 or later">
<a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-lightgrey" alt="MIT licence"></a>
<a href="https://www.opensourcealternatives.to"><img src="https://www.opensourcealternatives.to/badge-osa.svg" alt="As seen on Open Source Alternatives" height="20"></a>
</p>

<p align="center">
<a href="#install">Install</a> ·
<a href="#what-it-can-do">What it can do</a> ·
<a href="#pick-your-ai">Pick your AI</a> ·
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
Wilco is free, all of it, always.** The thinking is done by an AI you pick: Claude, ChatGPT or Gemini. What that costs is between you
and that company; [Pick your AI](#pick-your-ai) says what each one needs.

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
- **Your own commands:** say "New command." Wilco asks for the words, then for what to do when it hears them, and says
  back what it kept. Or say it in one go: "When I say lights out, pause the music and close every window." From then on
  "Lights out." is enough. "What are my commands?", "Change the command lights out." and "Forget lights out." work, too,
  and **Settings…** has them as a list. Before anything is sent, bought or deleted, Wilco still asks, and an own command is
  never the yes to that.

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
[Larynx](https://github.com/StopBanning/larynx) for the speech) and one of these: a Claude plan (Pro or higher),
a ChatGPT plan (Plus or higher) or a Google account. See [Pick your AI](#pick-your-ai).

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
4. The setup window opens. At the top, pick the AI that does the thinking; if you aren't sure, leave it as it is. Then
   press **Set up everything**. It shows you one step at a time, says what to click, reads it aloud, and goes on by
   itself when that's done. When the last step is done, Wilco starts.

   Can't use a mouse or trackpad yet? These few switches are the only clicks. Someone can press them for you, or
   Apple's Voice Control can ("Click Open System Settings").

   **On macOS 27.3 or later**, letting Wilco click and type takes a few more clicks, and setup walks you through them. The
   one to watch: choose **Override System Protections**, not **Choose Apps**. With Choose Apps, Wilco can only work in the
   apps you pick, and macOS may block its typing even there. We've opened that page on macOS 27.3.1 ourselves, but not
   gone through every screen of it; the rest of the steps come from [Apple's page](https://support.apple.com/en-us/149699)
   and other developers. If you gave Wilco this permission before you updated macOS, it stays.

<p align="center"><picture>
<source media="(prefers-color-scheme: dark)" srcset="docs/images/setup-dark.png">
<img src="docs/images/setup-light.png" alt="The Set up Wilco window at step 5 of 6, Let Wilco see the window it works in: click Open System Settings in the box that pops up, turn on the switch next to Wilco, click Quit & Reopen" width="560">
</picture></p>

Wilco then lives in the menu bar. Its menu starts, pauses and stops listening. **Start listening when Wilco opens**, in
the same menu, is for whoever can't click: with it on (it turns on **Open at login** too), Wilco opens and listens by
itself after a restart, once you are logged in. It is off until you turn it on, because then the microphone goes on
without anybody asking for it. **Setup…** brings the setup window back, for example after a macOS update asks for
permissions again. Updating Wilco keeps your permissions: every release is signed with the same key, so macOS knows it
is still Wilco.

## Pick your AI

- **Claude**, by Anthropic. Needs a Claude plan that includes Claude Code (Pro or higher), and you have to be 18 or older. On
  a personal plan Anthropic may use what you send to train its models, unless you
  [turn that off](https://claude.ai/settings/data-privacy-controls).
- **ChatGPT**, by OpenAI. Needs a ChatGPT plan (Plus or higher). It works on your plan, so what Wilco uses counts toward the
  same limit as your own chats with it. While you sign in, OpenAI's page says it hasn't verified Wilco: that's expected. On a
  personal plan OpenAI may use what you send to train its models, unless you turn that off in ChatGPT's settings, under Data
  controls. You can also let Wilco talk with **ChatGPT's own voice**: pick it under Voice in **Settings…**. It needs a second
  sign-in, to OpenAI's Codex, and starts about a second later than the Mac's voice. If it doesn't work, you hear the Mac's.
- **Gemini**, by Google. Needs a Google account, and you have to be 18 or older. Google doesn't offer it in every country;
  setup tells you if it doesn't let your account in. The free plan has a limit that renews every week; paid plans give
  more. On a personal account Google may use what you send to improve its products, and people there may
  look at it ([Google's terms](https://antigravity.google/terms/)). Once you are signed in there is a button against that,
  in setup and in **Settings…** under Brain: **Turn that off in my Google account**. It counts for the whole account, in
  Google's Antigravity app too, and there you can turn it on again ("Enable Telemetry").

Setup installs the company's own program for it: Claude Code, Google's Antigravity CLI or OpenAI's Codex CLI. You sign in on
the company's own page, and Wilco never sees your password. With Claude and Gemini the sign-in stays with their program, and
Wilco never sees that either. With ChatGPT, OpenAI gives Wilco a permission of its own: to use your plan, not to read your
chats. Wilco keeps it in one file on your Mac that only your user account can read, and it goes to nobody but OpenAI. **Sign out
of ChatGPT** in Settings takes it back.

You can change your mind any time in **Settings…**. The new one takes over
once it is installed and signed in; until then the one before goes on, so you are never left without your voice control.

Once another one is set up, your voice is enough: "Change the AI to Gemini." Wilco names the company your words go to from
then on and waits for your yes. That works even when the one in use can't go on, for example because its plan is used up.
Wilco never switches by itself, because what it hears and sees would then go to another company.

We tested most with Claude. ChatGPT and Gemini do the same things in our tests and take one to two seconds longer for each
request. We tried all three with paid plans. Even there Google's five-hour limit ran out halfway through our last test. Wilco tells you when
that happens, and when Google says it renews. Nobody has tried Google's free plan with Wilco yet. If you do,
[tell us how far it got you](https://github.com/StopBanning/wilco/issues/new/choose).

## Safety

- **Your yes first.** Anything that buys, sends, deletes, quits or closes waits for you: Wilco asks out loud and on
  screen, and nothing happens until you say "yes" or press Yes. Silence, "no" or "stop" means it isn't done.
- **When a "yes" could be a noise, it asks again.** Speech-to-text sometimes turns the sound of a machine, like a
  ventilator, into a word like "Yeah". When Wilco can't be sure that you said it, it asks you to name the action: "yes,
  send". Nobody has tried it beside a real ventilator yet, so if you use one, set **Before it buys, sends or deletes** in
  Settings to **Ask; I say the action**: then a plain "yes" never counts.
- **Never:** terminals (where one misheard word could run a command), password managers, or password fields. It never
  opens a program or script.
- **Stop any time:** press **Esc**, say "stop" (or "please stop", "cancel", "never mind"), or press the stop button on
  the pill. What it had begun stays stopped, also when you ask for something else right away. While it works, "wait" and
  "hold on" stop it too.
- **Esc stays yours:** macOS lends Wilco that one key only while it works, asks or talks. The rest of the time it goes to
  your apps as always. For a switch, or if another key is easier to reach, choose
  that key in Settings (a letter needs Control, Option or Command with it), or no key at all.
- **While it talks, it can't hear you:** its microphone is off, so that it doesn't answer itself. Esc and the stop button
  cut it short.
- **Nothing done late after an outage:** when your AI can't be reached, because the internet or the company's service is
  down, Wilco says so and keeps trying for about a minute. Then it drops the request and tells you, instead of doing it
  minutes later, and it says when the AI is back.
- **Only Wilco's three tools:** the AI can look at the app, act in it, and switch to another app you share. The company's
  other tools (running commands, reading or changing files, browsing by itself) are turned off, and if Gemini
  ever used one all the same, Wilco stops it at once and tells you.
- **Back by itself after a crash:** if Wilco's own program ends in the middle of something, everything it had started ends
  with it, so nothing goes on clicking without you. The app then starts it again as it was: listening, asleep, or with
  its microphone off. It tells you, and it never does what you had asked for a second time by itself.
- **Only what it sees:** it refuses to press something that changed since it last looked, and a mouse click only lands
  on the app it is working in.

## Privacy

- **Your voice stays on your Mac.** Each piece of sound is turned into text on the Mac (by Larynx, or macOS's own
  recognizer) and deleted at once.
- **What goes to the AI:** your words, as text, and what Wilco needs to see for them: the text in the window it is working
  in, and a picture of that window. They go to the company you picked, through its own program on your Mac, and to nobody
  else. [Pick your AI](#pick-your-ai) says what each company may do with them.
- **Only while awake.** Asleep, nothing is sent anywhere. When the AI doesn't answer, Wilco checks whether its address can
  be reached; that check sends nothing.
- **No account, no analytics.** There is no Wilco server. A log of each request stays on your Mac: when, how long and what
  kind of step, never what was said (`VD_NO_LOG=1` turns it off). "Show what it heard" in Wilco's menu holds the last 200
  lines, only while Wilco is open.
- **Your own commands** are kept on your Mac, in `commands.json` in Wilco's own folder
  (`~/Library/Application Support/Wilco`): the words, and what they stand for. When you say one, what it stands for goes to
  the AI like any other request.
- **Up to 0.1.9 more was kept.** Wilco sent none of those files anywhere (a Time Machine backup can hold older copies).
  Wilco's log held the words, too; the first time 0.1.10 listens, it takes them out. Claude Code kept every talk, with a
  picture of each window Wilco looked at, in `~/.claude/projects/-`, and the text of windows where a step didn't work in
  `~/Library/Caches/claude-cli-nodejs/-`. It no longer does. Wilco doesn't touch what is there already; you can delete
  those two folders. (They hold the talks that were started from the top of your disk, as Wilco's are.)

## What it costs

Wilco itself costs nothing. The thinking runs on your own plan with the company you picked: Claude and
ChatGPT need a paid one, Gemini starts with a free Google account. One request is usually a few seconds of the model's time, and Wilco sleeps
through conversations that aren't for it, so it doesn't spend your plan on them. When a plan's limit is reached, Wilco
says so, and says when it should work again if the company tells it.

With Claude, keep Claude Code up to date (`claude update`). The newest versions use Sonnet 5.6, which keeps its answers
shorter, so you wait less before you can speak again.

## Settings

**Settings…** in the menu changes which apps Wilco may use, how it asks before acting, your own commands, the key that
stops it, the AI and its model, its name and voice, how patiently it listens, and the pill's look.

<p align="center"><picture>
<source media="(prefers-color-scheme: dark)" srcset="docs/images/settings-dark.png">
<img src="docs/images/settings-light.png" alt="Wilco Settings: apps, asking before it buys, sends or deletes, the AI and its model, its name and voice" width="520">
</picture></p>

Its name is up to you: call it anything, and it wakes to "Hey" and that name. Names of two or three syllables that
are not everyday words work best. In our tests with 20 voices, "Wilco, wake up" was heard 20 times out of 20.

While Wilco is asleep its microphone stays on, so its name wakes it however long it has slept. A sentence that starts with
"wake up" wakes it too. Until then, what it hears is turned into words on your Mac, checked for that and thrown away:
nothing is sent or saved. A microphone that is on also keeps the Mac from going to sleep by itself. If you would rather
have it turn off after 20 minutes asleep, that is **Microphone while asleep** in Settings; from then on, only Wilco's menu
turns it back on. Saying "stop listening" or "mute" turns it off in the same way, and "goodbye" ends Wilco.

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
| `VD_AI` | The AI that does the thinking, hands-free: `claude` (default), `chatgpt` or `gemini`. Its company's program must be installed and signed in. |
| `VD_MODEL` | Its model. Claude: `sonnet` (default, the best in our tests); `opus` did as well but costs more to run; `haiku` costs the least, but in every test session it missed a request or lost part of a list. Gemini: `gemini-4-hydrogen-low` (default) or `gemini-helium-low`. |
| `VD_THEME` | The pill's look: `glass` (default), `white` or `black`. |
| `VD_TEXT_SCALE` | Bigger words on the pill, for example `1.5`. |
| `VD_MARK` | The status mark: `top` (default), `badge`, `pill` or `none`. |
| `VD_GLOW=0` | No glow around the screen while it works. |
| `VD_SOUNDS=0` | No sounds. |
| `VD_SLOW_NOTICE` | Seconds of waiting on the AI before Wilco says "Still working on it" (default 20; again, more plainly, at 60). 0 turns it off. |
| `VD_GIVE_UP` | Seconds it keeps trying after it said that it can't reach the AI, before it drops the request (default 45). |
| `VD_SPEAK=0` | Nothing read aloud. `VD_VOICE` and `VD_RATE` pick the voice and speed; `VD_VOICE=chatgpt` is ChatGPT's own, only while ChatGPT does the thinking. |
| `VD_YES=named` | Say the action to approve it ("yes, delete") instead of a plain "yes". |
| `VD_CONFIRM_S` | How long it waits for your yes (default 25 seconds). |
| `VD_STOP_KEY` | The key that stops it while it works, asks or talks: `esc` (default), `f13` or another key, or `off`. |
| `VD_SLEEP_MIN` | Minutes with no request before it falls asleep (default 5). |
| `VD_SLEEP_IGNORED` | Things not meant for it before it falls asleep (default 3, counted since your last request). Things you tell it for a request that's coming don't count, up to 8. |
| `VD_CLOSE_MIN` | Minutes asleep before the microphone turns off (default 0: it stays on, so its name wakes it however long it has slept). |
| `VD_WAKE` | Your own wake phrase, as a regular expression. |
| `VD_PAUSE` | Milliseconds of quiet that end what you said (default 800). |
| `VD_PATIENCE` | Seconds it waits for the rest when what you said sounds unfinished (default 2). Raise it if you need longer pauses. |
| `VD_MIN_LEVEL` | How loud a sound must be to count as speech (default 0.004). Raise it if a TV gets picked up; lower it if a soft voice is missed. |
| `VD_VOICE_FILTER=0` | Go only by how loud a sound is. Otherwise, on macOS 15 and later, Wilco also asks the Mac's own voice filter whether somebody is speaking when a machine is running nearby. |
| `VD_SPEECH` | `larynx` or `apple`: which on-device speech-to-text to use (default: Larynx when installed). |
| `VD_LARYNX` | Where Larynx's `larynx` program is, if it isn't in Applications. |

With VoiceOver on, Wilco's words go through VoiceOver instead of its own voice (built, not yet tested with VoiceOver
users).
</details>

## How it works

```
microphone → ears (cuts speech at your pauses) → speech to text, on the Mac → hear.py (wake, sleep, yes/no)
           → Claude, ChatGPT or Gemini, whose only tools are vd's look and do → the app you asked about
```

**In a noisy room** Wilco learns how loud the room is and listens for what stands out from it. We tried it with made-up
noise from machines (a ventilator, an oxygen machine, a CPAP, fans, a dishwasher), music and a crowd, and it picked out
9 of 10 requests whole. What still goes wrong is a video or TV that talks out loud: turn it down or pause it first.

| File | What it is |
|---|---|
| `menubar.swift` | The Wilco app: menu bar, setup window and Settings. |
| `ears.swift` | Listens to the microphone and cuts what you say at your pauses; also macOS's own speech-to-text. |
| `hear.py` | Turns each piece into text, wakes and sleeps, asks for your yes, and sends requests to the AI (Claude Code, unless you picked another). |
| `gemini.py`, `chatgpt.py`, `as_claude.py` | Let Google's or OpenAI's own program do the work in Claude Code's place, with only Wilco's tools. |
| `chatgpt_account.py`, `chatgpt_voice.py`, `chatvoice.swift` | The sign-in to ChatGPT, and ChatGPT's own voice. |
| `wake.py` | Hears its name at the start of what you say, by sound, for any name. |
| `commands.py` | A person's own commands: makes them by voice, and knows what their words stand for. |
| `instant.py` | Runs simple requests itself, with no model, in under a second. |
| `vd.swift` | The eyes and hands: a small tool server the AI uses to look at an app and act in it. It also draws the pill. |
| `prompt.txt` | Wilco's instructions to the AI. |
| `talk.sh`, `listen.sh` | Start it from the terminal: typing, or hands-free. |

### From the source

```bash
git clone https://github.com/StopBanning/wilco.git && cd wilco
./build.sh       # the helpers
./make-app.sh    # dist/Wilco.app and dist/Wilco.zip
```

## Status

Early. Tested by us on Calculator, Chrome and web pages, not yet by the people it is made for. If you rely on voice
control, we would love to hear where it struggles: [open an issue](https://github.com/StopBanning/wilco/issues).

## Credits

Some ideas, no code, from [freefall](https://github.com/walidboulanouar/freefall) (MIT): the on-screen pointer and the
quick local commands. The pill's waveform follows Larynx's.

## License

[MIT](LICENSE).
