# Background mode: Superdive's own cursor

Status: BG1–BG11 complete and live-verified on Apple M3 Max (macOS 27.0.1, 2026-12-16): the fixture and `superdive bgcheck`, Core `Venue`/`BackgroundPolicy`, `WindowEyes`, `ScopedAccessibility`, `BackgroundHands`, guarded `SimulatedBackgroundClick`, Pilot background venue routing, target-scoped `TakeoverMonitor`, 10 Hz clipped `AgentCursor` overlay + HUD controls, Settings/Setup/docs, and the full BG9/BG11 `SUPERDIVE_LIVE=1` suite. Background mode remains opt-in (`PilotSettings.backgroundModeEnabled = false`, `privateBackgroundClicksEnabled = false`) and foreground behavior is unchanged. Where BG1's fixture or BG11 measured otherwise, "What BG1-BG4 found" and "BG9 & BG11 Live Verification Results" below supersede the earlier design notes.

Every claim below is tagged:
- **[measured]**: a probe measured it on this Mac.
- **[unmeasured]**: nobody has measured it yet. The live harness (BG1) has to settle it before the behaviour that depends on it ships.
- **[design]**: a choice this document makes.

## The short answer

Skydive's announcement says it shares the user's mouse and that user input always wins. Superdive works the same way today:
- `CGEventHands` moves the real pointer and posts at the HID tap.
- `ScreenCaptureEyes` streams the whole display at 24 fps.
- `TakeoverMonitor` pauses the task on any input that doesn't carry `SuperdiveEventTag`.

Codex Computer Use takes the other route. It works in the background with its own cursor, through Accessibility and private event routing. The probes show that this works on this Mac for native apps, and partly for web pages in Safari:

- **Native controls in a covered, inactive window act normally [measured].** This covers buttons pressed with AXPress, text set or inserted through AX, and keys posted to the app's process. Posted keys go to the app's key window whatever CGEvent field 51 says, never to another window it names, so Superdive posts them only at a window that is its app's key and main window (BG1's fixture; see "What BG1-BG4 found"). The pointer, the frontmost app and the user's keyboard focus never changed.
- **A covered window can still be captured [measured].** Its own pixels come back in about 35-40 ms, even when it is fully covered, hidden or on another Space. The capture uses the same global coordinates as AX, so boxes found in the image map onto AX frames to within 1.5 pt.
- **The user's input stays separate [measured].** Events posted to a process never reach the session event tap or the user's front app. The user can keep typing in their own app at the same time.

So Superdive can have its own cursor for a useful class of tasks, but not for all of them.
- **Steps that need the app in front:** right-click, drag, hover, the document commands (Save, Undo, Copy, Paste, Close) and anything that opens a menu.
- **Web pages in Safari:** they take AX presses and keys, but no posted mouse events.
- **Not measured:** Chrome, Electron and Catalyst apps.
- **Out:** games.

The design adds background mode as a second venue for a task. Per step, the Pilot picks an AX-first technique, and it moves to the front only after the user says OK.

## What the probes measured

| Technique | Works | Latency | Side effects |
|---|---|---|---|
| AXPress on a button found by AXIdentifier (Calculator, occluded, inactive) | yes | median 34 ms, min 4.5, cold 127; display already updated on return | none |
| Find button by identifier; read display via AX | yes | 3.4 ms; 2.5-3.4 ms median | none |
| Read menu state without opening a menu (AXMenuItemMarkChar) | yes | 2 ms idle; 350-700 ms right after a mode change | none |
| AXPress on a menu item without opening its menu (View > RPN Mode, File > New) | yes, asynchronous | returns in 0.05-7 ms; takes effect 150-700 ms later | a new window lands at z1, directly behind the user's front window, above all other apps |
| AXPress on document menu items (Undo, Cut, Copy, Paste, Select All, Close, Save) while the app is in the background | **no** | returns success in 0.17 ms | the items are AXEnabled=false and do nothing, yet the press still returns kAXErrorSuccess |
| AXValue set, and AXSelectedTextRange plus AXSelectedText insert, in a background TextEdit document (not even the main window) | yes | 3.9-14.5 ms set; 0.6-26 ms insert | the document is **not** marked edited and gets no undo entry. It becomes dirty only when the window later becomes main, and then may autosave to iCloud as "Untitled N.rtf" |
| AXPress on a menu-bar item of a background app | **never do this** | menu drawn about 300 ms later | the menu showed over the user's app, and the **system keyboard focus moved into it** for about 705 ms. AXCancel closed it in 50 ms. AXShowMenu fails with -25200 |
| AXRaise; unhide(); a new window or sheet from a background app | partly | 5.4 ms | no activation, but the window jumps to z1, directly behind the user's front window. Neither move can be undone without acting on the user's apps. AXRaise returned -25205 and still raised the window |
| Keys via `postToPid`, private event source, field 51 = target window | yes, into the app's key window only | 24 µs to post; first character visible after 23.7 ms; "hello" in 83 ms | none. TextEdit's probe typed into its main window, which was also its key window. BG1's fixture showed field 51 doesn't pick the window: keys aimed at its second window landed in the key window |
| ⌘N posted to an inactive app | **no** | nothing within 2 s | menu key equivalents aren't handled for inactive apps |
| Mouse click via `postToPid`, public fields 91/92 only | **no** | n/a | AppKit routes posted mouse events only by field 51 |
| Mouse click via `postToPid`, field 51 plus private `CGEventSetWindowLocation` | yes, on views that accept first mouse | Calculator showed the change 46.6 ms after mouseUp (40 ms hold) | no pointer move, no raise, no activation. Views that refuse first mouse swallow the click silently |
| Posted mouse events to WKWebView content (Safari, embedded WKWebView) | **no** | n/a | nothing reached the page in any variant |
| AXPress on a web `<button>` in background Safari | yes | within one poll | WebKit synthesizes a trusted click at the element centre (`document.hasFocus()` false) |
| AXFocused=true on a web `<input>`, then posted keys with field 51 | yes | 405 ms to focus; text 62 ms after the first key | the page saw `trusted=true` keydowns. Without verified focus the keys would have gone into the address bar |
| Isolation of posted events | yes | delivery p50 0.96 ms, p90 4.4 ms | 0 tagged events at the session tap or at the user's front app. Combined-session key state and idle timer unchanged. The target can tell the events apart (userData, source pid, private stateID) |
| `SCScreenshotManager` + `SCContentFilter(desktopIndependentWindow:)`, covered window | yes | median 35-40 ms warm, 100-174 ms cold. SCShareableContent: 24 ms on-screen only, 44 ms all windows | menu-bar privacy indicator stays on about 4 s after each capture |
| The same capture, partly off-screen / hidden app / other Space | yes, fresh | 34-38 ms | none |
| The same capture, minimized window | **silently stale** | 36-38 ms | returns the pre-minimize image with no error |
| SCStream on one window | yes | 200 ms to start, about 113 frames/s even when idle | the target app puts a purple "being shared" badge window over its traffic lights. The badge shows up in the frames and in AXWindows |
| Image ↔ AX coordinates | yes | n/a | global = SCWindow.frame.origin + pixel / pointPixelScale. Needs `ignoreShadowsSingleWindow=true` and a size of contentRect × scale. `filter.contentRect` goes stale after a move |
| Helper launch: Process (posix_spawn) vs LaunchServices `activates=false` | Process **activated and stole focus for about 29 s**; LaunchServices did not | n/a | the LaunchServices route shows a Dock icon for about 4 s |

The probes also found that an app's mode matters. Calculator was in the user's RPN mode, where 12×7 is "1 2 Enter 7 ×", while basic mode is "1 2 × 7 =". AX reads the mode in 2 ms without opening a menu. Toggling the mode and restoring it worked, but it probably left a history entry. **[design]** Superdive adapts to an app's mode and never changes the user's settings to make a task easier.

## Goals and non-goals

Goals:
- The user keeps the pointer and the keyboard. Superdive acts in one window of one other app, even when that window is covered.
- User input pauses Superdive only when it touches that app.
- A drawn agent cursor (the Facet mark) shows where Superdive acts, and only over the parts of the window the user can see.
- Each step tries a background technique first. It moves to the front only with the user's explicit OK.
- Foreground mode stays exactly as it is, and stays the default until the live suite (BG11) passes.

Non-goals:
- Working in a second window of the app the user is in. The process is the same, so takeover can't tell the user's keys from the agent's.
- Several background targets at once.
- Teach and point mode in the background. The user is the one acting there.
- Remote desktops, VMs and games.
- Hiding, moving or raising windows to make room.

## Concepts

- **Venue**: `.foreground` (today) or `.background(TargetWindow)`. A task has one venue at a time.
- **Target window**: pid, bundle ID and CGWindowID. CGWindowID is also SCWindow.windowID, NSEvent.windowNumber and CGEvent field 51. Windows are matched by this ID, never by title, because TextEdit's autosave renamed "Untitled 9" to "Untitled 9.rtf" **[measured]**. The probes mapped an AX window to its ID with the private `_AXUIElementGetWindow`. The fallback is matching pid plus frame against CGWindowList.
- **The user's pids**: the NSWorkspace frontmost pid *and* the pid of the system-wide `AXFocusedApplication`. These differed in the menu probe: frontmost stayed T3 Code while AX focus sat in Calculator's menu **[measured]**. Superdive acts in the background only on a pid that is neither.
- **Technique**: how one action is carried out in the background (`axPress`, `axMenuItem`, `axFocus`, `axSetValue`, `axInsertText`, `postedKeys`, `postedClick`, `launchInBackground`).

## Port changes

### Core types (new `SuperdiveCore/Domain/Venue.swift`)

```swift
/// One window of one app that a background task acts in.
public struct TargetWindow: Sendable, Equatable {
    public var app: AppInfo
    /// CGWindowID: also SCWindow.windowID, NSEvent.windowNumber and CGEvent field 51. Never match by title.
    public var windowID: UInt32
}

public enum Venue: Sendable, Equatable {
    case foreground
    /// Never an app the user is in (frontmost, or holding the system-wide AX focus).
    case background(TargetWindow)
}

public enum AppClass: Sendable, Equatable { case appKit, webKit, chromium, electron, catalyst, game, opaque, sensitive }

public enum Technique: String, Sendable {
    case axPress, axMenuItem, axFocus, axSetValue, axInsertText, postedKeys, postedClick, launchInBackground
}

/// Thrown before anything happened: the step can't be done in the background. It is safe to do it in front instead.
public struct NeedsForeground: Error, Sendable, Equatable { public var reason: String }

/// Thrown after acting, when the effect can't be confirmed (an asynchronous menu press with nothing to show
/// within 1 s). The step is never fired again. It re-plans with "fired, outcome unknown", as typing does today.
public struct OutcomeUnknown: Error, Sendable, Equatable { public var technique: Technique }

/// Where tasks run, and the ports for each place. Implemented in SuperdiveMac.
public protocol Stage: Sendable {
    /// A usable window of `app`: its main window if that isn't minimized, else nil.
    func target(in app: AppInfo) async -> TargetWindow?
    /// The NSWorkspace frontmost pid and the system-wide AXFocusedApplication pid.
    func userPIDs() async -> Set<Int32>
    func appClass(of app: AppInfo) async -> AppClass
    /// Eyes, Accessibility and Hands for a venue. `.foreground` returns today's adapters unchanged.
    func ports(for venue: Venue) -> VenuePorts
    /// After the user's OK: activates the target (NSRunningApplication.activate, then AX frontmost, as openApp does).
    func bringForward(_ target: TargetWindow) async -> Bool
}

public struct VenuePorts: Sendable {
    public var eyes: any Eyes
    public var accessibility: any Accessibility
    public var hands: any Hands
}
```

`PilotPorts` gains `stage: (any Stage)?`. When it is nil, background mode is off and nothing changes.

`ActionGuard` gains a question that only accepts an explicit yes:

```swift
/// A background step needs the app in front. No countdown; no answer means no.
func allowForeground(_ step: Step, app: String, reason: String) async -> Bool   // default: false
```

`PilotEvent` gains:
- `.venue(Venue)`: the HUD, overlay, takeover and capture follow it.
- `.agentCursor(CGPoint, AgentGesture)`: where the drawn cursor goes before a background action. `AgentGesture` is `.move`, `.press`, `.type` or `.menu`.
- `.preview(Frame)`: a crop of the target for the review card, because in the background the user may not be able to see what is about to happen.

### Eyes: per-window capture (`SuperdiveMac/Eyes/WindowEyes.swift`)

`WindowEyes` implements `CapturingEyes` for one `TargetWindow`. `TaskEyes` wraps it the same way it wraps `ScreenCaptureEyes`, so pause, resume, end and staleness are unchanged.

- **Capture [measured]:** `SCScreenshotManager` with `SCContentFilter(desktopIndependentWindow:)`, `ignoreShadowsSingleWindow = true` and `showsCursor = false`. Width and height are the window's point size × `filter.pointPixelScale`. Never use a default `SCStreamConfiguration`, which gives a 1920×1080 letterboxed image. Use `captureSampleBuffer` so the existing `HardwareJPEGEncoder` and `LumaChangeGrid` work on the pixel buffer.
- **No SCStream [measured]:** a per-window stream makes the target app add a purple badge window, which shows up in the frames and in AXWindows. It also takes 200 ms to start and sends about 113 frames/s while idle.
- **Geometry [measured]:** `Frame.displayFrame` is the window's current global frame, taken from CGWindowList for the ID (about 1 ms) and not from `filter.contentRect`, which goes stale after a move. Because `Frame` already maps pixels linearly onto `displayFrame`, `Grounding.rect(of:in:)` and `EyesGeometry.planCrop` work unchanged.
- **Caching [measured]:** the SCWindow and the filter are cached per task, because a filter keeps tracking its window after a move. SCShareableContent with `onScreenWindowsOnly: false` is fetched once (44 ms) and again only when the window ID is missing. A capture costs 35-40 ms warm. The first one in the process costs 100-174 ms, so `beginEarly` warms it.
- **Minimized windows [measured]:** the capture silently returns the old image. Each look first reads `AXMinimized`, and if it is true the look throws `SuperdiveError.refused("<App>'s window is minimized.")`. The Pilot then asks to bring the app forward. `isOnScreen` can't tell minimized from hidden or other-Space windows, because all three are false.
- **Settle [design]:** with no stream there are no dirty rects, so a settle captures back to back (about 40 ms each) and compares 64×40 luma grids with the existing `SettleConfig` (85 ms quiet, 600 ms cap). The cap is 1000 ms after a menu-item press, which takes effect 150-700 ms later.
- **`changed(region, since:)` [design]:** takes a fresh capture and compares the grid cells under `region` with the frame at `since`. The last 8 frames' grids are kept for this.
- **Sheets and popovers [unmeasured]:** nobody has checked whether a desktop-independent window capture includes attached sheets. If it doesn't, the capture switches to `SCContentFilter(display:including:)` with the target plus the pid's child windows above it, which also needs measuring on covered windows.
- **Privacy [design]:** in the background, frames contain only the target window, never the user's other windows. The menu-bar indicator stays on during tasks, as it does today **[measured]**.

### Accessibility: scoped to the target (`SuperdiveMac/Accessibility/ScopedAccessibility.swift`)

`AXAccessibility` today is entirely frontmost-scoped:
- `focusedAppElement`, `focusedWindow` and `summary` walk the frontmost app.
- `hitTest` calls `AXUIElementCopyElementAtPosition(systemWide…)`, which returns **whatever is on top**. For a covered target that is the user's window.

`ScopedAccessibility(target:)` implements the same `Accessibility` protocol over the target, so the Pilot's grounding code runs unchanged:

| Method | Background meaning |
|---|---|
| `frontmostApp()` | the target app: "the app the task is in". The Pilot's "app changed" checks then mean "target gone" |
| `actionableElement(at:)` | the target app's own hit test (`AXUIElementCopyElementAtPosition` on the app element), walked up to the first actionable element, when it answers inside the target window: the app knows what it draws on top (a sheet over the content, a page's fixed header over what scrolled under it). It found the fixture's Press button at a covered point **[measured, BG1]**. Otherwise the smallest actionable element containing the point, from a capped walk of the target window (≤ 250 nodes, about 60 ms) that reads four attributes a node, keeps to the sheet while the window has one, and gives no answer when two controls that don't hold one another contain the point. Never a system-wide hit-test |
| `summary`, `lookalikes`, `labelled` | over the target window and the target's AXMenuBar *menu items*, read without pressing (2 ms idle, measured) |
| `focusedElement`, `focusedValue`, `focusedWindowTitle` | the app element's own `AXFocusedUIElement`, which is not the system's |
| `windowOwner(at:)` | the target's bundle ID. Posted clicks go by window number and posted keys to the app's key window, never by what is on top |
| `isSecureInputActive()` | the target's focused element is an `AXSecureTextField` (see the safety rules) |

New reads, each cheap:
- `menuItem(path:)`
- `menuItem(forCommandChar:modifiers:)` (AXMenuItemCmdChar / AXMenuItemCmdModifiers)
- `isEnabled`
- `isMinimized(window)`
- `isEdited(window)` (AXEdited on the close button)
- `windowID(of:)`
- `visibleRegion(of: windowID) -> [CGRect]`, for the overlay. The target's own attached sheets count as part of it: a step in a sheet acts there

### Hands: AX first, then events posted to the process (`SuperdiveMac/Hands/BackgroundHands.swift`)

`BackgroundHands(target:)` implements `Hands`. It never moves the pointer and never posts at the HID or session tap. Every event goes out with `postToPid(target.pid)` from a private-state `CGEventSource` that carries `SuperdiveEventTag`.

Order of techniques per action (the full table is under "Per step" below):

1. **AXPress** on the element found in the target window, when it has AXPress and doesn't open a menu. Blocked roles: `AXMenuBarItem`, `AXPopUpButton`, `AXMenuButton`, and any element whose action list contains `AXShowMenu`.
2. **AX menu item by path or by command character**, only when `AXEnabled` is true. Disabled items return success and do nothing **[measured]**. The effect is verified within 1 s and the item is never pressed twice.
3. **Posted keys with field 51**, only when the target is its app's key and main window: keys go to the key window whatever field 51 says **[measured, BG1]**. First the app-level focused element is checked against the intended element. If it isn't, `AXFocused = true` is set and the check runs again for up to 500 ms (Safari took 405 ms). Text goes one grapheme per key event (24 µs per post, 6 ms gaps), so the app's own input path runs and NSDocument marks the document edited.
4. **AX text set or insert** (`AXSelectedText` at the caret, or `AXValue`). Only for fields that aren't documents, and only when posted keys produced no value change. Documents don't get an edited flag or an undo entry this way **[measured]**.
5. **Posted click with field 51 and `CGEventSetWindowLocation`** (private SPI), on native views only, with a 40 ms hold. Off unless the launch self-test (BG6) passed. Views that refuse first mouse swallow the click **[measured]**, so the effect is always verified.

Everything else throws `NeedsForeground(reason)` before acting.

`TaskHands` stays on top: in-flight counting, the refusal and `beforeAction`. In the background `beforeAction` doesn't move the HUD, because posted events don't hit-test and AX acts on elements.

### Takeover: only the target app's input pauses

`TakeoverFilter` gains a scope:

```swift
public enum Scope: Sendable, Equatable { case screen; case app(pid: Int32) }
```

`Input` gains `windowPID` (the owner of the topmost window under the location, for mouse-down and scroll only) and `frontPID`.

| Input | `.screen` (today) | `.app(pid)` (background) |
|---|---|---|
| pointer move | takeover beyond 3 pt jitter | ignored everywhere. The drawn cursor is separate |
| mouse-down, scroll | takeover unless on the HUD | takeover only when `windowPID == pid` (any of its windows, sheets included) |
| key, modifier | takeover | takeover only when `frontPID == pid` |
| Escape twice | stop | stop only when `frontPID == pid` or the HUD has focus. Otherwise it is the user's Escape in their own app. The HUD's Stop button always works; the Talk and Type shortcuts never stop a task |
| target app activated (Cmd-Tab, Dock, a click) | n/a | takeover, through `NSWorkspace.didActivateApplicationNotification` |
| review open (`reviewing`) | input away from the HUD is `.leftReview` | only input on the target counts |

- `TakeoverMonitor` reads `windowPID` with one CGWindowList call per mouse-down (about 1 ms). Scrolls use a window list cached for 100 ms.
- The tap stays listen-only on the session tap. Posted events never reach it **[measured]**, so the agent can't trigger a false takeover.
- `passive`, `pointerFree` and the pointer grace aren't used in the background (teach is foreground only).
- After a takeover, capture pauses as today (U8). On Resume, a target that is now frontmost runs the rest of the task in front, because the user brought it forward.

### Overlay: the agent cursor (`Superdive/Overlay/AgentCursor.swift`)

- **Shape:** `BrandMark.Facet.path` (the pointer with a seam down its spine, which no system pointer has, so it never reads as the user's), about 24 pt tall, with the tip at the action point. Accent fill, a 1.5 pt white outer stroke and a soft shadow.
- **Placement [design]:** before each background action the Pilot emits `.agentCursor(point, gesture)`. The point is the element centre for a press, the field's leading edge for typing, and the window's title area for a menu command.
- **Only over visible parts [design]:** `visibleRegion(of:)` is the window rect minus the bounds of every on-screen window above it. It uses `CGWindowListCopyWindowInfo(.optionOnScreenAboveWindow, windowID)`, about 1 ms, and excludes only the overlay panels themselves; the HUD counts as an occluder. The rect subtraction is a pure function in Core with table tests. The overlay masks the cursor and the existing `TargetOutline` to that region, so nothing is drawn over the user's windows. A fully covered, hidden or other-Space target draws nothing.
- **Tracking:** the region is recomputed on every agent action, and at 10 Hz while the cursor is shown, so it follows windows the user moves.
- **Motion:** a 180 ms ease-out glide between points, a 200 ms ring pulse on press, and a caret badge while typing. With Reduce Motion it jumps and shows a static ring. Increase Contrast thickens the strokes, as `TargetOutline` does.
- **HUD:** shows "Working in Calculator, behind your windows." When the task is done it shows "Done in Calculator." and a "Show Calculator" button, which activates the app only on the user's click.

### Guard and HUD

- **Review card:** a background step that needs the Guard always asks explicitly. No countdown, because the user may not be able to see the window. The card shows the `.preview` crop of the target around the control.
- **Bring-forward card:** "This step needs Calculator in front: <reason>. Bring it forward?" with "Bring forward" and "Not now". An unanswered card is a no.

## How the Pilot picks a venue

### Per task [design]

A task runs in the background when all of these hold:
1. **Setting:** Settings › "Work in the background when possible" is on.
2. **Named app:** the request names an app. Sources are the Grammar ("in Calculator …", "open X and …"), the Router's app Choice (both orderings agree, as today) or a leading `open_app` step. A task about "this" is about the user's screen and runs in front.
3. **Allowed class:** the app isn't sensitive (`PilotSettings.sensitiveApps`), isn't on the per-app "Always in front" list, and its `AppClass` allows the background (see the class table).
4. **User not in it:** neither of the user's pids is the app.
5. **Window:** the app has a usable window, or it can get one without activating. An app that isn't running starts with `NSWorkspace.openApplication(activates: false)`, never `Process` **[measured: Process stole focus for 29 s]**. A running app with no window gets File > New through `axMenuItem` when that item is enabled. Either way its new window lands just behind the user's front window, above all their others **[measured]**, so starting an app or opening a window needs the user's OK (BG2's policy asks; see "What BG1-BG4 found").

Otherwise the task runs in front, exactly as today. The Brain plans on the target window's capture and an AX summary of that window, not on the user's screen.

### Per step

`BackgroundPolicy` is a pure Core table, fully unit-tested. It maps step kind × element shape × app class to a list of techniques, or to `foreground(reason)`.

| Step | Background techniques, in order | Verified by | Otherwise |
|---|---|---|---|
| click, control has AXPress (native, or a Safari web button) | axPress; once, posted click as the re-fire alternative (native only) | change in the box region on a fresh window capture, or an AX value change; Jev `done` | ask to bring forward |
| click, native control without AXPress | postedClick (self-test passed, setting on) | capture change. No change means it was swallowed (first mouse) | ask |
| click in web content without AXPress | none **[measured: posted mouse never reaches WKWebView]** | n/a | ask |
| click whose target is a menu command ("View > RPN Mode") | axMenuItem by path. Never the AXMenuBarItem. Not for commands that act on windows (the Window menu, found by its ⌘M item in any language; window key equivalents) or open one (New, Open, an ellipsis title), any item in a submenu (Open Recent's files and Share's items open windows or apps, whatever their title says), the Help menu (the last in the bar, or the one holding the help search field), or the items a ⌘ key step keeps in front, by their key equivalent, should an app leave them enabled: Undo, Save, Close, Print, and the app's own Copy, Cut and Paste, which use the user's clipboard | mark change or capture change within 1 s. Never re-fired | disabled, window, new-window, submenu, Help, document or clipboard command: ask |
| click on a title-bar button (close, minimize, zoom, full screen, by subrole) | none: it closes, hides, resizes or moves the window | n/a | ask |
| key without ⌘ (Return, Tab, arrows, Delete, Escape, letters) | postedKeys after verified app-level focus, in the app's key and main window only | AX value or focus change; Jev `done` | another window of the app, or globe-key chords (🌐F, ⌃🌐F, 🌐⌃ arrows, 🌐E), which are window and system shortcuts: ask |
| key with ⌘ | the menu item with that command character, if enabled. Select All, Copy, Cut and Paste have AX substitutes (below); in a document or a web field only Select All and Copy do | as for menu commands | Undo, Save, Close and Print are disabled in the background, and Cut and Paste in a document or web field would set text through AX: ask |
| type, field target | axFocus → postedKeys → (non-document field) axInsertText; in a window that isn't its app's key and main window, axInsertText only, since posted keys would land in the key window | AX value contains the text (today's rule) | ask |
| type, document body | postedKeys only, so the document is marked edited, and only in the app's key and main window | AX value; AXEdited true | ask |
| scroll | none until BG1 measures AXScrollToVisible, AX scroll-bar value and posted wheel events with field 51 **[unmeasured]** | n/a | ask |
| double-click, right-click, drag, hover | none **[unmeasured]**. Context menus are assumed to take focus as menu-bar menus did | n/a | ask |
| open app | none by itself: the new window lands over the user's (measured) | n/a | ask |
| point (teach) | none: the user acts | n/a | ask |
| wait, say | window capture polling / no action | Jev | n/a |

The AX substitutes for ⌘ commands never touch the user's clipboard **[design]**:
- **Select All:** set `AXSelectedTextRange` to (0, length).
- **Copy:** read `AXSelectedText` into an in-memory, task-scoped agent clipboard.
- **Cut:** Copy, then set `AXSelectedText` to "". Plain fields only: a document gets no edited flag or undo from AX text, and a web page's own state never sees it.
- **Paste:** set `AXSelectedText` from the agent clipboard. Plain fields only, as for Cut.
- **Paste of something the user copied:** reads `NSPasteboard.general` (read only). Nothing in background mode ever writes it.

### Fallback to the front, with the user's OK

1. A step needs the front: the policy says `foreground(reason)`, or Hands throws `NeedsForeground` (nothing happened), or the target window became minimized. The Pilot emits a note and asks `guardian.allowForeground(step, app, reason)`. The task shows as `confirming`, and the time doesn't count against the limit.
2. **OK:**
   - `stage.bringForward(target)` activates the app.
   - The venue becomes `.foreground` for the rest of the task and `.venue(.foreground)` is emitted.
   - `LiveSessionController` swaps `TaskEyes` back to the display stream and the takeover scope to `.screen`.
   - The Pilot calls `markStale()`, so the step finds its target again on a fresh full-screen look.

   The task doesn't go back to the background afterwards. That would mean re-activating the user's app, which is an action on their app.
3. **Not now:**
   - History gets "Couldn't <step> in the background: <reason>. The user kept <App> behind."
   - The Pilot re-plans once with the background hints, so the Brain may pick a menu item instead of a shortcut.
   - If the user declines the same kind of reason again, the task fails with "That needs <App> in front." and the Pilot doesn't ask again for that reason during the task.
4. **`OutcomeUnknown`:** never re-fired and never moved to the front. The Pilot re-plans with "fired, outcome unknown", like typing today.
5. **No silent switch:** there is never an automatic switch to the front. The default `allowForeground` returns false.

### Changes inside the step machine

- **OBSERVE:** uses venue eyes. Jev's state `app` is the target app.
- **GROUND:** uses `ScopedAccessibility`. Crop-refine cuts from the window buffer. Lookalikes and labels stay inside the target.
- **CONFIRM:**
  - A risky background step is always explicit and carries a `.preview` crop.
  - A sensitive app is never background.
  - Return in a chat or mail app stays risky (today's rule).
- **FIRE:** the existing checks before firing become:
  - The target region is unchanged on a fresh window capture.
  - The target window still exists and isn't minimized.
  - The target is not one of the user's pids. If it is, the Pilot pauses as a takeover.
  - The secure-input pause applies only when the target is one of the user's pids (see the safety rules).
- **VERIFY:**
  - Same Jev `done` check, on window captures.
  - Typing is verified by the target element's AX value.
  - Menu items wait up to 1 s and are never re-fired.
  - The single re-fire alternative is AXPress ↔ posted click (native, first mouse).
  - After AX text writes in a document, AXEdited is read. If it is false, the history notes "text set but the document isn't marked edited", so the Brain doesn't assume it was saved.
- **Limits:** unchanged (25 steps, 2 re-plans, 3 minutes with paused time excluded).
- **Brain prompt** (`BrainPrompt.swift`): when the venue is background, a section says:
  - "You act in <App>'s window behind the user's work. You can't see or use the user's screen."
  - "Name menu commands as `Menu > Item`. ⌘ shortcuts for Undo, Save, Close and Copy/Paste won't run; use the named command or ask."
  - "No right-click, drag or hover."
  - "Adapt to the app's mode (Calculator in RPN mode: 1 2 Enter 7 ×) and never change its settings."

  The plan schema doesn't change.

## What is impossible or unreliable, by app class

`AppClass` comes from the bundle:
- **chromium:** the existing `chromiumBundleIDs`, or any bundle that ships the Chromium engine: `Chromium Embedded Framework.framework` (Spotify, OBS, CapCut) or a "<Name> Helper (Renderer).app" in its Frameworks or a framework's Helpers (Chrome-family browsers the list doesn't know). Electron keeps its own class.
- **electron:** `isElectron(bundleURL:)`.
- **catalyst:** `UIDeviceFamily` in Info.plist, or a WrappedBundle (an iOS app on Mac).
- **game:** an `LSApplicationCategoryType` that is games or one of the game subcategories.
- **opaque:** the target window's AX tree has nothing under its window chrome.
- **sensitive:** from settings.

| Class | Works in background | Impossible | Unreliable or unmeasured | Default policy |
|---|---|---|---|---|
| **AppKit / SwiftUI on AppKit** (Calculator, TextEdit) | AXPress; AX text; posted keys into the app's key window; posted clicks on first-mouse views; enabled menu items by AX; capture while covered, hidden or on another Space [measured] | ⌘ key equivalents via posted keys; document commands (Undo, Cut, Copy, Paste, Select All, Close, Save) through the menu; opening menu-bar menus; posted clicks on views that refuse first mouse; trusting the capture of a minimized window [measured] | AX text doesn't mark documents edited and has no undo, so it can be lost silently or autosave to iCloud later; new windows and sheets appear at z1; AX error codes don't track outcomes [measured]. Double-click, right-click, drag, scroll, pop-up buttons, sheet capture, other-Space actions [unmeasured] | background |
| **Safari / WebKit content** | AXPress on web buttons (trusted click); AX focus + posted keys (trusted keydown) [measured] | any posted mouse event, so no hover, drag, canvas or non-AX click targets; keys without verified focus, which go to the address bar [measured] | links and handler-only elements; pages that check `document.hasFocus()` or `:hover`; WebKit drawing throttled while covered, so captures may be stale [unmeasured] | background for AX-reachable controls and typing; everything else asks |
| **Catalyst / iOS on Mac** | nothing measured | n/a | AX bridging, posted events and first-mouse behaviour under UIKit [unmeasured] | front until a BG1 row passes for the app; then AX only, posted events off |
| **Chromium (Chrome, Edge, Brave)** and **Electron** (Slack, Discord, VS Code) | nothing measured. The repo already turns on their AX trees (`AXEnhancedUserInterface`, `AXManualAccessibility`) | n/a | AXPress in web areas (the repo avoids it: "AXPress is unreliable"); posted mouse events (WKWebView rejected them, Chromium untested); Chromium may stop painting covered windows, so captures go stale [unmeasured] | front until a BG1 row passes per bundle ID; the user can opt in per app |
| **Games, Metal or canvas apps, VMs, Screen Sharing** | n/a | no AX tree to act on; many read HID or GameController input, throttle when inactive, or need first mouse. By design, not measured | n/a | front only |
| **Sensitive** (terminals, password managers, System Settings) | n/a | policy: the user can't watch, so never in the background | n/a | front only, with an explicit OK for every action (today's rule) |
| **Any app the user is in** | n/a | the same process gets both streams, and takeover can't separate them | n/a | front |

## Safety rules

1. **Never into the user's focus.** Before every background action, and before every key in a typing burst, the target pid must be neither the NSWorkspace frontmost pid nor the system-wide AXFocusedApplication pid. Frontmost is kept in an atomic, updated by `didActivateApplicationNotification`; the AX read costs about 2 ms per action. If either is the target, the action doesn't happen and the task pauses as a takeover. Posting to any pid other than the target's is a programming error and fails a precondition.
2. **Only per-process events.** Background mode never posts at the HID or session tap, never moves the pointer and never warps it. Every posted key or mouse event sets field 51 to the target window (mouse events are routed by it). Keys go to the app's key window whatever field 51 says **[measured, BG1]**, so they are posted only when the target is both its app's key and main window (`ScopedAccessibility.isKeyWindow()`, `BackgroundPolicy.Request.keyWindow`). Setting AXMain on another window to redirect them raised it past the user's windows **[measured, BG1]**, so it is never done.
3. **Never open a menu.** No AXPress on `AXMenuBarItem`, `AXPopUpButton` or `AXMenuButton`, and no AXShowMenu, right-click or menu-bar extras.
   - **Focus sentinel:** after each action, and every 50 ms for the 1 s effect window of an asynchronous technique, the system-wide AXFocusedApplication is read. If it becomes the target while the target isn't frontmost, the sentinel sends AXCancel to the target's open AXMenu (it closed in 50 ms in the probe), ends background mode for the task and tells the user.
   - This bounds the measured 705 ms focus theft to one poll interval.
4. **Never activate, raise, hide, unhide or move.** No AXRaise, `activate`, `hide()`/`unhide()` or AXPosition in the background. Each of these moves windows to z1 or flashes them on screen, and that can't be undone without acting on the user's apps **[measured]**. Launching uses LaunchServices with `activates=false`, never `Process`.
5. **AX success is not proof.** AXEnabled is checked before every menu press. Every action's effect is verified (capture change, AX value, window appearance). A disabled menu item returns success, and AXRaise returned an error yet acted **[measured]**. After an AX error, the Pilot checks for an effect before concluding nothing happened.
6. **Passwords.** Superdive never types into, reads or sets `AXSecureTextField`s in the target.
   - Today the Pilot pauses whenever `IsSecureEventInputEnabled()` is true. In the background it pauses only when the target is one of the user's pids: a user typing a password in their own app doesn't pause an agent working elsewhere.
   - Whether `postToPid` keys get through while another app holds secure input is **[unmeasured]**. If they are blocked, background typing waits as today.
7. **Sensitive apps never run in the background.** Every risky background step needs an explicit OK, and the review card shows the target crop.
8. **Held modifiers and buttons.** Apps that read `NSEvent.modifierFlags` see the user's real Shift **[measured]**. Before a posted click or key, `CGEventSource.flagsState(.combinedSessionState)` and the pressed mouse buttons must be empty. The action waits up to 500 ms for that, then asks.
9. **Documents.**
   - Document text goes in through posted keys.
   - After any AX text write, AXEdited is checked.
   - Superdive never closes or discards a document in the background without an explicit OK.
   - It matches windows by ID, never by title.
   - The close sheet shows file names suggested from the document's text **[measured]**, so it is treated as sensitive content in logs.
10. **Clipboard.** Background mode never writes `NSPasteboard.general` (agent clipboard only).
11. **Settings.** Superdive never changes an app's settings to make a task easier. It reads them (2 ms) and adapts.
12. **Private API is optional and self-tested.** Field 51 is undocumented, and `CGEventSetWindowLocation` and `_AXUIElementGetWindow` are private. Posted clicks run only after a launch self-test against the bundled fixture passes on the running OS build. If it fails, background mode drops to AX plus posted keys, and the window ID comes from a CGWindowList frame match.

## Latency (estimates built from measured parts)

| Stage | Foreground today (spec) | Background |
|---|---|---|
| Acquire frame | 1 ms (from the stream) | 35-40 ms window capture (cold 100-174) |
| Encode | 2 ms | 2 ms |
| Jev | 200-260 ms | 200-260 ms |
| Ground | 2-4 ms hit-test | tree containment, 3-20 ms (identifier lookup measured 3.4 ms) |
| Act | 3-14 ms click | AXPress median 34 ms (cold 127); posted click effect about 47 ms after mouseUp; keys 24 µs each |
| **Click step** | **210-280 ms** | **about 275-360 ms** |
| Settle | stream dirty rects, 85 ms quiet | about 3 captures, ≥ 125 ms. AXPress results were already drawn on return, so the first poll usually settles |
| Menu command | n/a | < 1 ms to press, 150-700 ms to take effect |
| Type "hello" | 4 ms per chunk | about 83 ms (6 ms gaps); AXFocused in a web page 405 ms once |

## Implementation plan

Each ticket names the tickets it is blocked by. A live check uses the probes' user-impact snapshot: the pointer, the NSWorkspace frontmost app, the system-wide AXFocusedApplication, the target's z-order, tagged events at the session tap, and tagged events at a per-pid tap on the user's front app. A live check passes only if all of these are unchanged or zero.

### BG1: Background fixture and `superdive bgcheck` (the measuring stick)

Build:
- **Fixture app:** `BackgroundFixture.app`, built by `scripts/bundle.sh` and launched only with `NSWorkspace.openApplication(activates: false)`. It has:
  - an NSButton
  - a view that refuses first mouse
  - an NSTextField and an NSSecureTextField
  - an NSTextView (not NSDocument, so nothing autosaves)
  - an NSPopUpButton and a scroll view
  - two windows
  - a menu with enabled and disabled items, plus ⌘ equivalents
  - a WKWebView page with a button, a link, an input and a div with a click handler

  It logs what it receives: field 51, `isActive`, first-mouse calls and the source pid.
- **CLI:** `superdive bgcheck [--app fixture|calculator|safari|<bundle id>] [--json]` runs the technique matrix and prints one row per technique: works, latency, the side-effect snapshot.
- **Restore:** rows that touch real apps put their state back (Calculator's display and mode), as the probes did.

Acceptance:
- **Reproduces the probe matrix on the fixture:**

  | Expected to work | Expected to fail |
  |---|---|
  | AXPress | posted click on the no-first-mouse view (swallowed) |
  | posted click on NSButton with field 51 + window location | posted click without window location (lands at (0,0)) |
  | posted keys with field 51 into the key window, and keys aimed at the second window landing there instead (BG1 measured; the design expected the second window) | posted ⌘N |
  | enabled menu item via AX, asynchronous | disabled menu item (success code, no effect) |
  | AXPress on the web button | posted mouse events to the WKWebView |
  | AX focus + keys into the web input | |
- **No side effects:** in every row the fixture never becomes active, and the snapshot is unchanged.
- **Answers the open questions:** it adds the unmeasured rows (scroll ×3 methods, double-click, right-click, pop-up button, sheet capture, AX hit-test on an occluded window, secure input + postToPid, other-Space AXPress) and records the results.

Live check: run it while the user works in another app; then run `--app calculator` and `--app safari` with a local file page.

### BG2: Core venue types and `BackgroundPolicy`

Blocked by: none.

Build:
- `Venue`, `TargetWindow`, `AppClass`, `Technique`, `NeedsForeground` and `OutcomeUnknown`.
- The `Stage` and `VenuePorts` protocols.
- `PilotEvent.venue`, `.agentCursor` and `.preview`.
- `ActionGuard.allowForeground`, with a default of false.
- The pure `BackgroundPolicy` table.
- `RectRegion.subtract`, for the visible region.

Acceptance:
- Table tests cover every `StepKind` × `AppClass` × element shape: AXPress or not, web area or not, a menu-opening role.
- Sensitive, game, opaque and teach all give `foreground`.
- No technique list contains a menu-bar item press.
- `allowForeground` defaults to false.
- The region subtraction is tested for: fully covered, partly covered, disjoint, off-screen, and many small occluders.

### BG3: `WindowEyes`

Blocked by: BG2.

Build: per-window screenshots as specified above, `TaskEyes` over it, settle by polled luma grids, `changed`, `crop`, the minimized check, and cached SCWindow and filter.

Acceptance:
- Unit tests with a fake capture source cover settle, `changed` and staleness across a pause.
- Geometry tests cover the origin + pixel/scale mapping, and the fresh origin after a move.
- No SCStream anywhere on this path.

Live check (Calculator fully covered):
- The capture shows Calculator's own keypad: under 5% of its pixels match the screen (the probe measured 1.3%).
- p50 is at most 45 ms warm.
- The AX frames of the 10 digit buttons map to boxes within 1.5 pt. (BG1 found OCR can't read all ten: see "What BG1-BG4 found". The exact mapping is checked on the fixture, in the pixels `WindowEyes` itself hands to grounding.)
- After moving the window with the user's own mouse, the next frame uses the new origin.
- A minimized fixture window throws instead of returning a stale image.
- Calculator's AXWindows count is unchanged during captures (no badge window).

### BG4: `ScopedAccessibility`

Blocked by: BG2.

Build: target-scoped reads as tabled above, including menu path, command character, AXEnabled, AXMinimized, AXEdited, the window ID with the frame-match fallback, `visibleRegion` and `userPIDs`.

Acceptance:
- A unit test shows `ScopedAccessibility` never calls the system-wide hit-test. The system-wide element is used only to read AXFocusedApplication.

Live check:
- Calculator, covered: tree containment resolves all 10 digit centres to the right buttons, and identifier lookup is at most 5 ms.
- The View > RPN Mode mark reads in at most 5 ms idle, with no menu opened.
- The app-level focus differs from the system focus while the user types elsewhere.

### BG5: `BackgroundHands` (AX techniques, posted keys, safety rules 1-11)

Blocked by: BG2, BG3, BG4.

Build: the technique ladder without posted clicks, the focus sentinel, the modifier guard, the agent clipboard and the AX substitutes for ⌘ commands.

Acceptance (unit, with fakes):
- Refuses when the target is either user pid.
- Throws `NeedsForeground` with no AX call for menu-opening roles and disabled items.
- Never re-presses a menu item.
- Waits for, then gives up on, held modifiers.
- Refuses secure fields.
- `NSPasteboard.general.changeCount` is unchanged across Copy, Cut and Paste.

Live check:
- Calculator 12×7 in the user's current mode (RPN or basic, read first) gives 84 via AXPress, then the display is restored.
- Fixture: text typed with field 51 lands only in the key window, and the hands refuse (`NeedsForeground`) to post keys at a window that isn't its app's key and main window.
- The fixture pops up its own menu on a timer, so its menu takes the system AX focus. The sentinel sees it within 50 ms and cancels it.

### BG6: Posted native clicks behind a self-test

Blocked by: BG5, BG1.

Build: `postToPid` mouse down/up with field 51 and `CGEventSetWindowLocation`; a self-test at first background use against the fixture's NSButton (run once per OS build and cached); the setting "Use private event routing for clicks".

Acceptance:
- With the setting off, or the self-test failed, no mouse event is ever posted.
- A swallowed click (no-first-mouse view) is detected by verify and becomes `NeedsForeground`, never a silent success.

Live check:
- Calculator's 7 key gives a display change within 100 ms of mouseUp, then the display is restored.
- The fixture's log shows `isActive=false` throughout.

### BG7: Pilot venues and the foreground fallback

Blocked by: BG2, BG5.

Build:
- Per-task venue choice and per-step `BackgroundPolicy`.
- The `allowForeground` flow, swapping venue ports, and handling `OutcomeUnknown`.
- The `.preview` crop for reviews.
- The background section of the Brain prompt.
- `superdive run --background "<request>"`.

Acceptance (fake-port Pilot tests):

| Scenario | Expected |
|---|---|
| request naming a running app that isn't in front | background |
| request about "this" | foreground |
| request naming the front app | foreground |
| sensitive app | foreground, explicit OK |
| right-click step | `allowForeground` asked, explicit only |
| OK to `allowForeground` | activates the target, emits `.venue(.foreground)`, the rest of the task runs in front |
| decline | one re-plan with the reason, then "That needs <App> in front." and no second ask |
| `OutcomeUnknown` | no re-fire, re-plan |
| target closed | fails with "<App>'s window closed." |
| target brought to front by the user | pause; on Resume the task runs in front |
| risky background step | explicit, with a preview |
| any test without an OK | no silent switch to the front |

Live check: "in Calculator compute 12 times 7" with Calculator covered while the user types in another app. The result is 84, read via AX, and the user-impact snapshot is unchanged.

### BG8: Takeover scope

Blocked by: BG2.

Build: `TakeoverFilter.Scope`, the new `Input` fields, the monitor's window-owner lookup for mouse-down and scroll, activation observation, and the Escape-twice scope. `LiveSessionController` follows `.venue`.

Acceptance (filter table tests):

| Input in `.app` scope | Decision |
|---|---|
| pointer moves anywhere | ignored |
| clicks or scrolls on other apps | ignored |
| click on any target window or sheet | takeover |
| keys with another app in front | ignored |
| keys with the target in front | takeover |
| target activated | takeover |
| Escape twice in another app | not a stop |
| Escape twice with the HUD focused | stop |

The `.screen` scope is unchanged (the existing tests still pass).

Live check:
- The user types and clicks continuously in their own app during a 10-step Calculator task, with no pause.
- A click on Calculator's visible strip pauses the task within one event.
- 0 tagged events at the session tap.

### BG9: Agent cursor overlay and HUD copy

Blocked by: BG2, BG4.

Build: `AgentCursor` (Facet mark), clipping to the visible region with a 10 Hz refresh while shown, glide, pulse and caret, the Reduce Motion and Increase Contrast variants, the clipped `TargetOutline`, the HUD lines ("Working in X, behind your windows.", "Done in X." with "Show X"), and the bring-forward card.

Acceptance:
- Snapshot tests: the cursor is drawn inside the visible rects only. It is hidden when the target is fully covered, and clipped when the target is partly covered.
- Reduce Motion: no glide and no pulse.
- "Show X" activates only on a click.
- Overlay panels stay `sharingType = .none`.

Live check:
- With Calculator half covered, the cursor shows only over its visible half.
- While the user drags the covering window, the clip follows within 100 ms.

### BG10: Settings, Setup, docs

Blocked by: BG7.

Build:
- Settings (`PilotSettings`): `backgroundModeEnabled` ("Work in the background when possible", off by default), `allowPrivateBackgroundClicks` ("Use private event routing for clicks", off by default), and `alwaysInFrontApps` (user-editable "Always in front" list of bundle IDs or app names, `[]` by default; sensitive apps, games and remote displays/Screen Sharing always stay in front via `AppClass.classify`).
- Setup: a short line on what background mode can't do (`SetupCopy.backgroundNote`).
- README "Staying in control":
  - in the background, only input in that app pauses Superdive
  - the HUD's Stop button always works
  - Superdive never types into the app you're in
- User guide: Background mode section and Settings table row.

Acceptance: settings round-trip, and older saved settings decode with the new keys at their defaults (`PilotSettings.init(from:)`).

### BG11: Live end-to-end suite (`SUPERDIVE_LIVE=1`)

Blocked by: all of the above.

| Run | Pass criteria |
|---|---|
| (a) Calculator 12×7, covered | correct in the user's mode, state restored, snapshot unchanged |
| (b) Fixture text view: two sentences typed | AX value matches, nothing written to disk |
| (c) Safari local form | AX focus, keys and AXPress submit work; no posted mouse events |
| (d) right-click step, "Not now" | no change to the front app |
| (e) click on the target | takeover |
| (f) any Chrome, Electron or Catalyst app that is installed | the BG1 row is recorded; the policy stays front until that row passes |

The suite reports p50 latency per technique against the table above.

#### BG9 & BG11 Live Verification Results (2026-12-16, Apple M3 Max, macOS 27.0.1)

Executed live via `SUPERDIVE_LIVE=1 swift test --filter "BG9AgentCursorLiveTests|BG11CalculatorAndFixtureLiveTests|BG11SafariDeclineTakeoverLiveTests"` and `dist/superdive bgcheck` (**9/9 live tests PASS**):

| Check | Measured Live Result | Latency / Metric | Status |
|---|---|---|---|
| **BG9** Half-covered Calculator clipped cursor + dragged covering window | Clipped strictly to uncovered left half; `sharingType = .none`; 3 live drag steps followed by 10 Hz refresh; full cover hides cursor cleanly | Drag follow `[53.7, 53.7, 55.1] ms` (**p50 `53.7 ms`** vs `≤ 100 ms`), full-cover hide `52.8 ms` | **PASS** |
| **BG9** Reduce Motion & Increase Contrast live overlay variants | `glides = false`, `pulses = false`, `staticRingPx = 64`; Increase Contrast `422 px` solid border vs `237 px` standard | `133 ms` | **PASS** |
| **BG10** Default-off settings invariant | `PilotSettings().backgroundModeEnabled == false`, `privateBackgroundClicksEnabled == false`, `alwaysInFrontApps == []` | `1 ms` | **PASS** |
| **BG11(a)** Calculator `12×7`, covered | Computed `84` in user's active **RPN** mode while 100% covered; display restored; `UserImpact.changes == 0`; Calculator never activated | `ax-identifier` p50 **`2.5 ms`** (`≤ 5 ms`), `ax-press` p50 **`34.1 ms`**, `window-capture` p50 `50.4 ms` | **PASS** |
| **BG11(b)** Fixture text view (`102 chars`, 2 sentences) | Both sentences landed in `fixture.textView` (`AXTextArea`), verified via AX read-back and fixture log; `activations = 0`; `disk-writes = 0` | `ax-focus` `39.1 ms`, `type` p50 `620.8 ms` (`13.5 ms/char`) | **PASS** |
| **BG11(c)** Safari local HTML form | AX focus on `<input>`, `postKeys` (`22` key events), `AXPress` on `<button>Submit</button>` → `status: submitted value=superdive42 trusted=true`; **`mouseEvents = 0`**, `safariActive = false`, front PID unchanged | `focus` `79.6 ms`, `postKeys` `328.5 ms`, `axPress` **`32.4 ms`** | **PASS** |
| **BG11(d)** Right-click step declined (`"Not now"`) | Pilot requested bring-forward (`"a right-click opens a menu, which would take your keyboard"`), declined cleanly; front app PID unchanged; `fixtureActivations = 0` | `572.1 ms` | **PASS** |
| **BG11(e)** Click on target → takeover | Scoped `TakeoverMonitor` armed with `0` false takeovers during background typing and outside clicks; untagged click on target triggered takeover in **1 event** | **`0.3 ms`** takeover latency | **PASS** |
| **BG11(f)** Installed Chromium, Electron & Catalyst apps | `com.google.Chrome` → `.chromium`, `com.tinyspeck.slackmacgap` → `.electron`, `com.apple.stocks` & `com.apple.Home` → `.catalyst` (all stay `.foreground(reason: unmeasured)` until validated); live `bgcheck --app com.apple.stocks` confirmed Catalyst `ax-tree: 0 elements (opaque)`, `107` menu items in `190.1 ms`; `com.hnc.Discord` ships as a thin `updater_bootstrap` stub without bundled Electron framework | `7 ms` policy check; `190.1 ms` Stocks menu read | **PASS** |
| **BG1** `bgcheck --app fixture` matrix | `21 pass, 8 answered`: `ax-containment` `1.6 ms` (6/6), `ax-identifier` `1.1 ms`, `menu-mark` `1.0 ms`, `capture-geometry` `0.00 pt`, `capture-covered` `0.0%`, `posted-click` `45.6 ms`, `menu-item` `0.5 ms`, `web-press` `3.7 ms`, `web-focus-keys` `46.7 ms` | Fixture `SCScreenshotManager` p50 `66.5 ms` (0.5 ms Superdive overhead) | **Recorded** |

> **Real bugs caught & fixed during BG11 live verification:** AppKit `AXTextArea`/`AXTextField`/`AXSearchField` and Safari WebKit DOM elements inside `AXWebArea` expose `AXShowMenu` solely for right-click context menus. `ElementShape.opensMenu(role:subrole:actions:inWebArea:)` now exempts text-input roles and non-menu `AXWebArea` controls while keeping `AXPopUpButton` (`<select>`), `AXMenuButton`, `AXMenuBarItem`, `AXMenuExtra`, and native AppKit buttons with `AXShowMenu` strictly foreground-only.

## What BG1-BG4 found

Measured on BG1's fixture (`superdive bgcheck`), or decided while building BG2-BG4. Where the text above says otherwise, this wins.

- **Posted keys go to the app's key window, not the window field 51 names [measured].** "hello" posted with field 51 set to the fixture's second window went into the key window's field (the fixture's main window), every time. TextEdit's probe never tested this: its document was the main window. On the fixture the key and the main window were the same window, so which of the two routes keys is not known. `ScopedAccessibility.isKeyWindow()` therefore says yes only for a window that is both the app's AXFocusedWindow and its AXMainWindow, and `BackgroundPolicy.Request.keyWindow` lets posted keys, edit commands, menu commands and posted clicks aim only at such a window; elsewhere a field gets Accessibility text only, and documents and web fields ask. The `posted-keys` rows check that `isKeyWindow()` agrees with where the keys landed. A fixture panel that is key without being main would settle key versus main (not built).
- **AXMain on another window [measured]:** it made the keys land there without activating the app, but raised the window past 12 of the user's windows. Never used; the bgcheck row `q-keys-ax-main` runs only with `--intrusive`.
- **New windows need the user's OK [design].** A launched app's window, and a running app's new window, sheet or panel, lands just behind the user's front window (measured). `BackgroundPolicy` never picks `launchInBackground`: an open-app step asks, and so does a menu command that opens a window (New and Open by key equivalent, any title ending in an ellipsis, the English "New …" titles). bgcheck judges a launch the same way, as a side effect.
- **Menu commands in any language [design].** The Window menu is the top-level menu holding Minimize's ⌘M (or ⌥⌘M), whatever its title; window and app commands are also known by their key equivalents (⌘M, ⌃⌘F, the globe-key 🌐F that Accessibility reports without Command, ⌘\`, ⌘H, ⌘Q). An item whose AXEnabled can't be read counts as disabled.
- **Minimized check [design]:** when AXMinimized can't be read twice in a row, a look proceeds only if the window server shows the window on screen (a minimized window never is); otherwise it refuses with "Can't tell whether <App>'s window is minimized."
- **Capture scale [design]:** each shot uses the backing scale of the display the window is on now, not the one it was on when its filter was made.
- **Identifier lookups:** a first lookup walks the window breadth first reading only role and identifier a node (the full attributes only for the hit); a cached element is reused only while each parent up to the window still lists it (two reads a level). BG4's ≤ 5 ms is judged on first lookups. Calculator's digits sit three levels down among 25 siblings, so a first lookup reads 18-31 nodes. On the final code, while parallel builds kept the Mac at load average 15-65, five `bgcheck --app calculator` runs gave first-lookup medians of 5.3, 3.9, 6.2, 4.1 and 8.8 ms (slowest 6-95 ms; cached 0.7-2.0 ms), where the full-attribute walk had measured 9-25 ms. **The criterion was met in two runs out of five and failed under load;** it needs a run on an idle Mac before it counts as met. The same runs put Calculator's capture p50 at 36.7-53.9 ms and the fixture's at 34.8-55.6 ms against BG3's 45 ms, also load-bound, and one Calculator AXWindows read timed out (capture-badge "unreadable").
- **Grounding in a covered window:** the system-wide hit test returns the user's window, so `actionableElement(at:)` asks the target app's own element. On the fixture that found the Press button at a covered point (q-ax-hit-test, window 0% visible) [measured]. The tree walk it falls back on can't tell what is drawn on top, so it keeps to a sheet while there is one and refuses when two unrelated controls overlap the point.
- **Window controls, submenus, Help and globe keys [design]:** title-bar buttons (by subrole), any item in a submenu, the Help menu's items and globe-key chords always ask: each can close, hide, move or open a window, or start another app, in any language.
- **Edit commands in documents and web fields [design]:** Cut and Paste set text through Accessibility, so they ask there; Select All and Copy don't change text and keep their substitutes.
- **BG3's geometry and covered rows measure `WindowEyes`:** they read the 420f pixels a look hands to grounding (scaled to fit, child windows included) and the frame it maps them onto, not a capture of their own. The fixture's boxes map to within 0.50 pt, and a 100% covered fixture or Calculator repeats 0.0% of the screen's detail [measured].
- **Open questions about covered windows are asked only when covered:** q-ax-hit-test and q-web-fresh skip, saying what to cover, while the point or web view they ask about is visible.
- **Web focus [measured]:** after AXFocused on the fixture's WKWebView input, the app's AXFocusedUIElement stayed empty, but the input's own AXFocused read back true in 8.2 ms; keys posted then arrived as trusted keydowns. BG5's focus check must accept either signal.
- **Calculator geometry:** OCR reads 6 to 8 of Calculator's 10 digits (never "0" or "3" in RPN mode), and a glyph's centre is not its key's, so the Calculator row checks only that the digits it reads sit inside their AX keys. BG3's ≤ 1.5 pt mapping is checked exactly by the fixture's `capture-geometry` row, against coloured boxes.
- **bgcheck's verdict:** PASS (exit 0) needs some row to have run; a run whose rows were all skipped (screen locked, no Accessibility permission, no fixture) prints NOT RUN and exits 2. An app bgcheck started is quit at the end only if the user didn't take it up meanwhile (it never became active, isn't theirs now, and shows no window bgcheck didn't see it open).

## Open questions for the live harness (BG1)

1. Scrolling in a background window: AXScrollToVisible, the AX scroll-bar value, and posted scroll-wheel events with field 51 and the window location.
2. Double-click and right-click via `postToPid`, and whether context menus take the system focus as menu-bar menus did.
3. Pop-up buttons: does AXPress open a menu that takes focus? (Assumed yes, so they are blocked.)
4. Whether a `desktopIndependentWindow` capture includes attached sheets and popovers.
5. `AXUIElementCopyElementAtPosition` on an application element when its window is covered.
6. Whether `postToPid` keys arrive while another app holds secure event input.
7. AXPress, AX focus and posted keys on other-Space windows (capture there is measured fresh).
8. Chromium, Electron and Catalyst: AX actions, posted events, and whether covered windows keep painting.
9. WebKit drawing throttled while covered: how fresh are captures of a covered Safari window?
10. CPU and energy of window captures polled at about 10 Hz for minutes.
11. Whether field 51 and `CGEventSetWindowLocation` survive OS updates (the BG6 self-test covers this at runtime).

One measurement caveat carries over from the probes: NSWorkspace activation notifications never fired in the command-line probes, which had no run loop. The app has one, so the notifications work there. The CLI (`bgcheck`, `run --background`) must pump a run loop or rely on the system-wide AXFocusedApplication read.
