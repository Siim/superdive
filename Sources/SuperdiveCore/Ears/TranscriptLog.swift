import Foundation

/// The rolling transcript of what the computer said, kept in memory only.
public struct TranscriptLog: Sendable {
    public struct Entry: Sendable, Equatable {
        public var at: ContinuousClock.Instant
        public var text: String
    }

    /// Entries older than this are dropped.
    public var window: Duration
    /// The text handed to the Brain is cut to the newest this many characters.
    public var maxCharacters: Int
    public private(set) var entries: [Entry] = []
    /// The segment still being spoken, if any.
    public private(set) var partial: String?

    public init(window: Duration = .seconds(300), maxCharacters: Int = 6000) {
        self.window = window
        self.maxCharacters = maxCharacters
    }

    public mutating func commit(_ text: String, at now: ContinuousClock.Instant) {
        partial = nil
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !flat.isEmpty else { return }
        entries.append(Entry(at: now, text: flat))
        trim(now: now)
    }

    public mutating func update(partial text: String) {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        partial = flat.isEmpty ? nil : flat
    }

    public mutating func trim(now: ContinuousClock.Instant) {
        entries.removeAll { now - $0.at > window }
    }

    public mutating func clear() {
        entries.removeAll()
        partial = nil
    }

    /// One line per segment, oldest first, each with its age ("[1m05s ago] …"), then the segment still being
    /// spoken. Nil when nothing was heard within the window.
    public mutating func text(now: ContinuousClock.Instant) -> String? {
        trim(now: now)
        var lines = entries.map { "[\(Self.age(now - $0.at))] \($0.text)" }
        if let partial { lines.append("[now] \(partial)…") }
        guard !lines.isEmpty else { return nil }
        var kept: [String] = []
        var count = 0
        for line in lines.reversed() {
            let cost = line.count + (kept.isEmpty ? 0 : 1)
            if count + cost > maxCharacters {
                if kept.isEmpty { kept.append(String(line.suffix(maxCharacters))) }
                break
            }
            kept.append(line)
            count += cost
        }
        return kept.reversed().joined(separator: "\n")
    }

    static func age(_ duration: Duration) -> String {
        let seconds = max(0, Int(duration.components.seconds))
        return seconds < 60 ? "\(seconds)s ago" : "\(seconds / 60)m\(String(format: "%02d", seconds % 60))s ago"
    }
}
