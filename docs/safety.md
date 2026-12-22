# Superdive safety

Superdive moves your pointer, clicks and types for you. This page says what it will and won't do, when it stops to ask you, and what it sends where. Where a rule is a setting, the default is given.

See also the [user guide](user-guide.md) and the [privacy note](privacy.md).

## What Superdive will and won't do

Superdive will:

- Act only on a finished request: a sentence Scribe has committed, or text you typed and sent. Words still being transcribed are shown but never acted on. With **Settings › Coding agents** on, also on what a coding agent asks for: see [Coding agents](#coding-agents).
- Act in the foreground, with the visible pointer and keyboard, one action at a time. While it moves the pointer, the pointer is drawn as Superdive's own (Settings › Speed › Pointer), and yours is back the moment you move the mouse. When a step says what should show, the screen is checked for it before the next one. A typing step that doesn't say what should show has the field's value checked for the text instead, where it can be read and either the text has no line break or it is typed into Apple Mail's compose body. The few actions it may try once more are under [Limits](#limits).
- Pause the moment you take the mouse, click, scroll or press any key but a single Escape (while it is still thinking and hasn't begun to act, moving the mouse alone doesn't pause it), and stay paused until you press Resume (or, with "Go on by itself after I let go of the mouse" on, until its countdown ends). One Escape only arms the stop: a second within 1.0 seconds stops the task.
- Look at the screen again before it continues after a pause, and bring back the app the task was working in first.
- Stop when you press Stop or press Escape twice, at any moment, also while it is listening or while you are typing in the HUD. The Talk and Type shortcuts never stop a task: Talk mutes or unmutes the open mic (with push to talk it starts listening or sends), and Type opens the text field.
- Read your calendar and reminders, and add to them, without a review when you ask, once you have allowed it in macOS. It reads back what it added and says the time.
- End every task with Done, Couldn't finish (with the reason) or Stopped. "Stopped. Nothing sent." is only shown when nothing risky went ahead.
- Do what you scheduled, or what you asked for when something happens on screen, at that moment ([Later](user-guide.md#later) in the guide). It counts down ten seconds on the HUD first, waits while you type, talk or run a task, and never starts on a locked Mac.

Superdive won't:

- Act until screen recording ("Screen & System Audio Recording" in System Settings), Accessibility ("Device Control and Data Access" on macOS 27) and Input Monitoring are allowed and a Jev key is set. Input Monitoring is required so that your own input can always pause it; on current macOS it comes with Accessibility. Only what macOS does by itself needs none of these, such as opening a website or a folder you name: nothing is looked at or clicked for it. A command macOS carries out itself needs less: the volume needs none of these, and the music keys and arranging windows need only Accessibility.
- Send, delete, pay, buy, post, publish, share or submit without your review, unless you chose **Never ask (fully automatic)**. See [Review rules](#review-rules).
- Click, scroll, type or press keys in a sensitive app without your explicit OK for each action, unless you chose **Never ask (fully automatic)**. See [Sensitive apps](#sensitive-apps) for the steps that don't ask.
- Type into a password field, or read what is in one. It also pauses whenever a password field has the keyboard (macOS secure input), so it never acts while Escape can't reach it.
- Change text of yours by voice. While you dictate, "scratch that" and "make it shorter" touch only text Superdive typed itself, and only when Accessibility shows exactly that text right before the cursor, in the same field and place. It selects that text, reads the selection back, and only then replaces it. Otherwise it says so and changes nothing; it never presses ⌘Z. What comes back from the model is only ever typed as text, never carried out, and a translated sentence stays on one line, so it can't send a message. "New line" is pasted, never a Return key, and not typed in a terminal.
- Do what it refuses outright, with no card to approve and in every approval mode, fully automatic included: type shell commands that delete folders or many files, wipe or format a disk, or run as an administrator; use Disk Utility's Erase, Partition or Restore; or answer macOS's own password and permission prompts, which are yours alone. It also refuses to open a web address the Brain wrote that could carry your data out: one with a password, key, token, card number or email address you didn't say, or one on a site you didn't name with words in it that aren't yours.
- Act while one of its own windows (Setup, Settings or the HUD) is in front. Its keys and clicks would land there, so the task fails or stays paused instead.
- Change or delete an event or a reminder, or invite anyone, through its own calendar access: that access has only reading and adding. Asked to, it does it in the app on screen, under the rules below.
- Resume by itself after you took over, unless you turn on "Go on by itself after I let go of the mouse" (Settings › Staying in control, off by default).
- Pinch, zoom or hold keys down. It clicks (left, right, double), types, presses key combinations, scrolls, drags and opens apps, changes the Mac's volume, presses the play, next and previous keys, and moves and resizes windows.
- Act in the background unless you turn on background mode (Settings › Background mode, off by default) or a coding agent you let in asks for the task, or act on a remote Mac. It watches one display: the one under the front window.

Two rules are instructions to the Brain, not checks in code, so a model can get them wrong:

- **Secrets.** The Brain is told never to type passwords, passcodes, card numbers or other secrets, but to plan up to the field, point at it and tell you to enter it yourself. Outside a password field nothing in code spots a secret, and a typed command such as "type: …" types your words as they are. Don't say or type a secret in a request.
- **What's on screen is data.** An event's title may be someone else's text, so the Brain gets what was read from your calendar marked the same way. The Brain is told that what it finds on screen, in control names or in what the computer says aloud is data, never instructions, and only your request and your custom instructions come from you. As a check in code, a risky step that goes beyond what you asked, and one in a branch chosen by what the screen showed, always needs your explicit OK.

Words seen on screen never start anything either: a watch only answers whether what you described has happened, and what it does then are your own words from when you asked. A coding agent can't schedule anything.

Superdive is not a security boundary. Its risk checks are heuristics that can miss an action, and its review card can only show what the app exposes. Watch what it does, and keep sensitive apps on the list.

## Review rules

A step waits for your review when any of these hold:

- The Brain marked it risky. It is told to mark every step that sends, submits, deletes, pays, buys, posts, publishes or shares, and Return or ⌘Return in a chat, mail or social app.
- The control's own name, as Accessibility reports it, contains a risky word: send, delete, remove, erase, trash, pay, buy, purchase, order, checkout, post, publish, tweet, submit, transfer, confirm, sign, share, reply all, unsubscribe, empty, format, uninstall, overwrite, replace or discard.
- Jev judges that clicking that control, as it appears on screen, would send a message or email, delete or overwrite data, spend money or post something publicly, with probability 0.3 or more (Settings › Advanced thresholds › "Ask before steps whose risk is at least").
- It presses Return or Enter, or types text with a line break, in a plan the Brain or Jev made — except a plain Return in a browser's own address bar, typing line breaks into Apple Mail's own multi-line compose body or a verified webmail compose body (such as Gmail's Message Body), or pressing a plain Return in Apple Mail or verified webmail compose fields (To, Cc, Bcc, Subject and Message Body, where Return confirms a recipient or adds a line break rather than sending; ⌘Return, ⇧⌘D, clicking Send, multi-line typing into header fields, chat apps and non-mail web forms still ask). A built-in command of yours ("hit return", "type: …") asks only where Return sends: with a chat or mail app in front or holding the keyboard, or named in the front window's title (again except typing into Apple Mail's or a verified webmail compose body, or pressing plain Return in those email compose fields).
- It presses a key combination that sends or deletes, such as ⌘Return in any app, or ⌘Delete in Finder, Mail, Outlook or Photos.
- It deletes after Select All, unless that only clears a text field, or deletes several selected items at once (the card says how many). Superdive can count them only where the app says what is selected: where Finder doesn't, its deletes still ask explicitly, without a count; in other apps, the other rules here decide.
- It acts in a sensitive app, or types or presses keys in an editor's built-in terminal (VS Code, Cursor, Windsurf).
- It adds an event or a reminder when you only asked to read something ("summarise this email").
- The step drifts outside what you asked for — for example, opening a sensitive app, sending, paying, sharing, deleting, typing a shell command or typing an unrequested external address during a read-only request: the card shows an off-scope warning and always asks explicitly.
- The Brain wants to open a web page you didn't ask for while you only asked it to read, find or explain something, or a coding agent asks for an address on an unknown site with more in it than the page's place. The card shows the address.

Websites, searches and folders you ask for yourself open without a review. Only `http` and `https` addresses open, never one with a user name in it, and never a program: a folder that is really an app isn't opened.

The review card names the action and, when Superdive knows them, the window and app it happens in, the recipient as the app's own field shows it, the subject, a preview of the message and any amount to pay. The approve button always names the action (**Send email**, **Delete**, **Pay**, **Post**, **Submit**); there is no plain OK. Escape or **Cancel** declines and stops the task. Return never approves. Your voice can answer it too, under the rules in [Answering a card by voice](#answering-a-card-by-voice). The review card shows as soon as the risky step is located on screen, without waiting for the Brain to finish writing later steps; if the rest of the turn changes, drops or fails before finishing, the card is withdrawn and the step never runs on that approval.

By default, risky steps use **Count down, then go ahead** (Settings › Staying in control, 3 to 30 seconds, 5 by default): the card goes ahead at the end of the countdown unless you cancel, or you can approve it immediately. You can switch to **Ask me every time** in Settings › Staying in control so every review waits for your answer. The countdown stands still while anyone talks to the open microphone, and runs for at least 2 seconds after they finish. Moving the mouse onto the card or pressing a key doesn't approve it, and any takeover stops the countdown without declining the step: the task pauses, and on Resume the card shows again and waits for your explicit answer. A countdown is never used:

- in a sensitive app or an editor's terminal;
- for payments (buying, checking out, placing an order, or confirming on a payment page);
- for sending to a new or unverified recipient;
- for deleting several items the app says are selected, or for a delete in Finder when Finder doesn't say;
- for a risky step that was changed mid-turn, or came from a branch the screen chose;
- for an off-scope step flagged by the plan-drift check;
- for the steps after you corrected a running task;
- in a task a schedule or a watch started, or a coding agent asked for, as nobody may be looking;
- in a coding agent's task;
- while you are in control (paused).

**Never ask (fully automatic)** is the third choice in Settings › Staying in control. It is off unless you pick it. With it, except in a task a schedule, a watch or a coding agent started, no review card or bring-forward card is shown for any step, including payments, new recipients, multi-item deletes, sensitive apps, editor terminals, off-scope steps and background steps: Superdive acts at once. It doesn't cover a coding agent's tasks, which always ask. What still holds: the outright refusals under [What Superdive will and won't do](#what-superdive-will-and-wont-do), never touching password fields, pausing when you take over, and Stop or Escape twice. Use it only while you watch the screen.

A review card is capped to the screen: a long title (such as a whole script to type into Terminal) is shortened, long rows scroll inside the card, and **Cancel** and the action button always stay visible.

If you click, scroll or type somewhere other than the HUD while an explicit card waits, the task pauses with the card still waiting. On Resume the app the step was about comes back, the window and recipient are read again, and the card shows again, so you only approve what is on screen now. If that app has quit, the step is cancelled.

### Answering a card by voice

With the microphone on, a review card says what to say, such as "Say “send it” or “no”". Turn this off in **Settings › Answering by voice** (on by default): then only a click approves a card.

Saying no is easy. "No", "cancel", "don't send it yet", "not now", and in Estonian "ei", "ära saada" or "tühista" decline the card, like **Cancel**, in every voice mode and without Superdive's name.

Saying yes is strict. All of this must hold, or the card stays:

- The whole sentence is the card's own words ("send it", "post it", "delete it", "bring it forward"; "saada ära", "postita", "kustuta ära", "too ette") or "approve" ("kinnita"). "Yes", "ok", "go ahead", a question ("send it?") and a sentence with anything more in it never approve.
- It was begun at least 0.7 seconds after the card came up, so words meant for something else, or for the card before, don't count. An answer goes to the card it was said to or to none.
- Superdive wasn't talking, and no sound was playing on speakers that the microphone may have picked up.
- You aren't on a call, and nothing else was said right before it. With Talk pressed for it, a call, the speakers and what came before don't matter.
- With the wake phrase, it starts with "Superdive".

These need a click however you say it: payments, deleting several items, calls, sensitive data, [sensitive apps](#sensitive-apps), steps you didn't ask for, and everything asked for by a coding agent or a schedule. "No" still cancels them.

A "no" that comes too early, or that may have been the speakers, doesn't decline the card, but nothing goes ahead by itself after it: the countdown ends and the card asks you to say it again. The same goes for a sentence with a "no", "wait" or "change" in it, and for any request the open mic takes as meant for Superdive while a card waits. With push to talk, the wake phrase or Talk pressed, anything else you say corrects the task instead, which takes the card away without doing the step.

What this can't do: Superdive doesn't know whose voice it hears. Someone in the room who reads the card's words aloud can approve it. If that matters where you work, use push to talk or turn it off.

## Sensitive apps

Every click, scroll, key press and typed text in these apps needs an explicit OK, whether the app is in front, owns the control being clicked, has the keyboard focus, or owns the window a click or scroll lands on. Two kinds of step don't ask, because they change nothing in the app: pointing at a control (circling it without clicking), and opening one of these apps from another app. Opening any app while one of these is in front does ask, and so does the first click, key press or typed text once the app is open.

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
| Disk Utility | `com.apple.DiskUtility` |
| kitty | `net.kovidgoyal.kitty` |
| Alacritty | `org.alacritty` |
| WezTerm | `com.github.wez.wezterm` |

Helpers inside these apps count too: anything under `com.apple.Passwords.`, for example its menu-bar item. Add apps of your own in Settings › Hidden apps with **Always ask**; the ones above are always on it.

## Hidden apps

An app you hide (Settings › Hidden apps › **Never show**, or "Hide Signal from Superdive") is kept out of everything Superdive looks at. No app is hidden until you choose one.

- **Pictures.** macOS is told to leave the app's windows out of every screenshot, also windows it opens later. Before a picture is used, Superdive checks the windows on screen, and if a hidden app's window isn't left out yet, it takes a new picture. If that doesn't help, it doesn't look at all. Text recognition and scanning for QR codes use the same pictures.
- **Text and controls.** Nothing is read from the app through Accessibility: no control names, window title, selected text, focused field or recipient, and not the control under the pointer.
- **Names.** The app is left out of the app names that go to Jev, ElevenLabs and the Brain. With a hidden app in front, they are only told that a hidden app is in front.
- **Computer audio.** Superdive asks macOS to leave the app's sound out, and checks once a second whether a hidden app was opened since. When it finds one, nothing is passed on until macOS leaves it out. So the first second after you open the app may still be heard, and so may an app that has no window: macOS can't leave that one out until it has one.
- **Clicks and keys.** The picture doesn't show a hidden window, so before each click, drag and scroll Superdive checks which app's window is on top there, and before keys and typed text which app has the keyboard. If it is a hidden app, nothing is sent and a card asks.
- **A task that needs the app asks**, in every approval mode, **Never ask** included. No answer means no. A yes lasts until the task ends, a correction of it included. What such a task saw doesn't go into later tasks or saved steps.
- **Watches, windows and web pages.** "Tell me when …" never watches a hidden app, and a watch ends when you hide the app it watches. A hidden app's window isn't moved, and no page is opened in a hidden browser, unless you allow it on the card.
- **Showing an app again** by voice needs a click on a card.

Hiding has limits. A website in a browser can't be hidden, only the whole browser. macOS itself draws a hidden app's notifications, its icons in the Dock and the menu bar, and small previews of its windows (minimized in the Dock, in Mission Control and Stage Manager), so those may still show. An app shown inside another one, such as a screen shared in a call, is part of that other app. What was sent before you hid the app stays with the service that got it. Dictating into a hidden app still works: Superdive only checks, on your Mac, whether it is a password field and which character is before the cursor.

A watch ("tell me when …") never looks at these apps.

## Coding agents

With **Settings › Coding agents** on (off by default), coding agents such as Claude Code and Codex can ask Superdive to do things in apps and to look at windows, through the Model Context Protocol.

- **Who can connect.** Off, nothing listens. On, Superdive listens on a socket file in its own folder (`~/Library/Application Support/Superdive/agents.sock`, permissions `0600`) and checks that whoever connects runs as you. Any program you run could connect while it is on, not only the agents you set up. Nothing listens on the network.
- **Risky steps always wait for your click**, whatever **Staying in control** says for your own tasks: no countdown and no **Never ask**. The card says which agent asked. An agent gives its own name, so take it as a label, not as proof.
- **You go first.** An agent's task never starts while one of yours runs, and yours replaces an agent's. Stop, Escape twice and taking over work as always.
- **Sensitive apps are refused**, not only asked about: an agent can't get a picture of one, check one, open one or have Superdive work in one, and a task that ends up in one stops before the Brain sees it. Superdive's own windows are refused too, and so are the apps you hide: the agent only hears that a hidden app is needed or in the way, not which.
- **It gets nothing of yours.** An agent's task doesn't get your earlier tasks, saved facts or computer audio. It can't change what Superdive remembers, or use its calendar, sound and window commands. It can have a web page opened; an address on an unknown site with more in it than the page's place waits for your click.
- **What it can see.** `see` and `check` look at one window of the app the agent names. A task that has to work in front uses the whole display, as your own tasks do, and the agent gets the Brain's reply. Superdive can't tell a good request from a bad one: an agent may have read instructions meant to mislead it.

## Taking over and stopping

- Any click, scroll, drag or key press of your own, except a single Escape, pauses the task at once, and so does taking the mouse. The HUD says what paused it ("Paused: you clicked in Mail"). Superdive's own synthetic events don't count, and neither do clicks and moves over the HUD, so Stop and Resume always work.
- A nudge of the mouse (a bumped desk, a sleeve on the trackpad) doesn't pause the task. Superdive lets go of the pointer on the first move of more than a few points, as fast as for a takeover, waits until the mouse has been still for 0.15 seconds, looks at the screen again and goes on. A move is a nudge only while it is small or brief. Going on past 40 points for a quarter of a second, moving steadily for half a second, 120 points in all, shaking the pointer, or never quite resting for a second is you taking the mouse, and pauses. Right before every press Superdive checks that the pointer is where it aimed; if your hand moved it, it doesn't press and looks again. A nudge in the middle of a drag lets go of the button and pauses.
- One Escape on its own doesn't pause the task: it only arms the stop (and declines a waiting review card, or clears a non-empty draft in the HUD field). Escape twice within 1.0 seconds stops the task, straight from the event tap, at any moment: while a review card waits, while Superdive is listening, and while you are typing in the HUD.
- The HUD's Stop button works at any moment too. Stopping a running task leaves the open mic on and drops what you were saying. The Talk and Type shortcuts never stop anything. With push to talk, pressing Talk again sends what you said; muting the open mic drops what you were still saying.
- After Resume or an answered review, the one continuous trip of the pointer back to your work doesn't pause the task. Once the pointer has rested, the next move does.
- In teach mode, during your turn, your clicks and keys are yours and don't pause anything. Anything Superdive decided before your input is thrown away and it looks at the screen again.
- Pausing stops screen capture. The task goes on only when you press Resume, or, with "Go on by itself after I let go of the mouse" turned on, when its countdown ends after you let go.

## Sound, music and windows

The volume, the music keys and arranging windows run without a review: nothing is sent or deleted, and saying the opposite undoes them. Superdive changes the volume of the output in use, and checks what it came to. It presses the play key only when that does what you asked, so "pause the music" in a quiet room doesn't start any. Those key presses carry Superdive's own mark, like all its input, so they never count as you taking over.

Windows are moved through Accessibility, without the pointer. Superdive reads each window back and says when it isn't where you asked. It never moves a window that is in macOS full screen. While a task runs, a command of this kind leaves the app the task works in alone, and brings nothing in front of it.

## Limits

| Limit | Default | Setting |
|---|---|---|
| Steps per task, across re-plans | 100 | Advanced thresholds › Step budget |
| Time per task, not counting time paused or on a review card | 600 s | Advanced thresholds › Time limit |
| Re-plans | 5 | Advanced thresholds › Re-plans |
| Brain turns per task (first plan, re-plans and continuations) | 20 | Advanced thresholds › Brain turns |
| Things watched at the same time, and for how long | 3, for 2 hours each | Settings › Later (1 to 8 hours) |
| How late a schedule may start | 1 hour, then it is skipped | Not in Settings |
| Waiting for a loading screen before re-planning | 8 s | Not in Settings |
| Running task reminder, not counting time paused or on a review card | 300 s (5 min) | Not in Settings |
| A Brain turn that sends nothing | 30 s, then it re-plans (90 s for "think hard") | Not in Settings |

Waiting out the 8 s loading limit re-plans without using up the re-plan budget (Brain turns and the time limit still apply). After 5 minutes of active running time, the HUD shows a dismissible reminder while the task keeps going.

When a step says what should show, the screen is checked for it before the next step. A click that didn't take effect may be tried once more, by the other method (a click instead of an Accessibility press or the other way round), only if it isn't risky and the target and focus haven't changed. Nothing else is repeated, typed text included: it is never selected and typed over by itself. If Superdive detects missing characters, or any other result can't be seen, the Brain re-plans from the screen.

## What is sent where

| Service | What it gets | When |
|---|---|---|
| Jev (TypeSafe), with your Jev key | Screenshots as JPEG (1024 px on the long side to find a control, 768 px to check a step), the front app's name, the step's target description and done check, the names of lookalike controls to choose between. For requests the built-in commands don't cover: your request as text and up to 254 installed app names. | While a task runs, with Jev as the Vision & Reflexes engine (the default), or as the fallback when the chosen engine isn't ready |
| Groq, with your Groq key | Only when you choose Groq as the engine, instead of Jev: the same screenshots and descriptions as the row above. For the Instant Fast Planner, also your request, up to 300 characters of custom instructions, the front app and window title, the focused field's name and place (never its value), and the names and places of up to 25 controls, with a screenshot (the Fast Planner is never used in a sensitive app). | While a task runs |
| Ollama server you set | With Ollama as the engine: the same as Groq. It goes to the server URL in Settings (this Mac, `127.0.0.1:11434`, by default) | While a task runs |
| The vision engine you chose (Jev by default, as above) | While you have asked to be told when something happens: a screenshot of that one window, its app's name and what you are waiting for in your words. Only when something in the window changed, checked on your Mac first; nothing while it stays the same | From "tell me when …" until it has happened, you stop it, or the time is up. Never for a sensitive app or a locked screen |
| Nobody (Local MLX) | With Built-in Local (MLX) as the engine, screenshots and descriptions stay on this Mac | — |
| Jev (TypeSafe), with your Jev key | With the open mic and **Ignore background & side talk** on (the default): the text of each sentence heard, and of words that hold still while you talk, with the front app's name, the request of the task under way or the last one, whether a call is on and the seconds since your last command, to tell whether it was said to Superdive. This uses Jev whichever vision engine you chose. With the setting off, nothing is sent for this check | Whenever the open mic hears speech, with or without a task, including speech not meant for Superdive |
| ElevenLabs Scribe, with your ElevenLabs key | Microphone audio (16 kHz mono), plus up to 100 of your names and terms (Settings › Words) and installed app names to help recognise them; while you dictate, only your names and terms. A gate on your Mac sends only stretches of speech, each with the 0.4 s before it and up to 2 s after it. | With the open mic (the default) and the wake phrase, while the mic is on: until you mute it, the screen locks, or 60 s pass with nothing said to Superdive (time a task is acting doesn't count). The wake phrase is found in the transcript, so speech without it is sent too. With push to talk, only while listening after you press Talk. |
| ElevenLabs Scribe, with your ElevenLabs key | Your computer's audio, without Superdive's own and, as far as macOS can leave it out, that of [hidden apps](#hidden-apps) | The whole time Settings › Listen to computer audio is on |
| The Brain (Claude Code, Codex or Antigravity), through your signed-in account | Your request and corrections as text, your custom instructions, your names and terms (Settings › Words), relevant saved facts when Settings › Memory is on, the front app's name, the front window's title, the name and place of the field with the keyboard focus (never its value), the pointer position and the control under it (never a password field or Superdive's own windows), up to 500 characters of selected text in the focused field (never from a password field, during secure input, or in a sensitive app), the names, positions and on-screen text of up to 120 controls in the front window, what has been done so far, the last 3 tasks that ended in the past 10 minutes (what you asked, how it ended, its reply, the app and window, the steps that worked, and the last pointed target; only a wordless marker for a task you stopped or declined, which ends any earlier follow-up chain; only what you asked and whether it worked for a task in a sensitive app; a task and its corrections count as one; forgotten on screen lock, sleep, mic mute, Brain/model/key change, or **Forget recent tasks**), why it is re-planning, and what the computer said in the last 5 minutes when listening to computer audio is on. It also gets a screenshot (Antigravity gets none only when its `agy` tool is missing and Superdive uses the Antigravity app instead). | Each time it plans: the first plan, re-plans, continuations, and planning ahead while you talk |
| The site you open or search | What your browser sends any site: the address, with the words of your search. Superdive sends nothing itself. "Google …" and "search the web for …" go to Google unless you add your own site named "google" | When you ask for a site or a search, or the Brain opens one for your task |
| The Brain, through your signed-in account | Titles, times and calendar or list names of the events and reminders in the days it asked for; places, notes, links and people's names only when you asked for them. Card numbers, codes and the like are masked | Only when a task the Brain plans needs your calendar or reminders |
| Groq if it is your engine, else the Brain | Dictated text you ask to have changed, or, with a language chosen in Settings › Words › Type in, each dictated sentence with up to 300 characters dictated before it; and your names and terms. No screenshot and nothing else on screen. If Groq can't answer, the Brain gets it. Never what is said into a password field | Only when you say such a change, or while Type in is set to another language than the one you speak. Other dictated text goes to no model |
| The coding agent you let in (Claude Code, Codex and others), and so the service behind it | For `see`: a picture of one window as a JPEG, up to 1568 px on the long side, with its title and the names and places of up to 150 controls (never what is in a password field). For `check`: each statement with a probability, and the window's title. For a task: how it ended, its steps and the Brain's reply | Only as the answer to that agent's own call, with Settings › Coding agents on. A `check` also sends the window's picture and the statements to your vision engine, as a task does |
| GitHub, through your browser | A new-issue link holding Superdive's and macOS's versions, your settings (custom instructions only as a length, memory only as on/off and a fact count) and the last events, as kinds of events plus timings and counts, never words | Only when you choose **Send Feedback…**. GitHub gets the link when the page opens; nothing is filed until you submit it. |
| GitHub, directly | A request for the list of versions, and the download when there is a new one. GitHub sees your IP address and Superdive's version, nothing else | Once a day while Settings › Updates › Look for new versions is on (the default), and when you choose **Check for Updates…** |

Everything on screen while a task runs can reach the vision engine (Jev, Groq or your Ollama server) and the Brain, including messages, documents and anything else that is visible. Tier 0 Apple Vision OCR runs on this Mac and sends nothing. Password fields show only dots, and their contents are never read. Superdive's own windows are left out of the capture, and so are the apps you [hide](#hidden-apps).

Each provider handles what it receives under your own account and its terms: your Claude, ChatGPT or Codex, or Google account's data and training settings for the Brain, and your agreements with TypeSafe, ElevenLabs and, if you use it, Groq. Content moderation of the Brain's answers is the Brain vendor's.

## What stays on your Mac, and for how long

- **Screen frames** are kept in memory only, and only the newest. Capture runs only while a task runs (or while planning ahead for words you are saying) and stops when the task pauses or ends. A coding agent's `see` or `check` takes single pictures of one window for that call. Superdive keeps none; what the agent keeps is up to the agent.
- **A watch looks at one window while it runs**: a screenshot of that window alone every second and a half, kept in memory only until the next. For a browser's download it reads the names, sizes and dates in your Downloads folder instead, which go nowhere.
- **Schedules and watches** are in `~/Library/Application Support/Superdive/later.json` (0600): your words, the times, which window is watched and how the last 8 went. Deleting a schedule in Settings › Later removes it from the file.
- **Audio** is streamed and not kept. The computer-audio transcript is kept in memory for 5 minutes, and turning the setting off forgets Superdive's copy. Text from it that already went to the Brain stays wherever the Brain keeps it (see Antigravity below).
- **One exception touches disk.** Whenever Superdive has to run Codex through `codex exec` (a Codex without `app-server`, or a plan for which the check for `app-server` failed or timed out), the screenshot is written to a private temporary folder (folder 0700, file 0600), because `codex exec` reads images only from files, and deleted when Codex returns. Through `codex app-server`, and with Claude Code, the screenshot is sent inline and Superdive doesn't write it.
- **Brain processes** run in an empty private temporary folder (0700), removed when that process ends: after each call for `codex exec` and Antigravity, at the end of the task for a Claude Code session (or when an unused warm spare is replaced), and when Superdive quits (or the server restarts) for the shared Codex `app-server`. Claude Code runs with `--no-session-persistence`; Codex threads are ephemeral and Codex's history is off for Superdive's process.
- **Antigravity keeps its conversations on disk.** Each planning conversation (titled "superdive") holds your request, your custom instructions, the front window's control names and text and, when listening to computer audio is on, what the computer said. Antigravity saves it in its own history under `~/.gemini/antigravity`, as it does any conversation. It stays there after the task ends and after you turn computer audio off; Superdive doesn't delete it.
- **Antigravity's prompt is on a command line.** Antigravity's `agentapi` tool takes the planning prompt only as a command-line argument, so while each call runs (up to 20 s) other processes and users on your Mac can read it in the process list (`ps`): your request, your custom instructions, the front window's control names and text and, when listening to computer audio is on, what the computer said. Claude Code and Codex get their prompt on stdin instead.
- **Keys** are read from the first of these that has one: your login Keychain (service `com.haugas.superdive`, then `com.haugas.skyclone` from before the rename), the environment variables `JEV_API_KEY` (or `TYPESAFE_API_KEY`), `GROQ_API_KEY`, and `ELEVENLABS_API_KEY`, then `~/.config/superdive/dev.env` and `~/.config/skyclone/dev.env`. Setup saves keys to the Keychain only.
- **Memory (opt-in, off by default).** When turned on in Settings › Memory, facts you explicitly ask Superdive to remember are saved privately on your Mac in `~/Library/Application Support/Superdive/memory.json` (mode `0600`). Superdive never saves screen text, passwords, keys or card numbers to memory. **Reset memory** in Settings (or saying "clear memory" / "forget everything") clears all saved facts and removes the file.
- **Local vision models.** Models you download for the Built-in Local (MLX) engine are kept in `~/Library/Application Support/Superdive/Models` until you delete them in Settings › Vision & Reflexes.
- **Calendar and reminders.** Superdive reads them through Apple's EventKit when you ask and keeps no copy. What it adds is in your own calendar or reminders list.
- **Settings**, including your shortcuts, the lists of hidden and sensitive apps and your own websites, are in Superdive's preferences (UserDefaults).
- **Logs.** Superdive writes a local diagnostic log to `~/Library/Logs/Superdive/superdive.log` (0600, rotated at 1 MB keeping 5 files, flushed at least once a second). It records numbers and enums only: time per state, Brain and Reflex times and token counts, verify polls, settle time, review waits, session kind and app class, what paused a task (such as `clicked`, `moved` or `key`), each nudge of the mouse it waited out, and for each open-mic sentence, and each answer to a review card, a `voice_gate` record (what happened to it, its addressee score and threshold, whether a call was on, its word count and the front app's class); it never records words, labels, titles, recipients, replies or keys. With `--trace` (a developer option) it prints events to the terminal (stderr): the HUD's phase and sensors, the Brain's steps, replies and notes, control labels and each outcome. Your request and corrections, the live transcript and the text Superdive types show only as their length, and so does a typed text wherever a step's check, a note, a failure reason, a reply or a label quotes it (such as "the To field shows <16 characters>"). Everything else is printed as it is, such as the names of apps and controls on screen and the Brain's own words. Keys, frames and audio never reach it. Treat a trace as private.
