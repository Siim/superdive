<div align="center">

<img src="assets/icon.svg" width="84" height="84" alt="Superdive icon">

# Superdive

**Talk to your Mac and watch it act.**

An open-source Mac app in the spirit of OpenAI's Skydive. Say or type what you want, in English, Estonian or another language, and Superdive finds the controls on your screen and clicks, types and scrolls for you. It plans with the Claude Code, Codex or Antigravity you already have.

<p>
  <a href="https://github.com/Siim/superdive/releases/latest/download/Superdive.dmg"><strong>Download Superdive.dmg</strong></a>
  &nbsp;·&nbsp;
  <a href="docs/user-guide.md">User Guide</a>
  &nbsp;·&nbsp;
  <a href="docs/safety.md">Safety</a>
  &nbsp;·&nbsp;
  <a href="docs/privacy.md">Privacy</a>
</p>

<sub>Apple silicon · macOS 26 or later · Signed and notarized · MIT license · Built by <a href="https://superscribe.io">Superscribe</a></sub>

<br>

<img src="assets/screenshots/hero-in-action.png" width="900" alt="Superdive at work: its panel shows a task in Mail, and its arrow is on the Compose button">

</div>

---

## What you can say

| | |
|---|---|
| **Do things in any app** | "Open Mail and reply to Anna that I'm running late", "find the invoice from the hotel and forward it" |
| **Go somewhere** | "Open youtube.com", "search YouTube for lo-fi beats", "open the Downloads folder" |
| **Sound and windows** | "Volume to 30%", "next song", "put Safari left and Notes right" |
| **Calendar and reminders** | "What's on my calendar tomorrow", "remind me every Friday at four to send the report" |
| **Later** | "Every Friday at four, do my weekly report", "tell me when the export finishes" |
| **Dictate anywhere** | Hold ⌥D and talk. Then say "make it shorter", "fix the grammar", "translate that to Estonian" or "scratch that" |
| **Learn an app** | "Show me how to turn on Dark Mode": it points, and you click |

The built-in commands work in English and Estonian. Anything else goes to your Brain (Claude Code, Codex or Antigravity), which understands many more languages. The [user guide](docs/user-guide.md) has the rest.

## Why this one

- **It speaks small languages too.** Built in Estonia: spoken commands, times and dates, dictation and spoken answers all work in Estonian as well as English.
- **Your voice can stay on your Mac.** On-device speech turns what you say into text with no audio sent anywhere, in 10 European languages (English, Estonian, French, German, Spanish, Italian, Dutch, Portuguese, Swedish and Russian) and six more. ElevenLabs is the other choice.
- **Your own subscriptions.** Planning runs through the Claude Code, Codex or Antigravity you are signed in to. There is no Superdive account, and Superdive collects no usage data. [Who gets what](docs/privacy.md).
- **It asks before it matters.** Sending, deleting, paying and posting show a card first, and you can answer it by voice.
- **It gives the Mac back.** Take the mouse and it pauses at once. Bump the desk and it only waits a moment.
- **You can hide apps from it.** A hidden app is left out of the pictures, the text and the names Superdive works with.
- **Coding agents can use it** to click through the apps they build and check what a window shows. Off until you turn it on.

## Install

1. Download **[Superdive.dmg](https://github.com/Siim/superdive/releases/latest/download/Superdive.dmg)** from the [latest release](https://github.com/Siim/superdive/releases/latest). It is signed and notarized by Apple.
2. Open it and drag **Superdive** into **Applications**.
3. Start Superdive. Setup asks for Screen Recording and Accessibility, and takes your keys, which it saves in the Keychain.

You need a [Jev](https://typesafe.ai) key for finding things on the screen (or a vision model on your Mac), one of the three Brains for tasks of more than a step or two, and an ElevenLabs key only for its speech recognition or for spoken answers.

From version 0.3.0 on, Superdive keeps itself up to date: new versions are signed and download in the background. One installs by itself when nothing is running and you've been away for five minutes, or when you quit Superdive ([Updates](docs/user-guide.md#updates)). Older versions need one more download by hand.

---

## See it in action

### It starts while you are still talking
Say "Open Safari and…" or "Click Compose…" and Superdive doesn't wait for the end of the sentence: it may already open the app, or move its arrow toward the control. It never clicks or types on half a sentence, and never moves early toward Send, Delete, Pay and the like. Drag the panel where you like and it remembers the spot; it steps aside while Superdive needs what is under it.

<img src="assets/screenshots/arrow-and-hud.png" width="900" alt="The panel while listening, and Superdive's arrow on a highlighted control">

### It shows you where
When Superdive picks a control or walks you through an app, it draws boxes, numbers, arrows and short labels on the screen. Your clicks go through them.

<img src="assets/screenshots/overlays-in-action.png" width="900" alt="Boxes, a connecting arrow, numbered steps and labels drawn over an app, with subtitles below">

### It asks before it matters
Before it sends, deletes, pays or posts, Superdive shows a review card in its panel, with who and what it is about, and outlines the control on the screen. Click, or just say "send it" or "no".

<img src="assets/screenshots/review-card.png" width="900" alt="A review card with the recipient, a countdown bar and the Send button outlined">

### It can answer aloud
Ask a question and hear the answer through ElevenLabs, with subtitles you can restyle by voice.

<img src="assets/screenshots/voice-answer-subtitles.png" width="900" alt="An answer card with spoken replies on, and subtitles over Calendar">

---

## Staying in control

- Take your mouse while it acts, click, scroll or press a key (one Escape alone only arms the stop): Superdive pauses at once and says what paused it. It goes on when you press Resume or tell it to: say "Superdive, continue", or just "continue", which the open mic first checks was meant for Superdive. If you turn it on in Settings, it also goes on once you let go for a few seconds.
- Press Stop or Escape twice (within 1.0 seconds) to stop, at any moment. In background mode, Escape twice ends a task of your own only while that app or the panel is in front; the panel's Stop button always works. Talk never stops a task: with the open mic, the default, it mutes or unmutes; with push to talk it starts listening and, pressed again, sends what you said.
- Sending, deleting, paying and posting show a review card as soon as the step is found. By default a card counts down for 5 seconds and goes ahead unless you stop it; touching the mouse or saying anything against it stops the countdown. Restarting, shutting down or logging out of the Mac, payments, new recipients, deleting several items, sensitive data, steps you didn't ask for, sensitive apps, and risky steps in a task that a schedule, a watch or a coding agent started always wait for your OK ([Safety](docs/safety.md#review-rules)).
- Settings › Staying in control has three choices: **Ask me every time**, **Count down, then go ahead** (the default) and **Never ask (fully automatic)**. The last one skips the cards for your own tasks, also in sensitive apps and for restarting the Mac. Hard refusals still apply (shell commands that wipe folders, disk erase, admin commands, macOS's own password prompts). Use it only when you are watching.
- Superdive never reads or types into password fields, and pauses while one is active.
- Superdive never saves screen frames or audio to disk. While a task runs, frames go to Jev (or the engine you picked) and to your Brain, and speech goes to ElevenLabs unless you use on-device speech ([who gets what](docs/privacy.md)). The one time a picture touches your disk is when Superdive has to run Codex through `codex exec` (a Codex without `app-server`, or when the check for it fails): the screenshot then goes in a private temporary file that is deleted when Codex returns.
- The Brain runs through your own signed-in account, so its data and training settings are your account's.

## For coding agents

Turn on **Settings › Coding agents** and copy the setup for Claude Code, Codex or another agent that speaks the Model Context Protocol. The agent can then ask Superdive to do a task in an app, run exact steps, check statements about a window ("the Save button is disabled"), or look at a window. Its risky steps always wait for your click, sensitive and hidden apps are refused, and your own tasks go first. [How it works](docs/user-guide.md#coding-agents).

## How it works

| Part | What it does |
|---|---|
| **Ears** | Turn speech into text: on your Mac with [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) models (English 71 MB, Estonian and English 156 MB, and 9 more), or with ElevenLabs Scribe v3 Live |
| **Reflexes** | Quick decisions about a picture of the screen: where a control is, whether a step worked, whether something is risky. Jev by default; Groq (experimental), a local MLX model or an Ollama server instead ([which to pick](docs/user-guide.md#vision--reflexes)) |
| **On-device matching** | Apple Vision and Accessibility look for the words on a control first, so some clicks need no vision model at all |
| **Brain** | Claude Code, Codex or Antigravity plans tasks and writes the text they need. It is asked again when the screen needs a new look or a step doesn't fit |
| **Eyes** | ScreenCaptureKit, at up to 60 frames a second. A picture is sent only when a decision needs one |
| **Hands** | Clicks land at the centre of the real control when the app says where it is, otherwise at the centre of the box the Reflexes chose |
| **Voice** | Optional spoken answers through ElevenLabs v4, and subtitles |

Simple commands ("open Safari", "click Compose", "scroll down", "copy", "press command N") and what macOS can do itself (volume, windows, calendar, sites) skip the Brain. Superdive also works with a running [T3 Code](docs/user-guide.md#t3-code) server, to list, start and steer its threads by voice, and with the [Superdive Car](SuperdiveCar/README.md) app for iPhone and CarPlay.

## Guides

- [User guide](docs/user-guide.md): setup, what to say, the panel, review cards, settings and troubleshooting.
- [Safety](docs/safety.md): what Superdive will and won't do, when it asks, what is sent where and what stays on disk.
- [Privacy](docs/privacy.md): who gets what.
- [How each claim is proven](docs/parity-verification.md) and the [red-team results](docs/red-team-results.md).
- [Background mode](docs/background-mode.md): how working in apps behind your windows works, its rules and its measurements.
- [Superdive Car](SuperdiveCar/README.md): the iPhone and CarPlay companion.

## Build it yourself

You need macOS 26 or later on Apple silicon, and an Xcode with Swift 6.2 or later.

```sh
swift build && swift test
scripts/bundle.sh              # dist/Superdive.app, dist/superdive (CLI) and mlx.metallib
scripts/bundle.sh --dmg        # signed dist/Superdive.dmg with drag-to-Applications layout
scripts/bundle.sh --release    # signed, notarized and stapled dist/Superdive.dmg and .zip
scripts/test-update.sh         # proves automatic updates end to end on a test copy of the built app
```

`bundle.sh` signs with your Developer ID when you have one, so macOS keeps Superdive's permissions across rebuilds; at launch Superdive asks for each missing one, Screen Recording first, then Accessibility. It also builds `mlx.metallib` (cached under `.build/mlx-metallib-cache/`) and places it inside the app, so the local MLX backend works without extra setup. Pass `--release` (or `--notarize --dmg`) with your `notarytool` keychain profile (`SUPERDIVE_NOTARY_PROFILE`, default `superscribe-notarize-2`) to get a notarized and stapled `dist/Superdive.dmg`. The project's own releases also get a signed update feed (`dist/appcast.xml`). It needs the project's signing key and `docs/releases/<version>.md`; without the key, bundling skips the feed and says so, and your copy doesn't update itself from it.

Keys are never stored in this repository. Paste them in Superdive's Setup window or Settings (saved in the Keychain, where the CLI reads them too), or set `JEV_API_KEY`, `ELEVENLABS_API_KEY` and, only for the Groq backend, `GROQ_API_KEY`, or put them in `~/.config/superdive/dev.env`. Keys saved under the old Skyclone names (`com.haugas.skyclone`, `~/.config/skyclone/dev.env`) still work. The first time the CLI reads a key the app saved, macOS asks whether it may; choose Always Allow. An ad-hoc signed build asks again after each rebuild.

To see where time goes, turn on Settings › Show the debug strip in the HUD: it shows the last decision's observe, Jev and act times, how long the Brain took to send its first step, and the task's Jev tokens. The local diagnostic log at `~/Library/Logs/Superdive/superdive.log` holds the same timings (numbers and enums only), plus a `voice_gate` record for each sentence the open mic had to check.

The app takes `--run "<request>"` to start a task at launch (for automation), `--brain claude-code|codex|antigravity|none` to override the Brain for one launch, `--audio-file <path>` to make the Talk shortcut play that file into Scribe instead of opening the mic (make one silently with `say -o cmd.aiff "open Calculator"`), `--capturable` to keep its own windows in screen captures, and `--demo` to play a scripted session without the engine.

## CLI

```sh
superdive point "the Apple menu"                       # where Jev finds it and which control it snaps to
superdive run "open Calculator and compute 12 times 7"
superdive listen                                       # talk; each committed sentence runs
superdive bench                                        # capture fps; encode and Jev p50/p95 at 768 and 1024 px; hit-test; click
superdive bench --click off                            # without the clicks (they land on a small pad of the bench's own)
superdive benchmark --jev --groq --mlx                 # vision backends head to head on the same UI frame (plus Apple Vision OCR)
superdive bgcheck --app calculator --intrusive         # which background techniques work on an app; quit Calculator first
superdive eval --dry-run                               # the 26-task macOS eval suite, offline
superdive eval --out results.json                      # the same on the real screen; Escape twice or the mouse ends it
```

`superdive --help` lists every option.

## How it's built

The spec is in [issue #1](https://github.com/Siim/superdive/issues/1). The engine (`SuperdiveCore`) depends only on ports (Eyes, Accessibility, Reflexes, Brain, Hands, Guard). It is tested through one seam with scripted fakes; live checks run with `SUPERDIVE_LIVE=1`. Every pull request builds and tests the Mac app and the phone app.

## License

[MIT](LICENSE). The licenses of the open-source software inside the app are in [THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt).
