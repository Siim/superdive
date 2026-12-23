import AppKit
import SuperdiveCore
import SuperdiveMac

extension AppModel {
    /// Schedules and watches over the real Mac: what `LaterCenter` asks for, from the session, the HUD and macOS. Started by
    /// the one copy of Superdive that has the place (`SoleCopy`).
    func makeLater() -> LaterCenter? {
        guard let live = session as? LiveSessionController else { return nil }
        let hud = hud, settings = settings
        let alarm = WallClockAlarm(), notifier = LaterNotifier(), picker = WatchWindowPicker()
        let display = LaterActivity(keepsDisplayOn: true, reason: "A scheduled task runs")
        let watching = LaterActivity(keepsDisplayOn: false, reason: "Watching a window the user asked about")

        var ports = LaterPorts(
            eyes: { WindowWatchEyes(target: $0, settings: settings.service, sensitiveApps: { await settings.pilot.sensitiveApps }) },
            ask: WatchLoop.asking { [weak live] in await live?.watchReflexes() },
            downloads: DownloadsFolder())
        ports.hold = { [weak live] in
            guard let live else { return .locked }
            if Presence.isLocked { return .locked }
            if live.hasTask || hud.isTaskActive { return .task }
            if live.isDictating || live.isFinishingDictation || live.checkingSentences || live.isSpeakingReply
                || !live.partialTranscript.isEmpty || (live.micLive && !live.micStaysOpen) { return .talking }
            return hud.isComposing || Presence.secondsSinceKey < Presence.typingPause ? .typing : nil
        }
        ports.giveWay = { hud.giveWay() }
        ports.isAway = { Presence.isLocked || Presence.secondsSinceInput >= Presence.awayAfter }
        ports.isLocked = { Presence.isLocked }
        ports.submit = { [weak live] in live?.submit($0, origin: .later) }
        ports.hasTask = { [weak live] in live?.hasTask ?? false }
        ports.stopTask = { [weak live] in live?.stop() }
        ports.lastTask = { [weak live] in await live?.lastTask() }
        ports.tasksStarted = { [weak live] in live?.tasksStarted ?? 0 }
        ports.tell = { [weak live] in live?.tell($0) }
        ports.say = { [weak live] in live?.sayAside($0) }
        ports.sayEnd = { [weak live] in live?.sayEnd($0) }
        ports.post = { title, text, app in
            await notifier.post(title: title, text: text, app: app, showTitle: app.map { HUDCopy.showApp($0.name) } ?? "")
        }
        ports.askForNotifications = { notifier.askOnce() }
        ports.ring = { alarm.set($0) }
        ports.frontApp = { [weak live] in live?.frontAppInfo }
        ports.sensitiveApps = { settings.pilot.sensitiveApps }
        ports.pickWindow = { await picker.pick(for: $0, front: $1, sensitiveApps: $2) }
        ports.isWindowThere = { WatchWindowPicker.isThere(windowID: $0, pid: $1) }
        ports.canSee = { [weak live] in live?.canSee ?? false }
        ports.login = { LoginItem.state }
        ports.setLogin = { isOn in
            let state = LoginItem.set(isOn)
            if state == .needsApproval { LoginItem.openSystemSettings() }
            return state
        }
        ports.keepDisplayOn = { display.set($0) }
        ports.stayAwake = { watching.set($0) }

        let later = LaterCenter(ports: ports)
        alarm.onRing = { [weak later] in later?.tick() }
        alarm.start()
        notifier.onShow = { pid in
            guard let app = NSRunningApplication(processIdentifier: pid) else { return }
            NSApp.yieldActivation(to: app)
            app.activate()
        }
        notifier.start()
        live.later = later
        hud.later = later
        return later
    }
}
