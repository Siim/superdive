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

- Move your mouse or press a key: Superdive pauses at once and never resumes on its own.
- Press Escape twice, or the shortcut again, to stop.
- Sending, deleting, paying and posting wait for your explicit OK. Terminals, password managers and System Settings ask before every action.
- Superdive never reads or types into password fields, and pauses while one is active.
- Screen frames and audio stay in memory. The one exception is a single screenshot file for a Codex re-plan, which is deleted when Codex returns.

## Build

Requires macOS 26 or later on Apple silicon, and Xcode 27 (Swift 6.2 or later).

```sh
swift build && swift test
scripts/bundle.sh          # dist/Superdive.app and dist/superdive (the CLI)
```

Keys are never stored in this repository. Paste them in Superdive's Setup window (saved in the Keychain), or for the CLI set `JEV_API_KEY` and `ELEVENLABS_API_KEY`, or put them in `~/.config/superdive/dev.env`.

## CLI

```sh
superdive point "the Apple menu"                       # where Jev finds it and which control it snaps to
superdive run "open Calculator and compute 12 times 7"
superdive listen                                       # talk; each committed sentence runs
superdive bench                                        # capture fps, encode and Jev latency
```

## How it's built

The spec is in [issue #1](https://github.com/Siim/superdive/issues/1). The engine (`SuperdiveCore`) depends only on ports (Eyes, Accessibility, Reflexes, Brain, Hands, Guard). It is tested through one seam with scripted fakes; live checks run with `SUPERDIVE_LIVE=1`.
