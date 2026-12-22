import Foundation

/// A language dictation can type in, or translate what it typed into.
public struct DictationLanguage: Sendable, Equatable, Identifiable {
    /// ISO 639-1.
    public let code: String
    /// In English, for the HUD, Settings and the model.
    public let name: String
    /// As in "inglise keeles", "inglise keelde".
    let estonian: String

    public var id: String { code }

    public static let all: [DictationLanguage] = [
        .init(code: "en", name: "English", estonian: "inglise"), .init(code: "et", name: "Estonian", estonian: "eesti"),
        .init(code: "da", name: "Danish", estonian: "taani"), .init(code: "nl", name: "Dutch", estonian: "hollandi"),
        .init(code: "fi", name: "Finnish", estonian: "soome"), .init(code: "fr", name: "French", estonian: "prantsuse"),
        .init(code: "de", name: "German", estonian: "saksa"), .init(code: "it", name: "Italian", estonian: "itaalia"),
        .init(code: "ja", name: "Japanese", estonian: "jaapani"), .init(code: "ko", name: "Korean", estonian: "korea"),
        .init(code: "lv", name: "Latvian", estonian: "läti"), .init(code: "lt", name: "Lithuanian", estonian: "leedu"),
        .init(code: "no", name: "Norwegian", estonian: "norra"), .init(code: "pl", name: "Polish", estonian: "poola"),
        .init(code: "pt", name: "Portuguese", estonian: "portugali"), .init(code: "ru", name: "Russian", estonian: "vene"),
        .init(code: "es", name: "Spanish", estonian: "hispaania"), .init(code: "sv", name: "Swedish", estonian: "rootsi"),
        .init(code: "uk", name: "Ukrainian", estonian: "ukraina"), .init(code: "zh", name: "Chinese", estonian: "hiina"),
    ]

    private init(code: String, name: String, estonian: String) {
        self.code = code
        self.name = name
        self.estonian = estonian
    }

    /// Nil for "" (type what is said) and for a code this build doesn't know.
    public init?(code: String) {
        guard let known = Self.all.first(where: { $0.code == code }) else { return nil }
        self = known
    }
}
