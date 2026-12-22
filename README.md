<div align="center">

<img src="assets/icon.svg" width="84" height="84" alt="Superdive icon">

# Superdive

**Talk to your Mac and watch it act.**

A blazing-fast, native macOS Liquid Glass approximation of OpenAI's Skydive — built from parts you already pay for. Speak naturally (even mid-sentence) and watch Superdive's glowing arrow glide straight to the right control.

<p>
  <a href="https://github.com/Siim/superdive/releases/latest/download/Superdive.dmg"><strong>Download Superdive.dmg</strong></a>
  &nbsp;·&nbsp;
  <a href="docs/user-guide.md">User Guide</a>
  &nbsp;·&nbsp;
  <a href="docs/safety.md">Safety</a>
  &nbsp;·&nbsp;
  <a href="docs/privacy.md">Privacy</a>
</p>

<sub>Apple Silicon · macOS 26+ · Signed with Developer ID &amp; Notarized by Apple · Built by <a href="https://superscribe.io">Superscribe</a></sub>

<br>

<img src="assets/screenshots/hero-in-action.png" width="900" alt="Superdive in action: Liquid Glass HUD running a multi-step Mail task with the glowing split-Facet arrow locking onto Compose and floating subtitles">

</div>

---

## Install

1. Download the signed, Apple-notarized **[Superdive.dmg](https://github.com/Siim/superdive/releases/latest/download/Superdive.dmg)** from the [latest release](https://github.com/Siim/superdive/releases/latest) (or build & notarize your own with `scripts/bundle.sh --release`).
2. Open `Superdive.dmg` and drag **Superdive** into **Applications**.
3. Launch Superdive — the Liquid Glass setup assistant walks through Screen Recording and Accessibility permissions and lets you paste your keys into the Keychain.

From version 0.3.0 on (the next one), Superdive keeps itself up to date: new versions are signed, download in the background, and install when nothing is running and you've been away for five minutes ([Updates](docs/user-guide.md#updates)). Older versions need one more download by hand.

---

## See It in Action

### Mid-sentence action & glowing arrow cursor
Start saying *"Open Safari and…"* or *"Click Send…"* and Superdive doesn't wait for silence: it pre-warms your Brain session on speech onset, opens safe apps or glides its bare, luminous split-Facet arrow toward the target **while you are still speaking**, and snaps back to your cursor the instant you touch the mouse. Drag the translucent Liquid Glass HUD anywhere on any screen — it stays right where you put it.

<img src="assets/screenshots/arrow-and-hud.png" width="900" alt="Liquid Glass listening HUD, bare floating cursor orb without a circular background, and glowing Superdive arrow clicking a highlighted target">

### Polished selection reticles & on-screen teaching overlays
When Superdive targets a button or walks you through an app, crisp Liquid Glass reticles, numbered corner-bracketed boxes, smooth directional arrows, and frosted obsidian callout pills guide your eye without blocking your work.

<img src="assets/screenshots/overlays-in-action.png" width="900" alt="Polished amber Liquid Glass selection boxes, smooth connecting arrow, numbered step badges, callout pills, and floating subtitles">

### Review cards that keep you in control
Before sending an email, deleting files, paying, or posting, Superdive surfaces a translucent review card right next to the highlighted control with recipient/action details and a live countdown (or explicit confirmation).

<img src="assets/screenshots/review-card.png" width="900" alt="Liquid Glass safety review card with recipient details, live countdown bar, and Send button reticle">

### Natural streaming voice replies & floating subtitles
Ask a question or give a command and hear low-latency streaming ElevenLabs voice replies without audio cut-ins, paired with Skydive-style bottom-center floating subtitles customizable by voice in English or Estonian.

<img src="assets/screenshots/voice-answer-subtitles.png" width="900" alt="Liquid Glass answer card with active voice reply toggle and floating bottom-center subtitles over Calendar">

---

## Modular Architecture

| Part | What it does |
|---|---|
| **Ears**: On-Device (`sherpa-onnx`) or ElevenLabs Scribe v3 Live | Stream speech **100% offline with zero ElevenLabs API key** using Superscribe Lite's local streaming Zipformer models (Kroko English 71 MB, TalTech Estonian &amp; English 156 MB, plus 9 more languages — auto-reuses models already installed by Superscribe Lite), or use ElevenLabs Scribe v3 Live over a pre-connected WebSocket. Press or hold `⌥D` (**Dictate**) anytime to stream speech straight into any active text field without triggering agent commands |
| **Reflexes**: Jev Cloud by default | Fast typed decisions over a live view of the screen: target location, visibility, step verification, screen readiness, and risk. Settings › Vision & Reflexes can also swap Jev for Groq (experimental cloud), a local MLX model on Apple silicon, or an Ollama server ([which to pick](docs/user-guide.md#vision--reflexes)) |
| **Tier 0 Grounding**: Apple Vision + Accessibility | Visible text labels ("Compose", "Save") and Accessibility controls (including Electron/Chromium trees and tooltips) are matched on-device first so safe clicks skip the vision model completely |
| **Brain**: Claude Code, Codex or Antigravity | Your own frontier model plans multi-step tasks and writes every piece of text (with Fast and Ultrafast speed tiers on Codex, warm session carry-over, and Fast mode on Claude Code). The Reflexes pick the box; the Brain writes what goes in it |
| **Eyes**: ScreenCaptureKit | 60 fps capture with hardware VideoToolbox JPEG in ~2 ms, zero-dirty-rect idle settle, and quantized crop buckets — sent only when a decision needs a frame |
| **Hands**: CGEvent + Accessibility | Clicks land at the centre of the real control under the chosen box. While Superdive moves the pointer, it wears the glowing split-Facet arrow, and yours comes back the moment you touch the mouse |
| **Voice & captions**: ElevenLabs v4 + floating subtitles | Optional streaming spoken replies (`eleven_v4_turbo`) with pre-buffered playback and hardware-VPIO-free echo protection, plus bottom-center Liquid Glass subtitles |

Simple commands (*"open Safari"*, *"click Compose"*, *"scroll down"*, *"copy"*, *"find"*, *"press command N"*) skip the Brain entirely. Multi-step tasks call the Brain once and run at Reflex speed; when a step opens a menu, profile switcher or dialog, Superdive keeps going until the target inside it is picked. Superdive also pairs directly with a running [T3 Code](docs/user-guide.md#t3-code) server (via pairing URL, auth code or on-screen QR scan) so you can list, start and steer T3 Code threads by voice, and with the [Superdive Car](SuperdiveCar/README.md) iPhone and CarPlay companion.

## Staying in control

- Move your mouse while it acts, or press a key (one Escape alone only arms the stop): Superdive pauses at once and goes on only when you press Resume (or, if you turn it on in Settings, once you let go for a few seconds).
- Press Stop or Escape twice (within 1.0 seconds) to stop, at any moment (in background mode only while that app or the HUD is in front; the HUD's Stop button always works). Talk never stops a task: with the open mic, the default voice mode, it mutes or unmutes; with push to talk it starts listening (during a task it pauses the task for a spoken correction) and, pressed again, sends what you said.
- Sending, deleting, paying and posting show a review card as soon as the step is located. By default, cards count down for 5 seconds and go ahead unless you cancel; payments, new recipients, multi-item deletes, steps that go beyond what you asked, and sensitive apps always wait for your explicit OK ([Safety](docs/safety.md#review-rules)). In terminals, password managers and System Settings every click, key press and typed text waits for your explicit OK.
- Settings › Staying in control has three choices: **Ask me every time**, **Count down, then go ahead** (the default) and **Never ask (fully automatic)**. Fully automatic skips every review card and bring-forward prompt, sensitive apps included; the hard refusals (shell commands that wipe folders, disk erase, admin commands, macOS's own password prompts) still apply. Use it only when you are watching.
- Superdive never reads or types into password fields, and pauses while one is active.
- In background mode (optional, off by default in Settings › Background mode): only input in that app pauses Superdive, the HUD's Stop button always works, and Superdive never types into the app you're in.
- Superdive never saves screen frames or audio to disk. While a task runs, frames go to Jev (or the engine you picked) and to your Brain, and speech goes to ElevenLabs unless you use on-device speech ([who gets what](docs/privacy.md)). The one time a picture touches your disk is when Superdive has to run Codex through `codex exec` (a Codex without `app-server`, or when the check for it fails): the screenshot then goes in a private temporary file that is deleted when Codex returns.
- The Brain runs through your own signed-in Claude Code, Codex or Antigravity, so its data and training settings are your account's. See [Privacy](docs/privacy.md).

## Guides

- [User guide](docs/user-guide.md): setup, talking and typing, the HUD, review cards, taking over and stopping, corrections, settings and troubleshooting.
- [Safety](docs/safety.md): what Superdive will and won't do, when it asks you, sensitive apps, limits, what is sent where and what stays on disk.
- [Privacy](docs/privacy.md): who gets what, and why the Brain follows your own Claude, Codex or Antigravity data and training settings.
- [Background mode](docs/background-mode.md): design notes and live measurements for working in apps behind your windows.
- [Parity verification](docs/parity-verification.md) and [red-team results](docs/red-team-results.md): the live Skydive-parity ledger and the safety suite's pass rates.
- [Superdive Car](SuperdiveCar/README.md): the iOS and CarPlay companion.

## Build & Notarize

Requires macOS 26 or later on Apple silicon, and Xcode 27 (Swift 6.2 or later).

```sh
swift build && swift test
scripts/bundle.sh              # dist/Superdive.app, dist/superdive (CLI) and mlx.metallib
scripts/bundle.sh --dmg        # signed dist/Superdive.dmg with drag-to-Applications layout
scripts/bundle.sh --release    # signed, Apple-notarized & stapled dist/Superdive.dmg + .zip, and the signed update feed
scripts/test-update.sh         # proves automatic updates end to end on a test copy of the built app
```

`bundle.sh` signs with your Developer ID when you have one, so macOS keeps Superdive's permissions across rebuilds; at launch Superdive asks for each missing one, Screen Recording first, then Accessibility. It also builds `mlx.metallib` (cached under `.build/mlx-metallib-cache/`) and places it inside the app, so the local MLX backend works without extra setup. Pass `--release` (or `--notarize --dmg`) with your `notarytool` keychain profile (`SUPERDIVE_NOTARY_PROFILE`, default `superscribe-notarize-2`) to produce a Gatekeeper-verified, notarized and stapled `dist/Superdive.dmg`.

Keys are never stored in this repository. Paste them in Superdive's Setup window or Settings (saved in the Keychain, where the CLI reads them too), or set `JEV_API_KEY`, `ELEVENLABS_API_KEY` and, only for the Groq backend, `GROQ_API_KEY`, or put them in `~/.config/superdive/dev.env`. Keys saved under the old Skyclone names (`com.haugas.skyclone`, `~/.config/skyclone/dev.env`) still work. The first time the CLI reads a key the app saved, macOS asks whether it may; choose Always Allow. An ad-hoc signed build asks again after each rebuild.

To see where time goes, turn on Settings › Show the debug strip in the HUD: it shows the last decision's observe, Jev and act times, how long the Brain took to send its first step, and the task's Jev tokens. The local diagnostic log at `~/Library/Logs/Superdive/superdive.log` holds the same timings (numbers and enums only), plus `voice_gate` records that show why the open mic took or ignored each sentence.

The app takes `--run "<request>"` to start a task at launch (for automation), `--brain claude-code|codex|antigravity|none` to override the Brain for one launch, `--audio-file <path>` to make the Talk shortcut play that file into Scribe instead of opening the mic (make one silently with `say -o cmd.aiff "open Calculator"`), `--capturable` to keep its own windows in screen captures, and `--demo` to play a scripted session without the engine.

## CLI

```sh
superdive point "the Apple menu"                       # where Jev finds it and which control it snaps to
superdive run "open Calculator and compute 12 times 7"
superdive listen                                       # talk; each committed sentence runs
superdive bench                                        # capture fps; encode and Jev p50/p95 at 768 and 1024 px; hit-test; click
superdive bench --click off                            # without the clicks (they land on a small pad of the bench's own)
superdive benchmark --jev --groq --mlx                 # vision backends head to head on the same UI frame (plus Apple Vision OCR)
superdive bgcheck --app calculator                     # which background techniques work on an app launched without activation
superdive eval --dry-run                               # the 26-task macOS eval suite, offline
```

`superdive --help` lists every option.

## How it's built

The spec is in [issue #1](https://github.com/Siim/superdive/issues/1). The engine (`SuperdiveCore`) depends only on ports (Eyes, Accessibility, Reflexes, Brain, Hands, Guard). It is tested through one seam with scripted fakes; live checks run with `SUPERDIVE_LIVE=1`.

## License

[MIT](LICENSE). The licenses of the open-source software inside the app are in [THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt).
