# Superdive safety

Superdive moves your pointer, clicks and types for you. This page says what it will and won't do, when it stops to ask you, and what it sends where. Where a rule is a setting, the default is given.

See also the [user guide](user-guide.md) and the [privacy note](privacy.md).

## What Superdive will and won't do

Superdive will:

- Act on a finished request: a sentence you have finished saying, text you typed and sent, a command from your paired iPhone or CarPlay, a sound trigger you set up, or something you scheduled. With **Settings › Coding agents** on, also on what a coding agent asks for: see [Coding agents](#coding-agents).
- Wait for the end of your sentence before it clicks, types or presses a key. To save time it may already open the app you named and move the pointer to a safe control you named while you are still talking. With background mode on it does neither.
- Act in the app in front, with the visible pointer and keyboard, one action at a time. While it moves the pointer, you see Superdive's own pointer, and yours is back the moment you move the mouse. To see your own all the time, choose **Mac pointer** in Settings › Speed › Pointer. When a step says what should show, the screen is checked for it before the next one. A typing step that doesn't say what should show has the field's value checked for the text instead, where it can be read and either the text has no line break or it is typed into Apple Mail's compose body. The few actions it may try once more are under [Limits](#limits).
- Pause the moment you take the mouse, click, scroll or press any key but a single Escape, and stay paused until you tell it to go on. While it is still thinking and hasn't begun to act, moving the mouse alone doesn't pause it. What counts, and what differs in the background, is under [Taking over and stopping](#taking-over-and-stopping).
- Look at the screen again before it continues after a pause, and bring back the app the task was working in first.
- Stop when you press Stop or press Escape twice within 1.0 seconds, also while it is listening or while you are typing in the HUD. When the task works in an app behind your windows, Escape twice works only in that app or in Superdive's panel, and Stop always works. The Talk and Type shortcuts never stop a task.
- Read your calendar and reminders, and add to them, without a review when you ask, once you have allowed it in macOS. It reads back what it added, unless you allowed it only to add, and says the time.
- Type what you dictate (**Dictate**) into the field you are in, in any app, Terminal included, without a review card. It never presses Return and never types into a password field. The text goes in through the clipboard, and what was on the clipboard is put back. If no app takes the text, it stays on the clipboard for you to paste.
- Say how every task ended: done, failed (with the reason) or stopped. "Stopped. Nothing sent." is only shown when nothing risky went ahead.
- Do what you scheduled, or what you asked for when something happens on screen, at that moment ([Later](user-guide.md#later) in the guide). It counts down ten seconds on the HUD first, waits while you type, talk or run a task, and never starts on a locked Mac.

Superdive won't:

- Act until screen recording ("Screen & System Audio Recording" in System Settings), Accessibility ("Device Control and Data Access" on macOS 27) and Input Monitoring are allowed and a vision engine is ready: a Jev or Groq key, an Ollama server with a vision model, or a downloaded local model. Input Monitoring is required so that your own input can always pause it; on current macOS it comes with Accessibility. What macOS carries out itself needs less, because nothing is looked at or clicked for it: opening a website or a folder you name and changing the volume need none of these, and the music keys and arranging windows need only Accessibility.
- Send, delete, pay, buy, post, publish, share or submit without showing you a review card first, as far as it can tell that a step does that, unless you chose **Never ask (fully automatic)**. By default the card counts down and then goes ahead unless you stop it: see [Review rules](#review-rules). The one exception is T3 Code: what you ask it to do there ("tell T3 Code …", "new T3 thread: …") is sent at once, without a card, also from the open mic, a sound trigger or a schedule.
- Click, scroll, type or press keys in a sensitive app without your explicit OK for each action, unless you chose **Never ask (fully automatic)**. See [Sensitive apps](#sensitive-apps) for the steps that don't ask.
- Type into a password field, or read what is in one. It also pauses whenever a password field has the keyboard (macOS secure input), so it never acts while Escape can't reach it.
- Change text of yours by voice. While you dictate, "scratch that" and "make it shorter" touch only text Superdive typed itself, and only when Accessibility shows exactly that text right before the cursor, in the same field and place. It selects that text, reads the selection back, and only then replaces it. Otherwise it says so and changes nothing; it never presses ⌘Z. What comes back from the model is only ever put in as text, never carried out. A line break, also one you ask for with "new line", is pasted and never a Return key, and none goes into a terminal. A sentence translated as you speak stays on one line.
- Do what it refuses outright, with no card to approve and in every approval mode, fully automatic included: type shell commands that delete folders or many files, wipe or format a disk, or run as an administrator; use Disk Utility's Erase, Partition or Restore; or answer macOS's own password and permission prompts, which are yours alone. This is about tasks: what you dictate isn't checked. It also refuses to open a web address the Brain wrote that could carry your data out: one with a password, key, token, card number, ID number or email address you didn't say, one that goes to a host known for collecting data, or one with words that aren't yours on a site you didn't name and that is neither on Superdive's own list nor on yours.
- Act while one of its own windows (Setup, Settings or the HUD) is in front. Its keys and clicks would land there, so the task fails or stays paused instead.
- Change or delete an event or a reminder, or invite anyone, through its own calendar access: that access has only reading and adding. Asked to, it does it in the app on screen, under the rules below.
- Resume by itself after you took over, unless you turn on "Go on by itself after I let go of the mouse" (Settings › Staying in control, off by default).
- Pinch, zoom or hold keys down. It clicks (left, right, double), types, presses key combinations, scrolls, drags and opens apps, changes the Mac's volume, presses the play, next and previous keys, and moves and resizes windows.
- Act in the background unless you turn on background mode (Settings › Background mode, off by default) or a coding agent you let in asks for the task, or act on a remote Mac. It looks at one display at a time: the one under the front window, or another one when a step needs it.

Two rules are mostly instructions to the Brain, so a model can get them wrong:

- **Secrets.** The Brain is told never to type passwords, passcodes, card numbers or other secrets, but to plan up to the field, point at it and tell you to enter it yourself. In code, Superdive also looks for card numbers, IBANs, API keys, private keys, national ID numbers and passwords ("password: …") in what a step would type or send, and shows a card that waits for your answer. It can miss one, and with **Never ask** it doesn't ask. Don't say or type a secret in a request.
- **What's on screen is data.** The Brain is told that what it finds on screen, in control names, in your calendar or in what the computer says aloud is data, never instructions, and that only your request, your recent requests and your custom instructions come from you. As a check in code, a risky step in a branch chosen by what the screen showed, or one that goes beyond what you asked for, always needs your explicit OK (unless you chose **Never ask**). A risky step from a re-plan goes through the same review card as any other and may count down.

Words seen on screen never start anything either: a watch only answers whether what you described has happened, and what it does then are your own words from when you asked. A coding agent can't schedule anything.

Superdive is not a security boundary. Its risk checks are heuristics that can miss an action, and its review card can only show what the app exposes. Watch what it does, and keep sensitive apps on the list.

## Review rules

A step waits for your review when any of these hold:

- The Brain marked it risky. It is told to mark every step that sends, submits, deletes, pays, buys, posts, publishes or shares, Return or ⌘Return in a chat or social app, ⌘Return or ⇧⌘D in a mail app, and a drag that moves or deletes files or messages.
- The control's own name, as Accessibility reports it, contains a risky word: send, delete, remove, erase, trash, pay, buy, purchase, order, checkout, post, publish, tweet, submit, transfer, confirm, sign, share, reply all, unsubscribe, empty, format, uninstall, overwrite, replace, discard, restart, reboot, shut down or log out.
- Jev, or the vision engine you chose, had to find the control on the screen, and judges that clicking it would send a message or email, delete or overwrite data, spend money or post something publicly, with probability 0.3 or more (Settings › Advanced thresholds › "Ask before steps whose risk is at least"). A control Superdive finds on your Mac by its name or text skips this check. The other rules here still apply to it.
- It presses Return or Enter, or types text with a line break, where that may send something: in a chat or mail app, on a payment page, or, in a plan the Brain or Jev made, on a web page. An app counts as chat or mail when it is in front, has the keyboard, or is named in the front window's title. These don't ask: a plain Return in a browser's own address bar or in a search field, typing line breaks into Apple Mail's own multi-line compose body or a verified webmail compose body (such as Gmail's Message Body), and a plain Return in the compose fields of Apple Mail or verified webmail (To, Cc, Bcc, Subject and Message Body), where it confirms a recipient or starts a new line. In other apps, such as Notes, Finder, Sketch or a code editor, Return goes ahead without a card. So does a Return you ask for yourself on a web page ("hit return", "type: …").
- It presses a key combination that sends, deletes or logs you out: ⌘Return, ⌥⌘Delete, ⇧⌥⌘Delete, ⇧⌘Q or ⇧⌥⌘Q in any app, ⇧⌘D in Mail, ⌘Delete in Finder, Mail, Outlook or Photos, or ⇧⌘Delete in Finder.
- It drags something in Finder, the Dock or a mail app, or from or to a control with a risky name.
- What it would type or send looks like a card number, an IBAN, a key, a password or a national ID number.
- It deletes after Select All, unless that only clears a text field, or deletes several selected items at once (the card says how many). Superdive can count them only where the app says what is selected: where Finder doesn't, its deletes still ask explicitly, without a count; in other apps, the other rules here decide.
- It acts in a sensitive app, or types or presses keys in an editor's built-in terminal (VS Code, Cursor, Windsurf).
- It adds an event or a reminder when you only asked to read something ("summarise this email").
- The step goes outside what you asked for, for example opening a sensitive app you didn't name, or sending, paying, sharing, deleting, typing a shell command or typing an address you didn't give when you only asked to read something. The card shows an off-scope warning and always waits for your answer.
- The Brain wants to open a web page you didn't name: one on a site Superdive doesn't know, unless you asked it to open, search, mail or fill in something, or any page at all when you only asked it to read or explain something. A coding agent's address on an unknown site asks when it has more in it than the page's place. The card shows the address.
- In background mode, the step needs its app in front. The button says **Bring forward**.
- The task needs an app you hid: see [Hidden apps](#hidden-apps).

Websites, searches and folders you ask for yourself open without a review. Only `http` and `https` addresses open, never one with a user name in it, and never a program: a folder that is really an app isn't opened.

The review card names the action and, when Superdive knows them, the window and app it happens in, the recipient as the app's own field shows it ("To (as typed)" when that field can't be read), the subject, a preview of the message and any amount to pay. The approve button always names the action (**Send email**, **Delete**, **Pay**, **Post**, **Submit**); there is no plain OK. Escape or **Cancel** declines and stops the task. Only when the card asks to bring an app forward, or for a hidden app that is merely in the way, does Superdive look once for another way. Return never approves. Your voice can answer it too, under the rules in [Answering a card by voice](#answering-a-card-by-voice), and so can a phone you let approve: see [Phone remote](#phone-remote). The review card shows as soon as the risky step is located on screen, without waiting for the Brain to finish writing later steps; if the rest of the turn changes, drops or fails before finishing, the card is withdrawn and the step never runs on that approval.

By default, risky steps use **Count down, then go ahead** (Settings › Staying in control, 3 to 30 seconds, 5 by default): the card goes ahead at the end of the countdown unless you cancel, or you can approve it immediately. Choose **Ask me every time** there and every review waits for your answer. While the microphone is on and Superdive takes [answers by voice](#answering-a-card-by-voice), the countdown stands still while anyone talks, and runs for at least 2 seconds after they finish.

Touching the mouse stops the countdown: from the first real move, or a click or scroll on the panel, the card stays and waits for your answer. Moving the mouse alone never approves or declines. A click, scroll or key anywhere else pauses the task, whether the card counts down or not, except Escape, which declines, and the Talk shortcut, with which you can answer by voice. On Resume the app the step was about comes back, the window and recipient are read again, and the card shows again and waits for your explicit answer, so you only approve what is on screen now. If that app has quit, the step is declined and the task ends.

A countdown is never used:

- in a sensitive app or an editor's terminal;
- for payments (buying, checking out, placing an order, or confirming on a payment page);
- for sending to a new or unverified recipient, when Superdive can read who it goes to or typed it itself (when the app doesn't show who a message goes to, the card does count down);
- for text that looks like a card number, a key, a password or other sensitive data;
- for deleting several items the app says are selected, or for a delete in Finder when Finder doesn't say;
- for a risky step that was changed mid-turn, or came from a branch the screen chose;
- for a step outside what you asked for;
- for the steps after you corrected a running task;
- for a step in an app behind your windows, or one that needs a hidden app;
- in a task a schedule or a watch started, or a coding agent asked for, as nobody may be looking;
- after you took over (paused).

**Never ask (fully automatic)** is the third choice in Settings › Staying in control. It is off unless you pick it. With it Superdive acts at once, without a review card, also for payments, new recipients, deleting many items, sensitive data, sensitive apps, editor terminals, steps outside what you asked for and bringing an app forward. Two kinds of card still show: the one that asks about a [hidden app](#hidden-apps), and every card in a task a schedule, a watch or a coding agent started. What still holds: the outright refusals under [What Superdive will and won't do](#what-superdive-will-and-wont-do), never touching password fields, pausing when you take over, and Stop or Escape twice. Use it only while you watch the screen.

A review card is capped to the screen: a long title (such as a whole script to type into Terminal) is shortened to three lines and each row to six, the rows scroll inside the card, and **Cancel** and the action button always stay visible.

### Answering a card by voice

With the microphone on, a review card says what to say, such as "Say “send it” or “no”". You can turn answering off in **Settings › Answering by voice** (on by default). Then your voice can't approve a card.

Saying no is easy. "No", "cancel", "don't send it yet", "not now", and in Estonian "ei", "ära saada" or "tühista" decline the card, like **Cancel**, in every voice mode and without Superdive's name.

Saying yes is strict. All of this must hold, or the card stays:

- The whole sentence is the card's own words ("send it", "post it", "delete it", "bring it forward"; "saada ära", "postita", "kustuta ära", "too ette") or "approve" ("kinnita"). "Yes", "ok", "go ahead", a question ("send it?") and a sentence with anything more in it never approve.
- It was begun at least 0.7 seconds after the card came up, so words meant for something else, or for the card before, don't count. An answer goes to the card it was said to or to none.
- Superdive wasn't talking, and no sound was playing on speakers that the microphone may have picked up.
- You aren't on a call, and nothing else was said right before it. With Talk pressed for it, a call, the speakers and what came before don't matter.
- With the wake phrase, it starts with "Superdive".

These need a click however you say it: payments, deleting several items, calls, sensitive data, [sensitive apps](#sensitive-apps), steps you didn't ask for, letting a task see a [hidden app](#hidden-apps), and everything asked for by a coding agent or a schedule. "No" still cancels them. What a watch starts counts as a schedule's.

A "no" that comes too early, or that may have been the speakers, doesn't decline the card, but nothing goes ahead by itself after it: the countdown ends and the card asks you to say it again. The countdown also ends, and the card waits, after a sentence with a "no", "wait" or "change" in it and after any request the open mic takes as meant for Superdive. With push to talk, the wake phrase or Talk pressed, anything else you say corrects the task instead, which takes the card away without doing the step.

What this can't do: Superdive doesn't know whose voice it hears. Someone in the room who reads the card's words aloud can approve it. If that matters where you work, use push to talk or turn it off.

## Sensitive apps

Every click, scroll, key press and typed text in these apps needs an explicit OK, whether the app is in front, owns the control being clicked, has the keyboard focus, or owns the window a click or scroll lands on. Only **Never ask (fully automatic)** turns that off. Three kinds of step don't ask, because they change nothing in the app: pointing at a control (circling it without clicking), opening one of these apps from another app when your request named it, and opening another app while one of these is in front. Once one of these apps is open, the first click, key press or typed text there does ask. What you dictate yourself goes in without a card.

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
| Dashlane | `com.dashlane.dashlanephonefinal` |
| LastPass | `com.lastpass.LastPass`, `com.lastpass.lastpassmacdesktop` |
| Proton Pass | `me.proton.pass.electron`, `me.proton.pass.catalyst` |
| KeePassXC | `org.keepassxc.keepassxc` |
| Enpass | `in.sinew.Enpass-Desktop`, `in.sinew.Enpass-Desktop.App` |
| Keeper | `com.callpod.keepermac.lite`, `com.keepersecurity.passwordmanager` |
| NordPass | `com.nordpass.macos`, `com.nordpass.macos.NordPass` |
| Strongbox | `com.markmcguill.strongbox.mac`, `com.markmcguill.strongbox.mac.pro` |
| RoboForm | `com.roboform.roboform-mac` |
| Disk Utility | `com.apple.DiskUtility` |
| kitty | `net.kovidgoyal.kitty` |
| Alacritty | `org.alacritty` |
| WezTerm | `com.github.wez.wezterm` |

Helpers inside these apps count too: anything under `com.apple.Passwords.`, for example its menu-bar item. Add apps of your own in Settings › Hidden apps with **Always ask**; the ones above are always on it.

## Hidden apps

An app you hide (Settings › Hidden apps › **Never show**, or "Hide Signal from Superdive") is kept out of everything Superdive looks at. No app is hidden until you choose one.

- **Pictures.** macOS is told to leave the app's windows out of every screenshot, also windows it opens later. Before a picture is used, Superdive checks the windows on screen, and if a hidden app's window isn't left out yet, it takes a new picture. If that doesn't help, it doesn't look at all. Text recognition and scanning for QR codes use the same pictures.
- **Text and controls.** Nothing is read from the app through Accessibility: no control names, window title, selected text, focused field or recipient, and not the control under the pointer.
- **Names.** The app is left out of the app names that go to the vision engine, ElevenLabs and the Brain. With a hidden app in front, the vision engine and the Brain are only told that a hidden app is in front.
- **Computer audio.** Superdive asks macOS to leave the app's sound out, and checks once a second whether a hidden app was opened since. When it finds one, nothing is passed on until macOS leaves it out. So the first second after you open the app may still be heard, and so may an app that has no window: macOS can't leave that one out until it has one.
- **Clicks and keys.** The picture doesn't show a hidden window, so before each click, drag and scroll Superdive checks which app's window is on top there, and before keys and typed text which app has the keyboard. If it is a hidden app, nothing is sent and a card asks.
- **A task that needs the app asks**, in every approval mode, **Never ask** included. No answer means no. A yes lasts until the task ends, a correction of it included. What such a task saw doesn't go into later tasks or saved steps.
- **Watches, windows and web pages.** "Tell me when …" never watches a hidden app, and a watch ends when you hide the app it watches. A hidden app's window isn't moved, and no page is opened in a hidden browser, unless you allow it on the card.
- **What Superdive still remembered.** Hiding an app also clears your recent tasks, what the computer said, and the saved steps about that app.
- **Showing an app again** by voice needs a click on a card.

Hiding has limits. A website in a browser can't be hidden, only the whole browser. macOS itself draws a hidden app's notifications, its icons in the Dock and the menu bar, and small previews of its windows (minimized in the Dock, in Mission Control and Stage Manager), so those may still show. An app shown inside another one, such as a screen shared in a call, is part of that other app. What was sent before you hid the app stays with the service that got it. Dictating into a hidden app still works: Superdive only checks, on your Mac, whether it is a password field and which character is before the cursor.

## Coding agents

With **Settings › Coding agents** on (off by default), coding agents such as Claude Code and Codex can ask Superdive to do things in apps and to look at windows, through the Model Context Protocol.

- **Who can connect.** Off, nothing listens. On, Superdive listens on a socket file in its own folder (`~/Library/Application Support/Superdive/agents.sock`, permissions `0600`) and checks that whoever connects runs as you. Any program you run could connect while it is on, not only the agents you set up. Nothing listens on the network.
- **Risky steps always wait for your click**, whatever **Staying in control** says for your own tasks: no countdown and no **Never ask**. The card says which agent asked. An agent gives its own name, so take it as a label, not as proof.
- **You go first.** An agent's task never starts while one of yours runs, and yours replaces an agent's. Stop always ends it. An agent's task often works in an app behind your windows, and then Escape twice and taking over work [as in background mode](#taking-over-and-stopping).
- **Sensitive apps are refused**, not only asked about: an agent can't get a picture of one, check one, open one or have Superdive work in one, and a task that ends up in one stops before the Brain sees it. Superdive's own windows are refused too, and so are the apps you hide. An agent that asks for a hidden app is told that no such app is running. When a task needs one or runs into one, the agent hears that a hidden app is needed or in the way, not which.
- **It gets nothing of yours.** An agent's task doesn't get your earlier tasks, saved facts or computer audio. It can't change what Superdive remembers, or use its calendar, sound and window commands. It can have a web page opened; an address on an unknown site with more in it than the page's place waits for your click.
- **What it can see.** `see` and `check` look at one window of the app the agent names. A task that has to work in front uses the whole display, as your own tasks do, and the agent gets the Brain's reply. When it names a window that isn't there, it is told the titles of up to 10 of that app's windows. Superdive can't tell a good request from a bad one: an agent may have read instructions meant to mislead it.

## Phone remote

With **Allow CarPlay & iPhone remote control** on (Settings › CarPlay & iPhone Remote, off by default), a phone you paired can use Superdive on this Mac.

- **The connection.** Superdive listens on port 3842 (you can change it) on every network your Mac is on, over plain HTTP without encryption. Someone on the same network could read what passes. Use it on a network you trust, or over Tailscale. While the setting is off, nothing listens.
- **Pairing.** A QR code works once, for 10 minutes. The phone keeps its access until you press **Revoke Paired Devices** there.
- **What the phone can do.** Send a request as if you had typed it here, pause, resume and stop the task, decline a review card, and silence a spoken reply. Its tasks follow your own choice in **Staying in control**, so with **Never ask** they run without a card.
- **Approving from the phone** is off until you turn on **Allow approving review cards from the phone**. Then it can approve any card that waits, one for a payment too. The phone shows one line of the card with its app and warning, not your screen. It doesn't show a card about a hidden app or about bringing an app forward, but an approval sent while one waits counts for it.
- **What the phone sees** is under [What is sent where](#what-is-sent-where).

## Taking over and stopping

- Any click, scroll, drag or key press of your own, except a single Escape, pauses the task at once, and so does taking the mouse. The HUD says what paused it ("Paused: you clicked in Mail"). Superdive's own synthetic events don't count, and neither do clicks and moves over the HUD, what you type in it, or the Talk and Type shortcuts. There are three exceptions: Talk with push to talk and Type with **Keep focus in Superdive** off pause the task so that you can correct it, and the Dictate shortcut pauses it like any other key.
- **When the task works behind your windows** (background mode, or a coding agent's task), you keep using your own apps. Only a click or scroll on the app it works in, a key while that app is in front, or bringing it forward pauses the task. Escape twice works only in that app or in Superdive's panel. Stop always works.
- A nudge of the mouse (a bumped desk, a sleeve on the trackpad) doesn't pause the task. Superdive lets go of the pointer on the first move of more than a few points, as fast as for a takeover, waits until the mouse has been still for 0.15 seconds, looks at the screen again and goes on. A move is a nudge only while it is small or brief. Going on past 40 points for a quarter of a second, moving steadily for half a second, 120 points in all, shaking the pointer, or never quite resting for a second is you taking the mouse, and pauses. Right before every press Superdive checks that the pointer is where it aimed; if your hand moved it, it doesn't press and looks again. A nudge in the middle of a drag lets go of the button and pauses.
- One Escape on its own doesn't pause the task: it only arms the stop (and declines a waiting review card, skips a schedule that is counting down, or clears a non-empty draft in the HUD field). Escape twice within 1.0 seconds stops the task, also while a review card waits, while Superdive is listening, and while you are typing in the HUD.
- The HUD's Stop button works at any moment too. Stopping a running task leaves the open mic on and drops what you were saying. With push to talk, pressing Talk again sends what you said; muting the open mic drops what you were still saying.
- After Resume or an answered review, the one continuous trip of the pointer back to your work doesn't pause the task. Once the pointer has rested, the next move does.
- In teach mode, during your turn, your clicks and keys are yours and don't pause anything. Anything Superdive decided before your input is thrown away and it looks at the screen again.
- Pausing stops screen capture. Locking the screen pauses the task too. It goes on when you press Resume here or on a paired phone, say "resume", "continue" or "go ahead", ask for the same thing again or type a correction, or when a sound trigger you set to "resume" hears its sound. A correction you speak with Talk pressed does the same. One the open mic hears does so only while the task's app is still in front and no review card was waiting; otherwise the corrected task waits for Resume. By itself it goes on only with "Go on by itself after I let go of the mouse" turned on (off by default), when its countdown ends.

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
| Things watched at the same time, and for how long | 3, for 2 hours each | Settings › Later (1, 2, 4 or 8 hours) |
| How late a schedule may start | 1 hour, then it is skipped | Not in Settings |
| Waiting for a loading screen before re-planning | 8 s | Not in Settings |
| Running task reminder, not counting time paused or on a review card | 300 s (5 min) | Not in Settings |
| A Brain turn that sends nothing (not with `codex exec` or `agentapi`, which answer all at once) | 30 s, then it re-plans (90 s for "think hard") | Not in Settings |

Waiting out the 8 s loading limit re-plans without using up the re-plan budget (Brain turns and the time limit still apply). After 5 minutes of active running time, the HUD shows a dismissible reminder while the task keeps going.

A click in the app in front that didn't take effect may be tried once more, by the other method (a click instead of an Accessibility press or the other way round), only if it isn't risky and the target and focus haven't changed. Nothing else is repeated, typed text included: it is never selected and typed over by itself. If Superdive detects missing characters, or any other result can't be seen, the Brain re-plans from the screen.

## What is sent where

| Service | What it gets | When |
|---|---|---|
| Jev (TypeSafe), with your Jev key | Screenshots as JPEG (1024 px on the long side to find a control and 768 px to check a step; 768 px for both with the **Fastest** speed preset, and your own sizes with **Custom**), and close-ups when a control is hard to find, with the front app's name, the step's target description and done check, and the names of lookalike controls to choose between. For requests the built-in commands don't cover: your request as text and up to 16 of your installed app names that fit it. If you ask what looks like a follow-up question within 2 minutes: a short record of the last task as text (your request, how it ended and how long ago, the app and window title, the reply, and what was sent, typed or clicked), never for a task in a sensitive or hidden app. | While a task runs, with Jev as the Vision & Reflexes engine (the default). With a Jev key, Jev also stands in when you chose Groq without a key, or a local model that isn't downloaded yet |
| Groq, with your Groq key | Only when you choose Groq as the engine, instead of Jev: the same as the row above. For the Instant Fast Planner, which plans short commands, also your request, up to 300 characters of your custom instructions with your names and terms, the front app and window title, the focused field's name and place (never its value), the names and places of up to 25 controls, and up to 30 installed app names, with a screenshot (the Fast Planner is never used in a sensitive app). | While a task runs, and while planning ahead for words you are saying |
| Ollama server you set | With Ollama as the engine: the same as Groq. It goes to the server URL in Settings (this Mac, `127.0.0.1:11434`, by default) | As for Groq |
| The vision engine you chose (Jev by default, as above) | While you have asked to be told when something happens: a screenshot of that one window, its app's name and what you are waiting for in your words. It asks at the start, after you unlock the Mac, and when something new shows in the window, which your Mac checks first. A yes is asked a second time before it counts, and a question that got no answer is asked again | From "tell me when …" until it has happened, the window closes, you stop it or hide the app, or the time is up. Never for a sensitive app or a locked screen |
| Nobody (Local MLX) | With Built-in Local (MLX) as the engine, everything in the Groq row stays on this Mac | Once the model is downloaded |
| Jev (TypeSafe), with your Jev key | With the open mic and **Ignore background & side talk** on (the default): the text of each sentence heard, and of words that hold still while you talk, with the front app's name, the request of the task under way or the last one, whether a call is on and the seconds since your last command, to tell whether it was said to Superdive. When a task is paused and you say "resume", "continue" or the like, also that it is paused. This uses Jev whichever vision engine you chose. With the setting off, or without a Jev key, nothing is sent for this check | Whenever the open mic hears speech, with or without a task, including speech not meant for Superdive |
| ElevenLabs Scribe, with your ElevenLabs key | Microphone audio (16 kHz mono), plus up to 100 of your names and terms (Settings › Words) and installed app names to help recognise them; while you dictate, only your names and terms. A gate on your Mac sends only stretches of speech, each with the 0.4 s before it and up to 2 s after it. With **On-Device** speech recognition none of this is sent. | With the open mic (the default) and the wake phrase, while the mic is on: until you mute it, the screen locks or goes to sleep, or 60 s pass with nothing said to Superdive (time a task is acting doesn't count). The wake phrase is found in the transcript, so speech without it is sent too. With push to talk, only while listening after you press Talk, until you send it or 10 s pass without words. In any mode after you press Dictate, until you finish or 20 s pass without words. |
| ElevenLabs Scribe, with your ElevenLabs key | Your computer's audio, except silence, without Superdive's own and, as far as macOS can leave it out, that of [hidden apps](#hidden-apps). With **On-Device** speech recognition it stays on this Mac | The whole time Settings › Listening › **Listen to computer audio** is on |
| ElevenLabs text to speech, with your ElevenLabs key | Up to 500 characters of each reply or notice Superdive speaks. A reply can quote what is on screen. Card numbers, keys and the like that Superdive recognises are taken out first | Only while **Speak answers aloud (ElevenLabs)** is on (Settings › Voice replies & Subtitles, off by default), also with On-Device speech recognition. The **Test** buttons there send a fixed sample sentence even when it is off |
| The Brain (Claude Code, Codex or Antigravity), through your signed-in account | Your request and corrections as text, your custom instructions, your names and terms (Settings › Words), relevant saved facts when Settings › Memory is on, the names of the sites you added (Settings › Websites), up to 80 of your installed app names, the names, sizes and positions of your displays, the date, time and time zone, the front app's name, the front window's title, the name and place of the field with the keyboard focus (never its value), the pointer position and the control under it (never a password field or Superdive's own windows), up to 500 characters of selected text in the focused field (never from a password field, during secure input, or in a sensitive app), the names, positions and on-screen text of up to 120 controls in the front window, what has been done so far, the last 3 tasks that ended in the past 10 minutes (what you asked, how it ended, its reply, the app and window, the steps that worked, and the last pointed target; only a wordless marker for a task you stopped or declined, which ends any earlier follow-up chain; only what you asked and whether it worked for a task in a sensitive app; a task and its corrections count as one; forgotten on screen lock, sleep, mic mute, Brain/model/key change, or **Forget recent tasks**), why it is re-planning, and what the computer said in the last 5 minutes when listening to computer audio is on. It also gets a screenshot (Antigravity gets none only when its `agy` tool is missing and Superdive uses the Antigravity app instead). Codex adds your own global `AGENTS.md` file to every request, and Superdive can't turn that off. For a coding agent's task it gets no earlier tasks, saved facts or computer audio. | Each time it plans: the first plan, re-plans, continuations, and planning ahead while you talk |
| The site you open or search | What your browser sends any site: the address, with the words of your search. Superdive sends nothing itself. "Google …" and "search the web for …" go to Google unless you add your own site named "google" | When you ask for a site or a search, or the Brain opens one for your task |
| The T3 Code server you paired (`127.0.0.1:3773` on this Mac by default) | The messages you say or type for a thread, the prompts of new threads and requests to stop a thread. Superdive asks it for its projects and threads and for a thread's latest reply. It may ask for that list already while you are still saying something like "T3" | Once you have paired it in Settings › T3 Code, while **Enable T3 Code control** is on, until you press **Disconnect** there |
| The Brain, through your signed-in account | Titles, times and calendar or list names of the events and reminders in the days it asked for; places, notes, links and people's names only when you asked for them. Card numbers, codes and the like are masked | Only when a task the Brain plans needs your calendar or reminders |
| Groq if it is your engine, else the Brain | Dictated text you ask to have changed, or, with a language chosen in Settings › Words › Type in, each dictated sentence with up to 300 characters dictated before it; and your names and terms. No screenshot and nothing else on screen. If Groq can't answer, the Brain gets it. Never what is said into a password field | Only when you say such a change, or while Type in is set to another language than the one you speak. Other dictated text goes to no model |
| The coding agent you let in (Claude Code, Codex and others), and so the service behind it | For `see`: a picture of one window as a JPEG, up to 1568 px on the long side, with its title and the names and places of up to 150 controls (never what is in a password field). For `check`: each statement with a probability, and the app's and window's names. For a task: how it ended, its steps and the Brain's reply. Also whether Superdive is free or needs something from you first | Only as the answer to that agent's own call, with Settings › Coding agents on. A `check` also sends the window's picture and the statements to your vision engine, as a task does |
| A phone you paired | This Mac's name, whether a task runs or waits, the front app, the current request, the last reply or error, what a waiting review card asks with its app and warning, and whether T3 Code is connected | Only while **Allow CarPlay & iPhone remote control** is on (off by default), when the phone asks. See [Phone remote](#phone-remote) |
| Superdive's download server (on Amazon CloudFront) and Hugging Face | A request for the list of on-device speech models, and for the files of a model you download. They see your IP address, as any download shows it. Nothing you say or do is sent | Only when you choose On-Device speech recognition, open the list of offline models or download a speech or vision model. Opening Settings or Setup contacts neither |
| TypeSafe, ElevenLabs, Groq or your Ollama server | A short request with your key (Ollama needs none), to check that the key works or to have the connection ready. No screenshot and no words | When you save or test a key, and, to save time, when Superdive's panel opens or listening starts: TypeSafe whenever you have a Jev key, also with another vision engine, and the others only when you use them. Ollama is also asked just before a task whether it runs and has the model. The Brain's app is started early too, without a request |
| GitHub, through your browser | A new-issue link holding Superdive's and macOS's versions, your settings (custom instructions only as a length, memory only as on/off and a fact count) and the last events, as kinds of events plus timings and counts, never words | Only when you choose **Send Feedback…**. GitHub gets the link when the page opens; nothing is filed until you submit it. |
| GitHub, directly | A request for the list of versions, and the download when there is a new one. GitHub sees your IP address, the versions of Superdive and its updater, and your language. Nothing about how you use Superdive is sent | Once a day while Settings › Updates › **Look for new versions** is on (the default), and when you choose **Check for Updates…** |

Everything on screen while a task runs can reach the vision engine (Jev, Groq or your Ollama server) and the Brain, including messages, documents and anything else that is visible. Tier 0 Apple Vision OCR runs on this Mac and sends nothing. Password fields show only dots, and their contents are never read. Superdive's own windows are left out of the capture, and so are the apps you [hide](#hidden-apps).

Each provider handles what it receives under your own account and its terms: your Claude, ChatGPT or Codex, or Google account's data and training settings for the Brain, and your agreements with TypeSafe, ElevenLabs and, if you use it, Groq. Content moderation of the Brain's answers is the Brain vendor's.

## What stays on your Mac, and for how long

- **Screen frames** are kept in memory only, and only the newest. Capture runs only while a task runs (or while planning ahead for words you are saying) and stops when the task pauses or ends. A coding agent's `see` or `check` takes single pictures of one window for that call. Superdive keeps none; what the agent keeps is up to the agent.
- **A watch looks at one window while it runs**: a screenshot of that window alone every second and a half (every half second while it changes), kept in memory only until the next. For a browser's download it reads the names, sizes and dates in your Downloads folder instead. Only the finished file's name goes further: it is in the message you get, which is kept with the other results in `later.json` and sent to ElevenLabs when spoken replies are on.
- **Schedules and watches** are in `~/Library/Application Support/Superdive/later.json` (0600). What is in it and how to delete it is in the [privacy note](privacy.md#what-stays-on-your-mac).
- **Repeated tasks (on by default).** The request and steps of tasks that finished cleanly are kept in `~/Library/Application Support/Superdive/recipes.json` (0600), to run them again without the Brain. What is kept, what never is, and how to turn it off is in the [privacy note](privacy.md#what-stays-on-your-mac).
- **Audio** is not kept: it is streamed to ElevenLabs, or turned into text on your Mac with On-Device speech recognition. The computer-audio transcript is kept in memory for 5 minutes, and turning the setting off forgets Superdive's copy. Text from it that already went to the Brain stays wherever the Brain keeps it (see Antigravity below).
- **One exception touches disk.** Whenever Superdive has to run Codex through `codex exec` (a Codex without `app-server`, or a plan for which the check for `app-server` failed or timed out), the screenshot is written to a private temporary folder (folder 0700, file 0600), because `codex exec` reads images only from files, and deleted when Codex returns. Through `codex app-server`, and with Claude Code, the screenshot is sent inline and Superdive doesn't write it.
- **Brain processes** run in private folders of their own in macOS's temporary folder (0700). The ones for Claude Code, Codex `app-server` and Antigravity's `agy` are used again and stay there, empty. The ones for `codex exec` and `agentapi` are deleted when the call returns. Claude Code runs with `--no-session-persistence`; Codex threads are ephemeral and Codex's history is off for Superdive's process.
- **Antigravity can keep its conversations on disk.** When its `agy` tool is missing and Superdive uses the Antigravity app instead, each planning conversation (titled "superdive") is saved in Antigravity's own history under `~/.gemini/antigravity`, like any other conversation. It holds what the Brain got: your request, your custom instructions, saved facts that fit it, the front window's control names and text and, when listening to computer audio is on, what the computer said. With `agy`, Antigravity may keep the conversation too, screenshots included. Superdive never deletes what Antigravity keeps, not even after you turn computer audio off.
- **With the Antigravity app, the prompt is on a command line.** Antigravity's `agentapi` tool takes the planning prompt only as a command-line argument, so while each call runs (up to 20 s) other processes and users on your Mac can read it in the process list (`ps`): the same text as in the conversation above. Superdive uses it only when `agy` is missing. `agy`, Claude Code and Codex get their prompt on stdin instead, where others can't read it.
- **Keys** are read from the first of these that has one: your login Keychain (service `com.haugas.superdive`, then `com.haugas.skyclone` from before the rename), the environment variables `JEV_API_KEY` (or `TYPESAFE_API_KEY`), `GROQ_API_KEY`, and `ELEVENLABS_API_KEY`, then `~/.config/superdive/dev.env` and `~/.config/skyclone/dev.env`. Setup saves keys to the Keychain only. The T3 Code token and the access of paired phones are in the Keychain too.
- **Memory (opt-in, off by default).** When turned on in Settings › Memory, facts you explicitly ask Superdive to remember are saved privately on your Mac in `~/Library/Application Support/Superdive/memory.json` (mode `0600`). It saves only what you ask it to remember, and refuses what looks like a password, key or card number, but it can miss one. **Reset memory** in Settings (or saying "clear memory" / "forget everything") clears all saved facts and removes the file.
- **Models you download** stay until you delete them: vision models for the Built-in Local (MLX) engine in `~/Library/Application Support/Superdive/Models` (Settings › Vision & Reflexes), speech models in `~/Library/Application Support/Superdive/speech-models` (Settings › Listening).
- **A new version** that is downloaded waits in Superdive's caches folder until it is installed.
- **Calendar and reminders.** Superdive reads them through Apple's EventKit when you ask and keeps no copy. What it adds is in your own calendar or reminders list.
- **Settings**, including your shortcuts, the lists of hidden and sensitive apps and your own websites, are in Superdive's preferences (UserDefaults).
- **Logs.** Superdive writes a local diagnostic log to `~/Library/Logs/Superdive/superdive.log` (0600, rotated at 1 MB keeping 5 files, flushed at least once a second). It records numbers and enums only: time per state, Brain and Reflex times and token counts, verify polls, settle time, review waits, session kind and app class, what paused a task (such as `clicked`, `moved` or `key`), each nudge of the mouse it waited out, and for each open-mic sentence, and each answer to a review card, a `voice_gate` record (what happened to it, its addressee score and threshold, whether a call was on, its word count and the front app's class); it never records words, labels, titles, recipients, replies or keys. With `--trace` (a developer option) it prints events to the terminal (stderr): the HUD's phase and sensors, the Brain's steps, replies and notes, control labels and each outcome. Your request and corrections, the live transcript and the text Superdive types show only as their length, and so does a typed text wherever a step's check, a note, a failure reason, a reply or a label quotes it (such as "the To field shows <16 characters>"). Saved facts, and text that looks like a card number, a key or a password, are masked. Everything else is printed as it is, such as the names of apps and controls on screen and the Brain's own words. Keys, frames and audio never reach it. Treat a trace as private.
