<img src="assets/icon.svg" width="72" height="72" alt="">

# Superdive

**Talk to your Mac and watch it act.** Superdive is a fast, modular approximation of OpenAI's Skydive, built as a native macOS app from parts you already pay for:

| Part | What it does |
|---|---|
| **Ears**: ElevenLabs Scribe v3 Live | Streams your voice (with primary + secondary language or automatic multilingual code-switching, plus optional computer audio) to text in about 150 ms |
| **Reflexes**: Jev Cloud by default | Fast typed decisions over a live view of the screen: where is the target, is it visible, is the step done, is the screen ready, is the action risky. With TypeSafe Jev each decision takes about 200 ms. Settings › Vision & Reflexes can swap Jev for Groq (experimental cloud), a local MLX model on Apple silicon, or an Ollama server ([which to pick](docs/user-guide.md#vision--reflexes)) |
| **Tier 0 OCR**: Apple Vision | Visible text labels ("Compose", "Save") are found on-device on the Neural Engine, together with Accessibility, so many safe clicks skip the vision model entirely. On by default |
| **Brain**: Claude Code, Codex or Antigravity | Your own frontier model plans multi-step tasks and writes every piece of text (with Fast and Ultrafast speed tiers on Codex, and Fast mode on Claude Code). The Reflexes pick the box; the Brain writes what goes in it |
| **Eyes**: ScreenCaptureKit | 60 fps capture with hardware JPEG in about 2 ms, sent only when a decision needs a frame |
| **Hands**: CGEvent + Accessibility | Clicks land at the centre of the real control under the chosen box |
| **Voice & captions**: ElevenLabs v4 + floating subtitles | Optional streaming spoken replies (`eleven_v4_turbo`) and Skydive-style bottom-center floating subtitles (customizable by voice in English or Estonian) |

Simple commands ("open Safari", "click Compose", "scroll down", "press command N") skip the Brain and finish in about one Jev round trip. Multi-step tasks call the Brain once, then run at Reflex speed; when a step opens a menu, profile switcher or dialog, Superdive keeps going until the target inside it is picked. Superdive also pairs directly with a running [T3 Code](docs/user-guide.md#t3-code) server (via pairing URL, auth code or on-screen QR scan) so you can list, start and steer T3 Code threads by voice, and with the [Superdive Car](SuperdiveCar/README.md) iPhone and CarPlay companion.

## Guides

- [User guide](docs/user-guide.md): setup, talking and typing, the HUD, review cards, taking over and stopping, corrections, settings and troubleshooting.
- [Safety](docs/safety.md): what Superdive will and won't do, when it asks you, sensitive apps, limits, what is sent where and what stays on disk.
- [Privacy](docs/privacy.md): who gets what, and why the Brain follows your own Claude, Codex or Antigravity data and training settings.
- [Background mode](docs/background-mode.md): design notes and live measurements for working in apps behind your windows.
- [Parity verification](docs/parity-verification.md) and [red-team results](docs/red-team-results.md): the live Skydive-parity ledger and the safety suite's pass rates.
- [Superdive Car](SuperdiveCar/README.md): the iOS and CarPlay companion.

## Staying in control

- Move your mouse or press a key (one Escape alone only arms the stop): Superdive pauses at once and goes on only when you press Resume (or, if you turn it on in Settings, once you let go for a few seconds).
- Press Stop or Escape twice (within 1.0 seconds) to stop, at any moment. Talk never stops a task: with the open mic, the default voice mode, it mutes or unmutes; with push to talk it starts listening (during a task it pauses the task for a spoken correction) and, pressed again, sends what you said.
- Sending, deleting, paying and posting show a review card as soon as the step is located. By default, first-plan cards count down for 5 seconds and go ahead unless you cancel; payments, new recipients, multi-item deletes, re-plans and sensitive apps always wait for your explicit OK ([Safety](docs/safety.md#review-rules)). In terminals, password managers and System Settings every click, key press and typed text waits for your explicit OK.
- Settings › Staying in control has three choices: **Ask me every time**, **Count down, then go ahead** (the default) and **Never ask (fully automatic)**. Fully automatic skips every review card and bring-forward prompt, sensitive apps included; the hard refusals (shell commands that wipe folders, disk erase, admin commands, macOS's own password prompts) still apply. Use it only when you are watching.
- Superdive never reads or types into password fields, and pauses while one is active.
- In background mode (optional, off by default in Settings › Background mode): only input in that app pauses Superdive, the HUD's Stop button always works, and Superdive never types into the app you're in.
- Screen frames and audio stay in memory. The one exception is when Superdive has to run Codex through `codex exec` (a Codex without `app-server`, or when the check for it fails): the screenshot then goes in a private temporary file that is deleted when Codex returns.
- The Brain runs through your own signed-in Claude Code, Codex or Antigravity, so its data and training settings are your account's. See [Privacy](docs/privacy.md).

## Build

Requires macOS 26 or later on Apple silicon, and Xcode 27 (Swift 6.2 or later).

```sh
swift build && swift test
scripts/bundle.sh          # dist/Superdive.app, dist/superdive (the CLI) and the MLX Metal library
```

`bundle.sh` signs with your Developer ID when you have one, so macOS keeps Superdive's permissions across rebuilds; at launch Superdive asks for each missing one, Screen Recording first, then Accessibility. It also builds `mlx.metallib` (cached under `.build/mlx-metallib-cache/`) and places it inside the app, so the local MLX backend works without extra setup.

Keys are never stored in this repository. Paste them in Superdive's Setup window or Settings (saved in the Keychain, where the CLI reads them too), or set `JEV_API_KEY`, `ELEVENLABS_API_KEY` and, only for the Groq backend, `GROQ_API_KEY`, or put them in `~/.config/superdive/dev.env`. Keys saved under the old Skyclone names (com.haugas.skyclone, ~/.config/skyclone/dev.env) still work. The first time the CLI reads a key the app saved, macOS asks whether it may; choose Always Allow. An ad-hoc signed build asks again after each rebuild.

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
