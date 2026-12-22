import Foundation
import Synchronization
import enum SuperdiveCore.DictationInsertion
import struct SuperdiveCore.DictatedPiece
import struct SuperdiveCore.DictationPlace
import enum SuperdiveCore.DictationReplacement
import struct SuperdiveCore.DictationSpot
import enum SuperdiveCore.DictationStanding
import protocol SuperdiveCore.DictationTyping

/// Where dictated words go: the HUD's own text field when the user is typing in it, and otherwise the field they are in,
/// `elsewhere`.
///
/// The HUD's text is the model's (`HUDModel.draft`), so it is changed there: the HUD lets none of Superdive's own keys
/// through, a paste included. The words go after what is typed.
final class HUDDictationField: DictationTyping {
    private let elsewhere: any DictationTyping
    private let hud: @MainActor @Sendable () -> HUDModel?
    private let began = Mutex(false)
    private static let pid = ProcessInfo.processInfo.processIdentifier
    /// Tells it from any field Accessibility knows.
    private static let field: UInt = .max

    init(elsewhere: any DictationTyping, hud: @escaping @MainActor @Sendable () -> HUDModel?) {
        self.elsewhere = elsewhere
        self.hud = hud
    }

    /// The dictation under way began in the HUD's text field. One that began elsewhere stays there: its last words may
    /// come seconds after the field was opened, and aren't part of what is typed in it.
    var beganInHUD: Bool {
        get { began.withLock { $0 } }
        set { began.withLock { $0 = newValue } }
    }

    func isSecure() async -> Bool {
        if await inHUD({ _ in true }) != nil { return false }
        return await elsewhere.isSecure()
    }

    /// Without the caret: what the user types in it meanwhile is no reason to leave their words out.
    func spot() async -> DictationSpot? {
        if let spot = await inHUD({ _ in DictationSpot(pid: Self.pid, field: Self.field) }) { return spot }
        return await elsewhere.spot()
    }

    func keep(_ text: String) async { await elsewhere.keep(text) }

    func type(_ text: String, continues: Bool) async -> DictationInsertion {
        let inserted = await inHUD { hud -> DictationInsertion in
            let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = words.first else { return .empty }
            let sticks = hud.draft.last?.isWhitespace ?? true || ".,!?;:)]}".contains(first)
            return Self.append(sticks ? words : " " + words, to: hud)
        }
        if let inserted { return inserted }
        return await elsewhere.type(text, continues: continues)
    }

    func breakLine(_ text: String) async -> DictationInsertion {
        if let inserted = await inHUD({ Self.append(text, to: $0) }) { return inserted }
        return await elsewhere.breakLine(text)
    }

    func standing(of piece: DictatedPiece) async -> DictationStanding {
        if let stands = await inHUD({ Self.stands(piece, in: $0) }) { return stands ? .stands : .changed }
        return await elsewhere.standing(of: piece)
    }

    func replace(_ piece: DictatedPiece, with text: String) async -> DictationReplacement {
        let replaced = await inHUD { hud -> DictationReplacement in
            guard Self.stands(piece, in: hud) else { return .refused(.changed) }
            hud.draft = hud.draft.dropLast(piece.text.count) + text
            return .replaced(DictatedPiece(text: text, place: piece.place))
        }
        if let replaced { return replaced }
        return await elsewhere.replace(piece, with: text)
    }

    /// Nil when the words don't go into the HUD's field now. Any other dictation doesn't wait for the main actor.
    private func inHUD<Result: Sendable>(_ body: @MainActor @Sendable (HUDModel) -> Result) async -> Result? {
        guard beganInHUD else { return nil }
        return await MainActor.run { hud().flatMap { $0.takesDictation ? body($0) : nil } }
    }

    @MainActor private static func append(_ text: String, to hud: HUDModel) -> DictationInsertion {
        // The user closed the field and dropped what was in it: these were a part of that.
        guard hud.lateWords != .dropped else { return .empty }
        let place = DictationPlace(pid: pid, field: field, location: hud.draft.utf16.count)
        hud.draft += text
        return .inserted(DictatedPiece(text: text, place: place), appName: nil)
    }

    /// It was typed here, and still ends the text.
    @MainActor private static func stands(_ piece: DictatedPiece, in hud: HUDModel) -> Bool {
        piece.place?.field == field && hud.draft.hasSuffix(piece.text)
    }
}
