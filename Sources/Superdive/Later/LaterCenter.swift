import Foundation
import Observation
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import struct SuperdiveCore.AppInfo
import struct SuperdiveCore.DownloadsLoop
import protocol SuperdiveCore.DownloadsListing
import struct SuperdiveCore.DownloadsTally
import struct SuperdiveCore.LaterBook
import enum SuperdiveCore.LaterCommand
import struct SuperdiveCore.LaterCopy
import enum SuperdiveCore.LaterGrammar
import enum SuperdiveCore.LaterHold
import struct SuperdiveCore.LaterQueue
import struct SuperdiveCore.LaterRecord
import class SuperdiveCore.LaterStore
import enum SuperdiveCore.LaterWhen
import enum SuperdiveCore.Outcome
import enum SuperdiveCore.PilotEvent
import enum SuperdiveCore.Recurrence
import enum SuperdiveCore.RequestOrigin
import struct SuperdiveCore.Schedule
import enum SuperdiveCore.SpokenTime
import struct SuperdiveCore.TargetWindow
import struct SuperdiveCore.Watch
import enum SuperdiveCore.WatchEnd
import protocol SuperdiveCore.WatchEyes
import struct SuperdiveCore.WatchLoop
import enum SuperdiveCore.WatchNews
import struct SuperdiveCore.WatchQuestion
import enum SuperdiveCore.WatchRefusal
import struct SuperdiveCore.WatchRequest
import enum SuperdiveMac.LoginItem

/// Everything `LaterCenter` needs from the Mac and from the session.
@MainActor
struct LaterPorts {
    var now: @Sendable () -> Date = { .now }
    var calendar: () -> Calendar = { .current }
    var twelveHours = LaterCopy.macUsesTwelveHours
    /// What keeps something due from starting now.
    var hold: () -> LaterHold? = { nil }
    /// Nobody touched the Mac for a while, or it is locked: the HUD would say it to an empty chair.
    var isAway: () -> Bool = { false }
    var isLocked: @Sendable () -> Bool = { false }
    /// Runs a request as the session does any other, with `RequestOrigin.later`.
    var submit: (String) -> Void = { _ in }
    var hasTask: () -> Bool = { false }
    var tasksStarted: () -> Int = { 0 }
    /// Shows a line on the HUD for a few seconds.
    var tell: (String) -> Void = { _ in }
    /// Says it aloud when spoken replies are on.
    var say: (String) -> Void = { _ in }
    /// A macOS notification, with a button that shows the app. False when macOS doesn't take it.
    var post: (_ title: String, _ text: String, _ app: (name: String, pid: Int32)?) async -> Bool = { _, _, _ in false }
    var askForNotifications: () -> Void = {}
    /// Calls `LaterCenter.tick` at a time on the wall clock, and when the Mac wakes or its clock changes.
    var ring: (Date?) -> Void = { _ in }
    var frontApp: () -> AppInfo? = { nil }
    var sensitiveApps: () -> [String] = { [] }
    var pickWindow: (WatchRequest, AppInfo?, [String]) async -> Result<TargetWindow, WatchRefusal> = { _, _, _ in .failure(.noWindow(app: nil)) }
    var isWindowThere: (_ windowID: UInt32, _ pid: Int32) -> Bool = { _, _ in false }
    var canSee: () -> Bool = { false }
    var eyes: (TargetWindow) -> any WatchEyes
    var ask: WatchLoop.Ask
    var downloads: any DownloadsListing
    var login: () -> LoginItem.State = { .unavailable }
    var setLogin: (Bool) -> LoginItem.State = { _ in .unavailable }
    /// Keeps the display on while something started by itself runs.
    var keepDisplayOn: (Bool) -> Void = { _ in }
    /// Keeps App Nap away while something is watched.
    var stayAwake: (Bool) -> Void = { _ in }
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
}

/// The line about later on the HUD, with its buttons.
struct LaterBanner: Equatable {
    enum Kind: Equatable {
        case countdown
        /// The countdown stands still while the user types or talks.
        case waiting
        case offersLogin
    }

    var kind: Kind
    var text: String
}

/// Does what the user asked for later: starts schedules, runs watches, and says how each went. One thing at a time, after
/// a countdown on the HUD.
///
/// What is due is written down as dealt with before it starts (`LaterBook.handled`), so nothing runs twice, whatever
/// happens in between. Nothing ends in silence: each result is a notification, a line on the HUD or both, and stays in the
/// menu and Settings (`LaterBook.records`).
@MainActor
@Observable
final class LaterCenter {
    private(set) var book = LaterBook()
    private(set) var banner: LaterBanner?
    /// Moves every minute while something is watched, for "Watching Xcode, 12 min".
    private var minutes = 0
    private(set) var loginState: LoginItem.State

    @ObservationIgnored private var ports: LaterPorts
    @ObservationIgnored private let store: LaterStore
    @ObservationIgnored private var queue = LaterQueue()
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var isLoaded = false
    /// Written down, and about to be submitted.
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private var running: Running?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var minuteLoop: Task<Void, Never>?
    @ObservationIgnored private var watchRuns: [Watch.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var loginOffer: Task<Void, Never>?

    private struct Running {
        var title: String
        var estonian: Bool
        /// The session's count of tasks once this one started.
        var task: Int
        /// Looks at a session without a task, while no outcome came.
        var idleLooks = 0
    }

    /// The shortest interval: each one takes the HUD for ten seconds, and the Mac for as long as it runs.
    static let shortestInterval = 5
    static let loginOfferLasts: Duration = .seconds(45)

    init(ports: LaterPorts, store: LaterStore = LaterStore()) {
        self.ports = ports
        self.store = store
        loginState = ports.login()
    }

    // MARK: For the HUD, the menu and Settings

    /// A watch looks at a window now: the menu-bar dot is on.
    var looksAtScreen: Bool { book.watches.contains(where: \.looksAtScreen) }
    /// Superdive mustn't close for an update now.
    var isBusy: Bool { banner != nil || running != nil || isStarting }
    /// "Watching Final Cut Pro, 12 min"; nil when nothing is watched.
    var watchingLine: String? { book.watches.first.map { line(for: $0) + (book.watches.count > 1 ? " +\(book.watches.count - 1)" : "") } }

    func line(for watch: Watch) -> String {
        _ = minutes
        return copy(false).watching(watch, now: ports.now())
    }

    func line(for schedule: Schedule) -> String { LaterCopy.capitalized(copy(false).when(schedule.when, now: ports.now())) }

    /// What comes up next, for the menu: "Weekly report, Friday, 25 December at 16:00".
    var nextLine: String? {
        let now = ports.now(), calendar = ports.calendar()
        let next = book.schedules.compactMap { schedule in schedule.next(after: now, calendar: calendar).map { (schedule, $0) } }.min { $0.1 < $1.1 }
        return next.map { "\(LaterCopy.title($0.0.request)), \(copy(false).date($0.1, now: now))" }
    }

    func setOn(_ isOn: Bool, _ schedule: Schedule) {
        book.setOn(isOn, schedule.id, now: ports.now(), calendar: ports.calendar())
        changed()
    }

    func remove(_ schedule: Schedule) {
        book.remove(schedule.id)
        changed()
    }

    func stop(_ watch: Watch) {
        end(watch)
        changed()
    }

    func setWatchHours(_ hours: Int) {
        book.watchHours = hours
        changed()
    }

    func setLogin(_ isOn: Bool) {
        loginOffer?.cancel()
        loginOffer = nil
        loginState = ports.setLogin(isOn)
        refreshBanner()
    }

    func refreshLogin() { loginState = ports.login() }

    // MARK: Launch

    func start() {
        guard loading == nil else { return }
        loading = Task { [weak self] in
            guard let self else { return }
            let read = await store.load()
            book = read.book
            isLoaded = true
            if read.lost {
                await announce("Superdive", "Your schedules couldn't be read. They are in later-unreadable.json; set them again.", estonian: false)
            }
            if let started = book.started {
                // Superdive quit, or the Mac went down, in the middle of it.
                book.started = nil
                await announce(started.title, copy(started.estonian).interrupted, estonian: started.estonian)
            }
            for watch in book.watches {
                if case .window(_, _, let pid, let windowID) = watch.place, !ports.isWindowThere(windowID, pid) {
                    book.remove(watch: watch.id)
                    await announce(title(of: watch), copy(watch.estonian).watchLost(watch), estonian: watch.estonian)
                } else {
                    run(watch, resumed: true)
                }
            }
            changed()
        }
    }

    func shutdown() {
        loop?.cancel()
        minuteLoop?.cancel()
        loginOffer?.cancel()
        for run in watchRuns.values { run.cancel() }
    }

    /// Returns once the file is read.
    func untilLoaded() async { await loading?.value }

    // MARK: What the user says

    /// Takes a request that is about later: what to do with it, which gives the reply (empty: nothing to say). Nil for any
    /// other request.
    func take(_ text: String, origin: RequestOrigin, taskRunning: Bool) -> (() async -> String)? {
        // Its own requests run now; a schedule never makes another.
        guard origin != .later else { return nil }
        if let banner, banner.kind != .offersLogin, let answer = Self.answer(text) {
            return { [weak self] in
                if answer { self?.startNow() } else { self?.skip() }
                return ""
            }
        }
        guard let command = LaterGrammar.parse(text, book: book, taskRunning: taskRunning, now: ports.now(), calendar: ports.calendar()) else { return nil }
        // Its words would come back later as the user's own.
        guard origin != .agent else {
            let refusal = copy(false).notYours
            return { refusal }
        }
        return { [weak self] in
            await self?.loading?.value
            return await self?.reply(to: command) ?? ""
        }
    }

    /// Said while the countdown shows: true to start now, false to skip.
    static func answer(_ text: String) -> Bool? {
        let said = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        if ["skip", "skip it", "skip that", "not now", "no", "jäta vahele", "jäta see vahele", "mitte praegu", "ei"].contains(said) { return false }
        if ["start now", "start it now", "do it now", "start", "go", "alusta", "alusta kohe", "tee kohe"].contains(said) { return true }
        return nil
    }

    private func reply(to command: LaterCommand) async -> String {
        let now = ports.now(), calendar = ports.calendar()
        switch command {
        case .schedule(let request, let when, let estonian):
            let copy = copy(estonian)
            if case .every(.interval(let minutes)) = when, minutes < Self.shortestInterval { return copy.tooOften }
            let schedule = Schedule(request: request, when: LaterWhen(when, calendar: calendar), estonian: estonian, createdAt: now)
            guard book.add(schedule) else { return copy.tooMany }
            guard await save() else {
                book.remove(schedule.id)
                return copy.notSaved
            }
            ports.askForNotifications()
            offerLogin()
            tick()
            return copy.added(schedule, now: now)
        case .watch(let request):
            return await startWatching(request)
        case .list(let estonian):
            return copy(estonian).overview(book, now: now)
        case .cancel(let schedules, let watches, let estonian):
            let titles = book.schedules.filter { schedules.contains($0.id) }.map { LaterCopy.title($0.request) }
                + book.watches.filter { watches.contains($0.id) }.map { copy(estonian).watching($0, now: now) }
            for id in schedules { book.remove(id) }
            for watch in book.watches where watches.contains(watch.id) { end(watch) }
            changed()
            return copy(estonian).cancelled(titles)
        case .whichOne(let ids, let estonian):
            return copy(estonian).whichOne(book.schedules.filter { ids.contains($0.id) }, now: now)
        case .turnAll(let isOn, let estonian):
            for schedule in book.schedules { book.setOn(isOn, schedule.id, now: now, calendar: calendar) }
            changed()
            return copy(estonian).turnedAll(on: isOn, count: book.schedules.count)
        case .stopWatching(let estonian):
            let count = book.watches.count
            for watch in book.watches { end(watch) }
            changed()
            return copy(estonian).stoppedWatching(count)
        }
    }

    private func copy(_ estonian: Bool) -> LaterCopy { LaterCopy(estonian: estonian, calendar: ports.calendar(), twelveHours: ports.twelveHours) }

    // MARK: Schedules

    /// Looks at what is due. Called at the next due time, when the Mac wakes or its clock changes, and a few times a second
    /// while something waits to start.
    func tick() {
        guard isLoaded, !isStarting else { return }
        let now = ports.now(), calendar = ports.calendar()
        if running != nil, !ports.hasTask() {
            // Its outcome comes just before or after the task goes; without one it is over all the same.
            running?.idleLooks += 1
            if let looks = running?.idleLooks, looks > 6 { return finished(nil) }
        }
        let due = book.due(now: now, calendar: calendar).map { LaterQueue.Item(id: $0.schedule.id, due: $0.at) }
        switch queue.tick(now: now, due: due, hold: running != nil ? .task : ports.hold()) {
        case .nothing:
            break
        case .start(let item):
            return start(item)
        case .skip(let item, let hold):
            if let schedule = book.schedules.first(where: { $0.id == item.id }) {
                book.handled(item.id, due: item.due, calendar: calendar)
                let next = schedule.when.repeats ? book.schedules.first { $0.id == item.id }?.next(after: now, calendar: calendar) : nil
                let text = copy(schedule.estonian).skippedLate(due: item.due, hold: hold, next: next, now: now)
                Task { await announce(LaterCopy.title(schedule.request), text, estonian: schedule.estonian) }
            }
            return changed()
        }
        refreshBanner()
        wait(forDue: !due.isEmpty)
    }

    /// Start now on the HUD, or "start now".
    func startNow() { if let item = queue.take() { start(item) } }

    /// Skip on the HUD, "skip", or Escape.
    func skip() {
        guard let item = queue.take(), let schedule = book.schedules.first(where: { $0.id == item.id }) else { return }
        let now = ports.now(), calendar = ports.calendar()
        book.handled(item.id, due: item.due, calendar: calendar)
        let next = book.schedules.first { $0.id == item.id }?.next(after: now, calendar: calendar)
        let text = copy(schedule.estonian).skippedByUser(next: next, now: now)
        book.record(LaterRecord(title: LaterCopy.title(schedule.request), text: text, at: now))
        ports.tell(text)
        changed()
    }

    /// One Escape while it counts down. While it waits for the user to stop typing, their Escape is for what they type in.
    var escapeSkips: Bool { banner?.kind == .countdown }

    private func start(_ item: LaterQueue.Item) {
        guard let schedule = book.schedules.first(where: { $0.id == item.id }) else { return changed() }
        let title = LaterCopy.title(schedule.request)
        isStarting = true
        book.handled(item.id, due: item.due, calendar: ports.calendar())
        book.started = LaterBook.Started(title: title, at: ports.now(), estonian: schedule.estonian)
        refreshBanner()
        Task {
            // On disk first: whatever happens from here on, this due time never comes up again.
            let isSaved = await save()
            isStarting = false
            guard isSaved else {
                book.started = nil
                await announce(title, copy(schedule.estonian).notSaved, estonian: schedule.estonian)
                return changed()
            }
            running = Running(title: title, estonian: schedule.estonian, task: ports.tasksStarted() + 1)
            ports.keepDisplayOn(true)
            ports.submit(copy(schedule.estonian).submitted(schedule))
            // Something the session does on the spot ("mute") starts no task.
            if ports.tasksStarted() < running?.task ?? 0, !ports.hasTask() { return finished(.done(nil)) }
            wait(forDue: true)
        }
    }

    /// The session's events, for the task a schedule started.
    func apply(_ event: PilotEvent) {
        guard let running else { return }
        switch event {
        case .outcome(let outcome):
            finished(outcome)
        case .confirm(let step) where ports.isAway():
            let text = copy(running.estonian).needsOK(step.summary)
            Task { _ = await ports.post(running.title, text, nil) }
        default:
            break
        }
    }

    private func finished(_ outcome: Outcome?) {
        guard let done = running else { return }
        running = nil
        ports.keepDisplayOn(false)
        book.started = nil
        let text = copy(done.estonian).ended(outcome)
        book.record(LaterRecord(title: done.title, text: text, at: ports.now()))
        // The HUD shows how it went to anyone who is there.
        if ports.isAway() { Task { _ = await ports.post(done.title, text, nil) } }
        changed()
    }

    // MARK: Watches

    private func startWatching(_ request: WatchRequest) async -> String {
        let copy = copy(request.estonian)
        guard book.watches.count < LaterBook.maxWatches else { return copy.refused(.tooMany) }
        let front = ports.frontApp()
        let now = ports.now()
        func make(_ place: Watch.Place) -> Watch {
            Watch(condition: request.condition, followUp: request.followUp, reminder: request.reminder, place: place, estonian: request.estonian, startedAt: now,
                  until: now + Double(book.watchHours) * 3600)
        }
        var place: Watch.Place?
        if request.isDownload {
            // A browser's downloads land in the folder; another app's ("the download in Xcode") show in its window.
            let files = try? await ports.downloads.files()
            let isBrowser = DownloadsTally.isUsed(by: front?.name)
            if files == nil, isBrowser { return copy.watchEnded(make(.downloads), .notAllowed, now: now) }
            if isBrowser || files.map({ DownloadsTally($0).isDownloading }) == true { place = .downloads }
        }
        if place == nil {
            guard ports.canSee() else { return copy.refused(.noVision) }
            switch await ports.pickWindow(request, front, ports.sensitiveApps()) {
            case .failure(let refusal): return copy.refused(refusal)
            case .success(let target):
                place = .window(app: target.app.name, bundleID: target.app.bundleID, pid: target.app.pid, windowID: target.windowID)
            }
        }
        guard let place else { return copy.refused(.noWindow(app: nil)) }
        let watch = make(place)
        guard book.add(watch) else { return copy.refused(.tooMany) }
        ports.askForNotifications()
        run(watch, resumed: false)
        changed()
        return copy.watchStarted(watch, hours: book.watchHours)
    }

    /// `resumed`: Superdive restarted meanwhile, so what is so now may have happened since.
    private func run(_ watch: Watch, resumed: Bool) {
        let ports = ports
        ports.stayAwake(true)
        watchRuns[watch.id] = Task { [weak self] in
            var result: (end: WatchEnd, file: String?)?
            switch watch.place {
            case .downloads:
                result = await DownloadsLoop(until: watch.until, folder: ports.downloads,
                                             waitsForAll: WatchRequest(condition: watch.condition).waitsForAllDownloads,
                                             now: ports.now, sleep: ports.sleep).run(resumed: resumed)
            case .window(let app, let bundleID, let pid, let windowID):
                let target = TargetWindow(app: AppInfo(name: app, bundleID: bundleID, pid: pid), windowID: windowID)
                let end = await WatchLoop(question: WatchQuestion(condition: watch.condition), until: watch.until, eyes: ports.eyes(target), ask: ports.ask,
                                          isLocked: ports.isLocked, now: ports.now, sleep: ports.sleep).run { [weak self] news in await self?.heard(news, about: watch) }
                result = end.map { ($0 == .happened(already: true) && resumed ? .happened(already: false) : $0, nil) }
            }
            guard let result, !Task.isCancelled else { return }
            await self?.ended(watch, result.end, file: result.file)
        }
        keepMinutes()
    }

    private func end(_ watch: Watch) {
        watchRuns.removeValue(forKey: watch.id)?.cancel()
        book.remove(watch: watch.id)
        if watchRuns.isEmpty { ports.stayAwake(false) }
        keepMinutes()
    }

    private func heard(_ news: WatchNews, about watch: Watch) async {
        guard book.watches.contains(where: { $0.id == watch.id }) else { return }
        await announce(title(of: watch), copy(watch.estonian).watchNews(watch, news), estonian: watch.estonian, app: app(of: watch))
    }

    private func ended(_ watch: Watch, _ end: WatchEnd, file: String?) async {
        guard book.watches.contains(where: { $0.id == watch.id }) else { return }
        self.end(watch)
        let now = ports.now()
        let text = copy(watch.estonian).watchEnded(watch, end, file: file, now: now)
        if case .happened = end, let followUp = watch.followUp {
            // It goes the way of everything else that is due: one at a time, with a countdown, asking before it sends.
            book.add(Schedule(request: followUp, context: copy(watch.estonian).context(for: watch), when: .moment(now), estonian: watch.estonian, createdAt: now))
        }
        changed()
        await announce(title(of: watch), text, estonian: watch.estonian, app: app(of: watch))
    }

    private func title(of watch: Watch) -> String {
        if case .window(let app, _, _, _) = watch.place { return app }
        return watch.estonian ? "Allalaadimised" : "Downloads"
    }

    private func app(of watch: Watch) -> (name: String, pid: Int32)? {
        if case .window(let app, _, let pid, _) = watch.place { return (app, pid) }
        return nil
    }

    // MARK: Telling

    /// Says something the user isn't looking at the HUD for: a notification, or a line on the HUD when macOS doesn't take
    /// one. Kept for the menu and Settings either way.
    private func announce(_ title: String, _ text: String, estonian: Bool, app: (name: String, pid: Int32)? = nil) async {
        book.record(LaterRecord(title: title, text: text, at: ports.now()))
        changed()
        if !(await ports.post(title, text, app)) { ports.tell(text) }
        ports.say(text)
    }

    private func offerLogin() {
        guard !book.offeredLogin else { return }
        book.offeredLogin = true
        loginState = ports.login()
        guard loginState == .off else { return }
        loginOffer = Task { [weak self, sleep = ports.sleep] in
            try? await sleep(Self.loginOfferLasts)
            guard !Task.isCancelled else { return }
            self?.dismissLoginOffer()
        }
    }

    func dismissLoginOffer() {
        loginOffer?.cancel()
        loginOffer = nil
        refreshBanner()
    }

    private func refreshBanner() {
        var next: LaterBanner?
        if let showing = queue.showing, !isStarting, let schedule = book.schedules.first(where: { $0.id == showing.item.id }) {
            let title = LaterCopy.title(schedule.request), copy = copy(schedule.estonian)
            switch showing.hold {
            case nil:
                next = LaterBanner(kind: .countdown, text: copy.countdown(title, seconds: max(1, Int(showing.left.rounded(.up)))))
            case .typing?, .talking?:
                // Not before the countdown was seen: a due time that comes while the user types stays out of their way.
                if showing.left < LaterQueue.countdown, let hold = showing.hold { next = LaterBanner(kind: .waiting, text: copy.waiting(title, for: hold)) }
            case .task?, .locked?:
                break
            }
        }
        if next == nil, loginOffer != nil, running == nil, !isStarting { next = LaterBanner(kind: .offersLogin, text: "Schedules run only while Superdive is open.") }
        if banner != next { banner = next }
    }

    // MARK: Time and saving

    /// Something in the book changed: it is saved, and what comes next is looked at again.
    private func changed() {
        Task { await save() }
        tick()
    }

    private func save() async -> Bool {
        revision += 1
        return await store.save(book, revision: revision)
    }

    /// Looks again soon while something waits to start or runs, and otherwise when the next thing is due.
    private func wait(forDue isDue: Bool) {
        let isWaiting = isDue || running != nil
        ports.ring(isWaiting ? nil : book.nextDue(now: ports.now(), calendar: ports.calendar()))
        if isWaiting, loop == nil {
            loop = Task { [weak self, sleep = ports.sleep] in
                while !Task.isCancelled {
                    let isCounting = self?.banner != nil
                    guard (try? await sleep(isCounting ? .milliseconds(250) : .seconds(1))) != nil, let self else { return }
                    self.tick()
                }
            }
        } else if !isWaiting {
            loop?.cancel()
            loop = nil
        }
    }

    private func keepMinutes() {
        guard !book.watches.isEmpty else {
            minuteLoop?.cancel()
            minuteLoop = nil
            return
        }
        guard minuteLoop == nil else { return }
        minuteLoop = Task { [weak self, sleep = ports.sleep] in
            while !Task.isCancelled {
                guard (try? await sleep(.seconds(60))) != nil, let self else { return }
                self.minutes += 1
            }
        }
    }
}
