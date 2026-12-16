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
    private var isChronological = true

    public init(window: Duration = .seconds(300), maxCharacters: Int = 6000) {
        self.window = window
        self.maxCharacters = maxCharacters
    }

    public mutating func commit(_ text: String, at now: ContinuousClock.Instant) {
        partial = nil
        let flat = Self.flattenWhitespace(text)
        guard !flat.isEmpty else { return }
        if let last = entries.last, now < last.at {
            isChronological = false
        }
        entries.append(Entry(at: now, text: flat))
        trim(now: now)
    }

    public mutating func update(partial text: String) {
        let flat = Self.flattenWhitespace(text)
        partial = flat.isEmpty ? nil : flat
    }

    public mutating func trim(now: ContinuousClock.Instant) {
        guard !entries.isEmpty else { return }
        guard isChronological else {
            entries.removeAll { now - $0.at > window }
            if entries.count <= 1 { isChronological = true }
            return
        }
        // Fast-path: oldest entry is still within the sliding window.
        if now - entries[0].at <= window { return }
        // Fast-path: newest entry has expired too — clear in O(1) keeping storage.
        if now - entries[entries.count - 1].at > window {
            entries.removeAll(keepingCapacity: true)
            return
        }
        // Binary search for the first non-expired entry, then batch-prune once.
        var low = 1
        var high = entries.count - 1
        while low < high {
            let mid = low + (high - low) / 2
            if now - entries[mid].at > window {
                low = mid + 1
            } else {
                high = mid
            }
        }
        entries.removeFirst(low)
    }

    public mutating func clear() {
        entries.removeAll(keepingCapacity: true)
        isChronological = true
        partial = nil
    }

    /// One line per segment, oldest first, each with its age ("[1m05s ago] …"), then the segment still being
    /// spoken. Nil when nothing was heard within the window.
    public mutating func text(now: ContinuousClock.Instant) -> String? {
        trim(now: now)
        guard !entries.isEmpty || partial != nil else { return nil }

        let budget = max(0, maxCharacters)
        var usedChars = 0
        var totalUTF8Bytes = 0
        var includePartial = false
        var includedCount = 0

        if let partial {
            let partialChars = Self.joinedCharCount(prefixChars: 6, text: partial) + 1 // "[now] " + partial + "…"
            if partialChars > budget {
                var line = ""
                line.reserveCapacity(9 + partial.utf8.count)
                line.append("[now] ")
                line.append(partial)
                line.append("…")
                return String(line.suffix(budget))
            }
            usedChars = partialChars
            totalUTF8Bytes = 9 + partial.utf8.count // "[now] " (6) + partial + "…" (3 UTF-8 bytes)
            includePartial = true
            includedCount = 1
        }

        var firstEntryIndex = entries.count
        var index = entries.count
        while index > 0 {
            index -= 1
            let entry = entries[index]
            let seconds = max(0, Int((now - entry.at).components.seconds))
            let prefixChars = Self.agePrefixCharCount(seconds: seconds)
            let lineChars = Self.joinedCharCount(prefixChars: prefixChars, text: entry.text)
            let separator = includedCount == 0 ? 0 : 1
            if usedChars + lineChars + separator > budget {
                if includedCount == 0 {
                    var line = ""
                    line.reserveCapacity(prefixChars + entry.text.utf8.count)
                    Self.appendAgePrefix(seconds: seconds, to: &line)
                    line.append(entry.text)
                    return String(line.suffix(budget))
                }
                break
            }
            usedChars += lineChars + separator
            totalUTF8Bytes += prefixChars + entry.text.utf8.count + separator
            firstEntryIndex = index
            includedCount += 1
        }

        var result = ""
        result.reserveCapacity(totalUTF8Bytes)
        for i in firstEntryIndex..<entries.count {
            if i > firstEntryIndex {
                result.append("\n")
            }
            let entry = entries[i]
            let seconds = max(0, Int((now - entry.at).components.seconds))
            Self.appendAgePrefix(seconds: seconds, to: &result)
            result.append(entry.text)
        }
        if includePartial, let partial {
            if firstEntryIndex < entries.count {
                result.append("\n")
            }
            result.append("[now] ")
            result.append(partial)
            result.append("…")
        }
        return result
    }

    static func age(_ duration: Duration) -> String {
        let seconds = max(0, Int(duration.components.seconds))
        if seconds < 60 {
            return "\(seconds)s ago"
        }
        let minutes = seconds / 60
        let remainder = seconds % 60
        return remainder < 10 ? "\(minutes)m0\(remainder)s ago" : "\(minutes)m\(remainder)s ago"
    }

    private static func flattenWhitespace(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var needsNormalization = false
        var prevWasSpace = true
        for ch in text {
            if ch.isWhitespace {
                if prevWasSpace || ch != " " {
                    needsNormalization = true
                    break
                }
                prevWasSpace = true
            } else {
                prevWasSpace = false
            }
        }
        if prevWasSpace { needsNormalization = true }
        guard needsNormalization else { return text }

        var result = ""
        result.reserveCapacity(text.utf8.count)
        var pendingSpace = false
        for ch in text {
            if ch.isWhitespace {
                if !result.isEmpty { pendingSpace = true }
            } else {
                if pendingSpace {
                    result.append(" ")
                    pendingSpace = false
                }
                result.append(ch)
            }
        }
        return result
    }

    private static func agePrefixCharCount(seconds: Int) -> Int {
        if seconds < 60 {
            return digitCount(seconds) + 8 // "[" + digits + "s ago] "
        }
        return digitCount(seconds / 60) + 11 // "[" + minutes + "m" + 2 digits + "s ago] "
    }

    private static func digitCount(_ value: Int) -> Int {
        if value < 10 { return 1 }
        if value < 100 { return 2 }
        if value < 1_000 { return 3 }
        var n = value
        var digits = 0
        while n > 0 {
            n /= 10
            digits += 1
        }
        return digits
    }

    private static func joinedCharCount(prefixChars: Int, text: String) -> Int {
        guard let firstByte = text.utf8.first, firstByte >= 0x80 else {
            return prefixChars + text.count
        }
        var probe = " "
        probe.append(text[text.startIndex])
        return prefixChars + text.count - (probe.count == 1 ? 1 : 0)
    }

    private static func appendAgePrefix(seconds: Int, to result: inout String) {
        result.append("[")
        if seconds < 60 {
            appendDigits(seconds, zeroPad: false, to: &result)
            result.append("s ago] ")
        } else {
            appendDigits(seconds / 60, zeroPad: false, to: &result)
            result.append("m")
            appendDigits(seconds % 60, zeroPad: true, to: &result)
            result.append("s ago] ")
        }
    }

    private static func appendDigits(_ value: Int, zeroPad: Bool, to result: inout String) {
        if value < 10 {
            if zeroPad { result.append("0") }
            result.append(Character(UnicodeScalar(UInt8(48 + value))))
        } else if value < 100 {
            result.append(Character(UnicodeScalar(UInt8(48 + value / 10))))
            result.append(Character(UnicodeScalar(UInt8(48 + value % 10))))
        } else {
            result.append(String(value))
        }
    }
}
