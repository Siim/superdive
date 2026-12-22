import struct SuperdiveCore.HiddenApp
import enum SuperdiveCore.HiddenAppsCommand
import enum SuperdiveCore.RequestOrigin
import enum SuperdiveCore.SpeechEngine

/// What "hide Signal from Superdive", "stop hiding Signal" and "which apps are hidden from Superdive" come to. Decided
/// here, carried out by the session: hiding at once, showing again only after a click.
enum HiddenAppsAnswer: Equatable {
    case hide([HiddenApp], reply: String)
    /// Show these again if the user says yes on the card.
    case askToShow([HiddenApp])
    case reply(String)
    /// The names on the list, for the screen only: read aloud, they would go to the voice service.
    case list(String)

    /// `hidden`: the list. `front`: the app the user is in. `resolve`: the app on this Mac a name means. Nil: the words
    /// didn't name Superdive or an app this knows, so they mean something else ("unhide the sidebar") and go on as an
    /// ordinary request.
    static func answer(to command: HiddenAppsCommand, in language: HiddenAppsWords, hidden: [HiddenApp], front: HiddenApp?,
                       resolve: (String) -> HiddenApp?) -> HiddenAppsAnswer? {
        switch command {
        case .list:
            return hidden.isEmpty ? .reply(language.noneHidden) : .list(language.list(hidden.map(\.name)))
        case .hide(nil, _):
            guard let front else { return .reply(language.noFrontApp) }
            return hide([front], missing: [], in: language, hidden: hidden)
        case .hide(let name?, let saysSuperdive):
            let (found, missing) = apps(called: name) { resolve($0) }
            guard !found.isEmpty || saysSuperdive else { return nil }
            return hide(found, missing: missing, in: language, hidden: hidden)
        case .show(let name, let saysSuperdive):
            let (found, missing) = apps(called: name) { spelled in
                hidden.first { $0.name.lowercased() == spelled } ?? resolve(spelled)
            }
            let onList = found.filter { app in hidden.contains { $0.covers(app.bundleID) } }
            if !onList.isEmpty {
                return .askToShow(hidden.filter { entry in onList.contains { entry.covers($0.bundleID) } })
            }
            guard saysSuperdive else { return nil }
            return .reply(found.isEmpty ? language.unknown(missing) : language.notHidden(found.map(\.name)))
        }
    }

    private static func hide(_ found: [HiddenApp], missing: [String], in language: HiddenAppsWords,
                             hidden: [HiddenApp]) -> HiddenAppsAnswer {
        guard !found.isEmpty else { return .reply(language.unknown(missing)) }
        let wanted = found.filter { !$0.isSuperdive }
        guard !wanted.isEmpty else { return .reply(language.notItself) }
        let new = wanted.filter { app in !hidden.contains { $0.covers(app.bundleID) } }
        let rest = missing.isEmpty ? "" : " " + language.unknown(missing)
        guard !new.isEmpty else { return .reply(language.alreadyHidden(wanted.map(\.name)) + rest) }
        return .hide(new, reply: language.nowHidden(new.map(\.name)) + rest)
    }

    /// The apps `name` says: one, or several ("signal and whatsapp"). An app whose own name has an "and" in it is one.
    private static func apps(called name: String, resolve: (String) -> HiddenApp?) -> (found: [HiddenApp], missing: [String]) {
        func find(_ name: String) -> HiddenApp? {
            HiddenAppsCommand.spellings(of: name).lazy.compactMap(resolve).first
        }
        if let app = find(name) { return ([app], []) }
        guard let names = HiddenAppsCommand.several(name) else { return ([], [name]) }
        var found: [HiddenApp] = [], missing: [String] = []
        for name in names {
            if let app = find(name) { found.append(app) } else { missing.append(name) }
        }
        return (found, missing)
    }
}

extension HiddenAppsCommand {
    /// Whether the answer may be read aloud, which gives it to the voice service: not with a name in it that the service
    /// hasn't heard, because the request was typed or was heard by a model on this Mac, or only said "this app".
    /// `saidAloud`: said to the voice service (`voiceServiceHeard`).
    func mayReadAnswerAloud(saidAloud: Bool) -> Bool {
        switch self {
        case .hide(nil, _): false
        case .hide, .show: saidAloud
        case .list: true
        }
    }

    /// Whether the voice service has heard a request that came this way: said aloud, with none of it typed, while the service
    /// listens and not a model on this Mac.
    static func voiceServiceHeard(_ origin: RequestOrigin, typedPart: String, engine: SpeechEngine) -> Bool {
        (origin == .openMic || origin == .pushToTalk) && typedPart.isEmpty && engine == .elevenLabs
    }
}

/// What Superdive says about hidden apps, in the language it was asked in.
enum HiddenAppsWords: Equatable {
    case english, estonian

    /// The language of a sentence `HiddenAppsCommand` took: its Estonian forms all have one of these words.
    init(of sentence: String) {
        let words = sentence.lowercased().split { !$0.isLetter }
        let estonian: Set<Substring> = ["peida", "varja", "ära", "näita", "luba", "lase", "lõpeta", "eest", "mis", "millised"]
        self = words.contains(where: estonian.contains) ? .estonian : .english
    }

    func nowHidden(_ names: [String]) -> String {
        switch self {
        case .english: "\(joined(names)) \(names.count == 1 ? "is" : "are") hidden from Superdive now."
        case .estonian: "\(joined(names)) on nüüd Superdive'i eest peidetud."
        }
    }

    func alreadyHidden(_ names: [String]) -> String {
        switch self {
        case .english: "\(joined(names)) \(names.count == 1 ? "is" : "are") already hidden from Superdive."
        case .estonian: "\(joined(names)) on juba Superdive'i eest peidetud."
        }
    }

    func shownAgain(_ names: [String]) -> String {
        switch self {
        case .english: "Superdive can see \(joined(names)) again."
        case .estonian: "\(joined(names)) ei ole enam Superdive'i eest peidetud."
        }
    }

    func staysHidden(_ names: [String]) -> String {
        switch self {
        case .english: "\(joined(names)) \(names.count == 1 ? "stays" : "stay") hidden from Superdive."
        case .estonian: "\(joined(names)) \(names.count == 1 ? "jääb" : "jäävad") Superdive'i eest peidetuks."
        }
    }

    /// A card for this would push away the one a running task may ask with.
    func notDuringTask(_ names: [String]) -> String {
        switch self {
        case .english:
            staysHidden(names) + " Ask again when the task is done, or change it in Settings › Hidden apps."
        case .estonian:
            staysHidden(names) + " Ütle uuesti, kui ülesanne on valmis, või muuda seda seadetes: Settings › Hidden apps."
        }
    }

    func notHidden(_ names: [String]) -> String {
        switch self {
        case .english: "\(joined(names)) \(names.count == 1 ? "isn't" : "aren't") hidden from Superdive."
        case .estonian: "\(joined(names)) ei ole Superdive'i eest peidetud."
        }
    }

    func unknown(_ names: [String]) -> String {
        switch self {
        case .english: "There's no app called \(joined(names)) on this Mac."
        case .estonian: "Selles Macis pole rakendust nimega \(joined(names))."
        }
    }

    func list(_ names: [String]) -> String {
        switch self {
        case .english: "Hidden from Superdive: \(names.joined(separator: ", "))."
        case .estonian: "Superdive'i eest on peidetud: \(names.joined(separator: ", "))."
        }
    }

    var noneHidden: String {
        switch self {
        case .english: "No apps are hidden from Superdive."
        case .estonian: "Ükski rakendus pole Superdive'i eest peidetud."
        }
    }

    var noFrontApp: String {
        switch self {
        case .english: "There's no app in front to hide."
        case .estonian: "Ees pole ühtegi rakendust, mida peita."
        }
    }

    var notItself: String {
        switch self {
        case .english: "Superdive already leaves its own windows out of what it looks at."
        case .estonian: "Superdive jätab oma aknad juba ise vaatamata."
        }
    }

    func joined(_ names: [String]) -> String {
        guard let last = names.last, names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + (self == .english ? " and " : " ja ") + last
    }
}

extension HiddenApp {
    var isSuperdive: Bool { id == "com.haugas.superdive" }
}
