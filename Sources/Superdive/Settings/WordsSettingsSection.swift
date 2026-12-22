import SwiftUI
import struct SuperdiveCore.DictationLanguage
import struct SuperdiveCore.Vocabulary

/// Settings › Words: the user's own names and terms, and the language dictation types in.
struct WordsSettingsSection: View {
    @Bindable var settings: SettingsStore
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Section {
            TextEditor(text: $settings.app.vocabulary.text)
                .font(.body)
                .frame(minHeight: 72, maxHeight: 160)
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(shape.fill(Color(nsColor: .textBackgroundColor).opacity(0.48)))
                .overlay(shape
                    .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.35 : 0.10),
                                  lineWidth: contrast == .increased ? 1 : 0.75)
                    .allowsHitTesting(false))
                .overlay(alignment: .topLeading) {
                    if settings.app.vocabulary.text.isEmpty {
                        Text("Superscribe\nhau gas = Haugas")
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("Your names and terms, one per line")
            Picker("Type in", selection: $settings.app.dictationLanguage) {
                Text("Same as spoken").tag("")
                ForEach(DictationLanguage.all) { Text($0.name).tag($0.code) }
            }
            .help("Speak one language and have Dictate type another.")
        } header: {
            Text("Words")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Names and terms, one per line, the way you write them. If one is heard wrong, put what is heard in front: hau gas = Haugas.")
                    Spacer()
                    Text("\(settings.app.vocabulary.count)/\(Vocabulary.maxEntries)").monospacedDigit()
                }
                if settings.app.dictationLanguage.isEmpty {
                    Text("Dictate types what you say. No model sees it.")
                } else {
                    Text("Each sentence you dictate goes to \(settings.dictationModelName) to be translated. If that takes over 3 seconds, your own words go in.")
                }
            }
        }
    }
}
