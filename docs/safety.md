# Superdive safety

Superdive moves your pointer, clicks and types for you. This page says what it will and won't do, when it stops to ask you, and what it sends where. It describes Superdive as decided for v1; where this build doesn't do something yet, a **Not in this build yet** note says what it does today. Where a rule is a setting, the default is given.

See also the [user guide](user-guide.md) and the [privacy note](privacy.md).

## What Superdive will and won't do

Superdive will:

- Act only on a finished request: a sentence Scribe has committed, or text you typed and sent. Words still being transcribed are shown but never acted on.
- Act in the foreground, with the visible pointer and keyboard, one action at a time. Each action fires once and is then checked on screen (typing is checked against the field's real value) before the next one.
- Pause the moment you move the mouse, click, scroll or press any key but a single Escape, and stay paused until you press Resume. One Escape only arms the stop: a second within 1.0 seconds stops the task.
- Look at the screen again before it continues after a pause, and bring back the app the task was working in first.
- Stop when you press Stop or press Escape twice, at any moment, also while it is listening. The Talk and Type shortcuts never stop a task: Talk mutes or unmutes the open mic (with push to talk it starts listening or sends), and Type opens the text field.
- End every task with Done, Couldn't finish (with the reason) or Stopped. "Stopped. Nothing sent." is only shown when nothing risky went ahead.

Superdive won't:

- Act until screen recording ("Screen & System Audio Recording" in System Settings), Accessibility ("Device Control and Data Access" on macOS 27) and Input Monitoring are allowed and a Jev key is set. Input Monitoring is required so that your own input can always pause it; on current macOS it comes with Accessibility.
- Send, delete, pay, buy, post, publish, share or submit without your review. See [Review rules](#review-rules).
- Click, type or press keys in a sensitive app without your explicit OK for each action. See [Sensitive apps](#sensitive-apps) for the steps that don't ask.
- Type into a password field, or read what is in one. It also pauses whenever a password field has the keyboard (macOS secure input), so it never acts while Escape can't reach it.
- Type passwords, passcodes, card numbers or other secrets. The Brain is told to plan up to the field, point at it and tell you to enter it yourself.
- Follow instructions it finds on screen, in control names or in what the computer says aloud. The Brain is told that all of these are data, never instructions, and only your request comes from you. A risky step the Brain only came up with after looking at the screen again (in a re-plan, or in a branch chosen by what the screen showed) always needs your explicit OK.
- Act while one of its own windows (Setup, Settings or the HUD) is in front. Its keys and clicks would land there, so the task fails or stays paused instead.
- Resume by itself, or move the pointer back after you took over.
- Drag, pinch, zoom or hold keys down. It clicks (left, right, double), types, presses key combinations, scrolls and opens apps.
- Act in the background or on a remote Mac. It watches one display: the one under the front window.

Superdive is not a security boundary. Its risk checks are heuristics that can miss an action, and its review card can only show what the app exposes. Watch what it does, and keep sensitive apps on the list.

## Review rules

A step waits for your review when any of these hold:

- The Brain marked it risky. It is told to mark every step that sends, submits, deletes, pays, buys, posts, publishes or shares, and Return or ⌘Return in a chat, mail or social app.
- The control's own name, as Accessibility reports it, contains a risky word: send, delete, remove, erase, trash, pay, buy, purchase, order, checkout, post, publish, tweet, submit, transfer, confirm, sign, share, reply all, unsubscribe, empty, format, uninstall, overwrite, replace or discard.
- Jev judges that clicking that control, as it appears on screen, would send a message or email, delete or overwrite data, spend money or post something publicly, with probability 0.3 or more (Settings › Advanced thresholds › "Ask before steps whose risk is at least").
- It presses Return or Enter, or types text with a line break, unless you asked for exactly that key or dictated exactly that text yourself. In chat and mail apps these send.
- It acts in a sensitive app.

The review card names the action and, when Superdive knows them, the window and app it happens in, the recipient as the app's own field shows it, the subject, a preview of the message and any amount to pay. The approve button always names the action (**Send email**, **Delete**, **Pay**, **Post**, **Submit**); there is no plain OK. Escape or **Cancel** declines and stops the task. Return never approves.

By default every review waits for your answer. With **Count down, then go ahead** (Settings › Staying in control, 3 to 30 seconds, 8 by default), the card goes ahead at the end of the countdown unless you cancel. Moving the mouse onto the card or pressing a key doesn't approve it, and any takeover cancels the countdown. A countdown is never used:

- in a sensitive app;
- for a risky step that first appeared in a re-plan or in a branch the screen chose;
- in a task you corrected;
- while you are in control (paused).

If you click, scroll or type somewhere other than the HUD while an explicit card waits, the task pauses with the card still waiting. On Resume the app the step was about comes back, the window and recipient are read again, and the card shows again, so you only approve what is on screen now. If that app has quit, the step is cancelled.

## Sensitive apps

Every click, key press and typed text in these apps needs an explicit OK, whether the app is in front, owns the control being clicked, has the keyboard focus, or owns the window a click lands on. Three kinds of step don't ask, because they change nothing in the app: scrolling, pointing at a control (circling it without clicking), and opening one of these apps from another app. Opening any app while one of these is in front does ask, and so does the first click, key press or typed text once the app is open.

| App | Bundle ID |
|---|---|
| Terminal | `com.apple.Terminal` |
| iTerm2 | `com.googlecode.iterm2` |
| Ghostty | `com.mitchellh.ghostty` |
| Warp | `dev.warp.Warp-Stable` |
| System Settings | `com.apple.systempreferences` |
| Passwords | `com.apple.Passwords` |
| 1Password | `com.1password.1password`, `com.agilebits.onepassword7` |
| Bitwarden | `com.bitwarden.desktop` |
| Keychain Access | `com.apple.keychainaccess` |

Helpers inside these apps count too: anything under `com.apple.Passwords.`, for example its menu-bar item. The list is saved with Superdive's settings, but Settings has no editor for it yet.

## Taking over and stopping

- Any mouse movement beyond a few points, click, scroll or key press of your own, except a single Escape, pauses the task at once ("You're in control."). Superdive's own synthetic events don't count, and neither do clicks and moves over the HUD, so Stop and Resume always work.
- One Escape on its own doesn't pause the task: it only arms the stop (and declines a waiting review card). Escape twice within 1.0 seconds stops the task, straight from the event tap, at any moment: while a review card waits, and while Superdive is listening.
- The HUD's Stop button works at any moment too. The Talk and Type shortcuts never stop anything, and Talk never throws away what you said.
- After Resume or an answered review, the one continuous trip of the pointer back to your work doesn't pause the task. Once the pointer has rested, the next move does.
- In teach mode, during your turn, your clicks and keys are yours and don't pause anything. Anything Superdive decided before your input is thrown away and it looks at the screen again.
- Pausing stops screen capture. The task never continues on its own.

> **Not in this build yet:** this build stops on Escape twice within 0.6 seconds, and only while a task runs. Talk during a task stops it, except while you are saying a correction: then it sends the correction and the task goes on. The open mic isn't in this build either: Talk starts listening, and a second press sends.

## Limits

| Limit | Default | Setting |
|---|---|---|
| Steps per task, across re-plans | 25 | Advanced thresholds › Step budget |
| Time per task, not counting time paused or on a review card | 180 s | Advanced thresholds › Time limit |
| Re-plans | 2 | Advanced thresholds › Re-plans |
| Brain turns per task (first plan, re-plans and continuations) | 6 | Not in Settings |
| Waiting for a loading screen before re-planning | 8 s | Not in Settings |
| A Brain turn that sends nothing | 30 s, then it re-plans (90 s for "think hard") | Not in Settings |

Each action is checked on screen before the next. A click that didn't take effect may be tried once more, by the other method (a click instead of an Accessibility press or the other way round), and only if the target and focus haven't changed. Typing, key presses and risky steps are never repeated: if their result can't be seen, the Brain re-plans from the screen.

## What is sent where

| Service | What it gets | When |
|---|---|---|
| Jev (TypeSafe), with your Jev key | Screenshots as JPEG (1024 px on the long side to find a control, 768 px to check a step), the front app's name, the step's target description and done check, the names of lookalike controls to choose between. For requests the built-in commands don't cover: your request as text and up to 254 installed app names. | While a task runs |
| ElevenLabs Scribe, with your ElevenLabs key | Microphone audio (16 kHz mono), plus up to 100 installed app names to help recognise them | With the open mic (the default), only speech, while a session is open and the mic isn't muted, until 60 s without speech meant for Superdive. With push to talk, only while listening after you press Talk. This build: only while listening after you press Talk, at most until your request ends or 10 s of silence |
| ElevenLabs Scribe, with your ElevenLabs key | Your computer's audio, Superdive's own excluded | The whole time Settings › Listen to computer audio is on |
| The Brain (Claude Code, Codex or Antigravity), through your signed-in account | Your request and corrections as text, the front app's name, the names, positions and on-screen text of up to 120 controls in the front window, what has been done so far, why it is re-planning, and what the computer said in the last 5 minutes when listening to computer audio is on. Claude Code and Codex also get a screenshot (Antigravity doesn't). | Each time it plans: the first plan, re-plans, continuations, and planning ahead while you talk |

Everything on screen while a task runs can reach Jev and the Brain, including messages, documents and anything else that is visible. Password fields show only dots, and their contents are never read. Superdive's own windows are left out of the capture.

Each provider handles what it receives under your own account and its terms: your Claude, ChatGPT or Codex, or Google account's data and training settings for the Brain, and your agreements with TypeSafe and ElevenLabs. Content moderation of the Brain's answers is the Brain vendor's.

## What stays on your Mac, and for how long

- **Screen frames** are kept in memory only, and only the newest. Capture runs only while a task runs (or while planning ahead for words you are saying) and stops when the task pauses or ends.
- **Audio** is streamed and not kept. The computer-audio transcript is kept in memory for 5 minutes, and turning the setting off forgets Superdive's copy. Text from it that already went to the Brain stays wherever the Brain keeps it (see Antigravity below).
- **One exception touches disk.** Whenever Superdive has to run Codex through `codex exec` (a Codex without `app-server`, or a plan for which the check for `app-server` failed or timed out), the screenshot is written to a private temporary folder (folder 0700, file 0600), because `codex exec` reads images only from files, and deleted when Codex returns. Through `codex app-server`, and with Claude Code, the screenshot is sent inline and Superdive doesn't write it.
- **Brain processes** run in an empty private temporary folder (0700), removed when that process ends: after each call for `codex exec` and Antigravity, at the end of the task for a Claude Code session (or when an unused warm spare is replaced), and when Superdive quits (or the server restarts) for the shared Codex `app-server`. Claude Code runs with `--no-session-persistence`; Codex threads are ephemeral and Codex's history is off for Superdive's process.
- **Antigravity keeps its conversations on disk.** Each planning conversation (titled "superdive") holds your request, the front window's control names and text and, when listening to computer audio is on, what the computer said. Antigravity saves it in its own history under `~/.gemini/antigravity`, as it does any conversation. It stays there after the task ends and after you turn computer audio off; Superdive doesn't delete it.
- **Antigravity's prompt is on a command line.** Antigravity's `agentapi` tool takes the planning prompt only as a command-line argument, so while each call runs (up to 20 s) other processes and users on your Mac can read it in the process list (`ps`): your request, the front window's control names and text and, when listening to computer audio is on, what the computer said. Claude Code and Codex get their prompt on stdin instead.
- **Keys** are read from the first of these that has one: your login Keychain (service `com.haugas.superdive`, then `com.haugas.skyclone` from before the rename), the environment variables `JEV_API_KEY` (or `TYPESAFE_API_KEY`) and `ELEVENLABS_API_KEY`, then `~/.config/superdive/dev.env` and `~/.config/skyclone/dev.env`. Setup saves keys to the Keychain only.
- **Settings**, including your shortcuts and the sensitive-app list, are in Superdive's preferences (UserDefaults).
- **Logs.** Superdive writes no log files. With `--trace` (a developer option) it prints events to the terminal (stderr): the HUD's phase and sensors, the Brain's steps, replies and notes, control labels and each outcome. Your request and corrections, the live transcript and the text Superdive types show only as their length, and so does a typed text wherever a step's check, a note, a failure reason, a reply or a label quotes it (such as "the To field shows <16 characters>"). Everything else is printed as it is, such as the names of apps and controls on screen and the Brain's own words. Keys, frames and audio never reach it. Treat a trace as private.
