import Foundation

/// A window of Finder or TextEdit, or a tab of Safari, as `EvalScripts` print it.
struct EvalWindow: Sendable, Equatable {
    var id: String
    /// The folder, the file or the page's address. Empty when it has none.
    var place = ""
    /// What a document says. Only TextEdit's.
    var text = ""
    /// Which of its window's tabs it is, from 1. Only Safari's.
    var tab = 1

    static func all(of app: EvalApp, in reading: String) -> [EvalWindow] {
        EvalJudge.records(reading).map { record in
            let parts = EvalJudge.parts(record)
            let last = parts.count > 2 ? parts[2] : ""
            return EvalWindow(id: parts[0], place: parts.count > 1 ? parts[1] : "", text: app == .textEdit ? last : "",
                              tab: app == .safari ? Int(last) ?? 1 : 1)
        }
    }
}

/// Decides what of all that is open the clean-up closes. The owner's windows are among it, so what isn't surely the run's stays,
/// and is counted for the report.
struct EvalCleanUp {
    /// The run's folder, which every page, file and folder of a task is in.
    var folder: String
    var mark: String
    /// Nobody has come back to the Mac since the task began: what is new is the run's.
    var alone: Bool
    /// The app wasn't open before the run.
    var openedByRun: Bool
    /// What a task types into a document without the run's mark in it.
    var ownTexts: [String]

    /// The windows or tabs to close, the last tab of a window first, and how many stay that the task had, or may have had, a hand in.
    func sort(_ now: [EvalWindow], of app: EvalApp, before: [EvalWindow]) -> (close: [EvalWindow], stay: Int) {
        let known = Set(before.map(\.id))
        var close: [EvalWindow] = [], stay = 0
        for window in now {
            let isNew = !known.contains(window.id), shows = window.place.contains(folder)
            let ours: Bool, touched: Bool
            switch app {
            case .textEdit:
                // Without a file, its words tell.
                let says = window.place.isEmpty && window.text.contains(mark)
                ours = shows || (isNew && says)
                    || (isNew && alone && window.place.isEmpty && (window.text.isEmpty || ownTexts.contains(window.text)))
                touched = isNew || says
            case .safari:
                // With as many tabs as before, a test page in an old window is in a tab of the owner's.
                let more = now.count { $0.id == window.id } > before.count { $0.id == window.id }
                // Safari brings back the owner's own windows when it opens, and may take its time.
                let blank = window.place.isEmpty || window.place.hasPrefix("favorites:") || window.place == "about:blank"
                ours = (shows && more) || (isNew && alone && (blank || !openedByRun))
                touched = isNew || shows
            default:
                ours = isNew && (shows || alone)
                touched = isNew || shows
            }
            if ours { close.append(window) } else if touched { stay += 1 }
        }
        return (close.reversed(), stay)
    }
}
