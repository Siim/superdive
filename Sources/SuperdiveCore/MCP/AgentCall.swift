import Foundation

/// Something wrong that the agent can put right itself: said in the tool's answer, never as a protocol error, which many
/// clients don't show to the model.
public struct AgentProblem: Error, Sendable, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
}

/// A task a coding agent asks for: plain words the Brain plans (`do`), or the exact steps (`steps`).
public struct AgentTask: Sendable, Equatable {
    /// What was asked, as the HUD shows it.
    public var words: String
    /// The app it is for, as the agent named it (`AgentAppMatch`).
    public var app: String?
    /// The exact steps to run, with no Brain. Nil: the Brain plans `words`.
    public var plan: Plan?
    /// Statements that must hold when it is over.
    public var expect: [String]

    public init(words: String, app: String? = nil, plan: Plan? = nil, expect: [String] = []) {
        self.words = words
        self.app = app
        self.plan = plan
        self.expect = expect
    }
}

/// One call of a tool, read from what the client sent.
public enum AgentCall: Sendable, Equatable {
    case run(AgentTask)
    case check(app: String, window: String?, statements: [String], within: Int)
    case see(app: String, window: String?)
    case status
    case stop

    static let maxTaskLength = 4000
    static let maxStatements = 20
    static let maxStatementLength = 400
    static let maxSteps = 50
    static let maxTextLength = 10_000
    static let maxWithin = 60

    public init(tool: AgentTool, arguments: [String: MCPValue]) throws(AgentProblem) {
        let read = Arguments(arguments)
        switch tool {
        case .do:
            let words = try read.text("task", limit: Self.maxTaskLength)
            let app = try read.optionalText("app")
            let expect = try read.statements("expect", required: false)
            guard expect.isEmpty || app != nil else {
                throw AgentProblem("`expect` needs `app`, to know which window to look at when the task is over.")
            }
            self = .run(AgentTask(words: words, app: app, expect: expect))
        case .steps:
            let app = try read.text("app", limit: Self.maxStatementLength)
            let plan = try AgentSteps.plan(from: arguments["steps"])
            self = .run(AgentTask(words: AgentSteps.words(for: plan), app: app, plan: plan,
                                  expect: try read.statements("expect", required: false)))
        case .check:
            self = .check(app: try read.text("app", limit: Self.maxStatementLength),
                          window: try read.optionalText("window"),
                          statements: try read.statements("statements", required: true),
                          within: try read.seconds("within", limit: Self.maxWithin))
        case .see:
            self = .see(app: try read.text("app", limit: Self.maxStatementLength), window: try read.optionalText("window"))
        case .status: self = .status
        case .stop: self = .stop
        }
    }

    /// Reads named arguments, saying which one is wrong and how.
    private struct Arguments {
        let values: [String: MCPValue]
        init(_ values: [String: MCPValue]) { self.values = values }

        func optionalText(_ name: String) throws(AgentProblem) -> String? {
            switch values[name] {
            case nil, .null: return nil
            case .string(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            default: throw AgentProblem("`\(name)` must be text.")
            }
        }

        func text(_ name: String, limit: Int) throws(AgentProblem) -> String {
            guard let text = try optionalText(name) else { throw AgentProblem("`\(name)` is missing.") }
            guard text.count <= limit else { throw AgentProblem("`\(name)` is too long (at most \(limit) characters).") }
            return text
        }

        /// Part of a second counts as a whole one, and more than the limit as the limit.
        func seconds(_ name: String, limit: Int) throws(AgentProblem) -> Int {
            switch values[name] {
            case nil, .null: return 0
            case .int(let seconds): return Int(min(max(seconds, 0), Int64(limit)))
            case .number(let seconds) where seconds.isFinite: return Int(min(max(seconds.rounded(.up), 0), Double(limit)))
            default: throw AgentProblem("`\(name)` must be a number of seconds.")
            }
        }

        func statements(_ name: String, required: Bool) throws(AgentProblem) -> [String] {
            let raw: [MCPValue]
            switch values[name] {
            case nil, .null: raw = []
            // One statement on its own is as clear as a list of one.
            case .string(let text): raw = [.string(text)]
            case .array(let items): raw = items
            default: throw AgentProblem("`\(name)` must be a list of statements.")
            }
            var statements: [String] = []
            for item in raw {
                guard let text = item.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                    throw AgentProblem("Every item of `\(name)` must be a plain statement, such as \"the Save button is disabled\".")
                }
                guard text.count <= AgentCall.maxStatementLength else {
                    throw AgentProblem("A statement in `\(name)` is too long (at most \(AgentCall.maxStatementLength) characters). "
                                       + "Say one fact in each.")
                }
                statements.append(text)
            }
            guard !required || !statements.isEmpty else { throw AgentProblem("`\(name)` is missing.") }
            guard statements.count <= AgentCall.maxStatements else {
                throw AgentProblem("`\(name)` takes at most \(AgentCall.maxStatements) statements at a time.")
            }
            return statements
        }
    }
}

/// The exact steps an agent lists, as the plan the Pilot runs.
enum AgentSteps {
    enum Kind: String, CaseIterable {
        case click, doubleClick = "double_click", rightClick = "right_click", type, key, scroll, wait
    }

    static func plan(from value: MCPValue?) throws(AgentProblem) -> Plan {
        guard let items = value?.array, !items.isEmpty else {
            throw AgentProblem("`steps` must be a list such as [{\"action\": \"click\", \"target\": \"the Save button\"}].")
        }
        guard items.count <= AgentCall.maxSteps else {
            throw AgentProblem("`steps` takes at most \(AgentCall.maxSteps) steps at a time.")
        }
        var steps: [Step] = []
        for (index, item) in items.enumerated() { steps.append(try step(item, number: index + 1)) }
        do {
            return try Plan(steps: steps).validated(maxSteps: AgentCall.maxSteps)
        } catch {
            throw AgentProblem("Superdive can't run these steps: \(error).")
        }
    }

    private static func step(_ item: MCPValue, number: Int) throws(AgentProblem) -> Step {
        func problem(_ text: String) -> AgentProblem { AgentProblem("Step \(number): \(text) Nothing was done.") }
        func text(_ name: String) throws(AgentProblem) -> String? {
            switch item[name] {
            case nil, .null: return nil
            case .string(let text): return text
            default: throw problem("`\(name)` must be text.")
            }
        }
        let names = Kind.allCases.map(\.rawValue).joined(separator: ", ")
        guard let action = try text("action") else { throw problem("`action` is missing (one of \(names)).") }
        guard let kind = Kind(rawValue: action.lowercased().replacingOccurrences(of: "-", with: "_")) else {
            throw problem("there is no action \"\(action.prefix(40))\" (use one of \(names)).")
        }
        func isBlank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let target = try text("target"), expect = try text("expect").flatMap { isBlank($0) ? nil : $0 }
        func needsTarget() throws(AgentProblem) -> String {
            guard let target, !isBlank(target) else {
                throw problem("`target` is missing: say what to click as it looks on screen.")
            }
            return target
        }
        switch kind {
        case .click: return Step(kind: .click, target: try needsTarget(), doneWhen: expect)
        case .doubleClick: return Step(kind: .doubleClick, target: try needsTarget(), doneWhen: expect)
        case .rightClick: return Step(kind: .rightClick, target: try needsTarget(), doneWhen: expect)
        case .type:
            guard let typed = try text("text"), !typed.isEmpty else { throw problem("`text` is missing.") }
            guard typed.count <= AgentCall.maxTextLength else {
                throw problem("`text` is too long (at most \(AgentCall.maxTextLength) characters).")
            }
            return Step(kind: .type, target: target, text: typed, doneWhen: expect)
        case .key:
            guard let keys = try text("keys") else { throw problem("`keys` is missing, such as \"cmd+s\" or \"return\".") }
            guard let chord = KeyChord(parsing: keys) else { throw problem("Superdive can't press \"\(keys.prefix(40))\".") }
            return Step(kind: .key, keys: chord.description, doneWhen: expect)
        case .scroll:
            let direction = try text("direction") ?? "down"
            guard let direction = ScrollDirection(rawValue: direction.lowercased()) else {
                throw problem("`direction` must be up, down, top or bottom.")
            }
            return Step(kind: .scroll, target: target, direction: direction, doneWhen: expect)
        case .wait:
            guard let expect else { throw problem("`expect` is missing: say what to wait for.") }
            return Step(kind: .wait, doneWhen: expect)
        }
    }

    /// The steps in words, for the HUD, and for the Pilot to know what was asked for.
    static func words(for plan: Plan) -> String {
        let shown = plan.steps.prefix(12).map { step in
            step.kind == .type ? Step(kind: .type, target: step.target, text: step.text.map { String($0.prefix(60)) }).summary
                : step.summary
        }
        let more = plan.steps.count - shown.count
        return shown.joined(separator: ". ") + (more > 0 ? ". And \(more) more steps." : ".")
    }
}

/// What a coding agent's run of the Pilot is for. With one, the Pilot keeps everything of the user's out of it (earlier
/// tasks, memory, computer audio, saved steps, the Mac's own commands), stays out of private apps, and works behind the
/// user's windows when it can.
public struct AgentScope: Sendable, Equatable {
    /// The app the task is for, already found. Nil: the one in front.
    public var app: AppInfo?
    /// Run exactly the preset plan: the first step that fails ends the task, with no Brain and nothing added.
    public var stepsOnly: Bool

    public init(app: AppInfo? = nil, stepsOnly: Bool = false) {
        self.app = app
        self.stepsOnly = stepsOnly
    }
}
