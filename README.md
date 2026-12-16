<img src="assets/icon.svg" width="72" height="72" alt="">

# Superdive

**Talk to your Mac and watch it act.** Superdive is a fast, modular approximation of OpenAI's Skydive, built as a native macOS app from parts you already pay for:

| Part | What it does |
|---|---|
| **Ears**: ElevenLabs Scribe v3 Live | Streams your voice (with primary + secondary language or automatic multilingual code-switching, plus optional computer audio) to text in about 150 ms |
| **Reflexes**: TypeSafe Jev | Fast typed decisions over a live view of the screen: where is the target, is it visible, is the step done, is the screen ready, is the action risky. Each decision takes about 200 ms |
| **Brain**: Claude Code, Codex or Antigravity | Your own frontier model plans multi-step tasks and writes every piece of text (with Fast and Ultrafast speed tiers on Codex, and Fast mode on Claude Code). Jev picks the box; the Brain writes what goes in it |
| **Eyes**: ScreenCaptureKit | 60 fps capture with hardware JPEG in about 2 ms, sent only when a decision needs a frame |
| **Hands**: CGEvent + Accessibility | Clicks land at the centre of the real control under Jev's box |
| **Voice & captions**: ElevenLabs v4 + floating subtitles | Optional streaming spoken replies (`eleven_v4_turbo`) and Skydive-style bottom-center floating subtitles (customizable by voice in English or Estonian) |

Simple commands ("open Safari", "click Compose", "scroll down", "press command N") skip the Brain and finish in about one Jev round trip. Multi-step tasks call the Brain once, then run at Jev speed. Superdive also pairs directly with a running [T3 Code](docs/user-guide.md#t3-code) server (via pairing URL, auth code or on-screen QR scan) so you can list, start and steer T3 Code threads by voice.

## Guides

- [User guide](docs/user-guide.md): setup, talking and typing, the HUD, review cards, taking over and stopping, corrections, settings and troubleshooting.
- [Safety](docs/safety.md): what Superdive will and won't do, when it asks you, sensitive apps, limits, what is sent where and what stays on disk.
- [Privacy](docs/privacy.md): who gets what, and why the Brain follows your own Claude, Codex or Antigravity data and training settings.

## Staying in control

- Move your mouse or press a key (one Escape alone only arms the stop): Superdive pauses at once and goes on only when you press Resume (or, if you turn it on in Settings, once you let go for a few seconds).
- Press Stop or Escape twice (within 1.0 seconds) to stop, at any moment. Talk never stops a task: with the open mic, the default voice mode, it mutes or unmutes; with push to talk it starts listening (during a task it pauses the task for a spoken correction) and, pressed again, sends what you said.
- Sending, deleting, paying and posting show a review card as soon as the step is located. By default, first-plan cards count down for 5 seconds and go ahead unless you cancel (switch to "Ask me every time" in Settings › Staying in control); payments, new recipients, multi-item deletes, re-plans and sensitive apps always wait for your explicit OK ([Safety](docs/safety.md#review-rules)). In terminals, password managers and System Settings every click, key press and typed text waits for your explicit OK.
- Superdive never reads or types into password fields, and pauses while one is active.
- In background mode (optional, off by default in Settings › Background mode): only input in that app pauses Superdive, the HUD's Stop button always works, and Superdive never types into the app you're in.
- Screen frames and audio stay in memory. The one exception is when Superdive has to run Codex through `codex exec` (a Codex without `app-server`, or when the check for it fails): the screenshot then goes in a private temporary file that is deleted when Codex returns.
- The Brain runs through your own signed-in Claude Code, Codex or Antigravity, so its data and training settings are your account's. See [Privacy](docs/privacy.md).

## Build

Requires macOS 26 or later on Apple silicon, and Xcode 27 (Swift 6.2 or later).

```sh
swift build && swift test
scripts/bundle.sh          # dist/Superdive.app and dist/superdive (the CLI)
```

`bundle.sh` signs with your Developer ID when you have one, so macOS keeps Superdive's permissions across rebuilds; at launch Superdive asks for each missing one, Screen Recording first, then Accessibility.

Keys are never stored in this repository. Paste them in Superdive's Setup window (saved in the Keychain, where the CLI reads them too), or set `JEV_API_KEY` and `ELEVENLABS_API_KEY`, or put them in `~/.config/superdive/dev.env`. Keys saved under the old Skyclone names (com.haugas.skyclone, ~/.config/skyclone/dev.env) still work. The first time the CLI reads a key the app saved, macOS asks whether it may; choose Always Allow. An ad-hoc signed build asks again after each rebuild.

To see where time goes, turn on Settings › Show the debug strip in the HUD: it shows the last decision's observe, Jev and act times, how long the Brain took to send its first step, and the task's Jev tokens.

The app takes `--run "<request>"` to start a task at launch (for automation), `--brain claude-code|codex|antigravity|none` to override the Brain for one launch, `--audio-file <path>` to make the Talk shortcut play that file into Scribe instead of opening the mic (make one silently with `say -o cmd.aiff "open Calculator"`), `--capturable` to keep its own windows in screen captures, and `--demo` to play a scripted session without the engine.

## CLI

```sh
superdive point "the Apple menu"                       # where Jev finds it and which control it snaps to
superdive run "open Calculator and compute 12 times 7"
superdive listen                                       # talk; each committed sentence runs
superdive bench                                        # capture fps; encode and Jev p50/p95 at 768 and 1024 px; hit-test; click
superdive bench --click off                            # without the clicks (they land on a small pad of the bench's own)
```

## How it's built

The spec is in [issue #1](https://github.com/Siim/superdive/issues/1). The engine (`SuperdiveCore`) depends only on ports (Eyes, Accessibility, Reflexes, Brain, Hands, Guard). It is tested through one seam with scripted fakes; live checks run with `SUPERDIVE_LIVE=1`.
