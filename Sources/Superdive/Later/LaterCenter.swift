import Foundation
import Observation
// Selective: SuperdiveCore's `Observation` struct would shadow the module @Observable expands into.
import struct SuperdiveCore.AppInfo
import struct SuperdiveCore.DownloadsLoop
import protocol SuperdiveCore.DownloadsListing
import struct SuperdiveCore.DownloadsTally
import enum SuperdiveCore.LaterAnswer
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
    /// Closes the HUD's text field when it was left open and empty. Returns whether it did.
    var giveWay: () -> Bool = { false }
    /// Nobody touched the Mac for a while, or it is locked: the HUD would say it to an empty chair.
    var isAway: () -> Bool = { false }
    var isLocked: @Sendable () -> Bool = { false }
    /// Runs a request as the session does any other, with `RequestOrigin.later`.
    var submit: (String) -> Void = { _ in }
    var hasTask: () -> Bool = { false }
    /// Stop, as the HUD's button.
    var stopTask: () -> Void = {}
    var tasksStarted: () -> Int = { 0 }
    /// What "do this every morning at nine" is about. Nil when the session can't tell any more.
    var lastTask: () async -> LastTask? = { nil }
    /// Shows a line on the HUD for a few seconds.
    var tell: (String) -> Void = { _ in }
    /// Says it aloud when spoken replies are on. It may go to the voice service: no file names, no hidden app's name.
    var say: (String) -> Void = { _ in }
    /// The same for how a task ended, whose reply the session may just have said.
    var sayEnd: (String) -> Void = { _ in }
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
    /// Keeps the display on while something started by itself works.
    var keepDisplayOn: (Bool) -> Void = { _ in }
    /// Keeps App Nap away while something is watched.
    var stayAwake: (Bool) -> Void = { _ in }
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
}

/// The user's last task, for one that is to be done again later.
struct LastTask: Equatable {
    /// In the user's words, with their corrections.
    var request: String
    /// It carried on the one before, and may mean nothing without it.
    var isContinuation = false
    /// Seconds since it ended. Nil while it runs.
    var ago: TimeInterval?
    /// It was in a sensitive or hidden app, or read the calendar: nothing of it goes anywhere else.
    var staysInTask = false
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
/// happens in between. Nothing ends in silence: each result is a notification, a line on the HUD or both. That it was done,
/// or why it wasn't, stays in the menu and Settings (`LaterBook.records`).
@MainActor
@Observable
final class LaterCenter {
    private(set) var book = LaterBook()
    private(set) var banner: LaterBanner?
    /// Moves every minute while something is watched, for "Watching Xcode, 12 min".
    private var minutes = 0
    private(set) var loginState: LoginItem.State
    /// Another copy of Superdive is open and has the schedules and watches: this one runs, shows and saves none.
    private(set) var isElsewhere = false
    /// The schedules of an earlier start couldn't be read, and that file is still kept.
    private(set) var keepsUnreadable = false

    @ObservationIgnored private var ports: LaterPorts
    @ObservationIgnored private let store: LaterStore
    @ObservationIgnored private var queue = LaterQueue()
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var isLoaded = false
    /// Written down, and about to be submitted. Observed, as Escape still skips it.
    private var starting: Starting?
    @ObservationIgnored private var running: Running?
    /// The user asked to hear when the task that runs is done.
    @ObservationIgnored private var promised: Promised?
    /// The request scheduled last, which "do the same on Fridays" said next is about.
    @ObservationIgnored private var scheduled: (request: String, at: Date)?
    /// What was submitted last with its context in front ("The export has finished. Now send it to Anna"): that is over.
    @ObservationIgnored private var submittedInContext: String?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var minuteLoop: Task<Void, Never>?
    @ObservationIgnored private var watchRuns: [Watch.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var loginOffer: Task<Void, Never>?

    private struct Starting {
        /// As it was before its due time was dealt with.
        var schedule: Schedule
        var isSkipped = false
    }

    private struct Promised {
        var reminders: [String]
        var reminder: String? { reminders.isEmpty ? nil : reminders.joined(separator: ", ") }
        var estonian: Bool
        /// The session's count of tasks: a correction is still the same one.
        var task: Int
    }

    private struct Running {
        var schedule: Schedule
        var title: String
        var estonian: Bool
        /// The session's count of tasks once this one started.
        var task: Int
        /// Looks at a session without a task, while no outcome came.
        var idleLooks = 0
        /// The card it waits on.
        var card: Card?
    }

    /// A question to the user that a scheduled task can't go on without.
    private struct Card {
        /// What it is about, when it is a risky step's.
        var step: String?
        /// The user was away, and was told once.
        var isTold = false
    }

    /// The shortest interval: each one takes the HUD for ten seconds, and the Mac for as long as it runs.
    static let shortestInterval = 5
    static let loginOfferLasts: Duration = .seconds(45)
    /// How long "wait" and "not now" put off a one-time schedule.
    static let putOffFor: TimeInterval = 600
    /// How long after a task "do this every morning" still means it: as long as the next tasks hear of it.
    static let lastTaskCounts: TimeInterval = 600

    init(ports: LaterPorts, store: LaterStore = LaterStore()) {
        self.ports = ports
        self.store = store
        loginState = ports.login()
    }

    // MARK: For the HUD, the menu and Settings

    /// A watch looks at a window now: the menu-bar dot is on.
    var looksAtScreen: Bool { book.watches.contains(where: \.looksAtScreen) }
    /// Superdive mustn't close for an update now.
    var isBusy: Bool { banner != nil || running != nil || starting != nil }
    /// A schedule counts down, waits to, or is just being started: "stop" and "no" are for it, as no task runs yet.
    var isAboutToStart: Bool { starting != nil || banner.map { $0.kind != .offersLogin } ?? false }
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

    /// What is kept about how the last ones went goes, and the file with schedules that couldn't be read: "Clear results",
    /// "forget everything", and an app hidden from now on.
    func forgetResults() {
        forgetUnreadable()
        guard !book.records.isEmpty else { return }
        book.clearRecords()
        changed()
    }

    private func forgetUnreadable() {
        let loading = loading
        Task {
            // Said right after a launch, before the file was even tried.
            await loading?.value
            keepsUnreadable = !(await store.forgetUnreadable())
        }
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

    /// Instead of `start`, while another copy of Superdive has the place (`SoleCopy`).
    func standBy() { isElsewhere = true }

    func start() {
        guard loading == nil else { return }
        isElsewhere = false
        loading = Task { [weak self] in
            guard let self else { return }
            let read = await store.load()
            book = read.book
            isLoaded = true
            keepsUnreadable = await store.keepsUnreadable()
            if read.lost {
                await announce("Superdive", "Your schedules couldn't be read. They are in later-unreadable.json; set them again.", about: UUID())
            }
            if let started = book.started {
                // Superdive quit, or the Mac went down, in the middle of it.
                book.started = nil
                await announce(started.title, copy(started.estonian).interrupted, about: started.about)
            }
            for watch in book.watches {
                if case .window(_, _, let pid, let windowID) = watch.place, !ports.isWindowThere(windowID, pid) {
                    book.remove(watch: watch.id)
                    await announce(title(of: watch), copy(watch.estonian).watchLost(watch), about: watch.id)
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

    /// Saves the schedules as they are now, for the end of the app: `save` needs the main actor, where nothing runs any
    /// more. Nil when there is nothing of this copy's to save.
    func lastSave() -> (@Sendable () async -> Void)? {
        guard isLoaded, !isElsewhere else { return nil }
        revision += 1
        return { [store, book, revision] in _ = await store.save(book, revision: revision) }
    }

    /// Returns once the file is read.
    func untilLoaded() async { await loading?.value }

    // MARK: What the user says

    /// Takes a request that is about later: what to do with it, which gives the reply (empty: nothing to say). Nil for any
    /// other request.
    func take(_ text: String, origin: RequestOrigin, taskRunning: Bool) -> (() async -> String)? {
        // Its own requests run now; a schedule never makes another.
        guard !origin.isLater else { return nil }
        if isAboutToStart, let answer = answer(in: text) {
            // Now, not when the reply is asked for: the countdown could run out in between.
            let said = act(on: answer)
            return { [ports] in
                if let said { ports.say(said) }
                return ""
            }
        }
        // "Stop the weekly report", which is being done: this one, and not those to come. "Don't send it to Anna" corrects it.
        if let running, taskRunning, LaterAnswer.stops(text, running.schedule, calendar: ports.calendar()) {
            // Now: a task that was paused for these words goes on once they are taken.
            ports.stopTask()
            return { "" }
        }
        var command = LaterGrammar.parse(text, book: book, taskRunning: taskRunning, now: ports.now(), calendar: ports.calendar())
        // "Cancel the report", with several that have one: the one on the HUD.
        if isAboutToStart, let shown, named(text, shown) == .delete { command = .cancel(schedules: [shown.id], watches: [], estonian: shown.estonian) }
        guard let command else { return nil }
        // Its words would come back later as the user's own.
        guard origin != .agent else {
            let refusal = copy(false).notYours
            return { refusal }
        }
        if case .tellOfTask(let reminder, let estonian) = command {
            // Now, as the task may end before the reply is asked for. What was to be told then already still is.
            let task = ports.tasksStarted()
            var reminders = promised?.task == task ? promised?.reminders ?? [] : []
            if let reminder, !reminders.contains(reminder) { reminders.append(reminder) }
            let asked = Promised(reminders: reminders, estonian: estonian, task: task)
            promised = asked
            ports.askForNotifications()
            let reply = copy(estonian).willTell(reminder: asked.reminder)
            return { reply }
        }
        guard !isElsewhere else {
            let refusal = copy(command.isEstonian).elsewhere
            return { refusal }
        }
        return { [weak self] in
            await self?.loading?.value
            return await self?.reply(to: command) ?? ""
        }
    }

    /// The schedule that counts down, or is just being started.
    private var shown: Schedule? {
        if let starting { return starting.schedule }
        return queue.showing.flatMap { showing in book.schedules.first { $0.id == showing.item.id } }
    }

    /// What the user answers to the countdown, also when they call the schedule by its name.
    func answer(in text: String) -> LaterAnswer? {
        if let answer = LaterAnswer(text, now: ports.now(), calendar: ports.calendar()) { return answer }
        if let shown, case .answer(let answer)? = named(text, shown) { return answer }
        return nil
    }

    private func named(_ text: String, _ schedule: Schedule) -> LaterAnswer.Named? { LaterAnswer.named(text, schedule, now: ports.now(), calendar: ports.calendar()) }

    /// Returns what it told the user.
    private func act(on answer: LaterAnswer) -> String? {
        switch answer {
        case .start:
            startNow()
            return nil
        case .skip: return skip()
        case .later(let until): return putOff(until: until)
        }
    }

    private func reply(to command: LaterCommand) async -> String {
        let now = ports.now(), calendar = ports.calendar()
        switch command {
        case .schedule(let request, let when, let estonian):
            return await add(request, when, estonian: estonian)
        case .again(let more, let when, let estonian):
            guard let request = await lastRequest() else { return copy(estonian).sayItInFull }
            return await add(request + (more.map { " " + $0 } ?? ""), when, estonian: estonian)
        case .unclear(let estonian):
            return copy(estonian).sayItInFull
        case .tellOfTask(let reminder, let estonian):
            return copy(estonian).willTell(reminder: reminder)
        case .watch(var request):
            // "When the build is done, do the same thing": what that is, what was waited for doesn't say.
            if let followUp = request.followUp, !LaterCopy.needsContext(followUp) {
                if LaterGrammar.variesWhatWasDone(followUp) { return copy(request.estonian).sayItInFull }
                if LaterGrammar.pointsBack(followUp) {
                    guard let last = await lastRequest() else { return copy(request.estonian).sayItInFull }
                    request.followUp = last
                }
            }
            return await startWatching(request)
        case .list(let estonian):
            return copy(estonian).overview(book, now: now)
        case .cancel(let schedules, let watches, let estonian):
            var cancelled = book.schedules.filter { schedules.contains($0.id) }
            // One that is just being started doesn't start. A one-time one is out of the book by then.
            if let starting, !starting.isSkipped, schedules.contains(starting.schedule.id) {
                self.starting?.isSkipped = true
                if !cancelled.contains(where: { $0.id == starting.schedule.id }) { cancelled.append(starting.schedule) }
            }
            let titles = cancelled.map { LaterCopy.title($0.request) }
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

    private func add(_ request: String, _ when: SpokenTime.When, estonian: Bool) async -> String {
        let now = ports.now(), copy = copy(estonian)
        if case .every(.interval(let minutes)) = when, minutes < Self.shortestInterval { return copy.tooOften }
        let schedule = Schedule(request: request, when: LaterWhen(when, calendar: ports.calendar()), estonian: estonian, createdAt: now)
        guard book.add(schedule) else { return copy.tooMany }
        guard await save() else {
            book.remove(schedule.id)
            return copy.notSaved
        }
        scheduled = (request, now)
        ports.askForNotifications()
        offerLogin()
        tick()
        return copy.added(schedule, now: now)
    }

    /// What was asked for last, in words that say it all by themselves. Nil when nobody can tell any more, and for a task that
    /// keeps to itself.
    private func lastRequest() async -> String? {
        let task = await ports.lastTask()
        // Said after another schedule was set, "do the same on Fridays" means that one.
        if let scheduled, case let ago = ports.now().timeIntervalSince(scheduled.at), ago <= Self.lastTaskCounts, task == nil || task?.ago.map({ ago <= $0 }) == true { return scheduled.request }
        guard let task, task.ago ?? 0 <= Self.lastTaskCounts, !task.staysInTask else { return nil }
        // With its corrections it still begins with that context.
        if let submittedInContext, task.request.hasPrefix(submittedInContext) { return nil }
        return LaterGrammar.repeatable(task.request, isContinuation: task.isContinuation)
    }

    private func copy(_ estonian: Bool) -> LaterCopy { LaterCopy(estonian: estonian, calendar: ports.calendar(), twelveHours: ports.twelveHours) }

    // MARK: Schedules

    /// Looks at what is due. Called at the next due time, when the Mac wakes or its clock changes, and a few times a second
    /// while something waits to start.
    func tick() {
        guard isLoaded, starting == nil else { return }
        let now = ports.now(), calendar = ports.calendar()
        if running != nil, !ports.hasTask() {
            // Its outcome comes just before or after the task goes; without one it is over all the same.
            running?.idleLooks += 1
            if let looks = running?.idleLooks, looks > 6 { return finished(nil) }
        }
        // The user may have left with the card already up.
        tellOfCard()
        if book.countFromNow(ifAheadOf: now, calendar: calendar) { Task { await save() } }
        let due = book.due(now: now, calendar: calendar).map { LaterQueue.Item(id: $0.schedule.id, due: $0.at) }
        var hold = running != nil ? .task : ports.hold()
        // Nobody is typing in it, and nobody may be there to close it: something due doesn't wait for that.
        if hold == .typing, !due.isEmpty, ports.giveWay() { hold = ports.hold() }
        switch queue.tick(now: now, due: due, hold: hold) {
        case .nothing:
            break
        case .start(let item):
            return start(item)
        case .skip(let item, let hold):
            if let schedule = book.schedules.first(where: { $0.id == item.id }) {
                book.handled(item.id, due: item.due, calendar: calendar)
                let next = schedule.when.repeats ? book.schedules.first { $0.id == item.id }?.next(after: now, calendar: calendar) : nil
                let text = copy(schedule.estonian).skippedLate(due: item.due, hold: hold, next: next, now: now)
                Task { await announce(LaterCopy.title(schedule.request), text, about: schedule.id) }
            }
            return changed()
        }
        refreshBanner()
        wait(forDue: !due.isEmpty)
    }

    /// Start now on the HUD, or "start now".
    func startNow() { if let item = queue.take() { start(item) } }

    /// Skip on the HUD, "skip", "stop" or "no", or Escape. Returns what it told the user; nil when nothing was about to start.
    @discardableResult
    func skip() -> String? {
        guard let schedule = takeShown() else { return nil }
        return skipped(schedule)
    }

    private func skipped(_ schedule: Schedule) -> String {
        let now = ports.now()
        let text = copy(schedule.estonian).skippedByUser(next: next(of: schedule), now: now)
        book.record(LaterRecord(about: schedule.id, title: LaterCopy.title(schedule.request), text: text, at: now))
        ports.tell(text)
        changed()
        return text
    }

    /// "Wait", "not now", "hiljem". One that repeats skips this time. A one-time one was put off, not called off: it counts
    /// down again in ten minutes, or at the time the user said. That one is kept for one that repeats too, once, unless it
    /// comes up by then anyway: "not now, tomorrow" to a daily one.
    @discardableResult
    func putOff(until: Date? = nil) -> String? {
        guard let schedule = takeShown() else { return nil }
        let now = ports.now()
        if schedule.when.repeats {
            guard let until, next(of: schedule).map({ $0 > until + Self.putOffFor }) ?? true, book.add(Schedule(request: schedule.request, context: schedule.context, when: .moment(until), estonian: schedule.estonian, createdAt: now)) else {
                return skipped(schedule)
            }
        }
        let date = until ?? now + Self.putOffFor
        if !schedule.when.repeats { book.putOff(schedule, until: date, now: now) }
        let text = copy(schedule.estonian).putOff(until: date, next: next(of: schedule), now: now)
        ports.tell(text)
        changed()
        return text
    }

    /// What is about to start is dealt with for this time. Nil when nothing is.
    private func takeShown() -> Schedule? {
        if let starting {
            // Written down already: only the start itself is left out.
            guard !starting.isSkipped else { return nil }
            self.starting?.isSkipped = true
            book.started = nil
            return starting.schedule
        }
        guard let item = queue.take(), let shown = book.schedules.first(where: { $0.id == item.id }) else { return nil }
        book.handled(item.id, due: item.due, calendar: ports.calendar())
        return shown
    }

    /// When one that repeats comes up again.
    private func next(of schedule: Schedule) -> Date? {
        guard schedule.when.repeats else { return nil }
        return book.schedules.first { $0.id == schedule.id }?.next(after: ports.now(), calendar: ports.calendar())
    }

    /// The user said it: the answer is said too.
    func skipAloud() { if let text = skip() { ports.say(text) } }

    /// The same, for words that may ask for later ("wait", "not now, in an hour").
    func answerAloud(_ words: String) {
        guard let answer = answer(in: words), let text = act(on: answer) else { return }
        ports.say(text)
    }

    /// One Escape while it counts down. While it waits for the user to stop typing, their Escape is for what they type in.
    var escapeSkips: Bool { banner?.kind == .countdown || starting != nil }

    private func start(_ item: LaterQueue.Item) {
        guard let schedule = book.schedules.first(where: { $0.id == item.id }) else { return changed() }
        let title = LaterCopy.title(schedule.request)
        starting = Starting(schedule: schedule)
        book.handled(item.id, due: item.due, calendar: ports.calendar())
        book.started = LaterBook.Started(about: schedule.id, title: title, at: ports.now(), estonian: schedule.estonian)
        refreshBanner()
        Task {
            // On disk first: whatever happens from here on, this due time never comes up again.
            let isSaved = await save()
            let isSkipped = starting?.isSkipped == true
            starting = nil
            if isSkipped { return changed() }
            guard isSaved else {
                book.started = nil
                await announce(title, copy(schedule.estonian).notSaved, about: schedule.id)
                return changed()
            }
            // Saving took a moment, in which the user may have started something. It waits for that: joined to it, its
            // words would be a correction of their task.
            if ports.hasTask() || [.task, .locked].contains(ports.hold()) {
                book.started = nil
                book.putBack(schedule)
                return changed()
            }
            running = Running(schedule: schedule, title: title, estonian: schedule.estonian, task: ports.tasksStarted() + 1)
            ports.keepDisplayOn(true)
            let request = copy(schedule.estonian).submitted(schedule)
            submittedInContext = schedule.context == nil ? nil : request
            ports.submit(request)
            // Something the session does on the spot ("mute") starts no task.
            if ports.tasksStarted() < running?.task ?? 0, !ports.hasTask() { return finished(.done(nil)) }
            wait(forDue: true)
        }
    }

    /// The session's events, for the task a schedule started.
    func apply(_ event: PilotEvent) {
        if case .outcome(let outcome) = event { tell(of: outcome) }
        guard running != nil else { return }
        switch event {
        case .outcome(let outcome):
            finished(outcome)
        case .confirm(let step):
            waits(on: Card(step: step.summary))
        case .state(.confirming):
            // Asking for a hidden app, or for one to come to the front, has no `.confirm` before it. Its card may name the
            // hidden app; what is told here doesn't.
            waits(on: running?.card ?? Card())
        case .confirmWithdrawn:
            running?.card = nil
        case .state(.paused):
            // A card left behind for a while still waits.
            ports.keepDisplayOn(false)
        case .state(.routing), .state(.planning), .state(.acting), .state(.waiting):
            running?.card = nil
            ports.keepDisplayOn(true)
        default:
            break
        }
    }

    /// Only the user can go on from here. The display may go off and the Mac lock itself meanwhile, as it would without
    /// Superdive.
    private func waits(on card: Card) {
        running?.card = card
        ports.keepDisplayOn(false)
        tellOfCard()
    }

    /// A user who is away is told once of each card.
    private func tellOfCard() {
        guard let running, let card = running.card, !card.isTold, ports.isAway() else { return }
        self.running?.card?.isTold = true
        let text = copy(running.estonian).needsOK(card.step)
        Task { _ = await ports.post(running.title, text, nil) }
    }

    private func finished(_ outcome: Outcome?) {
        guard let done = running else { return }
        running = nil
        ports.keepDisplayOn(false)
        let copy = copy(done.estonian)
        book.ended(copy.kept(outcome), at: ports.now())
        // The HUD shows how it went to anyone who is there.
        if ports.isAway() { Task { _ = await ports.post(done.title, copy.ended(outcome), nil) } }
        changed()
    }

    /// The task ended that the user asked to hear of. The HUD shows that, and the session says a reply: what is added is a
    /// notification for a user who is away, and words for an end that has none.
    private func tell(of outcome: Outcome) {
        guard let promised else { return }
        self.promised = nil
        // Another task came in its place.
        guard promised.task == ports.tasksStarted() else { return }
        let copy = copy(promised.estonian), reminder = copy.reminder(promised.reminder), isAway = ports.isAway()
        // One a schedule started tells of its end by itself, but not of what to be reminded of.
        if isAway && running == nil || !reminder.isEmpty {
            let text = copy.ended(outcome) + reminder
            Task { if !(await ports.post("Superdive", text, nil)) { ports.tell(text) } }
        }
        // Whoever stopped it knows.
        if case .stopped = outcome { return }
        guard !ports.isLocked() else { return }
        let reply: String? = if case .done(let reply?) = outcome, !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { reply } else { nil }
        ports.sayEnd((reply ?? copy.ended(outcome)) + reminder)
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
                                             now: ports.now, sleep: ports.sleep).run(since: resumed ? watch.startedAt : nil)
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
        await announce(title(of: watch), copy(watch.estonian).watchNews(watch, news), about: watch.id, app: app(of: watch))
    }

    private func ended(_ watch: Watch, _ end: WatchEnd, file: String?) async {
        guard book.watches.contains(where: { $0.id == watch.id }) else { return }
        self.end(watch)
        let now = ports.now()
        let copy = copy(watch.estonian)
        if case .happened = end, let followUp = watch.followUp {
            // It goes the way of everything else that is due: one at a time, with a countdown, asking before it sends.
            book.add(Schedule(request: followUp, context: copy.context(for: watch), when: .moment(now), estonian: watch.estonian, createdAt: now))
        }
        changed()
        // The file's name is for the screen. An app the user hides now isn't named anywhere.
        let isHidden = end == .appHidden
        await announce(isHidden ? "Superdive" : title(of: watch), copy.watchEnded(watch, end, now: now), shown: copy.watchEnded(watch, end, file: file, now: now),
                       about: watch.id, app: isHidden ? nil : app(of: watch))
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
    /// one. Kept for the menu and Settings either way, and said aloud, but not to a locked Mac. `shown`: what only the
    /// screen says, when that is more. `about`: the schedule or watch it is about.
    private func announce(_ title: String, _ text: String, shown: String? = nil, about: UUID, app: (name: String, pid: Int32)? = nil) async {
        book.record(LaterRecord(about: about, title: title, text: text, at: ports.now()))
        changed()
        let shown = shown ?? text
        if !(await ports.post(title, shown, app)) { ports.tell(shown) }
        if !ports.isLocked() { ports.say(text) }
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
        if let showing = queue.showing, starting == nil, let schedule = book.schedules.first(where: { $0.id == showing.item.id }) {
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
        if next == nil, loginOffer != nil, running == nil, starting == nil { next = LaterBanner(kind: .offersLogin, text: "Schedules run only while Superdive is open.") }
        if banner != next { banner = next }
    }

    // MARK: Time and saving

    /// Something in the book changed: it is saved, and what comes next is looked at again.
    private func changed() {
        Task { await save() }
        tick()
    }

    private func save() async -> Bool {
        // The file is the other copy's.
        guard !isElsewhere else { return false }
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
