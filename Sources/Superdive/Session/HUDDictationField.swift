import Foundation
import enum SuperdiveCore.DictationInsertion
import struct SuperdiveCore.DictatedPiece
import struct SuperdiveCore.DictationPlace
import enum SuperdiveCore.DictationReplacement
import struct SuperdiveCore.DictationSpot
import enum SuperdiveCore.DictationStanding
import protocol SuperdiveCore.DictationTyping

/// Where dictated words go: the HUD's own text field while the user is typing in it, and otherwise the field they are in,
/// `elsewhere`.
///
/// The HUD's text is the model's (`HUDModel.draft`), so it is changed there: the HUD lets none of Superdive's own keys
/// through, a paste included. The words go after what is typed.
@MainActor
final class HUDDictationField: DictationTyping {
    private let elsewhere: any DictationTyping
    private let hud: () -> HUDModel?
    private static let pid = ProcessInfo.processInfo.processIdentifier
    /// Tells it from any field Accessibility knows.
    private static let field: UInt = .max

    init(elsewhere: any DictationTyping, hud: @escaping () -> HUDModel?) {
        self.elsewhere = elsewhere
        self.hud = hud
    }

    private var open: HUDModel? { hud().flatMap { $0.takesDictation ? $0 : nil } }

    func isSecure() async -> Bool { open == nil ? await elsewhere.isSecure() : false }

    /// Without the caret: what the user types in it meanwhile is no reason to leave their words out.
    func spot() async -> DictationSpot? {
        open == nil ? await elsewhere.spot() : DictationSpot(pid: Self.pid, field: Self.field)
    }

    func keep(_ text: String) async { await elsewhere.keep(text) }

    func type(_ text: String, continues: Bool) async -> DictationInsertion {
        guard let open else { return await elsewhere.type(text, continues: continues) }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = words.first else { return .empty }
        let sticks = open.draft.last?.isWhitespace ?? true || ".,!?;:)]}".contains(first)
        return .inserted(append(sticks ? words : " " + words, to: open), appName: nil)
    }

    func breakLine(_ text: String) async -> DictationInsertion {
        guard let open else { return await elsewhere.breakLine(text) }
        return .inserted(append(text, to: open), appName: nil)
    }

    func standing(of piece: DictatedPiece) async -> DictationStanding {
        guard let open else { return await elsewhere.standing(of: piece) }
        return stands(piece, in: open) ? .stands : .changed
    }

    func replace(_ piece: DictatedPiece, with text: String) async -> DictationReplacement {
        guard let open else { return await elsewhere.replace(piece, with: text) }
        guard stands(piece, in: open) else { return .refused(.changed) }
        open.draft = open.draft.dropLast(piece.text.count) + text
        return .replaced(DictatedPiece(text: text, place: piece.place))
    }

    private func append(_ text: String, to hud: HUDModel) -> DictatedPiece {
        let place = DictationPlace(pid: Self.pid, field: Self.field, location: hud.draft.utf16.count)
        hud.draft += text
        return DictatedPiece(text: text, place: place)
    }

    /// It was typed here, and still ends the text.
    private func stands(_ piece: DictatedPiece, in hud: HUDModel) -> Bool {
        piece.place?.field == Self.field && hud.draft.hasSuffix(piece.text)
    }
}
