# Superdive user guide

Superdive lives in the menu bar. Tell it what to do, by voice or by typing, and watch your Mac do it. You can take over at any moment.

For what Superdive will and won't do, see [Safety](safety.md). For what leaves your Mac, see [Privacy](privacy.md).

## Getting started

### What you need

- macOS 26 or later on Apple silicon.
- A Jev (TypeSafe) API key. With the default vision backend, Superdive needs it to see the screen and act. Without one, pick another backend in **Settings… › Vision & Reflexes** (a Groq key, a downloaded local MLX model, or an Ollama server; see [Vision & Reflexes](#vision--reflexes)).
- A Brain: Claude Code, Codex or Antigravity, installed and signed in on this Mac. Superdive runs it through its command-line tool, with your own account.
  - Claude Code: install it from claude.com/code, then run `claude` once in Terminal to sign in.
  - Codex: install it from developers.openai.com/codex, then run `codex login` in Terminal.
  - Antigravity: install it from antigravity.google. With its `agy` command-line tool, it gets a screenshot with each plan, as Claude Code and Codex do. Without `agy`, keep the Antigravity app open: it then plans from text only.
- For voice only: an ElevenLabs API key and the microphone.

### Build and open the app

```sh
scripts/bundle.sh          # builds dist/Superdive.app and dist/superdive (the CLI)
open dist/Superdive.app
```

`bundle.sh` signs the app with your Developer ID when you have one (otherwise Apple Development, otherwise ad-hoc). With a Developer ID signature, macOS keeps Superdive's permissions across rebuilds and certificate renewals. An ad-hoc signed app has to be allowed again after every rebuild.

Look for Superdive's mark in the menu bar. It has no Dock icon unless you turn on **Settings… › Dock › Show in Dock**. The Setup window opens at launch while a required permission or the Jev key is missing, and again whenever a task can't run for want of one. You can open it any time from the menu bar: **Setup…**.

### Setup

Setup has one row for each thing Superdive needs, each with its own live status. Work down the window:

1. **Permissions.** When Setup opens at launch, Superdive asks macOS for each missing permission itself, one system dialog at a time: Screen Recording first, then Accessibility. Allow each one in its dialog or in System Settings › Privacy & Security; the next dialog comes once you have allowed it or come back to Superdive. On current macOS, allowing Accessibility also covers Input Monitoring, so that row turns **Allowed** with it, and Superdive asks for Input Monitoring separately only if it is still missing. Each row's status changes to **Allowed** when you come back. A row still missing has **Open Settings**, which opens its list in System Settings.
   - **Reopen.** macOS applies a new Screen Recording permission only once Superdive starts again. After Superdive has asked for it, the Screen Recording row says "Just allowed it? macOS applies it once Superdive reopens." Click **Reopen** to quit and open Superdive again.
   - **Not in the list?** The Accessibility (on macOS 27, Device Control and Data Access) and Input Monitoring rows show Superdive's icon. Drag it into the list, or click **Show in Finder**: Superdive is shown in Finder and the list opens, so you can drag it across. Clicking **+** in the list and choosing Superdive works too.
   - If Superdive runs outside its app (for example with `swift run`), macOS asks for these permissions for the app that started it, such as Terminal, and there is no icon to drag or Reopen button. Build the app with `scripts/bundle.sh` to give it its own entry.
2. **Keys.** Copy your Jev key and click **Paste**, or click **Type…** and enter it. Superdive tests the key at once and says whether it works. Keys are kept in your login Keychain. The **Vision & Reflexes** row shows which backend is in use (Jev Cloud with on-device Apple Vision OCR by default) and, for the local MLX backend, offers **Download…** for the model.
3. **Shortcuts.** Pick the Talk and Type shortcuts. Click the shortcut, press the new keys, or press Escape to keep the old one. Superdive refuses keys that macOS already uses (such as ⌘Space for Spotlight or ⌃Space for switching input sources), ⌘ shortcuts without ⌃ or ⌥ (apps use those for their menus, such as ⌘V and ⌘W), keys another app holds, and the same keys for both. While the shortcut shows "Press the shortcut…", every key press goes to it, so finish or press Escape before typing elsewhere.
4. **Voice (optional).** Allow the microphone and add your ElevenLabs key only if you want to talk to Superdive. You can skip this: Superdive asks the first time you press Talk.
5. **Try it.** Click **Show me the Apple menu**. Superdive circles the Apple menu and clicks nothing.

#### Permission names on your macOS

The names of these lists in System Settings depend on your macOS version, and Setup uses the names your Mac shows:

| Setup needs | macOS 26 | macOS 27 and later |
|---|---|---|
| Screen capture, to see the screen while a task runs | Screen & System Audio Recording | Screen & System Audio Recording |
| Control of the pointer and keyboard, and control names | Accessibility | Device Control and Data Access |
| Noticing your own mouse and keys, to pause when you take over | Input Monitoring | Input Monitoring |
| Hearing you, only for voice | Microphone | Microphone |

Screen capture, control and Input Monitoring are required before Superdive acts; on current macOS, Input Monitoring comes with control. The microphone is only for voice.

## Talking and typing

| Shortcut | Default | What it does |
|---|---|---|
| Talk | ⌥Space | With the open mic (the default voice mode) or the wake phrase, mutes or unmutes the microphone; muting drops what you were still saying. With push to talk, starts listening, and a second press sends what you said at once. Talk never stops a running task. |
| Type | ⌥⇧Space | Opens a text field in the HUD. During a task, it opens the correction field and pauses the task. While a review card waits, answer the card first: Type doesn't open the field then. Type never stops anything. |
| Dictate | ⌥D | Types what you say into the text field you are in, with no command run and no screenshot taken. Hold it while you speak and let go, or tap to start and tap again to finish. |

All three work from any app, and are also in the menu-bar menu. Change them in Setup or in **Settings… › Shortcuts**. To stop a task, press Escape twice or **Stop** (see [Taking over and stopping](#taking-over-and-stopping)).

### Voice modes

Choose how Superdive listens in **Settings… › Listening › Voice**:

- **Open mic**, the default. The microphone stays open while a session is open, and you just talk. During a task, what you say goes to the task as a correction or a next step, and the task doesn't stop. Talk mutes or unmutes the microphone. Only stretches of speech go to ElevenLabs, and Jev checks each sentence to tell whether it was meant for Superdive: commands and plain questions ("what's on my screen", "why didn't that work", in English or Estonian, with or without a question mark) count; room chatter, TV and speech during a call don't. A sentence it isn't sure about shows "Ignored as side talk" in the HUD instead of vanishing: say just "Superdive" within 12 seconds and that sentence runs, with no need to repeat it. While a task is running, the check is more lenient, since what you say then is nearly always a correction or a "keep going". Superdive's own spoken reply never blocks you: you can give the next command right after it, even on the laptop speakers. Having Slack, Discord, WhatsApp or Telegram in front doesn't make the check stricter; a call does (Zoom, Teams or FaceTime in front, or any app holding the microphone). Working alone? Turn off **Settings… › Listening › Ignore background & side talk**: every sentence then goes straight to Superdive, with no check and nothing sent to Jev. The microphone closes after 60 seconds with nothing said to Superdive (time a task is acting doesn't count), and when the screen locks.
- **Push to talk.** Press Talk to start listening and press it again to send at once. Or hold Talk while you speak and let go to send: a press held longer than about 0.4 seconds sends when you release it, and a quick tap starts or sends.
- **Wake phrase.** Like the open mic, but hands-free Superdive takes only requests that start with its name: "Superdive, open Notes" or "Hey Superdive, open Notes". During a task, "stop" or "wait" on its own needs no name: it stops or pauses the task at once. The phrase is found in the transcript, so other speech goes to ElevenLabs too.

### Talking

With push to talk, press Talk and speak. Your words appear in the HUD as you say them, but nothing acts on half a sentence: only the finished request is sent. A pause to think doesn't cut you off: Superdive sends once it predicts you have finished, or after 1.5 seconds of silence. The microphone closes by itself once you finish, or after 10 seconds without hearing anything. Press Talk again to send at once.

To save time, Superdive starts planning while you are still talking, once your words have held still for a moment. If you then stop without a request, that plan is dropped.

In **Settings… › Listening**, you can pick a **Secondary language** (for example Estonian + English) to constrain Scribe v3 Live to those two languages for faster, cleaner mid-sentence code-switching, or choose **Detect automatically** to enable automatic multilingual code-switching (`multilang_mode`) across languages.

### Dictating

Dictate (⌥D) puts your words into the focused text field sentence by sentence, also across pauses to think, and stops by itself after 20 seconds of silence. An open mic pauses meanwhile and comes back afterwards. Your clipboard is left as it was. If no text field takes the words, they stay on the clipboard and the HUD says so: press ⌘V where you want them. Superdive never dictates into password fields.

#### Changing what you dictated

While you dictate, say one of these on its own, with a short pause before it:

| Say | In Estonian | What happens |
|---|---|---|
| "scratch that", "delete that" | "kustuta see" | Removes the last thing you dictated. Say it again to remove the one before. Right after a change, it puts your words back instead. |
| "make it shorter" (longer, more formal, less formal, friendlier, more polite, simpler) | "tee lühemaks" (pikemaks, ametlikumaks, vabamaks, sõbralikumaks, viisakamaks, lihtsamaks) | Rewrites it |
| "fix the grammar" | "paranda grammatika" | Fixes grammar, spelling and punctuation, nothing else |
| "make that a list", "make that a numbered list" | "tee sellest nimekiri" | One item per line |
| "translate that to Estonian" | "tõlgi see inglise keelde" | Translates it into one of 20 languages |
| "new line", "new paragraph" | "uus rida", "uus lõik" | Starts a new line. It never presses Return, so it doesn't send a message. In a terminal nothing is typed, as a new line could run a command. |

**To type those very words**, say "type" first (in Estonian "kirjuta"): "type scratch that" types "Scratch that". With other words around them they are typed too: "scratch that idea" is just text.

A rewrite is for everything you have dictated since you pressed Dictate, as long as it still stands together right before the cursor. If you pressed Dictate again and haven't said anything new, it is for what you dictated before. The HUD shows "Making it shorter…" meanwhile. If no answer comes within 12 seconds, your text stays as it was.

Superdive only changes text it typed itself, and only while it can see that text right before the cursor. If you have typed, clicked or moved since, or the app doesn't show its text (some web editors don't), the HUD says so and nothing changes. It remembers what it typed until two minutes after you finish, so you can also press Dictate again and say "scratch that".

#### Speak one language, type another

In **Settings… › Words › Type in**, pick a language, or say "dictate in English" ("dikteeri inglise keeles") to Superdive or while you dictate. The HUD then shows "Dictating in English…", and each sentence goes in translated. The language you speak has to be set in **Settings… › Listening**: with only English there, English is typed as you say it and nothing is translated. If the translation fails or isn't there 3 seconds after you said the sentence, your own words go in and the HUD says so. To turn it off, choose **Same as spoken**, which is the default, or say "dictate as spoken" ("dikteeri nagu räägin").

#### Your names and terms

If names come out wrong, list them in **Settings… › Words**, one per line, written the way you want them. "super scribe" then becomes "Superscribe", in dictation and in requests, with ElevenLabs and on your Mac. If something quite different is heard, put that in front: `hau gas = Haugas`. You can also say "add Haugas to my words" ("lisa Haugas minu sõnadesse") or "remove Haugas from my words" ("eemalda Haugas minu sõnadest").

Only whole words with the same letters are changed. A name that is also an ordinary word is always written your way, so leave out names like Mark or Rose if you use the words too. Very common small words ("it", "will") are left as they were heard. ElevenLabs also gets the list as a hint, which the on-device models can't take.

### Speech on your Mac

In **Settings… › Listening** (or Setup), choose **On-Device** to turn speech into text on your Mac instead of with ElevenLabs. It needs no ElevenLabs key, and your audio never leaves the Mac. Pick a model to download, such as Kroko English (71 MB) or TalTech Estonian & English (156 MB); models Superscribe Lite has already downloaded are used as they are.

### Typing

Press Type, write the request and press Return. Shift-Return adds a line. Escape clears what you typed, and Escape twice closes the field. Before Superdive acts, the app you were using comes back to the front.

### What you can ask

Simple commands skip the Brain and finish in about one Jev round trip:

| Say or type | What happens |
|---|---|
| "open Safari", "switch to Notes" | Opens the installed app that best matches the name |
| "open YouTube", "go to github.com", "ava delfi" | Opens the site in your browser (see [Websites and folders](#websites-and-folders)) |
| "search YouTube for lo-fi", "google the weather in Tartu", "otsi YouTube'ist lo-fi" | Opens the site's search results |
| "open the Downloads folder", "ava allalaadimiste kaust" | Opens the folder in Finder |
| "click Compose", "double-click the file", "right-click the photo" | Finds the control on screen and clicks it |
| "type: see you at five" | Types exactly those words into the focused field |
| "press command N", "hit return" | Presses the keys |
| "scroll down", "scroll to the top", "scroll down half a page", "scroll up two pages", "keri pool lehte alla" | Scrolls the front window. A page keeps the last lines in view. For 15 seconds after a scroll, "again", "a bit more" and "back a bit" ("veel", "natuke tagasi") go on from there |
| "louder", "volume 30 percent", "mute the sound", "pause the music", "next song" | Changes the sound (see [Sound and music](#sound-and-music)) |
| "Safari left, Notes right", "make it full size", "put them back" | Arranges windows (see [Arranging windows](#arranging-windows)) |
| "where is Export?", "show me the Wi-Fi menu" | Circles it on screen with a label, without clicking |
| "remember my work email is …", "forget my work email", "clear memory" | Saves, removes or resets facts in local memory (opt-in in Settings › Memory) |
| "make the text bigger", "make the text yellow on black", "subtiitrid suuremaks", "taasta subtiitrid" | Adjusts floating subtitle and reply text size or colours (English or Estonian) |
| "turn on voice replies", "turn off voice replies", "be quiet", "lülita häälvastused sisse" | Toggles ElevenLabs v4 spoken replies or silences current speech (English or Estonian) |
| "what's on my calendar tomorrow?", "am I free on Friday at three?", "remind me to call mum tomorrow at nine", "add dentist on Friday at 10 to my calendar" | Reads or adds to your calendar and reminders without opening an app (English or Estonian; see [Calendar and reminders](#calendar-and-reminders)) |
| "hide Signal from Superdive", "stop hiding Signal", "peida Signal Superdive'i eest", "lõpeta Signali peitmine" | Keeps an app out of Superdive's sight, or asks whether to show it again (see [Hidden apps](#hidden-apps)) |
| "list t3 threads", "tell t3 code …", "new t3 thread: …", "open t3 thread …", "stop t3 thread …", "what did t3 say?" | Controls a paired T3 Code server's threads directly (English or Estonian) |
| "every Friday at four, do my weekly report", "tell me when the export finishes" | Does it later, or watches for it (see [Later](#later)) |

Anything else goes to the Brain, which plans the steps: "reply to Anna that I'm running late", "open Calculator and compute 12 times 7". The Brain writes all the text Superdive types. Questions it can answer ("what does this error mean?") get an answer in the HUD with a **Copy** button (spoken too when spoken replies are on).

Superdive keeps the steps that finished a task the Brain planned. Ask for the same thing again from the same app ("Please select everything and then bold it." counts as the same request as "select everything and then bold it") and it runs those steps straight away, with "Reusing the steps that worked last time" in the HUD instead of waiting for the Brain. Each step still finds its target on the screen as it is then, risky steps still ask for your OK, and the first step that doesn't fit hands the rest to the Brain, whose steps become the new recipe. Ask again within two minutes of a replay and the Brain plans it afresh, as it does when you stop or decline a replay, which also forgets those steps. Nothing is kept for questions, tasks in sensitive apps, tasks you corrected, stopped or declined, or tasks that typed text the Brain wrote (only text in your own words is replayed). Turn it off, or **Forget saved steps**, in Settings › Repeated tasks; "forget everything" clears them too.

When a step opens a menu, profile switcher, dropdown or dialog ("switch my profile to anna@example.com"), Superdive looks again and picks the target inside it, instead of stopping once the menu is open.

Start a request with "think hard" or "carefully" to have the Brain think longer about it. For everyday tasks, keep the Brain's effort at low or medium with a Fast or Ultrafast tier: high and extra-high effort make each Brain turn take several seconds, and they turn off the Instant Fast Planner.

### Websites and folders

Superdive opens a site, a search or a folder straight away. It doesn't look at the screen or type into the address bar for it, so it is also quicker than asking for the same thing in steps.

- **Sites by name:** "open YouTube", "go to Hacker News", "ava Postimees", "mine lehele delfi.ee". It knows about 80 well-known sites, many of them Estonian. Any other site opens by its address: "go to example.org", "open github dot com slash apple", "mine lehele neti punkt ee".
- **Searches:** "search YouTube for lo-fi", "look up Alan Turing on Wikipedia", "search the web for cheap flights", "google hotels in Paris", "otsi Google'ist Tartu ilm", "otsi netist odavaid lende". "Open YouTube and search for lo-fi" works too.
- **Folders:** Downloads, Desktop, Documents, Pictures, Movies, Music, your home folder and Applications: "open the Downloads folder", "ava töölaua kaust". You can also type a path in your home folder: "open ~/Projects".

A page opens in a new tab of the browser you are in, or else in your default browser. To choose another, name it: "open YouTube in Safari", "ava youtube Chrome'is".

An app you have wins over a site with the same name: with Spotify installed, "open Spotify" opens the app. Say "open the Spotify website" for the site. Names that look like files or apps ("budget.csv", "Notes.app") are never opened as sites; if a site really ends that way, say "visit linear.app". Anything with more to it ("search YouTube for lo-fi and play the first one") goes to the Brain, which can open sites, searches and folders the same way.

**Your own sites.** Add them in **Settings… › Websites**: a name to say and an address. Put `{}` in the address where the search words go. With the name "wiki" and the address `https://wiki.example.com/search?q={}`, "open wiki" opens the site and "search wiki for holidays" searches it. A site you add is used instead of a built-in one with the same name, so to search the web with something other than Google, add a site named "google" with that search engine's address. To turn a site of yours off, remove it there.

If nothing opens, the HUD says why: the browser you named isn't on this Mac, there is no such folder, or the browser didn't answer.

### Calendar and reminders

Superdive reads and adds to the calendar and reminders on your Mac directly. No app opens, nothing is clicked, and it works whatever is on screen.

| Say or type | In Estonian |
|---|---|
| "what's on my calendar today", "what do I have this week", "what do I have on Friday afternoon" | "mis mul täna kalendris on", "mis mul sel nädalal kalendris on" |
| "am I free tomorrow at three" | "kas ma olen homme kell kolm vaba" |
| "when is my next meeting" | "millal on mul järgmine koosolek" |
| "what are my reminders for today" | "mis meeldetuletused mul täna on" |
| "remind me to call mum tomorrow at nine", "remind me in 20 minutes to check the oven", "remind me every Friday at four to send the report" | "tuleta mulle homme kell üheksa meelde emale helistada" |
| "add dentist on Friday at 10 to my calendar", "add standup every weekday at 9:30 to my calendar" | "lisa kalendrisse hambaarst reedel kell 10" |

- The answer is short: "Two things tomorrow: Standup at 9:30 and Dentist at 15:00." Asked during the day, it leaves out what is over. Events that repeat are included; ones you declined are not.
- After adding, Superdive looks the event or reminder up again before it says "Added", and says the time back. Say "at four" and you hear "at 16:00": from one to six it takes the afternoon, from seven to eleven the morning. It also says what a new event overlaps.
- An event lasts an hour unless you say otherwise. A day without a time makes it all day.
- New ones go to your default calendar and reminders list. Name another ("in my Work calendar") and the Brain puts it there.
- Anything it can't read with certainty ("remind me about this email when I'm back on Monday") goes to the Brain, which can set places, notes, alerts and repeats too.
- It only reads and adds this way. To change, move or delete an event, or to invite someone, ask as usual: Superdive does that in the app, on screen.

The first time you ask, macOS asks whether Superdive may use your calendar, and separately your reminders. It asks for full access because Superdive reads back what it added. With **Add Only Access** it can still add events, but says "Saved" instead of "Added", since it can't look, and can't say what they overlap or choose a calendar. If you refuse, Superdive tells you where to change it, and tasks the Brain plans use the Calendar and Reminders apps on screen instead.

To turn it off, switch Superdive off in System Settings › Privacy & Security › **Calendars** and **Reminders**.

### Sound and music

macOS does these itself, so they take no clicks, no screen and no Brain. Say them in English or Estonian:

| Say or type | What happens |
| "volume 30 percent", "half volume", "heli 30 protsenti" | Sets the volume |
| "louder", "a bit quieter", "volume up 10 percent", "valjemaks", "natuke vaiksemaks" | Changes it by 10 points, by 5 with "a bit", by 25 with "much", or by as much as you say |
| "mute the sound", "unmute the sound", "vaigista heli", "lülita heli sisse" | Turns the Mac's sound off and on |
| "pause the music", "play the music", "pane muusika pausile" | Pauses or starts whatever plays: Music, Spotify, a video |
| "next song", "previous song", "järgmine lugu", "eelmine lugu" | Skips forward or back |

Superdive reads the volume back and says where it ended up. Many displays and docks have no volume the Mac can change; then it says so, and you use the buttons on the display. Say "the sound" or "the music": "mute" on its own is not about the Mac's sound, and "stop", "wait" and "keep going" are for the task.

There is no quick command for the screen's brightness or for dark mode. Ask for them and the Brain tries it in System Settings, like any other task.

### Arranging windows

| Say or type | What happens |
| "Safari left, Notes right", "Safari ja Notes kõrvuti", "Safari vasakule, Notes paremale" | Puts them side by side. Three apps with a "middle" get a third each |
| "move this to the right half", "put it in the top left corner", "pane see paremasse serva" | Moves the window in front to a half, a third, two thirds or a quarter of the screen |
| "make it full size", "tee see täissuuruseks" | Fills the screen, with the menu bar and the Dock still there (not macOS full screen) |
| "centre it", "pane see aken keskele" | Puts it in the middle, as big as it is |
| "move this to the other screen", "liiguta see teisele ekraanile" | Moves it to your next display |
| "swap these", "swap Safari and Notes", "vaheta need" | The two windows in front, or the two apps you name, change places |
| "put them back", "put the windows back", "pane aknad tagasi" | Undoes the last arranging |

An app you name that isn't running is opened first. Your pointer doesn't move. When an app doesn't let its window get that small, or won't be moved, Superdive says so. A window in macOS full screen stays where it is. "Move this to the left" alone may be about a picture on the page, so for the window say "this window", or "the left half". "Put them back" means the windows only right after you arranged them; "put the windows back" always does. Superdive forgets the old places when it quits.

Both kinds of command also work while a task is running: the task goes on undisturbed, and doesn't take them as a correction. The window the task works in stays where it is until the task is done.

### Later

Superdive can do something at a time you say, or when something happens on screen. It works the same in English and Estonian.

**At a time.** Say when and what to do:

- "every Friday at four, do my weekly report", "every weekday at 9 open Calendar"
- "tomorrow at 8 open Mail and reply to Anna", "in 20 minutes check the build"
- "igal reedel kell neli tee nädala aruanne", "homme kell 8 ava Mail"

Superdive says back what it understood, with the next time. "At four" means 16:00 and "at nine" means 9:00; say "4 am" or "9 in the evening" for the other one. A day without an hour means 9:00. Every 5 minutes is the most often. Only something to *do* becomes a schedule: "add a meeting every Friday" and "remind me to call mum" don't.

When the time comes, the HUD counts down: "Weekly report starts in 10 s". Press **Start now** or **Skip**, or Escape to skip. The countdown waits while you type or talk and while another task runs. Several at the same time run one after another. Anything that sends, deletes, pays or posts waits for your OK, also with **Count down, then go ahead** or **Never ask**.

Schedules run while Superdive is open and the Mac is awake and unlocked. If it is asleep, locked or busy at that moment, Superdive starts as soon as it can within an hour; after that it skips that time and tells you. Nothing runs twice for the same time, also after a restart or a change of clock or time zone. With your first schedule, Superdive offers to **open at login** (off until you turn it on, in the HUD or in Settings › Later).

- "what's scheduled" lists everything
- "cancel the Friday report" deletes one; if several fit, Superdive asks which
- "stop all schedules" turns them all off, "start all schedules" on again

**When something happens.** Say what to wait for, and what to do then if you like:

- "tell me when the export finishes", "let me know when Anna replies"
- "when the build is done, open the log", "open the log when the build is done"
- "anna teada, kui eksport on valmis", "kui ehitus on valmis, ava logi"

Superdive watches the main window of the app in front, or of the app you name ("the export in Final Cut"). You can go on working: the window may be behind others, but not minimized. In a browser, leave that tab showing. While the screen is locked or off it doesn't look, and looks again as soon as it is back. It looks twice before it tells you, and says so if it is already true. What you asked for next then counts down like a schedule. "Tell me when the download finishes" in a browser watches your Downloads folder instead of the screen; macOS asks you once to allow that.

Superdive watches three things at most, each for up to 2 hours (Settings › Later: 1 to 8). It also tells you when the time is up, when the window closed or is minimized, and when an error or a question seems to be in the way. While it watches, the menu bar shows "Watching Final Cut Pro, 12 min" with **Stop Watching**; "stop watching" does the same. It never watches a [sensitive app](safety.md#sensitive-apps), so not a build in Terminal.

Superdive uses macOS notifications to tell you when you are away or in another app. If you don't allow them, the HUD says it, and the last result is in the menu bar and in Settings › Later. During a task, "when it's done, …" is a correction of that task, not a watch.

### Teach mode

Ask "show me how to …" and Superdive teaches instead of doing: it circles each control in turn, labelled "Your turn · Click Export", and moves on when the screen shows you did it. During your turn your own clicks and keys don't pause anything. Escape twice still stops.

## The HUD

The HUD is a small panel at the top of the screen, in the centre until you drag it to a side. It moves to the bottom if it would cover what Superdive is about to click. Superdive's own windows are left out of what it sees, so the HUD and the outlines never confuse it.

| Status | What it means |
|---|---|
| Listening… | The microphone is on. Your words show as you speak. |
| Planning | "Planning your request…": the request is being read or the Brain is planning. |
| Acting | The step under way, with "2 of 5" for longer plans. The chevron shows the whole plan. "Plan updated" means the Brain re-planned. |
| Waiting | "Waiting for Safari to load…": the screen is still loading. |
| Needs you | A review card. See below. |
| Paused | What paused it, such as "Paused: you clicked in Mail", or "You're in control." Nothing happens until you press **Resume** (or, with "Go on by itself after I let go of the mouse" on, until its countdown ends). |
| Your turn | Teach mode: do the step shown. |
| Done | The result, or an answer with **Copy**. A plain Done hides after 6 seconds; answers and pointing stay until you dismiss them. |
| Failed | "Couldn't finish: …" with the reason, and **Try again**. |
| Stopped | "Stopped. Nothing sent." when nothing risky was done, otherwise "Stopped." It hides after 3 seconds. |

Notices such as "Ignored as side talk" also show, and expand the HUD from its orb, after a task has ended, so an open-mic sentence that wasn't taken never disappears silently.

While Superdive acts, an outline shows the control it is about to use.

To get the HUD out of the way, hover over it and click its **X**: it shrinks to a small orb. Neither shortcut minimizes it. After 5 minutes of active running time (not counting time paused or on a review card), the HUD shows a dismissible reminder while the task keeps going.

### Floating subtitles and spoken replies

Skydive-style floating subtitles appear near the bottom centre of the display as a click-through pill, showing live captions while you speak along with Superdive's replies and status updates. Like the HUD, subtitles are excluded from screen captures. Change their size, text colour and background in **Settings… › On-screen text** (checked for 4.5:1 WCAG AA contrast), or ask by voice or typing in English or Estonian — for example `"make the text bigger"`, `"make the text yellow on black"`, `"reset text style"`, `"subtiitrid suuremaks"`, `"kollased subtiitrid mustal"` or `"taasta subtiitrid"`.

Superdive can also speak replies aloud using ElevenLabs v4 streaming TTS (`eleven_v4_turbo` by default, supporting 90+ languages including Estonian, with automatic fallback if unavailable on your workspace). Spoken replies are off by default and use your ElevenLabs API key. Toggle them in **Settings…**, with the HUD's speaker button, or by voice in English or Estonian (e.g. `"turn on voice replies"`, `"turn off voice replies"`, `"lülita häälvastused sisse"`, `"lülita häälvastused välja"`). Say `"be quiet"` or `"ole vait"` — or start speaking a new request — to silence playback right away.

## Review cards

Before anything that sends, deletes, pays, posts or submits, and before every click, scroll, key press and typed text in Terminal, password managers and System Settings, Superdive stops and shows a review card (pointing and opening those apps don't ask; see [Safety](safety.md#sensitive-apps)):

- A question naming the action, such as "Send email to Anna Kask?".
- Where it happens (the window and app), who it goes to, the subject and a preview of the message, or the amount to pay, when Superdive knows them. The recipient is read from the app's own field. When it can't be read, the card shows what was typed as "To (as typed)" and the question doesn't name anyone.
- **Cancel** and a button with the specific verb, such as **Send email** or **Delete**. There is never a plain OK.

Escape or **Cancel** declines, and the task stops there ("Stopped. Nothing sent." when nothing risky went ahead before it). Return never approves. If you click, scroll or type somewhere else while a card waits, the task pauses; on Resume the card comes back with the window and recipient read again.

The card appears as soon as the risky step is located on screen, even while the Brain is still writing the rest of the plan; if the rest of the turn changes, drops or fails that step, the card is withdrawn and never acts on that approval. By default, first-plan risky steps use "Count down, then go ahead" (3 to 30 seconds, 5 by default): the card says "Sending in 5s" and goes ahead unless you cancel, or you can click the action button right away. In **Settings… › Staying in control** you can change the duration or switch to "Ask me every time". A countdown is never used in sensitive apps or an editor's terminal, for payments, for sending to a new or unverified recipient, for deleting several items the app says are selected (in Finder, also when it doesn't say), for a risky step the Brain only came up with in a re-plan or changed mid-turn, after a correction, or while you are in control. Those always wait for your answer.

The third choice, **Never ask (fully automatic)**, shows no review cards at all: Superdive sends, deletes, types in Terminal and brings background apps forward without asking. Only the hard refusals remain (see [Safety](safety.md#what-superdive-will-and-wont-do)), and Superdive still asks before it uses an app you hide from it. Stop and Escape twice still work at any moment.

A review card never grows past the screen: long content, such as a whole script for Terminal, is shortened in the title and scrolls inside the card, and **Cancel** and the action button stay visible below it.

### Answer a card by voice

The card says what to say, such as "Say “send it” or “no”".

- **To go ahead**, say just the words on the card, or "approve". In Estonian: "saada ära", "postita", "kustuta ära" or "kinnita". "Yes", "ok" and longer sentences don't count, so nothing is sent because you said "okay" to someone else.
- **To cancel**, say "no", "cancel", "don't send it" or "not now", or "ei", "ära saada" or "tühista".
- **While you talk, the countdown waits.** If you say something else to the open mic, the card stays up until you answer it. With push to talk or the wake phrase, anything else you say corrects the task, as it always does.
- With push to talk, press Talk and say it. With the wake phrase, start with "Superdive" to go ahead; "no" works without it.
- Payments, deleting several items, calls, sensitive data, Terminal, password managers, System Settings, steps you didn't ask for, and anything a coding agent or a schedule asked for need a click to go ahead. You can still say "no".
- On a call, only "no" works by voice, unless you press Talk first.

Turn it off in **Settings… › Answering by voice**. See [Safety](safety.md#answering-a-card-by-voice) for the exact rules.

## Hidden apps

Some apps are none of Superdive's business. Say "Hide Signal from Superdive" (or "Peida Signal Superdive'i eest"), and from the next look on Superdive doesn't see its windows, its text or its name, and never clicks or types in it. That also works in the middle of a task. "Hide this app from Superdive" hides the one you are in.

- **A task needs it.** Say "open Signal" and a card asks: "Signal is hidden from Superdive. Allow it for this task?" Choose **Allow for this task** or **Keep hidden**. The app is hidden again when the task ends.
- **It is in the way.** Superdive can't see a hidden window, but it checks for one before each click, scroll and key press. If one covers the spot or has the keyboard, the card says so and nothing happens until you answer.
- **Show it again.** Say "Stop hiding Signal" (or "Lõpeta Signali peitmine") and confirm on the card, or turn it off in **Settings… › Hidden apps**.
- **See the list.** Ask "Which apps are hidden from Superdive?" or open **Settings… › Hidden apps**.

Settings lists each app with two switches: **Never show** hides it, and **Always ask** lets Superdive use it but asks before every click, scroll, key press and typed text. Password managers found on your Mac are suggested. Terminals, password managers and System Settings always ask; that switch can't be turned off for them.

What hiding can't do:

- **A website can't be hidden**, only the whole browser.
- **A hidden app's notifications** may still show in what Superdive sees, and so may its icons in the Dock and the menu bar.
- **What Superdive saw before** you hid the app isn't taken back from the services that got it. Superdive forgets its own recent tasks, and the steps it saved in that app.

You can still dictate into a hidden app: the words go in without Superdive looking at it.

## Taking over and stopping

- **Take the mouse, click, scroll or press a key** (any key but a single Escape) and Superdive pauses at once. The HUD says why: "Paused: you clicked in Mail".
- **A bumped mouse doesn't stop the work.** After a small or brief move, Superdive lets go of the pointer, waits until the mouse is still, looks at the screen again and goes on. Keep moving, or move further, and it pauses.
- While it is still thinking, before it acts, only a click, scroll or key pauses it: you can move the mouse. A paused task doesn't resume by itself unless you turn on "Go on by itself after I let go of the mouse" (Settings › Staying in control, off by default): then, once you let go, the HUD counts down. A click, scroll or key cancels the countdown, moving the mouse starts it over, and so does talking. After you say "wait" it goes on only when you say so. **Resume** looks at the screen again before it continues, and brings back the app the task was working in first.
- **Stop** on the HUD ends the task, at any moment, also while Superdive is listening. Stopping a running task leaves the open mic on and drops what you were saying.
- **Escape twice** (within 1.0 seconds) stops from anywhere, at any moment, also while Superdive is listening or while you are typing in the HUD. One Escape alone does nothing to the task, except that it cancels a waiting review card and clears a non-empty draft in the HUD field.
- **Talk and Type never stop anything.** Talk mutes or unmutes the open mic, or with push to talk starts listening or sends what you said; Type opens the text field.

While Superdive moves the pointer, it is Superdive's own: the app icon's split pointer, drawn exactly where your pointer is, which leans into each glide and closes its split as it clicks. Your Mac's pointer is back the moment you move the mouse or take over, and when the task pauses, waits for you or ends; during a review countdown Superdive's pointer rests on the control it is about to press until you move. Choose **Sky** for the same pointer in blue, or **Mac pointer** to keep your own (Settings › Speed › Pointer). The pointer follows the size set in System Settings › Accessibility › Display, Reduce Motion keeps it still apart from the click, and it shows in your screen recordings and screen shares but never in the screenshots the Reflexes or the Brain see.

Clicks on the HUD itself, such as Stop or Resume, don't count as taking over. After you press Resume or answer a card, moving the pointer back to your work doesn't either.

Superdive also pauses while a password field has the keyboard, and it never types into a password field.

### Background mode

Background mode is optional and off by default (**Settings… › Background mode › Work in the background when possible**). When a task runs in another app behind your windows:

- Superdive draws its own pointer mark only over the visible part of the target window, so it disappears cleanly behind any window covering it and leaves your pointer and keyboard alone.
- The HUD shows "Working in \<App>, behind your windows." while acting, and "Done in \<App>." with a **Show \<App>** button when finished. **Show \<App>** brings the app forward only when you click it.
- Risky background steps always wait for your explicit answer (never a countdown) and include a preview crop of the target window around the control. Steps that need the app in front (right-click, drag, hover, menus, or document shortcuts such as Save and Undo) ask on a bring-forward card (**Bring forward** or **Not now**). With **Never ask (fully automatic)**, neither asks: risky steps go ahead and the app is brought forward when needed.
- Only input in that target app pauses Superdive; the HUD's **Stop** button always works, and Superdive never types into the app you're in.
- Sensitive apps, games, Screen Sharing and any apps you add to **Always in front** always stay in front.

## Corrections

While a task runs, click **Type a correction…** or press the Type shortcut. The task pauses and the HUD asks "What should change?". Type the correction and press Return. The task starts again with your original request, the steps already done and your corrections, so it doesn't repeat what worked. A corrected run's review cards always wait for your answer.

With the open mic, just say the correction: the task doesn't pause, and goes on with it. If a task seems stuck, say "keep going" (or repeat the request): when it has shown nothing new for 10 seconds, it plans again from where it is, and if a second nudge a few seconds later still changes nothing, the task restarts with what it has already done. While it is visibly working, the HUD just says "Still working on that…". A task you paused stays paused until you press **Resume**. While a review waits for your explicit answer, spoken corrections are dropped: answer it first, by voice or with a click (see [Review cards](#review-cards)), then say the correction again. "Stop" and "wait" still work. The HUD's microphone button mutes or unmutes.

With push to talk, click the HUD's microphone or press Talk: the task pauses while you say the correction. Pressing Talk while you are saying it sends it at once: it doesn't stop the task. To stop the task, press Stop or Escape twice.

After a task ends, **Try again** reruns it as it last ran, corrections included. A new request after Stop is a new task.

## T3 Code

Pair Superdive directly with a running T3 Code server in **Settings… › T3 Code** to control coding threads by voice or typing without switching windows:

- **Pair by URL or code:** paste a pairing link (`t3code://pair?…` or `http(s)://…/pair#token=…`) or bare authorization code into **Pairing link or code** (with **Server URL**, defaulting to `http://127.0.0.1:3773`) and click **Pair**.
- **Pair by QR code:** click **Scan QR on Screen** to scan and pair with a T3 Code pairing QR code visible on screen.

Your bearer token is stored only in macOS Keychain. Once paired, you can choose a **Default project** and **Default thread**, click **Refresh Threads**, or **Disconnect** at any time. Say or type commands in English or Estonian (`"open T3 Code"` still opens the app itself):

| Say or type | What happens |
| --- | --- |
| "list t3 threads", "what's running in t3" | Reads out your threads and what they're doing |
| "tell t3 code to run the tests", "tell t3 thread skyclone to …" | Sends the message to the default thread, or the one named |
| "new t3 thread: add dark mode", "new t3 thread in skyclone: …" | Starts a thread in the default project, or the one named |
| "what did t3 say?", "is t3 thread skyclone done?", "mida t3 ütles?" | Says whether the thread is still working and reads the start of its latest reply |
| "stop t3 thread", "stop t3 thread skyclone" | Interrupts the running thread, or the one named |
| "open t3 thread skyclone" | Brings T3 Code to the front and clicks the thread in its sidebar |

Every command but "open t3 thread" talks to the server only, so it works while a task is running without disturbing it: the answer shows as a notice and is spoken. "T three" and "tea three code", as speech-to-text sometimes writes T3, work too. A command that names no thread goes to your **Default thread**, and without one to your most recently active thread. Threads an agent started (subagents and delegated tasks) are never picked unless you name them, so set a **Default thread** if you work in one thread most of the time.

## Coding agents

Claude Code, Codex, Cursor and other coding agents can use Superdive to test the apps they build: click through them, type, and check what a window shows. It is off until you turn it on.

1. Turn on **Settings… › Coding agents › Let coding agents use Superdive**.
2. Click the button for your agent. **Claude Code** copies a command to paste in Terminal. **Codex** copies a few lines for `~/.codex/config.toml`. **JSON** copies a config for Cursor and other apps that read `mcpServers`.
3. Start your agent again, then ask it something like "build the app, open it, and check with Superdive that Save is disabled until I type a name".

The same section shows which agents are connected now. If Superdive isn't running when an agent needs it, it starts in the background, without opening a window.

| The agent can | What happens |
|---|---|
| `do` | Does a task you or the agent put in plain words, and says how it ended |
| `steps` | Runs an exact list of clicks, typing, keys and waits, with no Brain. It stops at the first step that fails and says which one and why |
| `check` | Says whether statements such as "the Save button is disabled" are true, false or unsure, all from one picture |
| `see` | Gets a picture of one app's window and the names of its controls |
| `status`, `stop` | Sees whether Superdive is free, and stops its own task |

What to expect:

- **You see who asks.** The HUD shows the agent's name before everything it does ("Claude Code: Click the Save button"), and so does a review card.
- **You go first.** While your own task runs, or while you talk or type to Superdive, an agent waits, and after 30 seconds it is told that Superdive is busy. If you ask for something while an agent's task runs, that task stops and yours starts.
- **Your work stays in front.** An agent's task works behind your windows when its app allows it. Apps that don't, such as Electron apps, come to the front.
- **Sending, deleting, paying and posting wait for your click**, also with **Never ask** or a countdown chosen for your own tasks. An agent's task that waits for you for 5 minutes, on a card or paused, stops.
- **Stop and Escape twice** stop an agent's task as any other, and the agent is told that you stopped it.
- **Private apps are off limits.** Agents never see or use terminals, password managers, System Settings and the other [sensitive apps](safety.md#sensitive-apps).

To end it, turn the switch off: running tasks of agents stop and their connections close.

## Vision & Reflexes

The Reflexes are the fast checks that find controls and confirm each step. Pick their engine in **Settings… › Vision & Reflexes › Engine**:

| Engine | Needs | Typical time per check | Notes |
|---|---|---|---|
| **Jev (Cloud)**, the default | A Jev key | About 170–210 ms | Fastest and most reliable in daily use. Multi-step planning still runs through your Brain. |
| **Groq (Fast Cloud)**, experimental | A Groq API key | About 0.4–0.9 s | `qwen/qwen3.8-27b` (default) or `qwen/qwen3.6-27b`. Also runs the Instant Fast Planner. |
| **Built-in Local (MLX)** | A one-time model download (about 2–16 GB) | About 1.2–2.3 s with Qwen3-VL 4B | Screenshots for these checks stay on this Mac; the Brain still gets one when it plans, and until the model is downloaded the checks go to Jev if you have a Jev key. **Unified** (one model, Qwen3-VL 4B by default) is the most accurate; **Dual-Model Turbo** is faster but its small Gemma 4 E2B reflex model often misreads the screen. |
| **Ollama / Local Server** | An Ollama server with a vision model (such as `qwen3-vl:4b`) | Depends on your hardware | Click **Detect Local Models** to refresh. |

Times are from `superdive benchmark` on an M3 Max; yours will differ. With Groq, Local MLX or Ollama selected and no model ready, Superdive falls back to Jev when you have a Jev key.

Two more switches sit in the same section:

- **Fast Apple Vision OCR clicks (Tier 0)**, on by default and used with every engine: visible text labels are found on-device with Apple Vision and Accessibility, so safe clicks on buttons such as "Compose" skip the vision model. Risky targets always go through the full check.
- **Instant Local Fast Planner (1–3 step commands)**, Groq, Local MLX and Ollama only: short commands are planned by the vision model in well under a second, and anything complex, multi-step, in a sensitive app, or asked with high or extra-high Brain effort goes to the Brain instead.

## Settings

Open **Settings…** from the menu bar. Changes are saved as you make them.

| Section | Settings |
|---|---|
| Custom instructions | How you like things done: preferences the Brain uses when it plans |
| Memory | Opt-in cross-session memory (off by default): remember facts you explicitly ask Superdive to save, inspect or delete individual facts, and **Reset memory** |
| Repeated tasks | **Reuse steps for repeated tasks** (on by default) and **Forget saved steps** |
| Later | Your schedules, each with a switch and a delete button; what is being watched now, with **Stop**; how long a watch lasts at most (2 hours by default); **Open at login** (off by default); how the last ones went |
| Brain | Claude Code, Codex or Antigravity; the model; the effort (not used by Antigravity); **Speed tier** (`Standard`, `Fast` or `Ultrafast` for Codex; `Standard` or `Fast` for Claude Code — uses a higher speed/priority tier when available on your account; not used by Antigravity) |
| T3 Code | Direct T3 Code server pairing via pairing URL, authorization code or **Scan QR on Screen** (token kept in Keychain), plus default project and thread selection |
| Coding agents | Off by default. **Let coding agents use Superdive**, who is connected, and setup to copy for Claude Code, Codex and others (see [Coding agents](#coding-agents)) |
| CarPlay & iPhone Remote | Off by default (no port open). Turn on to pair [Superdive Car](../SuperdiveCar/README.md) with a single-use QR code that expires after 10 minutes; paired device tokens are kept in the Keychain; **Revoke Paired Devices** removes them |
| Speed | Speed preset (Default, Fastest or Custom); Action speed (Deliberate, Balanced or Fast; Balanced by default); Pointer (Superdive, Sky or Mac pointer; Superdive by default, see [Taking over and stopping](#taking-over-and-stopping)). Applies to the next task |
| Vision & Reflexes | The engine (Jev by default, Groq, Local MLX or Ollama, see [above](#vision--reflexes)) and its model, key or server; Tier 0 Apple Vision OCR (on by default); the Instant Local Fast Planner; screen frames per second (60 by default); local model downloads, warm-up and deletion |
| Staying in control | Before sending, deleting, paying or posting: **Ask me every time**, **Count down, then go ahead** (5 s by default) or **Never ask (fully automatic)**; Keep focus in Superdive; go on by itself after you let go of the mouse (off by default) |
| Answering by voice | Answer review cards by voice, such as "send it" or "no" (on by default) |
| Hidden apps | One list with two switches per app: **Never show** and **Always ask** (see [Hidden apps](#hidden-apps)) |
| Background mode | Work in the background when possible (off by default); use private event routing for clicks (off by default); apps that always stay in front |
| Listening | Voice: open mic (the default), push to talk or wake phrase; **Ignore background & side talk** (open mic only, on by default; turn off when working alone so every sentence is taken); primary **Language** (Mac default, specific language, or **Detect automatically**, which enables Scribe v3 Live automatic multilingual code-switching via `multilang_mode`); **Secondary language** (e.g. Estonian + English) to constrain Scribe v3 Live to two languages for faster mid-sentence code-switching; listen to computer audio, so you can say "reply to what she just said" (kept in memory for 5 minutes only). |
| Words | Your names and terms, one per line, and **Type in**: the language Dictate types (Same as spoken by default), see [Dictating](#dictating) |
| Voice replies & Subtitles | Optional ElevenLabs v4 streaming TTS (`eleven_v4_turbo` by default, off by default): enable or disable spoken answers, pick a voice, model and speed; also toggleable by voice or the HUD speaker button |
| Sound triggers | Off by default. On-device Apple SoundAnalysis listens on the session mic for sounds such as a snap and runs a standing rule ("when I snap, send the draft"). Triggered commands go through the same review rules as any other request |
| Websites | Your own sites to open and search by name, with `{}` in the address where the search words go (see [Websites and folders](#websites-and-folders)) |
| On-screen text | Text colour, background and size for replies, callouts and floating subtitles (WCAG AA 4.5:1 contrast checked; also adjustable by voice in English or Estonian) |
| Shortcuts | Talk and Type |
| Dock | Show in Dock (off by default) |
| Updates | The version you have and what's new in it; **Look for new versions** and **Install them automatically** (both on by default, see [Updates](#updates)); **Check for Updates…** |
| Advanced thresholds | How sure Jev must be before acting, the step budget (100), the time limit (600 s), the number of re-plans (5) and Brain turns (20) |
| Debug strip | Shows each decision's observe, Jev and act times, the Brain's wait for its first step, and the task's Jev tokens |

### Updates

Once a day, Superdive asks GitHub whether there is a new version. A new one downloads in the background and waits for a quiet moment: nothing running, no window of Superdive's open, nothing being said or typed, and the mouse and keyboard untouched for five minutes. Then Superdive closes, installs it and opens again as you left it, with the session panel and the open mic as they were. Your permissions, keys and settings stay.

- **Don't want to wait?** Choose **Update to … and Reopen** in the menu bar. It only waits for a running task to finish.
- **Prefer to be asked?** Turn off **Install them automatically** in Settings › Updates. The menu bar then says when a new version is available, and nothing is downloaded until you choose it.
- **Prefer to do it yourself?** Turn off **Look for new versions**. **Check for Updates…** in the menu bar still works.

Every update must carry two signatures, Superdive's own update key and Apple's Developer ID, and the list of versions is signed too. Anything else is refused. Versions before 0.3.0 can't update themselves: download the new one once from the [latest release](https://github.com/Siim/superdive/releases/latest).

## What Superdive is sensing

The menu-bar mark shows a dot while the microphone is live or the screen is being watched, and a ring while computer audio is on. The menu spells it out: "Microphone is live", "Screen is being observed", "Computer audio is on". The screen is only watched while a task runs, while Superdive plans ahead for words you are still saying, and, one window of it, while you have asked to be told when something happens there ("Watching Xcode, 12 min" in the menu).

## Troubleshooting

| You see | What to do |
|---|---|
| "Superdive needs … before it can act. Allow it in Setup." | Setup opens. Turn Superdive on in that list in System Settings. If it isn't in the Accessibility or Input Monitoring list, drag its icon from Setup into it. |
| The status stays "Not set up" after you turned it on | For Screen Recording, click **Reopen** on its row: macOS applies it only after a relaunch. Otherwise quit and reopen Superdive. |
| macOS asks for the permissions again after a rebuild | The app was signed ad-hoc, so macOS treats each build as a new app. Build with a Developer ID identity in your keychain and `bundle.sh` signs with it, so the permissions stay. For an ad-hoc build, turn the permission off and on, or remove Superdive from the list and add it again. |
| "Add your Jev key in Setup first." | Paste your Jev key in Setup and click **Test**. |
| "Add your ElevenLabs key in Setup to use voice." or "ElevenLabs rejected your key." | Paste or replace the ElevenLabs key in Setup. |
| "Claude Code is signed out. Sign in from Terminal." (or Codex) | Run `claude` or `codex login` in Terminal. |
| "… hit its usage limit." | Wait, or pick another Brain in Settings. |
| "Antigravity isn't running." | Open the Antigravity app, then try again. |
| "… stays hidden from Superdive." or "… is in the way, and it stays hidden from Superdive." | The task needed an app you hide. Run it again and choose **Allow for this task**, move that app's window away, or show the app again in **Settings… › Hidden apps**. |
| "Couldn't keep an app you hide out of the picture, so Superdive didn't look. Try again." | The hidden app was just opening. Try again in a moment. |
| "Superdive's own window stayed in front, so nothing was done." | Click the app you want to use, then try again. Superdive never acts on its own windows. |
| "… is a macOS shortcut." when picking a shortcut | Pick other keys, or turn that shortcut off in System Settings › Keyboard › Keyboard Shortcuts. |
| "… is a menu shortcut in apps." when picking a shortcut | Add ⌃ or ⌥ to it, so it doesn't take a menu command such as paste from every app. |
| "Couldn't find …" | Describe the control as it looks on screen, for example "the blue Send button". |
| "Superdive isn't allowed to use your calendar." (or reminders) | Turn Superdive on in System Settings › Privacy & Security › Calendars (or Reminders), then ask again. |
| "Superdive may only add to your calendar, not read it." | Choose **Full Access** for Superdive in System Settings › Privacy & Security › Calendars. |
| "… is minimized, so Superdive can't see it." | macOS gives no picture of a minimized window. Open it; it may stay behind other windows. |
| "Skipped. It was due …" | The Mac was asleep, locked or busy, or Superdive wasn't open, for more than an hour. Turn on **Open at login** in Settings › Later. |
| "Stopped after 100 steps." or "Took longer than the time limit." | Split the task, or raise the step budget or time limit in Advanced thresholds. Time spent paused or on a review card doesn't count. |
| "Download the local vision model first, or add a Jev key in Setup." | The engine is Built-in Local (MLX) and its model isn't downloaded. Download it in **Settings… › Vision & Reflexes**, or switch the engine to Jev. |
| "Add your Groq API key in Settings → Vision & Reflexes first." | Paste a Groq key there, or switch the engine back to Jev. |
| "Set an Ollama server URL and model in Settings → Vision & Reflexes." | Start Ollama with a vision model pulled, then click **Detect Local Models**. |
| "Picking it back up…" | You said "keep going" or repeated the request while the task had shown nothing new for 10 seconds, so it is planning again from where it is. |
| "Ignored as side talk. Say "Superdive" to run it." | The open mic wasn't sure the sentence was meant for Superdive. Say just "Superdive" within 12 seconds to run it as you said it, start your next request with "Superdive", or turn off **Ignore background & side talk** in Settings › Listening when you work alone. |
| An answer appears in the HUD but you hear nothing | Spoken replies are off by default. Say "turn on voice replies" or turn them on in **Settings… › Voice replies & Subtitles**. |
| Every step feels slow, or steps fail to see what's on screen | Check **Settings… › Vision & Reflexes**: Jev is the fastest engine, and Local MLX's Dual-Model Turbo profile often misreads the screen (use Unified). Check the Brain's effort too: high and extra-high make every Brain turn take several seconds. |

The `superdive` command-line tool runs the same engine without the HUD, which helps when something only fails in the app: `superdive run "<request>"`, `superdive point "<thing>"`, `superdive listen`, `superdive bench` and `superdive benchmark` (vision engines head to head). It reads the same keys as the app. The local diagnostic log at `~/Library/Logs/Superdive/superdive.log` (numbers and enums only) shows time per state, Brain and Reflex times and, for the open mic, a `voice_gate` record for each sentence with its addressee score and the threshold it had to pass, a `pause` record with what paused the task (`pause_cause`), a `hold` record of the kind `hand_moving` for each nudge of the mouse it waited out, and a `hold` record for any wait of half a second or more that nothing else records (the zero-VLM label and text lookup, a speculative plan winding down, a step held while Superdive's text field has the keyboard, a Brain turn that went quiet), so a stall names its cause.
