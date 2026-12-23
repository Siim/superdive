import Foundation

/// A time as the clock on the wall shows it, whatever the time zone: "tomorrow at 8" is 8 o'clock where the Mac is then.
public struct WallTime: Codable, Sendable, Hashable, Comparable {
    public var year: Int
    public var month: Int
    public var day: Int
    public var hour: Int
    public var minute: Int

    public init(_ date: Date, calendar: Calendar) {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        year = parts.year ?? 0
        month = parts.month ?? 1
        day = parts.day ?? 1
        hour = parts.hour ?? 0
        minute = parts.minute ?? 0
    }

    /// An hour a clock change skips becomes the next one that exists, as `Calendar` does it.
    public func date(in calendar: Calendar) -> Date? {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))
    }

    public static func < (a: WallTime, b: WallTime) -> Bool {
        (a.year, a.month, a.day, a.hour * 60 + a.minute) < (b.year, b.month, b.day, b.hour * 60 + b.minute)
    }
}

/// When a schedule runs.
public enum LaterWhen: Codable, Sendable, Equatable {
    /// "In 20 minutes": that moment, wherever the Mac is by then.
    case moment(Date)
    /// "Tomorrow at 8": what the clock on the wall says.
    case clock(WallTime)
    case every(Recurrence)

    public init(_ when: SpokenTime.When, calendar: Calendar) {
        switch when {
        case .every(let recurrence): self = .every(recurrence)
        case .once(let date, _):
            // A time of day has no seconds; "in 20 minutes" counts from now, which does.
            let isClock = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60) == 0
            self = isClock ? .clock(WallTime(date, calendar: calendar)) : .moment(date)
        }
    }

    public var repeats: Bool {
        if case .every = self { return true }
        return false
    }
}

/// Something the user asked Superdive to do later, in their own words.
public struct Schedule: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var request: String
    /// What the request's "it" is, for one that follows a watch: "The export has finished in Final Cut Pro."
    public var context: String?
    public var when: LaterWhen
    public var isOn: Bool
    /// Asked in Estonian: what Superdive says about it is too.
    public var estonian: Bool
    public var createdAt: Date
    /// The due time dealt with last (run, skipped or passed while off), and what the clock on the wall said then. Nothing
    /// due up to it runs again: also not after the clock was set back or the Mac changed its time zone.
    public private(set) var handled: Date?
    public private(set) var handledClock: WallTime?

    public init(id: UUID = UUID(), request: String, context: String? = nil, when: LaterWhen, isOn: Bool = true, estonian: Bool = false, createdAt: Date) {
        self.id = id
        self.request = request
        self.context = context
        self.when = when
        self.isOn = isOn
        self.estonian = estonian
        self.createdAt = createdAt
    }

    /// How far back a missed time still counts: longer than a month, for the monthly ones.
    private static let lookBack: TimeInterval = 40 * 86400
    /// Clocks differ by at most 26 hours. A due time dealt with further ahead than that was written by a wrong clock.
    private static let widestClockChange: TimeInterval = 26 * 3600

    /// The due time to deal with next: one in the past when it was missed (the latest, should there be several).
    public func due(now: Date, calendar: Calendar) -> Date? {
        guard isOn else { return nil }
        let handled = handled.flatMap { $0 > now + Self.widestClockChange ? nil : $0 }
        switch when {
        case .moment(let date): return handled == nil ? date : nil
        case .clock(let wall): return handled == nil ? wall.date(in: calendar) : nil
        case .every(.interval(let minutes)):
            let step = Double(max(1, minutes)) * 60
            var from = handled ?? createdAt
            // The clock was set back: count from now, instead of standing still until it catches up.
            if from > now { from = now }
            let missed = ((now.timeIntervalSince(from)) / step).rounded(.down)
            return from + step * max(1, missed)
        case .every(let recurrence):
            let usesHandledClock = handled != nil
            func next(after date: Date) -> Date? {
                var date = date
                while let candidate = recurrence.next(after: date, calendar: calendar) {
                    if usesHandledClock, let handledClock, WallTime(candidate, calendar: calendar) <= handledClock {
                        date = candidate
                        continue
                    }
                    return candidate
                }
                return nil
            }
            var found = next(after: max(handled ?? createdAt, now - Self.lookBack))
            while let candidate = found, candidate <= now, let later = next(after: candidate), later <= now { found = later }
            return found
        }
    }

    /// The first due time after `now`, for "Next: …".
    public func next(after now: Date, calendar: Calendar) -> Date? {
        guard let due = due(now: now, calendar: calendar) else { return nil }
        guard due <= now else { return due }
        var copy = self
        copy.markHandled(due, calendar: calendar)
        return copy.due(now: now, calendar: calendar)
    }

    mutating func markHandled(_ due: Date, calendar: Calendar) {
        handled = due
        handledClock = WallTime(due, calendar: calendar)
    }

    /// The clock was set back past the time this counts from, so it counts from now: an interval, and what is left of "in
    /// 20 minutes". Written down once, as `due` alone would put it off again at every look. False: nothing to do.
    mutating func countFromNow(ifAheadOf now: Date, calendar: Calendar) -> Bool {
        guard handled ?? createdAt > now else { return false }
        switch when {
        case .every(.interval):
            markHandled(now, calendar: calendar)
        case .moment(let date):
            when = .moment(now + max(0, date.timeIntervalSince(createdAt)))
            createdAt = now
        case .clock, .every:
            return false
        }
        return true
    }
}

/// How something Superdive did later went, for the menu, Settings and a Mac without notifications: that it was done or why
/// it wasn't, never what it read out (`LaterCopy.kept`).
public struct LaterRecord: Codable, Sendable, Equatable {
    /// The schedule or watch it is about: deleting that one deletes this too.
    public var about: UUID
    public var title: String
    public var text: String
    public var at: Date

    public init(about: UUID, title: String, text: String, at: Date) {
        self.about = about
        self.title = title
        self.text = text
        self.at = at
    }
}

/// Everything Superdive has to do later: what `later.json` holds.
public struct LaterBook: Codable, Sendable, Equatable {
    /// A schedule that was started, until it ended: still here after a launch, Superdive quit in the middle of it.
    public struct Started: Codable, Sendable, Equatable {
        public var about: Schedule.ID
        public var title: String
        public var at: Date
        public var estonian: Bool

        public init(about: Schedule.ID, title: String, at: Date, estonian: Bool) {
            self.about = about
            self.title = title
            self.at = at
            self.estonian = estonian
        }
    }

    public static let maxWatches = 3
    public static let maxSchedules = 50
    public static let watchHourChoices = [1, 2, 4, 8]
    static let maxRecords = 8

    public private(set) var schedules: [Schedule] = []
    public private(set) var watches: [Watch] = []
    public var started: Started?
    /// Newest first.
    public private(set) var records: [LaterRecord] = []
    /// "Open at login" was offered once, with the first schedule.
    public var offeredLogin = false
    /// How long a watch lasts at most.
    public var watchHours = 2

    public init() {}

    private enum CodingKeys: String, CodingKey { case schedules, watches, started, records, offeredLogin, watchHours }

    /// One entry this build can't read (a newer one's) doesn't take the others with it.
    private struct Lenient<Value: Decodable>: Decodable {
        var value: Value?
        init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func list<Value: Decodable>(_ type: Value.Type, _ key: CodingKeys) throws -> [Value] {
            try container.decodeIfPresent([Lenient<Value>].self, forKey: key)?.compactMap(\.value) ?? []
        }
        schedules = try list(Schedule.self, .schedules)
        watches = try list(Watch.self, .watches)
        started = try? container.decodeIfPresent(Started.self, forKey: .started)
        records = (try? list(LaterRecord.self, .records)) ?? []
        offeredLogin = (try? container.decodeIfPresent(Bool.self, forKey: .offeredLogin)) ?? false
        watchHours = (try? container.decodeIfPresent(Int.self, forKey: .watchHours)) ?? 2
    }

    public var isEmpty: Bool { schedules.isEmpty && watches.isEmpty }

    // MARK: Schedules

    /// False when there is no room for another.
    @discardableResult
    public mutating func add(_ schedule: Schedule) -> Bool {
        guard schedules.count < Self.maxSchedules else { return false }
        schedules.append(schedule)
        return true
    }

    /// The user deletes it, and with it what is kept about how it went. While it runs, that isn't kept either (`ended`).
    public mutating func remove(_ id: Schedule.ID) {
        schedules.removeAll { $0.id == id }
        forget(id)
        if started?.about == id { started = nil }
    }

    /// Turned on again, a schedule goes on with its next time, not with the ones that passed while it was off. A one-off
    /// that passed is gone.
    public mutating func setOn(_ isOn: Bool, _ id: Schedule.ID, now: Date, calendar: Calendar) {
        guard let index = schedules.firstIndex(where: { $0.id == id }), schedules[index].isOn != isOn else { return }
        schedules[index].isOn = isOn
        guard isOn, let due = schedules[index].due(now: now, calendar: calendar), due <= now else { return }
        if schedules[index].when.repeats { schedules[index].markHandled(due, calendar: calendar) } else { schedules.remove(at: index) }
    }

    /// What is due by `now`, earliest first, each with its due time.
    public func due(now: Date, calendar: Calendar) -> [(schedule: Schedule, at: Date)] {
        schedules.compactMap { schedule in
            schedule.due(now: now, calendar: calendar).flatMap { $0 <= now ? (schedule, $0) : nil }
        }.sorted { ($0.1, $0.0.createdAt) < ($1.1, $1.0.createdAt) }
    }

    /// When something is due next (in the past: now).
    public func nextDue(now: Date, calendar: Calendar) -> Date? {
        schedules.compactMap { $0.due(now: now, calendar: calendar) }.min()
    }

    /// `due` is dealt with, and never comes up again. Saved before anything starts, so a crash can't run it twice. A
    /// one-off is done and gone.
    public mutating func handled(_ id: Schedule.ID, due: Date, calendar: Calendar) {
        guard let index = schedules.firstIndex(where: { $0.id == id }) else { return }
        if schedules[index].when.repeats { schedules[index].markHandled(due, calendar: calendar) } else { schedules.remove(at: index) }
    }

    /// It didn't start after all: `schedule`, as it was before `handled`, is due again. One the user deleted or turned off
    /// meanwhile stays so.
    public mutating func putBack(_ schedule: Schedule) {
        if let index = schedules.firstIndex(where: { $0.id == schedule.id }) {
            let isOn = schedules[index].isOn
            schedules[index] = schedule
            schedules[index].isOn = isOn
        } else if !schedule.when.repeats {
            schedules.append(schedule)
        }
    }

    /// `schedule`, a one-time one that was about to start, comes up again at `date`. Dealt with already, it is gone from the
    /// book, and comes back.
    public mutating func putOff(_ schedule: Schedule, until date: Date, now: Date) {
        var later = Schedule(id: schedule.id, request: schedule.request, context: schedule.context, when: .moment(date), estonian: schedule.estonian, createdAt: now)
        if let index = schedules.firstIndex(where: { $0.id == schedule.id }) {
            later.isOn = schedules[index].isOn
            schedules[index] = later
        } else {
            schedules.append(later)
        }
    }

    /// The clock was set back: what counts from a time that is ahead now counts from now (`Schedule.countFromNow`). True
    /// when something changed.
    public mutating func countFromNow(ifAheadOf now: Date, calendar: Calendar) -> Bool {
        var changed = false
        for index in schedules.indices where schedules[index].countFromNow(ifAheadOf: now, calendar: calendar) { changed = true }
        return changed
    }

    // MARK: Watches

    @discardableResult
    public mutating func add(_ watch: Watch) -> Bool {
        guard watches.count < Self.maxWatches else { return false }
        watches.append(watch)
        return true
    }

    /// It is over: what it said meanwhile goes, and how it ended is recorded after this, unless the user stopped it.
    public mutating func remove(watch id: Watch.ID) {
        watches.removeAll { $0.id == id }
        forget(id)
    }

    // MARK: Records

    public mutating func record(_ record: LaterRecord) {
        records.insert(record, at: 0)
        if records.count > Self.maxRecords { records.removeLast(records.count - Self.maxRecords) }
    }

    /// What was started is over. How it went is kept, unless its schedule was deleted while it ran.
    public mutating func ended(_ text: String, at now: Date) {
        guard let started else { return }
        self.started = nil
        record(LaterRecord(about: started.about, title: started.title, text: text, at: now))
    }

    public mutating func clearRecords() { records = [] }

    private mutating func forget(_ id: UUID) { records.removeAll { $0.about == id } }
}

/// Keeps the book in a file only the user can read.
public actor LaterStore {
    private let fileURL: URL?
    private var savedRevision = 0

    /// No file: in memory only.
    public init(fileURL: URL? = LaterStore.defaultFileURL) { self.fileURL = fileURL }

    /// `~/Library/Application Support/Superdive/later.json`.
    public static var defaultFileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Superdive", isDirectory: true)
            .appendingPathComponent("later.json")
    }

    /// The saved book. `lost`: there was one that can't be read; it is kept beside the new one.
    public func load() -> (book: LaterBook, lost: Bool) {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return (LaterBook(), false) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        if let book = try? decoder.decode(LaterBook.self, from: data) { return (book, false) }
        if let unreadable {
            try? FileManager.default.removeItem(at: unreadable)
            try? FileManager.default.moveItem(at: fileURL, to: unreadable)
        }
        return (LaterBook(), true)
    }

    /// The file `load` couldn't read. It holds the user's words too.
    private var unreadable: URL? { fileURL?.deletingLastPathComponent().appendingPathComponent("later-unreadable.json") }

    /// Whether one is kept.
    public func keepsUnreadable() -> Bool { unreadable.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }

    /// The user wants what is kept about them forgotten. False when it is still there.
    @discardableResult
    public func forgetUnreadable() -> Bool {
        if let unreadable { try? FileManager.default.removeItem(at: unreadable) }
        return !keepsUnreadable()
    }

    /// Saves `book` unless a newer `revision` was saved already. False when it couldn't be written.
    @discardableResult
    public func save(_ book: LaterBook, revision: Int) -> Bool {
        guard revision > savedRevision else { return true }
        guard let fileURL else { savedRevision = revision; return true }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            try encoder.encode(book).write(to: fileURL, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch { return false }
        savedRevision = revision
        return true
    }
}
