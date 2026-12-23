import SwiftUI

/// Settings › Answering by voice: whether a review card takes a spoken answer (`SpokenReview`).
struct VoiceReviewSettingsSection: View {
    @Bindable var settings: SettingsStore

    var body: some View {
        Section {
            Toggle("Answer review cards by voice", isOn: $settings.app.voiceReviews)
                .help("On: say what the card says, such as “send it” or “no”. Off: only a click approves a card, and Cancel or Escape declines it.")
        } header: {
            Text("Answering by voice")
        } footer: {
            Text(Self.footer)
        }
    }

    static let footer = "“No” cancels any card. Only the words on the card go ahead, never “yes” or “ok”. Payments, deleting several items, calls, sensitive data, Terminal, password managers, System Settings, apps you hid, steps you didn’t ask for, and what a coding agent, a schedule or a watch asked for always need a click. Superdive doesn’t know whose voice it hears."
}
