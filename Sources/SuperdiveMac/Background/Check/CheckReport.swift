import Foundation

/// One row of `superdive bgcheck`: one technique or open question, what happened, and what it did to the user.
public struct CheckRow: Sendable, Equatable, Codable {
    public enum Expectation: String, Sendable, Codable {
        /// The probes measured it working: the row passes when it works and nothing else changes.
        case works
        /// The probes measured it failing: the row passes when it still fails and nothing else changes.
        case fails
        /// Nobody measured it yet: the row records the answer.
        case question
    }

    public enum Status: String, Sendable, Codable {
        case pass, fail, answered, skipped
    }

    /// Short and stable, e.g. "posted-keys-window2".
    public var id: String
    /// The ticket stage the row checks: "BG1" … "BG4".
    public var stage: String
    public var title: String
    public var expect: Expectation
    public var status: Status
    /// What happened, or why the row was skipped.
    public var result: String
    /// The time the technique took, when it was timed.
    public var milliseconds: Double?
    /// Changes the user could see or feel: pointer, front app, keyboard focus, window order, agent events reaching the
    /// takeover tap or the user's app. Any one fails the row.
    public var sideEffects: [String]

    public init(id: String, stage: String, title: String, expect: Expectation, status: Status, result: String,
                milliseconds: Double? = nil, sideEffects: [String] = []) {
        self.id = id
        self.stage = stage
        self.title = title
        self.expect = expect
        self.status = status
        self.result = result
        self.milliseconds = milliseconds
        self.sideEffects = sideEffects
    }

    public static func skipped(_ id: String, stage: String, title: String, expect: Expectation, reason: String) -> CheckRow {
        CheckRow(id: id, stage: stage, title: title, expect: expect, status: .skipped, result: "skipped: \(reason)")
    }
}

/// What a row measured, before it is judged.
public struct Measurement: Sendable, Equatable {
    /// Whether the technique had its effect; nil when that couldn't be told.
    public var worked: Bool?
    public var result: String
    public var milliseconds: Double?
    /// Why the row couldn't run at all (the user is in the target, a permission is off).
    public var skipReason: String?
    /// What the measurement itself saw happen to the user in passing (a menu that took the keyboard and gave it back
    /// before the after-snapshot): side effects of the row like the snapshots' own.
    public var sideEffects: [String] = []

    public init(worked: Bool?, _ result: String, milliseconds: Double? = nil) {
        self.worked = worked
        self.result = result
        self.milliseconds = milliseconds
    }

    public static func unknown(_ result: String) -> Measurement { Measurement(worked: nil, result) }

    public static func skip(_ reason: String) -> Measurement {
        var measurement = Measurement(worked: nil, reason)
        measurement.skipReason = reason
        return measurement
    }
}

extension CheckRow.Status {
    /// The verdict: any side effect fails a row, whatever was expected. Otherwise a row expected to work passes when
    /// it worked, one expected to fail passes when it didn't, and a question is answered either way. A row that
    /// couldn't tell whether the technique worked fails when something was expected of it, and is skipped as a
    /// question.
    public static func judge(_ expect: CheckRow.Expectation, worked: Bool?, sideEffects: [String]) -> CheckRow.Status {
        if !sideEffects.isEmpty { return .fail }
        switch (expect, worked) {
        case (.works, true?), (.fails, false?): return .pass
        case (.works, _), (.fails, _): return .fail
        case (.question, nil): return .skipped
        case (.question, _): return .answered
        }
    }
}

/// The whole run, printed as a table or as JSON.
public struct CheckReport: Sendable, Equatable, Codable {
    public var app: String
    /// Context lines: OS build, permissions, coverage, the fixture's pid.
    public var notes: [String]
    public var rows: [CheckRow]

    public init(app: String, notes: [String] = [], rows: [CheckRow] = []) {
        self.app = app
        self.notes = notes
        self.rows = rows
    }

    /// No row failed (skipped rows don't count either way).
    public var passed: Bool { !rows.contains { $0.status == .fail } }

    /// Some row measured something (passed, failed or answered). A run whose every row was skipped (a locked screen,
    /// no Accessibility permission, no fixture) checked nothing, and says so rather than PASS.
    public var ran: Bool { rows.contains { $0.status != .skipped } }

    /// "FAIL" when a row failed, "NOT RUN" when no row ran, else "PASS".
    public var verdict: String { !passed ? "FAIL" : ran ? "PASS" : "NOT RUN" }

    /// The CLI's exit status: 0 passed, 1 a row failed, 2 nothing ran.
    public var exitCode: Int32 { !passed ? 1 : ran ? 0 : 2 }

    /// The open questions this run left unanswered (skipped, not automated or not run): BG1's "answers the open
    /// questions" isn't met while any remain, whatever `passed` says.
    public var unanswered: [String] { rows.filter { $0.expect == .question && $0.status == .skipped }.map(\.id) }

    public var counts: [CheckRow.Status: Int] {
        Dictionary(grouping: rows, by: \.status).mapValues(\.count)
    }

    /// One line per row, aligned: status, stage, id, expectation, time, result, side effects.
    public func table() -> String {
        var lines = ["superdive bgcheck --app \(app)"] + notes.map { "  \($0)" } + [""]
        let idWidth = max(4, rows.map(\.id.count).max() ?? 0)
        let header = "STATUS    STAGE  " + "ROW".padding(toLength: idWidth, withPad: " ", startingAt: 0)
            + "  EXPECT    TIME       RESULT"
        lines.append(header)
        lines.append(String(repeating: "-", count: header.count + 20))
        for row in rows {
            let time = row.milliseconds.map { String(format: "%.1f ms", $0) } ?? "-"
            var line = row.status.rawValue.uppercased().padding(toLength: 10, withPad: " ", startingAt: 0)
                + row.stage.padding(toLength: 7, withPad: " ", startingAt: 0)
                + row.id.padding(toLength: idWidth, withPad: " ", startingAt: 0) + "  "
                + row.expect.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0)
                + time.padding(toLength: 11, withPad: " ", startingAt: 0)
                + row.result
            if !row.sideEffects.isEmpty { line += "  SIDE EFFECTS: " + row.sideEffects.joined(separator: "; ") }
            lines.append(line)
        }
        let counts = self.counts
        lines.append("")
        lines.append("\(counts[.pass] ?? 0) pass, \(counts[.fail] ?? 0) fail, \(counts[.answered] ?? 0) answered, "
                     + "\(counts[.skipped] ?? 0) skipped: \(verdict)")
        let open = unanswered
        if !open.isEmpty {
            lines.append("\(open.count) open question\(open.count == 1 ? "" : "s") unanswered: \(open.joined(separator: ", "))")
        }
        return lines.joined(separator: "\n")
    }

    public func json() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
