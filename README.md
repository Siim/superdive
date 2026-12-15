<img src="assets/icon.svg" width="72" height="72" alt="">

# Superdive

**Talk to your Mac and watch it act.** Superdive is a fast, modular approximation of OpenAI's Skydive, built as a native macOS app from parts you already pay for:

| Part | What it does |
|---|---|
| **Ears**: ElevenLabs Scribe v3 Live | Streams your voice (and, if you turn it on, your computer's audio) to text in about 150 ms |
| **Reflexes**: TypeSafe Jev | Fast typed decisions over a live view of the screen: where is the target, is it visible, is the step done, is the screen ready, is the action risky. Each decision takes about 200 ms |
| **Brain**: Claude Code, Codex or Antigravity | Your own frontier model plans multi-step tasks and writes every piece of text. Jev picks the box; the Brain writes what goes in it |
| **Eyes**: ScreenCaptureKit | 24 fps capture with hardware JPEG in about 2 ms, sent only when a decision needs a frame |
| **Hands**: CGEvent + Accessibility | Clicks land at the centre of the real control under Jev's box |

Simple commands ("open Safari", "click Compose", "scroll down", "press command N") skip the Brain and finish in about one Jev round trip. Multi-step tasks call the Brain once, then run at Jev speed.

## Staying in control

- Move your mouse or press a key: Superdive pauses at once and goes on only when you press Resume (or, if you turn it on in Settings, once you let go for a few seconds).
- Press Escape twice within a second, or Stop on the HUD, to stop. Talk never stops a task: during one it pauses it for a spoken correction, and pressed again sends what you said.
- Sending, deleting, paying and posting wait for your explicit OK. Terminals, password managers and System Settings ask before every action.
- Superdive never reads or types into password fields, and pauses while one is active.
- Screen frames and audio stay in memory. The one exception is a single screenshot file for a Codex re-plan, which is deleted when Codex returns.

## Build

Requires macOS 26 or later on Apple silicon, and Xcode 27 (Swift 6.2 or later).

```sh
swift build && swift test
scripts/bundle.sh          # dist/Superdive.app and dist/superdive (the CLI)
```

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
