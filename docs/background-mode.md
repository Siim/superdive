# Background mode

In background mode Superdive works in one window of one app, behind the windows you use. You keep your pointer and your keyboard. It is off by default: how to turn it on, and what you see, is in the [user guide](user-guide.md#background-mode).

This page is for people who work on Superdive. It says when a task runs behind your windows, how each kind of step is done, which rules keep it off your windows, and what was measured. Every measurement has its date. Anything without a measurement says what the code does.

## In short

- **Works behind your windows:** pressing buttons, typing, plain keys such as Return and Tab, Select All and Copy, menu commands named by their path ("View > RPN Mode"), and ⌘ shortcuts whose menu command is enabled. This holds for ordinary Mac apps, and for buttons and text fields on pages in Safari.
- **Asks to bring the app forward:** right-click, double-click, drag, scroll, anything that opens a menu or a window, drawing on the screen, Undo, Save, Close, Print, and opening another app.
- **Always runs in front:** Chrome and its relatives, Electron apps, iPad apps on the Mac, games, Screen Sharing, sensitive apps, and the app you are in.

With **Never ask (fully automatic)** on, Superdive brings the app forward without asking, and risky steps run without a card. Tasks from a coding agent, a schedule or a watch ask even then.

While a task works in the background, the Brain and Jev see only that app's window, and no picture of your screen is sent before it starts there. So with background mode on, Superdive plans nothing while you are still speaking. When your words don't name the app, the model that sorts requests, which gets only text, answers before anyone gets a picture.

## When a task runs behind your windows

All of these must hold. If one doesn't, the task runs in front.

1. **Work in the background when possible** is on. A task from a coding agent that names an app doesn't need this setting.
2. The request names an app: "in Calculator …", "… in Calculator", "open Calculator and …". In Estonian: "ava Kalkulaator ja …", "arvuta Kalkulaatoris …", "kasuta kalkulaatorit, et …". When these word rules find no app, the model that sorts requests (Jev, unless you chose another) may name one, but it isn't asked about a request in several parts. A bare "open Calculator" runs in front. So do a request that takes something from one app to another ("copy the address from Safari to Notes", "kopeeri aadress Safarist Notesisse"), a request with the word "this" ("see", "seda", "sellele"), and "show me …", "how do I …" or "where is …".
3. The app is running and has a window that isn't minimized. Superdive takes its main window if it can. It doesn't start an app or open a window in the background.
4. You aren't in the app: it isn't in front, and it doesn't have your keyboard.
5. The app isn't sensitive, isn't one you hid from Superdive, isn't in your **Always in front** list, and is of a kind that works in the background (see [What works, by app class](#what-works-by-app-class)).

With background mode on, words you have only half said never open an app or move the pointer, and nothing is planned on them. So "open Calculator and …" said aloud can still run behind your windows. When a coding agent names an app that can't work behind your windows, that app is brought to the front without a card.

A task whose app was brought to the front stays there to its end.

The limits are the same as in front (see [Limits](safety.md#limits)).

## Per step

`BackgroundPolicy` holds most of these rules in code, and `BackgroundPolicyTests` tests them row by row. "Asks" means the card described under [Bringing the app forward](#bringing-the-app-forward). Keys, shortcuts, menu commands and clicks sent to the app need the window to be the front one of its own app. If it isn't, they ask. Text for a plain field still goes in through Accessibility.

| Step | How it is done in the background | Asks when |
|---|---|---|
| Click on a control Accessibility can press | Accessibility presses it | it is a pop-up, a menu button or a menu item; it is a native control that also offers a menu; it is greyed out; or it closes, zooms or minimizes the window |
| Click on a native control Accessibility can't press | a click sent only to that app, if you turned on **Use private event routing for clicks** | the setting is off, its self-test failed, or nothing changed within 100 ms |
| Click on such an element in a web page | not possible | always |
| A menu command named by its path ("View > RPN Mode") | Accessibility presses it once, without opening the menu. A mode that is on already is left on | see the list below. A risky one shows a review card, as a click on it would. The command's own name counts, not the menu's: "Format > Checklist" doesn't ask |
| A plain key (Return, Tab, arrows, letters) | sent only to that app | Superdive can't tell what has the focus there, or a password field, a menu button or a window button has it |
| ⌘A and ⌘C | done through Accessibility. The copy stays with the task and never reaches your clipboard | nothing has the focus |
| ⌘X and ⌘V | through Accessibility, in plain text fields | in a document or a web page |
| Another ⌘ shortcut | presses the menu command that has this shortcut, if it is enabled | see the list below |
| Typing in a plain text field | sets the focus, then sends one character at a time. If nothing arrives within 1 second, the text is put in through Accessibility | the field can't be found or takes no text |
| Typing in a document or a web page | sets the focus, then sends one character at a time | the field can't get the focus |
| Typing in a password field | never | always, and in front it isn't typed either |
| Scroll, drag, double-click, right-click, pointing at a control | not possible | always |
| Drawing circles, arrows and notes on the screen | not possible: it would lie over your own windows | always |
| Opening another app, or a web page the Brain chose | not possible | always |
| Wait, reply | nothing to press in the app | never |
| Sound, calendar and window commands | run as they do in front | only for the reasons that hold in front |

⌘ shortcuts, and menu commands, that always ask:

- Undo, Save, Close and Print (⌘Z, ⌘S, ⌘W, ⌘P). As menu commands also Cut, Copy and Paste, which would use your clipboard.
- Settings (⌘,).
- Hide, Quit, Minimize, full screen, and going to the next window (⌘H, ⌘Q, ⌘M, ⌃⌘F, ⌘\`), and every shortcut with the globe key.
- New and Open (⌘N, ⌘O), and any command whose title ends in "…", because they open a window over yours.
- Commands in the Window, Help, Apple or app menu, or in a submenu.
- A shortcut that no menu command has, or whose command is greyed out.

When a step pastes and the task hasn't copied anything itself, Superdive pastes the text on your clipboard. It never writes to your clipboard.

When a step says what should show after a press, Superdive looks for it. If it doesn't show, Superdive never presses again, since the press may have worked all the same: the Brain looks at the window and decides. For a menu command it already does so when no effect shows within 1 second.

## Bringing the app forward

The card says "This step needs \<App> in front: \<reason>. Bring it forward?" with **Bring forward** and **Not now**. It has no countdown. Without a Yes the app stays where it is.

- **Bring forward:** the app comes to the front and the rest of the task runs there.
- **Not now:** the Brain gets one chance to find another way. If that needs the front too, the task ends with "That needs \<App> in front."
- **If you minimize the window** during the task, Superdive asks to bring the app forward.
- **If you close the window,** the task ends with "\<App>'s window closed."

The card for a risky step behind your windows never counts down. It shows a picture of the part of the window Superdive is about to act on, or of the whole window when the step names no place.

## What works, by app class

`AppClassifier` reads the class from the app's bundle, and `BackgroundPolicy` decides.

| Class | How it is recognised | In the background |
|---|---|---|
| Ordinary Mac app (AppKit, SwiftUI) | none of the others | yes |
| Safari and Safari Technology Preview | their bundle IDs | yes: pressing buttons and typing in fields |
| Chromium (Chrome, Edge, Brave, Spotify) | a list, or the Chromium engine in the bundle | no, runs in front |
| Electron (Slack, Discord, VS Code) | Electron in the bundle, or a list for apps such as Discord whose bundle holds only an updater | no, runs in front |
| Catalyst and iPad apps | what the bundle says about itself | no, runs in front |
| Games | the App Store category | no, runs in front |
| No readable controls | Screen Sharing and a list of remote desktop and virtual machine apps, always. Any other app when its window holds nothing but title-bar buttons, the title and empty groups | no, runs in front |
| Sensitive | the [built-in list](safety.md#sensitive-apps), and the apps you set to **Always ask** in Settings › Hidden apps | no, runs in front |

Chromium, Electron and Catalyst apps run in front because nobody has measured how they behave behind other windows. There is no setting to allow one of them, and Superdive doesn't read the results of `superdive bgcheck`.

A window's controls are read when the task starts, and only for apps that could work in the background. If they can't be read, the app counts by its bundle alone.

Pages in Safari don't react to clicks sent to the app, so an element Accessibility can't press needs the front. Superdive checks the focus before it types there, because keys without a focused field land in the address bar.

## Safety rules

The numbers are used in the code and its tests.

1. **Never into the app you are in.** Superdive acts only while its app is neither in front nor holding your keyboard. The app in front is checked before every key. Who holds the keyboard is checked at least every 8 characters or 25 ms. If you are in the app, nothing happens there: the task pauses or asks.
2. **Only to one app.** Keys and clicks go to the process of the target app, never to the whole Mac. The pointer isn't moved. Keys go to the app's key window whatever window they name, so they are sent only when the target is both the key and the main window of its app.
3. **Never open a menu.** Pop-ups, menu buttons, menu-bar items and right-clicks ask instead.
   - **Focus sentinel:** for 1 second after every action, Superdive looks every 25 ms whether the app took your keyboard. It doesn't hold up the next step.
   - If the app did, Superdive tries to close the open menu, ends background mode for the task and tells you: "\<App> opened a menu that took your keyboard. Superdive closed it." If the keyboard didn't come back, it says "\<App> took your keyboard while Superdive worked in it in the background."
   - During an action one look is enough, and the task ends there. After an action it takes two looks in a row, and the next step asks to bring the app forward.
4. **No press or key raises, hides or moves a window** to get its work done. Only a window command ("Safari left, Notes right") moves windows. Only a Yes on the bring-forward card, or **Never ask**, brings the app to the front.
5. **Success isn't proof.** macOS reports success for a disabled menu command that does nothing, so Superdive checks that a command is enabled first and looks for its effect afterwards.
6. **Passwords.** Superdive never types into or reads a password field. A password field you use in your own app doesn't pause a task that works elsewhere. One that has the focus in the target app does.
7. **Sensitive apps** never run in the background.
8. **Held keys and buttons.** An app sees the Shift key you hold. Before it sends a key or a click, Superdive waits up to 500 ms for you to let go of modifier keys and mouse buttons. If you still hold one, it asks.
9. **Documents.** Text goes into a document as keys, so the document knows it was edited and Undo works. Windows are matched by their number, never by their title.
10. **Clipboard.** Background mode never writes to your clipboard.
11. **Settings of the app.** The Brain is told to work with the mode the app is in (Calculator in RPN mode, for example) and not to change its settings. That is an instruction, not a check. ⌘, asks.
12. **Private parts of macOS.** Clicks sent to one app use a private function. They need the setting **Use private event routing for clicks** and a self-test against a small test app, `BackgroundFixture.app`, once per session. The test app comes only with a copy built from source. In the downloaded app the setting is hidden, with a line that says why. Reading a window's number uses another private function. Without it, Superdive tells windows apart by their place and size.

## Taking over

Of your own clicks and keys, only those in the target app pause the task: a click or a scroll on one of its windows, a key while it is in front, or bringing it to the front. Moving the pointer never does. When you press **Resume** and the app is in front, the rest of the task runs in front.

Escape twice stops a task of your own only while the target app is in front or Superdive's panel has the keyboard. A coding agent's task it stops in any app. The panel's Stop button always works.

How it works in front is in [Taking over and stopping](safety.md#taking-over-and-stopping).

## The drawn pointer

Superdive draws its own blue pointer where it acts, only over the parts of the window you can see. While it shows, the visible part is worked out again 10 times a second, so the pointer goes under a window you drag over it. With Reduce Motion it jumps instead of gliding. With Increase Contrast its outline is thicker.

The picture of the window comes from single screenshots, not a video stream. When a stream was tried on 15 December 2026, macOS put a purple "being shared" mark on the app's window.

## Measurements

These are measurements of the day and the commit they name. The code has changed since.

### Probes, 15 December 2026

Small test programs, run on one developer Mac before the feature was built (commit `1adf2ca`). The programs aren't in the repository, and the model of the Mac wasn't written down.

| What was tried on an app behind other windows | Result | Time |
|---|---|---|
| Accessibility press on a Calculator button | works, the display changed at once | median 34 ms, first one 127 ms |
| Reading the display, or finding a button by its identifier | works | about 3 ms |
| Press on a menu command without opening its menu | works, a moment later | effect after 150 to 700 ms |
| The same for Undo, Cut, Copy, Paste, Select All, Close and Save | nothing happens, but macOS reports success | |
| Setting text in a TextEdit document through Accessibility | works, but the document isn't marked as edited and has no Undo | 1 to 26 ms |
| Press on a menu-bar item | the menu opened over the user's app and held the keyboard for about 705 ms | |
| Raising a window, or opening a new one | it lands right behind the user's front window, above all others | |
| Keys sent to the app | arrive in its front window | first character seen after 24 ms |
| ⌘N sent to the app | nothing within 2 seconds | |
| A click sent to the app with public functions | nothing | |
| A click sent with the private function | works where the control accepts a first click, else it is lost without a sign | display changed after 47 ms |
| A click sent to a web page in Safari | nothing | |
| Accessibility press on a web button in Safari | works | |
| Focus on a web field in Safari, then keys | works | 405 ms for the focus |
| Do sent events reach the user's app? | none did | |
| Screenshot of a covered window | works | median 35 to 40 ms, first one 100 to 174 ms |
| The same for a minimized window | returns an old picture without an error | |
| Starting an app as a plain process | it took the focus for about 29 seconds | |
| Starting an app through LaunchServices without activating it | didn't take the focus | |

### First runs of `superdive bgcheck`, 15 December 2026

Run on the test app and Calculator while the feature was built.

- Keys sent to the app's second window arrived in its key window every time. Making the other window the main one raised it above 12 of the user's windows, so Superdive never does that.
- Asked what is at a point of the covered test window, the test app gave the right control. macOS as a whole gives the user's window on top, so Superdive asks the app.
- After the focus was set on a web field in the test app, only the field said so (after 8.2 ms), not the app. Superdive accepts either.
- Finding a Calculator button for the first time took 5.3, 3.9, 6.2, 4.1 and 8.8 ms (medians of five runs on a busy Mac). The goal was 5 ms, met in two of five.

### Live run, 16 December 2026

Commit `421535e`, Apple M3 Max with 36 GB, macOS 27.0.1. The suites are `BG9AgentCursorLiveTests`, `BG11CalculatorAndFixtureLiveTests` and `BG11SafariDeclineTakeoverLiveTests`, plus `superdive bgcheck`. All nine tests passed.

| Check | Result |
|---|---|
| 12 × 7 in a covered Calculator, in RPN mode | 84. Calculator never came to the front. A button press took 34.1 ms, finding a button 2.5 ms, a screenshot 50.4 ms (medians) |
| Two sentences (102 characters) typed into the test app | arrived whole, nothing written to disk. 13.5 ms per character |
| A form on a local page in Safari: focus, 22 key events, press Submit | sent with the right text, no mouse events, Safari never came to the front. Focus 79.6 ms, keys 328.5 ms, press 32.4 ms |
| A right-click step, answered **Not now** | asked, and the front app stayed in front |
| Takeover by a click on the target | the handler paused after one made-up event, in 0.3 ms. How fast a real click arrives wasn't measured |
| Drawn pointer over a half-covered Calculator | only over the visible half. It followed a dragged window after 53.7 to 55.1 ms (goal 100 ms) |
| Class of the installed Chrome, Slack, Stocks and Home | kept in front |
| `superdive bgcheck --app fixture` | 21 rows passed and 8 open questions got an answer, which wasn't written down. Screenshot median 66.5 ms |

Two notes on this run:

- The goal for a screenshot was a median of 45 ms. Both apps missed it (50.4 and 66.5 ms). `superdive bgcheck` counts that as a failed row, which the old record left out.
- The Calculator check clears the display before and after. It doesn't put back what you had there.

The live tests print their times. Only the one for the drawn pointer fails when it is slow: over 100 ms to follow a window.

## Check it on your Mac

```bash
superdive bgcheck --app fixture                   # the test app, from a source build
superdive bgcheck --app calculator --intrusive    # quit Calculator first
superdive bgcheck --app safari --intrusive        # quit Safari first
```

It tries each technique, prints one row for each, and ends with code 0 (passed), 1 (failed) or 2 (nothing could run, for example with a locked screen or no Accessibility permission). It presses keys only in a Calculator or Safari it started itself, and it starts one only with `--intrusive`. That option also adds rows that can show a menu, a sheet or a window over yours.

With Calculator open, `superdive run --background "in Calculator compute 12 times 7"` runs one task in the background without changing your settings.

## Open questions for the live harness

`superdive bgcheck` has a row for most of these. Their names start with `q-`. No answer is recorded here yet.

1. Scrolling in a background window: through Accessibility, by the scroll bar, or by scroll events sent to the app.
2. Double-click and right-click sent to the app, and whether a context menu takes the keyboard.
3. Whether a press on a pop-up button opens a menu that takes the keyboard. Superdive assumes it does.
4. Whether a screenshot of a window includes its sheets and popovers. The code asks macOS to include them.
5. Whether keys arrive while another app has a password field open.
6. Pressing and typing in a window on another Space.
7. How Chromium, Electron and Catalyst apps take presses and keys, and whether they keep drawing while covered.
8. How fresh a picture of a covered Safari window is.
9. How much processor time and energy the screenshots take over several minutes.
10. Whether the private click function survives a macOS update. The self-test checks this before the first such click of a session.

## Labels in the code

Comments and tests use the names of the original work items.

| Label | What it is |
|---|---|
| BG1 | the test app and `superdive bgcheck` |
| BG2 | `Venue`, `Technique` and `BackgroundPolicy` |
| BG3 | `WindowEyes`, the screenshots of one window |
| BG4 | `ScopedAccessibility`, reading only the target app |
| BG5 | `BackgroundHands`, pressing and typing |
| BG6 | `SimulatedBackgroundClick`, clicks through the private function |
| BG7 | the choice of venue and the bring-forward card, in `Pilot` and `MacStage` |
| BG8 | what pauses a background task, in `TakeoverFilter` |
| BG9 | the drawn pointer and the panel's texts |
| BG10 | the settings |
| BG11 | the live test suites |
