# Superdive privacy note

Superdive has no server of its own: no account, no analytics, no crash reports. It talks only to the three services you bring: Jev (TypeSafe), ElevenLabs and the Brain you choose. The one other thing that leaves your Mac is a feedback report, and only when you choose **Send Feedback…** (see below). Setup shows a short version of this note before first use.

## Who gets what

- **Jev (TypeSafe)**, with your Jev key, while a task runs: screenshots, to find controls and check each step, with the front app's name and the step's description. For requests the built-in commands don't cover, also your request as text and the names of your installed apps, to sort simple commands from tasks for the Brain.
- **Jev**, with the open mic (the default voice mode), also before any task: the text of each sentence the mic hears, and of words that hold still while you talk, with the front app's name, the request of the task under way, whether a call is on and the seconds since your last command, to tell whether it was said to Superdive. That includes speech that wasn't meant for Superdive.
- **ElevenLabs Scribe**, with your ElevenLabs key: your microphone audio, with your installed app names as hints. A gate on your Mac sends only stretches of speech, each with the 0.4 seconds before it and up to 2 seconds after it. With the open mic and the wake phrase, that is while the mic is on: until you mute it, the screen locks, or 60 seconds pass with nothing said to Superdive (time a task is acting doesn't count). The wake phrase is found in the transcript, so speech without it is sent too. With push to talk, only while Superdive is listening after you press Talk. If you turn on Settings › Listen to computer audio, also your computer's audio, the whole time that setting is on.
- **The Brain** (Claude Code, Codex or Antigravity), through the app you are signed in to: each time it plans, your request and corrections as text, your custom instructions, relevant facts you asked Superdive to remember when Settings › Memory is on, the title of the front window, the name and place of the field that has the keyboard focus (never what is in it), the names and text of the front window's controls, what has been done so far, the last 3 tasks that ended in the past 10 minutes (what you asked, how it ended, its reply, the app and window, and the steps that worked, also for requests the built-in commands handled; no reply or steps for a task you stopped; only what you asked and whether it worked for a task in a password manager, a terminal or another sensitive app; a task and its corrections count as one; forgotten when the screen locks), what the computer said in the last 5 minutes when listening to computer audio is on, and, for Claude Code and Codex, a screenshot.
- **GitHub**, only when you choose **Send Feedback…**: it opens a new GitHub issue in your browser, filled in with Superdive's and macOS's versions, your settings (custom instructions only as a length, memory only as on/off and a fact count) and the last events, as kinds of events plus timings and counts, never words. They are in the page's link, so GitHub gets them when the page opens; nothing is filed until you submit it.

To save time, Superdive starts planning while you are still talking: once your words hold still, screen capture starts and the Brain may get your words so far with what is on screen, even if you then stop. Capture stops again if no request follows.

Anything visible on screen while a task runs can be in those screenshots. Superdive leaves its own windows out, and never reads what is in a password field. The [safety page](safety.md#what-is-sent-where) has the full table.

## Your accounts, your settings

Superdive doesn't run a model of its own and doesn't proxy any service. Each service gets your data under your own account:

- **The Brain** runs through the Claude Code, Codex or Antigravity app you are signed in to, so what it receives follows that account's own data, retention and training settings, exactly as your other chats there do. If you don't want your Brain requests used for training, turn that off in your Anthropic, OpenAI or Google account. Superdive asks the CLIs not to keep sessions where they offer it: Claude Code runs with `--no-session-persistence`, and Codex threads are ephemeral with Codex's history off. Antigravity keeps each planning conversation (titled "superdive") in its own history on your Mac, like any other conversation (see below).
- **Jev** and **ElevenLabs** receive their part under your keys and your agreements with TypeSafe and ElevenLabs, including whatever retention they apply.

## What stays on your Mac

- Screen frames stay in memory, and only the newest is kept. The screen is captured only while a task runs (or while planning ahead for words you are saying), and capture stops when a task pauses or ends.
- Audio is streamed, not kept. The computer-audio transcript stays in memory for 5 minutes; turning the setting off forgets Superdive's copy, but not what already went to the Brain.
- Superdive saves no screenshot or recording, with one exception: whenever it has to run Codex through `codex exec` (a Codex without `app-server`, or when the check for `app-server` fails or times out), Codex reads images only from files, so the screenshot goes into a private temporary file that is deleted as soon as Codex answers. Through `codex app-server`, and with Claude Code, it is sent inline.
- With Antigravity as the Brain, each planning conversation (your request, your custom instructions, relevant saved memory facts when Memory is on, the front window's control names and text and, when listening to computer audio is on, what the computer said) is saved by Antigravity in its own history under `~/.gemini/antigravity`. It stays there after you turn computer audio off; Superdive doesn't delete it.
- With Antigravity as the Brain, the planning prompt goes to Antigravity's `agentapi` tool on its command line, the only way that tool takes one. While each call runs (up to 20 s), other processes and users on your Mac can read the prompt, custom instructions and saved memory facts included, in the process list (`ps`). Claude Code and Codex get theirs on stdin.
- **Memory (opt-in, off by default).** When you turn on Settings › Memory (**Remember facts across sessions**), facts you explicitly ask Superdive to remember are saved locally in `~/Library/Application Support/Superdive/memory.json` (permissions `0600`). Superdive never saves screen text, passwords, keys or card numbers to memory. You can inspect or delete individual facts, or clear everything with **Reset memory** in Settings (which removes the file from disk).
- Your keys are wherever you put them (see below). Your settings, including the shortcuts, are in Superdive's preferences.
- Superdive writes no log files.

## Seeing and stopping it

- The menu-bar mark shows a dot while the microphone is live or the screen is being watched, and a ring while computer audio is on. The menu says which.
- Press Stop or Escape twice to end a task. Screen capture stops with it; the open mic stays on. Talk mutes or unmutes the open mic, and the menu-bar mark shows when the microphone is live.
- Turn off computer audio in Settings › Listening.
- Inspect, delete or clear saved facts in Settings › Memory (or say "forget …" or "clear memory"). **Reset memory** deletes `memory.json`.
- Remove a permission in System Settings › Privacy & Security. Without a required one, the next task doesn't start and Setup opens (on current macOS, Accessibility also covers Input Monitoring). Without the microphone, only voice stops working.
- To stop Superdive using a key, remove it from every place Superdive reads keys from, or revoke it with TypeSafe or ElevenLabs. Superdive uses the first of these that has one: your login Keychain (service `com.haugas.superdive`, then `com.haugas.skyclone` from before the rename), the environment variables `JEV_API_KEY` (or `TYPESAFE_API_KEY`) and `ELEVENLABS_API_KEY`, then the files `~/.config/superdive/dev.env` and `~/.config/skyclone/dev.env`. Setup only saves keys, to the Keychain: remove a Keychain key in Keychain Access, and the others where you set them.
