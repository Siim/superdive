# Superdive user guide

Superdive lives in the menu bar. Tell it what to do, by voice or by typing, and watch your Mac do it. You can take over at any moment.

This page is about using it. [Safety](safety.md) says what Superdive will and won't do, and [Privacy](privacy.md) says what leaves your Mac.

- [Getting started](#getting-started)
- [Talking and typing](#talking-and-typing)
- [What you can ask](#what-you-can-ask): [websites](#websites-and-folders), [sound](#sound-and-music), [windows](#arranging-windows), [calendar and reminders](#calendar-and-reminders), [schedules and watches](#later)
- [Dictating](#dictating)
- [The HUD](#the-hud), [review cards](#review-cards), [taking over](#taking-over-and-stopping) and [corrections](#corrections)
- [Hidden apps](#hidden-apps)
- [Coding agents](#coding-agents), [T3 Code](#t3-code) and the [iPhone remote](#iphone-and-carplay-remote)
- [Vision & Reflexes](#vision--reflexes), [Settings](#settings), [updates](#updates) and [troubleshooting](#troubleshooting)

## Getting started

### What you need

- macOS 26 or later on Apple silicon.
- Something that finds things on the screen. By default that is Jev (TypeSafe), with your own Jev key. A Groq key, a model on your Mac or an Ollama server can do it instead (see [Vision & Reflexes](#vision--reflexes)).
- A Brain, for anything beyond [simple commands](#simple-commands): Claude Code, Codex or Antigravity, installed and signed in on this Mac. Superdive uses it with your own account.
  - Claude Code: install it from claude.com/code, then run `claude` once in Terminal to sign in.
  - Codex: install it from developers.openai.com/codex, then run `codex login` in Terminal.
  - Antigravity: install it from antigravity.google. With its `agy` command-line tool, it gets a screenshot with each plan, as Claude Code and Codex do. Without `agy`, keep the Antigravity app open: it then plans from text only.
- To talk to it: a microphone, and either an ElevenLabs key or a [speech model on your Mac](#languages-and-speech-on-your-mac).

### Install

Download Superdive as the [README](../README.md#install) says. Or build it yourself:

```sh
scripts/bundle.sh          # builds dist/Superdive.app and dist/superdive (the CLI)
open dist/Superdive.app
```

`bundle.sh` signs the app with your Developer ID when you have one (otherwise Apple Development, otherwise ad-hoc). With a Developer ID signature, macOS keeps Superdive's permissions across rebuilds. An ad-hoc signed app has to be allowed again after every rebuild.

Look for Superdive's mark in the menu bar. It has no Dock icon unless you turn on **Settings › Dock › Show in Dock**.

### Setup

The Setup window opens at launch while a required permission or the key for seeing the screen is missing, and again when a task can't run for want of a permission or the Jev key. You can open it any time from the menu bar: **Setup…**. Work down its rows:

1. **Permissions.** When Setup opens at launch, Superdive asks macOS for each missing permission itself, one system dialog at a time: Screen Recording first, then Accessibility. Allow each one in its dialog or in System Settings › Privacy & Security. The next dialog comes once you have allowed it or come back to Superdive. On current macOS, allowing Accessibility also covers Input Monitoring, and Superdive asks for Input Monitoring separately only if it is still missing. A row turns **Allowed** when it is done. One still missing has **Open Settings**, which opens its list in System Settings.
   - **Reopen.** macOS applies a new Screen Recording permission only once Superdive starts again. After Superdive has asked for it, the row says "Just allowed it? macOS applies it once Superdive reopens." Click **Reopen**.
   - **Not in the list?** The Accessibility (on macOS 27, Device Control and Data Access) and Input Monitoring rows show Superdive's icon. Drag it into the list, or click **Show in Finder** and drag it from there. Clicking **+** in the list and choosing Superdive works too.
   - If Superdive runs outside its app (for example with `swift run`), macOS asks for the app that started it, such as Terminal. Build the app with `scripts/bundle.sh` to give it its own entry.
2. **Keys.** Copy a key and click **Paste**, or click **Type…** and enter it. Superdive tests it at once and says whether it works. Keys are kept in your login Keychain. The **Vision & Reflexes** row shows which engine finds things on the screen.
3. **Shortcuts.** Pick the Talk, Type and Dictate shortcuts: click one and press the new keys, or press Escape to keep the old ones. Superdive refuses keys that macOS uses (such as ⌘Space for Spotlight), ⌘ shortcuts without ⌃ or ⌥ (apps use those for their menus, such as ⌘V), keys another app holds, and the same keys for two of them.
4. **Voice (optional).** Allow the microphone, and add an ElevenLabs key or download a speech model. You can skip this if you only type.
5. **Try it.** Click **Show me the Apple menu**. Superdive circles the Apple menu and clicks nothing.

#### Permission names on your macOS

The names of these lists in System Settings depend on your macOS version. Setup uses the names your Mac shows:

| Setup needs | macOS 26 | macOS 27 and later |
|---|---|---|
| Screen capture, to see the screen while a task runs | Screen & System Audio Recording | Screen & System Audio Recording |
| Control of the pointer and keyboard, and control names | Accessibility | Device Control and Data Access |
| Noticing your own mouse and keys, to pause when you take over | Input Monitoring | Input Monitoring |
| Hearing you, only for voice | Microphone | Microphone |

All but the microphone are required before Superdive acts.

## Talking and typing

| Shortcut | Default | What it does |
|---|---|---|
| Talk | ⌥Space | With the open mic (the default voice mode) or the wake phrase, mutes or unmutes the microphone; muting drops what you were still saying. With push to talk, starts listening, and a second press sends what you said at once. Talk never stops a running task. |
| Type | ⌥⇧Space | Opens a text field in the HUD, Superdive's small panel. During a task, the field is for a [correction](#corrections). While a review card waits, answer the card first: Type doesn't open the field then. While a [coding agent's](#coding-agents) task runs, the field always opens, and is for a request of your own. |
| Dictate | ⌥D | Types what you say into the text field you are in, the HUD's own too (see [Dictating](#dictating)). No command runs and no screenshot is taken. Hold it while you speak and let go, or tap to start and tap again to finish. |

All three work from any app and are also in the menu-bar menu. Change them in Setup or in **Settings › Shortcuts**. To stop a task, press Escape twice or **Stop** (see [Taking over and stopping](#taking-over-and-stopping)).

### Voice modes

Choose how Superdive listens in **Settings › Listening › Voice**:

- **Open mic**, the default. The microphone stays open and you just talk. During a task of yours, what you say goes to the task as a correction, and the task doesn't stop. The microphone closes after 60 seconds with nothing said to Superdive (time a task is acting doesn't count), and when the screen locks or the Mac sleeps. Press Talk to open it again.
- **Push to talk.** Press Talk, speak, and press it again to send at once. Or hold Talk while you speak: a press held longer than about 0.4 seconds sends when you release it, and nothing before that, however long you pause to think. After a short press you can also just finish: Superdive sends when it is sure you are done, or after a second and a half of silence. If it hears nothing for 10 seconds, the microphone closes, unless you hold the key. If part of a request is missing, nothing runs: what was heard is in the text field, and the HUD says why. That happens when the connection drops, when no answer comes, or when a part sounded like your Mac's own speakers. Pressing Dictate in the middle of a request also puts it there.
- **Wake phrase.** Like the open mic, but Superdive takes only requests that start with its name: "Superdive, open Notes" or "Hey Superdive, open Notes". During a task, "stop" or "wait" on its own needs no name: it stops or pauses the task at once. Going on does need it: say "Superdive, continue". The name is found in the written-out words, so with ElevenLabs your other speech goes there too.

Your words appear in the HUD as you say them. Superdive never clicks, types or presses keys on half a sentence. To save time, it starts planning once your words have held still for a moment, and it may already open the app you named and move the pointer to a control you named. With [background mode](#background-mode) on it does none of this before you have finished. If no request comes of it, the plan is dropped, but an app it opened stays open.

### What the open mic takes as yours

A sentence that starts with "Superdive" always counts. For any other, Jev reads the text and judges whether it was meant for Superdive. Requests and plain questions count ("what's on my screen", "why didn't that work"). Talk in the room and a TV shouldn't. It is a judgment, so it can be wrong both ways.

- **Not sure?** The HUD shows `Ignored as side talk. Say "Superdive" to run it.` Say just "Superdive" within 12 seconds and that sentence runs. The same works when Jev didn't answer and the HUD says `Didn't catch whether that was for me.` Talk that clearly wasn't for Superdive is ignored without a notice.
- **During a task** the check is a little more lenient, as what you say then is mostly about the task.
- **On a call** Jev is told that you are on one, so you may well be talking to someone else. The check is then no more lenient during a task. A call means that Zoom, Teams, FaceTime, Webex, Skype, RingCentral or Phone is in front, or that one of them, Slack, Discord, WhatsApp, Telegram or a web browser is using the microphone.
- **While a task is paused**, "resume", "continue" or "go ahead" on its own is checked first, so a colleague's words don't restart it. "Superdive, continue" works at once, unless a review card waits.
- **While your Mac plays something through its speakers**, Superdive may not tell that sound from your voice. Start with "Superdive" then. During a task, "stop" and "wait" still work without the name. Other sentences are dropped, and the HUD says that the speakers are playing. This doesn't apply while **Listen to computer audio** is on.

**Without a Jev key** there is no such check. The open mic then takes only sentences that start with "Superdive", "stop", "wait" and "resume" during a task, and what you say right after an answer (10 seconds) or a question (20 seconds) it showed, unless you are on a call. The first time it drops a sentence after the microphone opened, the HUD tells you so.

**Working alone?** Turn off **Settings › Listening › Ignore background & side talk**. Every sentence is then taken as a request, also ones you didn't mean for Superdive, and like any request it can go to Jev and the Brain. While a task runs, single words and fillers are still ignored.

### Languages and speech on your Mac

Set the language you speak in **Settings › Listening › Language**. If you mix two, such as Estonian and English, add a **Secondary language**. **Detect automatically** leaves it to the speech recognition to work out the language.

ElevenLabs turns your speech into text unless you choose **On-Device** in **Settings › Listening › Speech recognition** (or in Setup) and download a model, such as Kroko English (71 MB) or TalTech Estonian and English (156 MB). Models that Superscribe Lite downloaded are found by themselves. With **On-Device**, no audio leaves your Mac, and plain dictation works offline. Voice commands still send their text to Jev and your Brain, and spoken replies still use ElevenLabs.

### Typing

Press Type, write the request and press Return. Shift-Return adds a line. Escape clears what you typed, and Escape twice closes the field. Before Superdive acts, the app you were using comes back to the front.

Nothing else takes your words or the keyboard while you type. When a task ends, its answer shows under the field, and what you send then is a new request. A review card waits until you close the field or press **Show review**; typing "no" and Return declines it, and typing "yes" only shows it. Press Type again, or **Resume**, and the field closes but keeps your words for the next time. Only a field left open and empty closes by itself: when your phone, a schedule or a coding agent asks for something and nobody has typed or dictated in it for 10 seconds.

Typing turns the microphone off, and what you were just saying moves into the field. To go back to talking, press Talk or ⌘D: what you typed goes in front of the next sentence you say. If that sentence answers a review card, is for the task ("wait") or isn't taken, what you typed is back in the field instead. After you send or close the field, the microphone stays off until you press Talk.

## What you can ask

### Simple commands

These skip the Brain. Nearly all of them work in English and Estonian:

| Say or type | What happens |
|---|---|
| "open Safari", "switch to Notes" | Opens the installed app that best matches the name |
| "open YouTube", "search YouTube for lo-fi", "open the Downloads folder" | Opens the site, search or folder (see [Websites and folders](#websites-and-folders)) |
| "click Compose", "double-click the file", "right-click the photo" | Finds the control on screen and clicks it |
| "type: see you at five" | Types exactly those words into the text field you are in |
| "press command N", "hit return" | Presses the keys |
| "scroll down", "scroll to the top", "scroll down half a page", "scroll up two pages", "keri pool lehte alla" | Scrolls the front window. A page keeps the last lines in view. For 15 seconds after a scroll, "again", "a bit more" and "back a bit" ("veel", "natuke tagasi") go on from there, also with "scroll" or "keri" in front. At other times "scroll a bit more" and "keri veel" go down, and "scroll back two pages" goes up |
| "where is Export?", "show me the Wi-Fi menu" | Circles it on screen with a label, without clicking |
| "louder", "pause the music" | Changes the sound (see [Sound and music](#sound-and-music)) |
| "Safari left, Notes right", "make it full size" | Arranges windows (see [Arranging windows](#arranging-windows)) |
| "what's on my calendar tomorrow?", "am I free on Friday at three?", "remind me to call mum tomorrow at nine" | Reads or adds, without opening an app (see [Calendar and reminders](#calendar-and-reminders)) |
| "every Friday at four, do my weekly report", "tell me when the export finishes" | Does it later, or watches for it (see [Later](#later)) |
| "hide Signal from Superdive" | Keeps an app out of Superdive's sight (see [Hidden apps](#hidden-apps)) |
| "list t3 threads", "tell t3 code to run the tests" | Works with your T3 Code threads (see [T3 Code](#t3-code)) |
| "remember my work email is …", "forget my work email" | Saves or removes a fact. Saving works once you turn on **Remember facts across sessions** in **Settings › Memory** |
| "make the text bigger", "turn on voice replies", "be quiet" | Changes what you see and hear of its answers (see [Subtitles and spoken replies](#subtitles-and-spoken-replies)) |

### Bigger tasks

Anything else goes to the Brain, which plans the steps: "reply to Anna that I'm running late", "open Calculator and compute 12 times 7". The Brain can write the text that goes in. If you ask something it can answer ("what does this error mean?"), the answer shows in the HUD with a **Copy** button.

Start a request with "think hard" or "carefully" and the Brain thinks longer about it. For everyday tasks, low or medium effort in **Settings › Brain** is enough. High effort and above make the Brain slower, and they turn off the Instant Fast Planner (see [Vision & Reflexes](#vision--reflexes)).

### Showing you how

Ask "show me how to …" and Superdive teaches instead of doing. It circles each control in turn, labelled "Your turn · Click Export", and moves on when the screen shows you did it. During your turn, your own clicks and keys don't pause anything. Escape twice still stops.

### Repeated tasks

When a task the Brain planned finishes cleanly the first time, Superdive keeps its steps. Ask for the same thing again and it runs those steps at once, without waiting for the Brain. "Please" and punctuation don't matter. If the steps don't begin with opening an app, you have to be in the same app as the first time.

Each step still finds its target on the screen as it is then. The first step that doesn't fit hands the rest to the Brain. If the result wasn't what you wanted, ask again within two minutes and the Brain plans it afresh.

Superdive never keeps the steps of:

- a task that sends, deletes, pays or posts
- a task the Brain had to re-plan, or that you corrected, stopped or declined
- a task in a sensitive app or in the background, one that needed or ran into an app you hide, and one that used your calendar or reminders
- a question
- a task that typed text in other words than yours, dragged or drew something, or was very long

To turn it off, use **Settings › Repeated tasks**. **Forget saved steps** there deletes them, and so does saying "forget everything", which also clears Superdive's memory.

### Websites and folders

Superdive opens a site, a search or a folder straight away. It doesn't look at the screen or type into the address bar for it.

- **Sites by name:** "open YouTube", "go to Hacker News", "ava Postimees", "mine lehele delfi.ee". It knows about 80 well-known sites, many of them Estonian. Any other site opens by its address: "go to example.org", "open github dot com slash apple", "mine lehele neti punkt ee".
- **Searches:** "search YouTube for lo-fi", "look up Alan Turing on Wikipedia", "search the web for cheap flights", "google hotels in Paris", "otsi YouTube'ist lo-fi", "otsi Google'ist Tartu ilm", "otsi netist odavaid lende". "Open YouTube and search for lo-fi" works too.
- **Folders:** Downloads, Desktop, Documents, Pictures, Movies, Music, your home folder and Applications: "open the Downloads folder", "ava töölaua kaust", "ava allalaadimiste kaust". You can also type a path in your home folder: "open ~/Projects".

A page opens in the browser you are in, or else in your default browser. To choose another, name it: "open YouTube in Safari", "ava youtube Chrome'is".

An app you have wins over a site with the same name: with Spotify installed, "open Spotify" opens the app. Say "open the Spotify website" for the site. Names that look like files or apps ("budget.csv", "Notes.app") aren't taken for sites. If a site really ends that way, say "visit linear.app". Anything with more to it ("search YouTube for lo-fi and play the first one") goes to the Brain, which can open sites, searches and folders the same way. So does a search for something on the screen, such as reviews of "this restaurant": the Brain has to look first.

**Your own sites.** Add them in **Settings › Websites**: a name to say and an address. Put `{}` in the address where the search words go. With the name "wiki" and the address `https://wiki.example.com/search?q={}`, "open wiki" opens the site and "search wiki for holidays" searches it. Your own site is used instead of a built-in one with the same name. So to search the web with something other than Google, add a site named "google" with the other search engine's address.

If nothing opens, the HUD says why: the browser you named isn't on this Mac, there is no such folder, or the browser didn't answer.

### Sound and music

macOS does these itself, so Superdive doesn't look at the screen or click anything.

| Say or type | What happens |
|---|---|
| "volume 30 percent", "half volume", "heli 30 protsenti" | Sets the volume |
| "louder", "a bit quieter", "volume up 10 percent", "valjemaks", "natuke vaiksemaks" | Changes it by 10 points, by 5 with "a bit", by 25 with "much", or by as much as you say |
| "mute the sound", "unmute the sound", "vaigista heli", "lülita heli sisse" | Turns the Mac's sound off and on |
| "pause the music", "play the music", "pane muusika pausile" | Pauses or starts whatever plays: Music, Spotify, a video. When Superdive can't tell whether it is music, as with a browser that is also in a call, it doesn't pause it and says so. If you started a video again by hand and it says "Superdive paused it already", say it once more. With Music and Spotify once is enough |
| "next song", "previous song", "järgmine lugu", "eelmine lugu" | Skips forward or back |

Superdive reads the volume back and says where it ended up. Many displays and docks have no volume the Mac can change. Then it says so, and you use the buttons on the display. Say "the sound" or "the music": "mute" on its own is not about the Mac's sound, and "stop", "wait" and "keep going" are for the task.

There is no quick command for the screen's brightness or for dark mode. Ask for them and the Brain tries it in System Settings, where every step asks for your OK (see [Review cards](#review-cards)).

### Arranging windows

| Say or type | What happens |
|---|---|
| "Safari left, Notes right", "Safari ja Notes kõrvuti", "Safari vasakule, Notes paremale" | Puts them side by side. Three apps with a "middle" get a third each |
| "move this to the right half", "put it in the top left corner", "pane see paremasse serva" | Moves the window in front to a half, a third, two thirds or a quarter of the screen |
| "make it full size", "tee see täissuuruseks" | Fills the screen, with the menu bar and the Dock still there (not macOS full screen) |
| "centre it", "pane see aken keskele" | Puts it in the middle, as big as it is |
| "move this to the other screen", "liiguta see teisele ekraanile" | Moves it to your next display |
| "swap these", "swap Safari and Notes", "vaheta need" | The two windows in front, or the two apps you name, change places |
| "put them back", "put the windows back", "pane aknad tagasi" | Undoes the last arranging |

An app you name that isn't running is opened first. Your pointer doesn't move. When an app doesn't let its window get that small, or won't be moved, Superdive says so. A window in macOS full screen stays where it is.

"Move this to the left" alone may be about a picture on the page, so for the window say "this window" or "the left half". "Put them back" means the windows only for 10 minutes after you arranged them, and only until another task of yours has run. "Put the windows back" always does. Superdive forgets the old places when it quits.

Sound commands also work while a task is running, and so do window commands that say "window" or say what to do with an app you name: "put the windows back", "put Safari on the left". The task goes on, and only the window it works in stays where it is until the task is done. What may be about the task's own work goes to the task as a [correction](#corrections): "swap them", "put them back", "centre Mail", or an app and a place without "put", as in "Mail on the left". So do "centre it" and "move this to the right half", unless the task works behind your windows: then they are for the window in front.

### Calendar and reminders

Superdive reads and adds to the calendar and reminders on your Mac directly. No app opens, nothing is clicked, and it works whatever is on screen, also during a task.

| Say or type | In Estonian |
|---|---|
| "what's on my calendar today", "what do I have this week", "what do I have on Friday afternoon" | "mis mul täna kalendris on", "mis mul sel nädalal kalendris on" |
| "am I free tomorrow at three" | "kas ma olen homme kell kolm vaba" |
| "when is my next meeting" | "millal on mul järgmine koosolek" |
| "what are my reminders for today" | "mis meeldetuletused mul täna on" |
| "remind me to call mum tomorrow at nine", "remind me in 20 minutes to check the oven", "remind me every Friday at four to send the report" | "tuleta mulle homme kell üheksa meelde emale helistada" |
| "add dentist on Friday at 10 to my calendar", "add standup every weekday at 9:30 to my calendar" | "lisa kalendrisse hambaarst reedel kell 10" |

- The answer is short: "Two things tomorrow: Standup at 9:30 and Dentist at 15:00." Asked during the day, it leaves out what is over. Events that repeat are included, and ones you declined are not.
- After adding, Superdive looks the event or reminder up again before it says "Added", and says the time back. For an event it also says what it overlaps.
- "At four" means 16:00: from one to six it takes the afternoon, from seven to eleven the morning. "Tonight at twelve" is midnight. "Next Friday" said on a Friday is a week later.
- An event lasts an hour unless you say otherwise. A day without a time makes it all day.
- New ones go to your default calendar and reminders list. Name another ("in my Work calendar") and the Brain puts it there.
- What it can't read with certainty goes to the Brain, which can set places, notes, alerts and repeats too: "remind me about this email when I'm back on Monday", a time that is only roughly said ("around five", "kella viie paiku", "in spring"), or a day that may be two, such as "next Friday" said on a Tuesday.
- It only reads and adds this way. To change, move or delete an event, or to invite someone, ask as usual: Superdive does that in the app, on screen.

The first time you ask, macOS asks whether Superdive may use your calendar, and separately your reminders. It asks for full access because Superdive reads back what it added. With **Add Only Access** it can still add events, but it says "Saved" instead of "Added" and can't see overlaps or choose a calendar. If you refuse, Superdive tells you where to change it.

To turn it off, switch Superdive off in System Settings › Privacy & Security › **Calendars** and **Reminders**.

### Later

Superdive can do something at a time you say, or when something happens on screen.

**At a time.** Say when and what to do:

- "every Friday at four, do my weekly report", "every weekday at 9 open Calendar"
- "tomorrow at 8 open Mail and reply to Anna", "in 20 minutes check the build"
- "every night at ten turn on Do Not Disturb until seven", "open the budget on 5 January at nine"
- "igal reedel kell neli tee nädala aruanne", "homme kell 8 ava Mail", "iga 30 minuti järel kontrolli ehitust"

Superdive says back what it understood, with the next time. "At four" means 16:00 and "at nine" means 9:00. Say "4 am" or "9 in the evening" for the other one. Without an hour, "every Friday" means 9:00, and so does "tomorrow" at the start of the sentence. "Every evening" means 19:00 and "every night" 22:00. Every 5 minutes is the most often.

After a task you can say "do this every morning at nine", "do it again in an hour" or "tee sama homme kell üheksa". Superdive schedules what you last asked for, and says it back: "Every day at 09:00: open Numbers and update the sales sheet." This works while the task runs and for ten minutes after it. It doesn't for a task that was in a sensitive or hidden app or used your calendar. Then, and when Superdive can't tell what you mean, it asks you to say it in full, and schedules nothing.

Only something to *do* becomes a schedule: "add a meeting every Friday" and "remind me to call mum" don't. Neither does a time that belongs to the message or the appointment: an email that invites Anna to dinner on Friday at seven is written now, and the dentist on Friday at ten goes into your calendar now. Superdive also doesn't schedule a time it can't read whole or can't keep to, such as every other Friday, every morning until June, every weekday but not on Friday, or two times in one sentence.

When the time comes, the HUD counts down: "Weekly report starts in 10 s". Press **Start now** or **Skip**, or say or type "start now" ("tee ära") or "skip". Escape skips it too, and so do "stop", "cancel", "no" and "don't do that" ("peata", "tühista", "ei", "ära tee", "jäta vahele"). You can use its name: "skip the weekly report", "don't do the report". A schedule that repeats comes up again at its next time. A one-time one is gone, and Superdive says so: "Skipped. It won't run."

"Wait", "not now" and "later" ("oota", "mitte praegu", "hiljem") put a one-time schedule off by 10 minutes: "Put off until 14:20." One that repeats skips this time. You can also say when: "not now, in an hour". One that repeats then runs once at that time, unless its next time comes first. While loudspeakers play, use "stop" or "wait", or start with "Superdive", as a "no" may have come from them.

The countdown waits while you type or talk and while another task runs. Several at the same time run one after another. Anything that sends, deletes, pays or posts then waits for your click, whatever you chose in **Settings › Staying in control**. Only a message to [T3 Code](#t3-code) goes at once. If you are away, you get one notification for each card, and meanwhile the display may turn off and the Mac lock.

Schedules run while Superdive is open and the Mac is awake and unlocked. If the Mac is asleep, locked or busy then, or Superdive isn't open, it starts as soon as it can within an hour. After that it skips that time and tells you. Nothing runs twice for the same time. If two copies of Superdive are open, only the first runs schedules and watches and has the shortcuts. The other says so, and takes over when the first quits. With your first schedule, Superdive offers **Open at login**. You can also turn that on in **Settings › Later**.

- "what's scheduled" lists everything
- "cancel the Friday report" deletes one, and so does "stop doing my weekly report every Friday". If several fit, Superdive asks which
- "stop all schedules" turns them all off, "start all schedules" on again

**When something happens.** Say what to wait for, and what to do then if you like:

- "tell me when the export finishes", "let me know when Anna writes back"
- "when the build is done, open the log", "open the log when the build is done"
- "anna teada, kui eksport on valmis", "kui ehitus on valmis, ava logi"

Superdive watches the main window of the app in front, or of the app you name ("the export in Final Cut"). You can go on working. The window may be behind others, but not minimized, and in a browser that tab has to stay showing. While the screen is locked or off, Superdive doesn't look. It looks twice before it tells you, and says so if it is already true. What you asked for next then counts down like a schedule.

After "tell me when", Superdive only tells you, unless you add what to do, with "and" or "then" or as a sentence of its own: "tell me when the export finishes and open the folder". So "tell me when the update is ready to install" doesn't install it, and "remind me when the build is done to email Anna" reminds you and writes no email.

"Tell me when the download finishes" in a browser watches your Downloads folder instead of the screen. The first time, macOS asks you to allow that.

Superdive watches three things at most, each for up to 2 hours (you can choose 1, 4 or 8 in **Settings › Later**). It also tells you when the time is up, when the window closed or is minimized, when an error or a question seems to be in the way, and when it couldn't look at the end and so can't say whether it happened. If you quit Superdive, a watch goes on once it is open again, as long as its window is still there. It also finds a download that finished meanwhile. The menu bar shows "Watching Final Cut Pro, 12 min" with **Stop Watching**. Saying "stop watching" ends all of them. It never watches a [sensitive app](safety.md#sensitive-apps), so not a build in Terminal, and never an app you hide. A watch ends when you make its app one of those.

Results of a watch come as a macOS notification. So do results of a schedule when you are away, with the answer in them. If you don't allow notifications, the HUD says it. Whether the last one was done, or why not, is also in the menu bar and in **Settings › Later**. The answer itself isn't kept.

"Tell me when …" also works during a task. "Tell me when it's done" is then about the task itself, and no window is watched: Superdive says how it ended if spoken replies are on, and sends a notification if you are away. "When it's done, close the window" during a task is a correction of that task.

## Dictating

Press Dictate (⌥D) and your words go into the text field you are in, sentence by sentence. It waits through pauses to think and ends by itself after 20 seconds of silence. An open mic pauses meanwhile and comes back afterwards, unless you mute it, press Type or Stop, or lock the Mac before that. Superdive never dictates into password fields. With the HUD's text field open, your words go in there after what you typed, and Return ends the dictation; Return again sends it, once your last words are in. If some of them are missing, it isn't sent, and the HUD says so under the field until you type on, send it or close the field.

Your words go in only where you said them. They go on the clipboard instead, in place of what was there, and the HUD says so, when:

- no text field takes them
- you have gone to another app or field, or selected something, before they are ready. When they take longer, as a translation does, moving the cursor counts too. In a terminal, only another app or field counts
- they weren't heard to the end, as when the connection drops, or sounded like your Mac's own speakers

Press ⌘V where you want them. If more words land there before you copy something else, they go after the first ones. They stay on this Mac: Universal Clipboard doesn't pass them on. Otherwise your clipboard is left as it was. If something you said never showed as words, there is nothing to paste, and the HUD says that some of it is missing. Some apps don't tell macOS which field you are in: there, Superdive notices only that you went to another app.

### Changing what you dictated

While you dictate, say one of these on its own, with a short pause before it:

| Say | In Estonian | What happens |
|---|---|---|
| "scratch that", "delete that" | "kustuta see" | Removes the last thing you dictated. Say it again to remove the one before. Right after a change, it puts your words back instead. |
| "make it shorter" (longer, more formal, less formal, friendlier, more polite, simpler) | "tee lühemaks" (pikemaks, ametlikumaks, vabamaks, sõbralikumaks, viisakamaks, lihtsamaks) | Rewrites it |
| "fix the grammar" | "paranda grammatika" | Fixes grammar, spelling and punctuation |
| "make that a list", "make that a numbered list" | "tee sellest nimekiri" | One item per line |
| "translate that to Estonian" | "tõlgi see inglise keelde" | Translates it into one of 20 languages |
| "new line", "new paragraph" | "uus rida", "uus lõik" | Starts a new line. It never presses Return, so it doesn't send a message. In a terminal nothing is typed, as a new line could run a command. |

**To type those very words**, say "type" first (in Estonian "kirjuta"): "type scratch that" types "Scratch that". With other words around them they are typed too: "scratch that idea" is just text.

A rewrite is for everything you have dictated since you pressed Dictate, as long as it still stands together right before the cursor. If you pressed Dictate again and haven't said anything new, it is for what you dictated before. The HUD shows "Making it shorter…" meanwhile. If no answer comes within 12 seconds, your text stays as it was. A rewrite takes up to 2,200 characters.

Superdive only changes text it typed itself, and only while it can see that text right before the cursor. If you have typed, clicked or moved since, if the app doesn't show its text (some web editors don't), or in a terminal, the HUD says so and nothing changes. It remembers what it typed until two minutes after you finish, so you can also press Dictate again and say "scratch that".

### Speak one language, type another

In **Settings › Words › Type in**, pick a language, or say "dictate in English" ("dikteeri inglise keeles") while you dictate. You can also say or type it to Superdive: it then starts dictating, unless a task is running. Sent from your phone, it only changes the setting. The HUD shows "Dictating in English…", and each sentence goes in translated. The language you speak has to be set in **Settings › Listening**: with only English there, English is typed as you say it and nothing is translated. If the translation fails or isn't there 3 seconds after you said the sentence, your own words go in and the HUD says so. To turn it off, choose **Same as spoken**, the default, or say "dictate as spoken" ("dikteeri nagu räägin").

Rewrites and translations are made by your Brain, or by Groq when Groq is your vision engine. Antigravity can make them only with its `agy` tool.

### Your names and terms

If names come out wrong, list them in **Settings › Words**, one per line, written the way you want them. "super scribe" then becomes "Superscribe", in dictation and in requests. If something quite different is heard, put that in front: `hau gas = Haugas`. You can also say "add Haugas to my words" ("lisa Haugas minu sõnadesse") or "remove Haugas from my words" ("eemalda Haugas minu sõnadest").

Only whole words with the same letters are changed. A name that is also an ordinary word is always written your way, so leave out names like Mark or Rose if you use the words too. Very common small words ("it", "will") are left as they were heard. ElevenLabs also gets the list as a hint. The on-device models can't take one.

## The HUD

The HUD is a small panel at the top of the screen. Drag it where you like. It moves aside when it covers what Superdive is about to click. Superdive's own windows are left out of the pictures it takes.

| Status | What it means |
|---|---|
| Listening… | The microphone is on. Your words show as you speak. |
| Planning | "Planning your request…": the request is being read or the Brain is planning. |
| Acting | The step under way, with "2 of 5" for longer plans. The chevron shows the whole plan. "Plan updated" means the Brain planned again. "Reusing last time's steps" means it does a [task you asked before](#repeated-tasks) with its saved steps. "Waiting until you finish typing" means the step waits until you send or close the text field. |
| Waiting | "Waiting for Safari to load…": the screen is still loading. "Waiting for your answer: …": a review card waits until you have finished typing. |
| Needs you | A [review card](#review-cards). |
| Paused | What paused it, such as "Paused: you clicked in Mail", or "You're in control." See [going on after a pause](#going-on-after-a-pause). |
| Your turn | Superdive is [showing you how](#showing-you-how): do the step shown. |
| Done | The result, or an answer with **Copy**. A plain Done hides after 6 seconds. Answers stay until you dismiss them. |
| Failed | What went wrong, and **Try again**. |
| Stopped | "Stopped. Nothing sent." when nothing risky was done, otherwise "Stopped." It hides after 3 seconds. |

While Superdive acts, an outline shows the control it is about to use. After 5 minutes of a running task (not counting time paused or on a review card), the HUD shows a reminder that you can dismiss. The task keeps going.

To get the HUD out of the way, hover over it and click its **X**: it shrinks to a small orb. No shortcut minimizes it. Click the orb to open it again. A notice, such as `Ignored as side talk`, opens it too.

### Subtitles and spoken replies

Superdive's answers and short messages also show as a subtitle near the bottom of the screen. Clicks go through it. Turn it off with **Settings › Voice replies & Subtitles › Floating subtitles**. Change the size and colours in **Settings › On-screen text**, or ask: "make the text bigger", "make the text yellow on black", "reset text style", "subtiitrid suuremaks", "kollased subtiitrid mustal", "taasta subtiitrid". If you ask for colours that are hard to read on each other, Superdive says so and changes nothing.

Superdive can also read its answers aloud with ElevenLabs, using your ElevenLabs key. This is off by default. Turn it on or off in Settings, in the menu bar, with the HUD's speaker button, or by saying "turn on voice replies", "turn off voice replies", "lülita häälvastused sisse" or "lülita häälvastused välja". Say "be quiet" or "ole vait", or start a new request, to silence it right away.

## Review cards

Before anything that sends, deletes, pays, posts or submits, Superdive stops and shows a review card. In Terminal, System Settings, 1Password and the other [sensitive apps](safety.md#sensitive-apps), it does so before every click, scroll, key press and typed text. The card has:

- A question that names the action, such as "Send email to Anna Kask?".
- Where it happens, who it goes to, the subject and the start of the message, or the amount to pay, when Superdive knows them. The recipient is read from the app's own field. When it can't be read, the card shows what was typed as "To (as typed)".
- **Cancel**, and a button that says what it does, such as **Send email** or **Delete**.

Escape or **Cancel** declines, and the task stops there. Return never approves. If the Brain changes or drops the step while the card shows, the card goes away and that step isn't done.

### The countdown

By default a card counts down (3 to 30 seconds, 5 by default). It says "Sending in 5s" and goes ahead at the end unless you cancel. Click the action button to go ahead at once.

- **Touch the mouse, or press Type or Dictate,** and the countdown ends. The card stays and waits for your answer. One that comes while you type in the HUD waits until you are done.
- **While the microphone hears someone talk**, the countdown stands still. After that you get at least 2 more seconds. This works while **Answering by voice** is on.
- **Click, scroll or type somewhere else** and the task pauses and the card goes away. Saying "wait", locking the Mac and pausing from your phone do the same. Nothing approves the card while it is away, neither your voice nor your phone. "No" still declines it, and so does Escape if you have done nothing else since and the Mac wasn't locked. Press **Show review** and it comes back, with the window and recipient read again, and waits for your answer.
- **Dictate into the app the task works in** and the card goes away too. It comes back by itself once your words are in, unless you clicked or typed something meanwhile: then press **Show review**.

A card never counts down, but waits for your answer:

- for restarting or shutting down the Mac, or logging out of it: the card says that unsaved work may be lost. Your yes also answers macOS's own question about it, and if you stop or correct the task on the way, Superdive cancels that question
- in sensitive apps or an editor's terminal
- for payments
- for sending to a new or unverified recipient
- for deleting several items the app says are selected (in Finder, also when it doesn't say)
- when it found sensitive data, such as a card number, in what is typed or sent
- for a step you didn't ask for, one that changed while the Brain was still planning, or one the plan chose by what the screen showed
- in a task you corrected
- in [background mode](#background-mode), and in tasks a coding agent, a schedule or a watch started

In **Settings › Staying in control** you can change the seconds or choose another way:

- **Ask me every time**: every card waits for your answer.
- **Never ask (fully automatic)**: your own tasks show no review cards. Superdive sends, deletes, pays, restarts the Mac and types in Terminal without asking. It still asks in tasks a coding agent, a schedule or a watch started, and before it uses an app you hide. What it [never does](safety.md#what-superdive-will-and-wont-do) stays the same, and you can still [stop it](#taking-over-and-stopping).

### Answer a card by voice

The card says what to say, such as "Say “send it” or “no”".

- **To go ahead**, say just the words on the card, or "approve". In Estonian: "saada ära", "postita", "kustuta ära" or "kinnita". "Yes", "ok" and longer sentences don't count, so nothing is sent because you said "okay" to someone else.
- **To cancel**, say "no", "cancel", "don't send it" or "not now", or "ei", "ära saada" or "tühista".
- **If you say something else**, the open mic ends the countdown and the card waits for your answer. With push to talk or the wake phrase, anything else you say to Superdive corrects the task and takes the card away. Quick things, such as "louder", are done beside it, and the card stays.
- With push to talk, press Talk and say it. With the wake phrase, start with "Superdive" to go ahead. "No" works without it.
- **These need a click to go ahead**: payments, deleting several items, calls, sensitive data, sensitive apps, hidden apps, steps you didn't ask for, and anything a coding agent or a schedule asked for. You can still say "no".
- **On a call**, the open mic and the wake phrase take only "no". With push to talk you can still go ahead by voice.

Turn it off in **Settings › Answering by voice**. See [Safety](safety.md#answering-a-card-by-voice) for the exact rules.

## Taking over and stopping

- **Take the mouse, click, scroll or press a key** (any key but a single Escape) and Superdive pauses at once. The HUD says why: "Paused: you clicked in Mail". Clicking or typing in the HUD doesn't count, and neither do your Talk, Type and Dictate shortcuts.
- **Talking, typing or dictating to Superdive can pause a task for a moment**: Talk with push to talk, Type with [Keep focus](#corrections) off, and Dictate when the task works in the app you dictate into. The task goes on by itself once you have dictated, or when what you said or typed wasn't about it ("louder"), but never while you are talking or typing to Superdive again. It waits for **Resume** if you pressed Talk and said nothing, closed the field without sending, or clicked or typed elsewhere meanwhile.
- **A bumped mouse doesn't stop the work.** After a small or brief move, Superdive lets go of the pointer, waits until the mouse is still, looks at the screen again and goes on. Keep moving, or move further, and it pauses. While it is still thinking, before it acts, moving the mouse doesn't pause it.
- **Stop** on the HUD ends the task at any moment, also while Superdive is listening. The open mic stays on, and what you were saying is dropped.
- **Escape twice** (within 1.0 seconds) stops from anywhere, also while Superdive is listening or while you type in the HUD. The one exception is a task of your own that works behind your windows (see [Background mode](#background-mode)). A coding agent's task stops whatever app you are in. One Escape alone does nothing to the task, except that it cancels a waiting review card and clears a draft in the HUD's field. A stop from elsewhere, such as your phone, leaves what you typed there. What you typed before you went on by voice is back in the field after a stop.
- **Talk and Type never stop anything.**

Superdive also pauses when the screen locks and while a password field has the keyboard. It never types into a password field.

While Superdive moves the pointer, you see Superdive's own pointer instead of yours. Yours is back the moment you take over, and when the task pauses, waits for you or ends. In **Settings › Speed › Pointer** you can choose **Sky**, the same pointer in blue, or **Mac pointer** to keep your own.

### Going on after a pause

A paused task goes on when you:

- press **Resume** (or **Show review**, when a review card was waiting)
- say "continue", "resume" or "go ahead" (see [what the open mic takes](#what-the-open-mic-takes-as-yours))
- repeat the request or type a correction
- say a correction to the open mic while the task's app is still in front. If you moved to another app, the task takes the correction and waits for **Resume**

Superdive looks at the screen again first, and brings back the app it was working in. A task behind your windows goes on there.

To have it go on without asking, turn on **Go on by itself after I let go of the mouse** in **Settings › Staying in control** (off by default). Once you let go of the mouse and keyboard, the HUD counts down 3 seconds (you can choose 1 to 30) and the task goes on. A click, scroll or key cancels that, and moving the mouse or talking starts it over. It goes on by itself only if the task's app is still in front, and never after you said "wait", after the screen was locked, or while a review waits.

### Background mode

With **Settings › Background mode › Work in the background when possible** (off by default), a task can work in another app behind your windows while you go on with your own work.

- Superdive draws its own pointer mark over the part of that window you can see, and leaves your pointer and keyboard alone.
- The HUD shows "Working in Mail, behind your windows." and at the end "Done in Mail." with a **Show Mail** button. The app comes forward only when you click it.
- Risky steps always wait for your answer, with a picture of the spot in the window.
- Some steps need the app in front: scrolling, drags, right-clicks, drawings, opening a menu or a window, and commands such as Save and Undo. Superdive asks first, with **Bring forward** and **Not now**.
- With **Never ask (fully automatic)**, your own tasks ask for neither.
- Of what you do, only what you do in that app pauses the task. **Escape twice stops it only in that app or in the HUD. The HUD's Stop button always works.**
- Sensitive apps, games, Screen Sharing and the apps you list under **Always in front** always work in front.

## Corrections

**By typing.** Press the Type shortcut, or open the plan with the chevron and click **Type a correction…**. The HUD asks "What should change?". Write it and press Return. The task keeps going meanwhile. Its typing and key presses wait until you send or close the field, and so does everything that would bring another app to the front: opening an app, a web page or a folder, placing another app's window, and a click in another app or on the Dock. Scrolling and clicks in the app in front don't wait. It then goes on from where it is, with your correction. If you'd rather have it pause while you type, set **Keep focus in Superdive** to **Off** in **Settings › Staying in control**.

**With the open mic**, just say it. The task doesn't pause, and goes on with the correction. While a review waits for your explicit answer, spoken corrections are dropped by the open mic: answer the card first, then say the correction again.

**With the wake phrase**, say "Superdive" and then the correction.

**With push to talk**, click the HUD's microphone or press Talk, also from the open text field: the task pauses while you say the correction. If you say something else, such as "louder" or "what's scheduled", the task goes on afterwards. Pressing Talk while you are saying it sends it at once: it doesn't stop the task. To stop the task, press Stop or Escape twice.

After a correction, the task's review cards always wait for your answer.

**If a task seems stuck**, say "keep going" or repeat the request. When it has shown nothing new for 10 seconds, it plans again from where it is. If a second nudge a few seconds later changes nothing, the task starts over with what it has already done in mind. While it is still moving, the HUD just says "Still working on that…".

**After a task that finished**, a spoken sentence that starts with "and", "then" or "also" within 10 seconds carries it on: "And make a new note called groceries." **Try again** on a failed task runs it once more, corrections included.

## Hidden apps

Say "Hide Signal from Superdive" ("Peida Signal Superdive'i eest"), and from the next look on Superdive doesn't see its windows, its text or its name, and never clicks or types in it. That also works in the middle of a task. "Hide this app from Superdive" hides the one you are in.

- **A task needs it.** Say "open Signal" and a card asks: "Signal is hidden from Superdive. Allow it for this task?" Choose **Allow for this task** or **Keep hidden**. The app is hidden again when the task ends.
- **It is in the way.** Superdive can't see a hidden window, but it checks for one before each click, scroll and key press. If one covers the spot or has the keyboard, the card says so and nothing happens until you answer.
- **Show it again.** Say "Stop hiding Signal" ("Lõpeta Signali peitmine") and confirm with a click on the card, or turn it off in Settings. During a task, Superdive asks you to wait until the task is done.
- **See the list.** Ask "Which apps are hidden from Superdive?" or open **Settings › Hidden apps**.

Settings lists each app with two boxes. **Never show** hides it. **Always ask** lets Superdive use it, but asks before every click, scroll, key press and typed text. For the built-in [sensitive apps](safety.md#sensitive-apps), such as Terminal, System Settings and 1Password, this box can't be unticked. With **Never ask (fully automatic)** your own tasks don't ask there either. Settings also suggests hiding the password managers it finds on your Mac.

What hiding can't do:

- **A website can't be hidden**, only the whole browser.
- **A hidden app's notifications** may still show in what Superdive sees, and so may its icons in the Dock and the menu bar.
- **What Superdive saw before** you hid the app isn't taken back from the services that got it. Superdive forgets its own recent tasks and the steps it saved in that app.

You can still dictate into a hidden app: the words go in without Superdive looking at it.

## Coding agents

Claude Code, Codex, Cursor and other coding agents can use Superdive to test the apps they build: click through them, type, and check what a window shows. It is off until you turn it on.

1. Turn on **Settings › Coding agents › Let coding agents use Superdive**.
2. Click the button for your agent. **Claude Code** copies a command to paste in Terminal. **Codex** copies a few lines for `~/.codex/config.toml`. **JSON** copies a config for Cursor and other apps that read `mcpServers`.
3. Start your agent again, then ask it something like "build the app, open it, and check with Superdive that Save is disabled until I type a name".

The same section shows which agents are connected now. If Superdive isn't running when an agent needs it, it starts in the background, without opening a window.

| The agent can | What happens |
|---|---|
| `do` | Does a task put in plain words, and says how it ended |
| `steps` | Runs an exact list of clicks, typing, keys and waits, with no Brain. It stops at the first step that fails and says which one and why |
| `check` | Says whether statements such as "the Save button is disabled" are true, false or unsure, all from one picture |
| `see` | Gets a picture of one app's window and the names of its controls |
| `status`, `stop` | Sees whether Superdive is free and what it still needs, such as a permission or a key, and stops its own task |

What to expect:

- **You see who asks.** The HUD shows the agent's name with what it does ("Claude Code: Click the Save button"), and so does a review card.
- **You go first.** While your own task runs, or while you talk or type to Superdive, an agent waits, and after 30 seconds it is told that Superdive is busy. Press Type while an agent's task runs, and it waits with its review card until you close the field. An empty field closes by itself when nobody has typed in it for 10 seconds. What you typed stays, whatever becomes of that task. When you send it, or ask for something by voice, the agent's task stops and yours starts. Quick things, such as the volume, hiding an app or a sound rule, are done beside it.
- **Your work stays in front** when the agent names the app and that app can be used from behind your windows. Other apps, such as Chrome and Electron apps, come to the front.
- **Sending, deleting, paying and posting wait for your click**, whatever you chose for your own tasks. An agent's task that waits for you for 5 minutes, on a card, paused or because your text field is open, stops.
- **You can stop it** with Stop or Escape twice, whatever app you are in, and the agent is told that you did.
- **Private apps are off limits.** An agent can't look at or use Terminal, System Settings, 1Password and the other [sensitive apps](safety.md#sensitive-apps), or apps you hide. But when its task works in front, your vision engine, and your Brain when it plans, get pictures of the whole display, with the windows beside the app in them. [Hide](#hidden-apps) an app that must never be there.

To end it, turn the switch off: running tasks of agents stop and their connections close.

## T3 Code

Superdive can work with the coding threads of a T3 Code server without you switching windows. Turn on **Enable T3 Code control** in **Settings › T3 Code**, then pair in one of two ways:

- Paste a pairing link or code into **Pairing link or code** and click **Pair**. The **Server URL** is `http://127.0.0.1:3773` unless you change it.
- Show T3 Code's pairing QR code on your screen and click **Scan QR on Screen**.

The token is kept in your Keychain. With **Enable T3 Code control** off, nothing goes to the server and the pairing stays. **Disconnect** ends the pairing.

| Say or type | What happens |
|---|---|
| "list t3 threads", "what's running in t3" | Lists up to five threads and what they are doing |
| "tell t3 code to run the tests", "tell t3 thread skyclone to …" | Sends the message to your default thread, or the one named |
| "new t3 thread: add dark mode", "new t3 thread in skyclone: …" | Starts a thread in the default project, or the one named |
| "what did t3 say?", "is t3 thread skyclone done?", "mida t3 ütles?" | Says whether the thread is still working, and the start of its latest reply |
| "stop t3 thread", "stop t3 thread skyclone" | Interrupts the running thread, or the one named |
| "open t3 thread skyclone" | Brings T3 Code to the front and clicks the thread in its sidebar |

- **Messages are sent at once**, without a review card.
- All but "open t3 thread" talk to the server only, so they also work while a task is running and don't disturb it. The answer shows in the HUD, and is spoken too when spoken replies are on.
- A command that names no thread goes to your **Default thread**, and without one to the most recent of your own threads (in your **Default project**, if you chose one). A thread an agent started is used only when you name it or choose it as the default.
- "T three" and "tea three code", as speech recognition sometimes writes it, work too. "open T3 Code" opens the app itself.

## iPhone and CarPlay remote

With [Superdive Car](../SuperdiveCar/README.md) on your iPhone, you can start, pause, resume and stop tasks from the phone or from CarPlay. It is off by default.

1. Turn on **Settings › CarPlay & iPhone Remote › Allow CarPlay & iPhone remote control**.
2. Scan the QR code it shows with the phone. A code works once, for 10 minutes.

- While Superdive's text field is open on your Mac with something typed in it, a task from the phone waits before it types or opens anything. The phone says so: "Superdive waits: its text field is open on your Mac." Stop on the phone ends the task, and what you typed stays. An empty field closes by itself when nobody has typed in it for 10 seconds.
- A paired phone sees your Mac's name, the app in front, whether a task runs or waits (also for that text field), the current request, the last reply or error, and what a waiting review card asks. It isn't told the name of an app you hide, unless the request itself has it, nor the answer of a task that you let see one.
- The phone can always decline the review card it shows. It can approve it only after you turn on **Allow approving review cards from the phone** (off by default): with a tap, or by saying "approve" or "kinnita" for what doesn't need a click on the Mac. "Yes" isn't enough. The card says which coding agent asked. Cards about a hidden app, or about bringing an app forward, are answered at the Mac. With **Never ask**, the phone's tasks run without a card.
- What you say or type to a T3 Code thread goes to that thread, also while a card waits. With **T3 Code** as the phone's target and no thread chosen, "approve", "kinnita" and "decline" still answer the card.
- While this is on, Superdive listens on port 3842 (you can change it) on every network your Mac is on, without encryption. Use it on a network you trust, or over Tailscale.

A paired phone keeps its access until you click **Revoke Paired Devices**.

## Vision & Reflexes

The Reflexes are the fast checks that find controls and see whether each step worked. Pick their engine in **Settings › Vision & Reflexes › Engine**:

| Engine | Needs | Typical time per check | Notes |
|---|---|---|---|
| **Jev (Cloud)**, the default | A Jev key | About 170 to 210 ms | |
| **Groq (Fast Cloud)**, experimental | A Groq key | About 0.4 to 0.9 s | `qwen/qwen3.8-27b` (default) or `qwen/qwen3.6-27b` |
| **Built-in Local (MLX)** | A model download, about 2.6 GB for the default one | About 1.2 to 2.3 s with Qwen3-VL 4B | Pictures for these checks stay on this Mac once the model is there. **Unified** uses one model for everything. **Dual-Model Turbo** uses a smaller one for the quick checks |
| **Ollama / Local Server** | An Ollama server with a vision model, such as `qwen3-vl:4b` | Depends on your hardware | Click **Detect Local Models** to see what the server has |

The times are from `superdive benchmark` on an M3 Max. Yours will differ.

- **If the engine isn't ready.** With Groq and no Groq key, or with Built-in Local (MLX) and no model yet, the checks go to Jev when you have a Jev key. With Ollama they don't: its server has to be running, and a task doesn't start until it is.
- **The Brain still gets a screenshot** when it plans, whichever engine you choose (except Antigravity [without `agy`](#what-you-need)).

Two more switches sit in the same section, both on by default:

- **Fast Apple Vision OCR clicks (Tier 0)**: visible labels such as "Compose" are found on your Mac, without asking the engine. Risky ones always get the full check.
- **Instant Fast Planner (1–3 step commands)**, for every engine but Jev: the engine plans short commands instead of the Brain. If it isn't done in 2.5 seconds, the Brain takes over. The Brain also plans anything complex, anything in a sensitive app, and everything while its effort is high or above, whether you chose that in Settings or asked it to think hard.

## Settings

Open **Settings…** from the menu bar. Changes are saved as you make them.

| Section | Settings |
|---|---|
| Custom instructions | How you like things done: preferences the Brain uses when it plans |
| Memory | **Remember facts across sessions** (off by default): keeps the facts you ask Superdive to remember. You can see and delete each one, or **Reset memory** |
| Repeated tasks | **Reuse steps for repeated tasks** (on by default) and **Forget saved steps** (see [Repeated tasks](#repeated-tasks)) |
| Later | Your schedules, each with a switch and a delete button. What is being watched, with **Stop**. **Stop watching after** 1, 2, 4 or 8 hours (2 by default). **Open at login** (off by default). How the last ones went (done, or why not), with **Clear results**, which also deletes schedules Superdive couldn't read |
| Brain | Claude Code, Codex or Antigravity, the model, and the effort (for Antigravity, only with its `agy` tool). **Speed tier**: Standard, Fast or Ultrafast for Codex, Standard or Fast for Claude Code, not used by Antigravity. **Recent tasks**, which you can make it forget |
| T3 Code | **Enable T3 Code control** (off by default), pairing, **Default project** and **Default thread** (see [T3 Code](#t3-code)) |
| Coding agents | **Let coding agents use Superdive** (off by default), who is connected, and what to copy for each agent (see [Coding agents](#coding-agents)) |
| CarPlay & iPhone Remote | Off by default (see [iPhone and CarPlay remote](#iphone-and-carplay-remote)) |
| Speed | **Speed preset** (Default, Fastest or Custom), **Action speed** (Deliberate, Balanced or Fast) and **Pointer** (Superdive, Sky or Mac pointer). Applies to the next task |
| Vision & Reflexes | The engine with its key, model or server, the two switches [above](#vision--reflexes), and **Screen frames per second** |
| Staying in control | **Before sending, deleting, paying or posting**: Ask me every time, Count down, then go ahead (the default), or Never ask (see [Review cards](#the-countdown)). **Keep focus in Superdive** (see [Corrections](#corrections)). **Go on by itself after I let go of the mouse** (see [Going on after a pause](#going-on-after-a-pause)) |
| Answering by voice | Answer review cards by voice, such as "send it" or "no" (on by default) |
| Hidden apps | **Never show** and **Always ask** for each app (see [Hidden apps](#hidden-apps)) |
| Background mode | **Work in the background when possible** (off by default) and **Always in front**. **Use private event routing for clicks** (off by default) is only in a copy built from source, as it needs a test app the download doesn't have |
| Listening | **Speech recognition** (ElevenLabs or On-Device) and the offline models. **Voice** (see [Voice modes](#voice-modes)). **Ignore background & side talk** (open mic only, on by default). **Language** and **Secondary language**. **Listen to computer audio** (off by default): what your Mac plays is turned into text by the same speech recognition, so you can say "reply to what she just said". Superdive keeps the last 5 minutes in memory, and the Brain gets them when it plans. While it is on, a sentence that repeats what your Mac has just said isn't taken as yours, except on headphones after you press Dictate, or Talk with push to talk |
| Words | Your names and terms, up to 200, and **Type in**, the language Dictate types (see [Dictating](#dictating)) |
| Voice replies & Subtitles | **Floating subtitles** (on by default). **Speak answers aloud (ElevenLabs)** (off by default), with the speech model, a voice for each language, and the speed |
| Sound triggers | Off by default. While the microphone is open, Superdive listens for sounds you choose, such as a snap, and runs the command you set for each. Your Mac recognises them itself. The commands follow **Staying in control**: with Never ask, they run without a card |
| Websites | Your own sites, by name and address (see [Websites and folders](#websites-and-folders)) |
| On-screen text | Text color, background and size of replies, labels and subtitles. **Fix contrast** makes hard-to-read colours readable |
| Shortcuts | Talk, Type and Dictate |
| Dock | **Show in Dock** (off by default). Clicking the Dock icon starts listening |
| Updates | The version you have and what's new in it, **Look for new versions** and **Install them automatically** (both on by default, see [Updates](#updates)) |
| Advanced thresholds | How sure Superdive must be before acting, the step budget (100), the time limit (600 s), the number of re-plans (5) and Brain turns (20) |
| Show the debug strip in the HUD | Off by default. Shows how long each decision took and the tokens a task used |

### Updates

Once a day, Superdive asks GitHub whether there is a new version. A new one downloads in the background and waits for a quiet moment: no task, nothing being said, typed, read aloud or downloaded, Settings and Setup closed, and nothing touched for five minutes. Then Superdive closes, installs it and opens again as you left it, with the HUD and the open mic as they were. A downloaded update also installs when you quit Superdive.

- **Don't want to wait?** Choose **Update to … and Reopen** in the menu bar. It then waits only until Superdive isn't busy. Settings and Setup close for it, unless you typed something there that isn't saved yet: then Superdive says so and waits.
- **Prefer to be asked?** Turn off **Install them automatically** in **Settings › Updates**. The menu bar then says when a new version is available, and nothing is downloaded until you choose it.
- **Prefer to do it yourself?** Turn off **Look for new versions**. **Check for Updates…** in the menu bar still works.

The list of versions and every download must be signed with Superdive's update key, and the app inside must be signed by the same developer as the copy you have. Anything else is not installed. A copy you built without a Developer ID can't make the second check.

Versions before 0.3.0 can't update themselves: download the new one once from the [latest release](https://github.com/Siim/superdive/releases/latest).

## What Superdive is sensing

The menu-bar mark shows a dot while the microphone is live or the screen is being looked at, and a ring while computer audio is on. The menu says which:

- "Microphone is listening (nothing is sent)" while the open mic waits for speech, and "Microphone is live" while you speak
- "Screen is being observed" while a task runs or Superdive plans ahead for words you are still saying
- "Watching Xcode, 12 min" while you have asked to be told when something happens there
- "Computer audio is on"

## Troubleshooting

| You see | What to do |
|---|---|
| "Superdive needs … before it can act. Allow it in Setup." | Setup opens. Turn Superdive on in that list in System Settings. If it isn't in the list, drag its icon from Setup into it. |
| The status stays "Not set up" after you turned it on | For Screen Recording, click **Reopen** on its row. Otherwise quit and reopen Superdive. |
| macOS asks for the permissions again after a rebuild | The app was signed ad-hoc, so macOS treats each build as a new app. Build with a Developer ID, or remove Superdive from the list and add it again. |
| "Add your Jev key in Setup first." | Paste your Jev key in Setup, or choose another engine in **Settings › Vision & Reflexes**. |
| "Download the local vision model first, or add a Jev key in Setup." | The engine is Built-in Local (MLX) and its model isn't downloaded. Download it in **Settings › Vision & Reflexes**, or switch the engine. |
| "Add your Groq API key in Settings → Vision & Reflexes first." | Paste a Groq key there, or switch the engine. |
| "Set an Ollama server URL and model in Settings → Vision & Reflexes." | Fill in **Server URL** and **Model** there. **Detect Local Models** lists what a running server has. |
| "Ollama isn't answering at …" | Start Ollama, or switch the engine in **Settings › Vision & Reflexes**. |
| "Ollama at … doesn't have the model …" | Run the `ollama pull` command it shows, in Terminal, or choose another model in **Settings › Vision & Reflexes**. |
| "T3 Code control is off. …" | Turn on **Enable T3 Code control** in **Settings › T3 Code**. |
| "Add your ElevenLabs key, or download an on-device speech model, in Setup to use voice." | Do either one in Setup. |
| "ElevenLabs rejected your key. Replace it in Setup." | Paste a new key in Setup. |
| `Start with "Superdive": without a Jev key I can't tell what's meant for me.` | Start with "Superdive", add a Jev key, or use push to talk. |
| `Ignored as side talk. Say "Superdive" to run it.` | Say just "Superdive" within 12 seconds. If it happens often, see [what the open mic takes](#what-the-open-mic-takes-as-yours). |
| "The speakers are playing, so that may not have been you. …" | Say it again, starting with "Superdive", or use headphones. Clicking the waveform in the HUD while you speak also sends what you are saying, and closes the microphone. |
| "Claude Code is signed out. Sign in from Terminal." (or Codex) | Run `claude` or `codex login` in Terminal. |
| "… hit its usage limit. Try again later or switch the Brain." | Wait, or pick another Brain in Settings. |
| "Antigravity isn't running. …" | Open the Antigravity app or install its `agy` tool, then try again. |
| "Superdive's own window stayed in front, so nothing was done. …" | Click the app you want to use, then try again. |
| "Couldn't find …" | Describe the control as it looks on screen, for example "the blue Send button". |
| "Stopped after 100 steps." or "Took longer than the time limit." | Split the task, or raise the limit in **Settings › Advanced thresholds**. Time spent paused or on a review card doesn't count. |
| "Picking it back up…" | You said "keep going" or repeated the request, and the task is planning again (see [Corrections](#corrections)). |
| "… stays hidden from Superdive." or "… is in the way, and it stays hidden from Superdive." | The task needed an app you hide. Run it again and choose **Allow for this task**, move that app's window away, or show the app again (see [Hidden apps](#hidden-apps)). |
| "Couldn't keep an app you hide out of the picture, so Superdive didn't look. Try again." | The hidden app was just opening. Try again in a moment. |
| "Superdive isn't allowed to use your calendar. …" (or reminders) | Turn Superdive on in System Settings › Privacy & Security › Calendars (or Reminders), then ask again. |
| "Superdive may only add to your calendar, not read it. …" | Choose **Full Access** for Superdive in System Settings › Privacy & Security › Calendars. |
| "…'s window is minimized, so Superdive can't see it. …" | Open it and ask again. It may stay behind other windows. |
| "Skipped. It was due …" | The Mac was asleep, locked or busy, or Superdive wasn't open, for more than an hour. Turn on **Open at login** in **Settings › Later**. |
| "Superdive … was downloaded but not installed: …" | Superdive couldn't confirm that it comes from the developer of your copy. Download it from the [latest release](https://github.com/Siim/superdive/releases/latest) yourself. |
| "… is a macOS shortcut. …" when picking a shortcut | Pick other keys, or turn that shortcut off in System Settings › Keyboard › Keyboard Shortcuts. |
| "… is a menu shortcut in apps. …" when picking a shortcut | Add ⌃ or ⌥ to it, so it doesn't take a menu command such as paste from every app. |
| An answer appears in the HUD but you hear nothing | Spoken replies are off by default. Say "turn on voice replies". |
| Every step feels slow | Check the engine in **Settings › Vision & Reflexes** and the Brain's effort: high effort and above make the Brain slower. |

A build from source also makes `dist/superdive`, a command-line tool that runs the same engine without the HUD: `superdive run "<request>"`, `superdive point "<thing>"`, `superdive listen`, `superdive bench` and `superdive benchmark` (which compares vision engines). It reads the same keys as the app.

For a closer look, the log at `~/Library/Logs/Superdive/superdive.log` has times, numbers and codes, and none of your words. It shows how long each state, Brain turn and check took. A `pause` record says what paused a task (`pause_cause`). A `hold` record says what a step waited for, such as a nudge of the mouse (`hand_moving`). For the open mic there is a `voice_gate` record for each sentence that had to be checked, with its score when there was one and the score it needed. A `t3_command` record shows each T3 Code voice command: its kind, what it came to (`t3_result`) and how long T3 Code took (`t3_list_ms` for the thread list, `t3_call_ms` for sending or reading), never the thread or what you said.
