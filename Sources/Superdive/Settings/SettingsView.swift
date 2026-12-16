import SuperdiveCore
import SuperdiveMac
import SwiftUI

/// Settings, saved as you change them (UserDefaults, Codable).
struct SettingsView: View {
    @Bindable var settings: SettingsStore
    let shortcutProblem: (Shortcut, HotKeyCenter.Slot) -> String?
    let recordingShortcut: (Bool) -> Void
    /// Why computer audio went off although it was turned on.
    var computerAudioProblem: () -> String? = { nil }
    @State private var advanced = false

    var body: some View {
        Form {
            instructionsSection
            brainSection
            jevSection
            controlSection
            backgroundSection
            listeningSection
            shortcutsSection
            appSection
            Section {
                DisclosureGroup("Advanced thresholds", isExpanded: $advanced) {
                    ThresholdsView(settings: settings)
                }
                Toggle("Show the debug strip in the HUD", isOn: $settings.app.showDebugStrip)
                    .help("Last decision's observe, reflex and act times, the Brain's wait for its first step, and the task's Jev usage")
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(maxHeight: .infinity)
    }

    // MARK: Custom instructions

    private var instructionsSection: some View {
        Section {
            TextEditor(text: $settings.app.customInstructions)
                .font(.body)
                .frame(minHeight: 72, maxHeight: 140)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(alignment: .topLeading) {
                    if settings.app.customInstructions.isEmpty {
                        Text("For example: Use Apple Mail for email.")
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("Custom instructions")
        } header: {
            Text("Custom instructions")
        } footer: {
            HStack(alignment: .firstTextBaseline) {
                Text("How you like things done. Superdive follows them in every new task unless you ask otherwise.")
                Spacer()
                Text("\(settings.app.customInstructions.count)/\(AppPreferences.customInstructionsLimit)")
                    .monospacedDigit()
            }
        }
    }

    // MARK: Brain

    private var brainSection: some View {
        Section {
            Picker("Brain", selection: Binding(get: { settings.service.brain }, set: { settings.selectHarness($0) })) {
                ForEach(HarnessKind.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            SuggestedField(title: "Model", text: $settings.service.brainModel,
                           suggestions: BrainFactory.suggestedModels(for: settings.service.brain))
            let efforts = BrainFactory.efforts[settings.service.brain] ?? []
            if efforts.isEmpty {
                LabeledContent("Effort") { Text("Not used by \(settings.service.brain.label)").foregroundStyle(.secondary) }
            } else {
                SuggestedField(title: "Effort", text: $settings.service.brainEffort, suggestions: efforts)
            }
        } header: {
            Text("Brain")
        } footer: {
            Text("The Brain plans multi-step tasks and writes the text Superdive types. It runs through the CLI you're signed in to.")
        }
    }

    private var jevSection: some View {
        Section("Jev") {
            SuggestedField(title: "Model", text: $settings.service.jevModel, suggestions: ["jev-1.14.0"])
                .help("Pinned, so an alias update can't change behaviour silently")
            Stepper(value: $settings.service.framesPerSecond, in: 5...60, step: 1) {
                LabeledContent("Screen frames per second", value: "\(settings.service.framesPerSecond)")
            }
        }
    }

    // MARK: Control

    private var approvalIsCountdown: Binding<Bool> {
        Binding(get: {
            if case .countdown = settings.pilot.approval { return true }
            return false
        }, set: { countdown in
            settings.pilot.approval = countdown ? .countdown(seconds: 8) : .explicit
        })
    }

    private var countdownSeconds: Binding<Int> {
        Binding(get: {
            if case .countdown(let seconds) = settings.pilot.approval { return seconds }
            return 8
        }, set: { settings.pilot.approval = .countdown(seconds: $0) })
    }

    private var controlSection: some View {
        Section {
            Picker("Before sending, deleting, paying or posting", selection: approvalIsCountdown) {
                Text("Ask me every time").tag(false)
                Text("Count down, then go ahead").tag(true)
            }
            .pickerStyle(.radioGroup)
            if approvalIsCountdown.wrappedValue {
                Stepper(value: countdownSeconds, in: 3...30) {
                    LabeledContent("Countdown", value: "\(countdownSeconds.wrappedValue) s")
                }
            }
            Picker("Cursor speed", selection: $settings.app.cursorSpeed) {
                ForEach(CursorSpeed.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Toggle("Go on by itself after I let go of the mouse", isOn: $settings.app.autoResume)
                .help("Off: after you take over, Superdive waits for Resume. On: once you let go of the mouse and keyboard, the HUD counts down and Superdive looks at the screen again and goes on. Touching the mouse or keyboard during the countdown cancels it, and Superdive waits for Resume.")
            if settings.app.autoResume {
                Stepper(value: $settings.app.autoResumeSeconds, in: AutoResume.secondsRange) {
                    LabeledContent("After", value: "\(settings.app.autoResumeSeconds) s without input")
                }
            }
        } header: {
            Text("Staying in control")
        } footer: {
            Text(approvalIsCountdown.wrappedValue
                 ? "Escape, Cancel or touching the mouse stops the countdown. Steps in a re-plan, deleting several files, Terminal, password managers and System Settings always ask."
                 : "Superdive shows what it's about to do and waits for you. Return never approves. \(settings.app.cursorSpeed.detail)")
        }
    }

    // MARK: Background mode

    private var backgroundSection: some View {
        Section {
            Toggle("Work in the background when possible", isOn: $settings.pilot.backgroundModeEnabled)
                .help("Act in another app's window behind yours using Accessibility, so you keep your pointer and keyboard.")
            Toggle("Use private event routing for clicks", isOn: $settings.pilot.allowPrivateBackgroundClicks)
                .disabled(!settings.pilot.backgroundModeEnabled)
                .help("Allow background clicks on native controls without Accessibility press, after the launch self-test passes.")
            AlwaysInFrontEditor(apps: $settings.pilot.alwaysInFrontApps)
        } header: {
            Text("Background mode")
        } footer: {
            Text("Off by default. Sensitive apps, games and Screen Sharing always stay in front. Steps that need the app in front (right-click, drag, hover, menus, or document shortcuts like Save and Undo) ask before bringing it forward.")
        }
    }

    private var listeningSection: some View {
        Section {
            Picker("Voice", selection: $settings.app.voiceMode) {
                ForEach(VoiceMode.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .help(voiceModeHelp)
            Picker("Language", selection: $settings.app.voiceLanguage) {
                Text("Same as the Mac (\(VoiceRouting.languageCode(setting: "") ?? "auto"))").tag("")
                Text("Detect automatically").tag(VoiceRouting.autoLanguage)
                ForEach(VoiceRouting.languages, id: \.code) { Text($0.name).tag($0.code) }
            }
            .help("Telling ElevenLabs the language makes the first words come out right and commits sooner.")
            Toggle("Listen to computer audio", isOn: $settings.app.listenToComputerAudio)
        } header: {
            Text("Listening")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let problem = computerAudioProblem(), !settings.app.listenToComputerAudio {
                    Text(problem).foregroundStyle(.red)
                }
                Text(voiceModeHelp)
                Text("Lets you say “reply to what she just said”. What the computer says is transcribed by ElevenLabs and kept in memory for 5 minutes only. Turning this off forgets it.")
            }
        }
    }

    private var voiceModeHelp: String {
        switch settings.app.voiceMode {
        case .openMic:
            "The mic stays open while you work. Only speech leaves the Mac, Superdive ignores what isn't said to it, and the mic closes after a minute of silence or when the screen locks."
        case .wakePhrase:
            "The mic stays open, but only sentences that start with “Superdive” are acted on. Good for calls."
        case .pushToTalk:
            "Talk opens the mic for one request: press it again to send, or hold it while you speak and let go. Good for noisy rooms."
        }
    }

    private var shortcutsSection: some View {
        Section("Shortcuts") {
            LabeledContent("Talk") {
                ShortcutRecorder(title: "Talk", shortcut: $settings.app.talkShortcut,
                                 problem: { shortcutProblem($0, .talk) }, onRecording: recordingShortcut)
            }
            LabeledContent("Type") {
                ShortcutRecorder(title: "Type", shortcut: $settings.app.typeShortcut,
                                 problem: { shortcutProblem($0, .type) }, onRecording: recordingShortcut)
            }
            Text(SetupCopy.shortcutRoles)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var appSection: some View {
        Section {
            Toggle("Show in Dock", isOn: $settings.app.showInDock)
        } header: {
            Text("Dock")
        } footer: {
            Text("Click the Dock icon to start talking. Its menu has Talk, Type, Send Feedback… and Settings. Off, Superdive lives in the menu bar only.")
        }
    }
}

/// A text field with a menu of suggested values. Free text stays allowed.
struct SuggestedField: View {
    let title: String
    @Binding var text: String
    let suggestions: [String]

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                TextField(title, text: $text, prompt: Text(suggestions.first ?? ""))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 180)
                    .accessibilityLabel(title)
                Menu {
                    ForEach(suggestions, id: \.self) { suggestion in
                        Button(suggestion) { text = suggestion }
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Suggested \(title.lowercased())s")
            }
        }
    }
}

/// The Pilot's thresholds and limits.
struct ThresholdsView: View {
    @Bindable var settings: SettingsStore
    /// The slow-typing list as typed: written back as bundle IDs on every change, never rewritten while typing.
    @State private var slowTyping = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ThresholdSlider(title: "Act when the target is visible at", value: $settings.pilot.visibleThreshold)
            ThresholdSlider(title: "Act when the box confidence is at", value: $settings.pilot.boxConfidence)
            ThresholdSlider(title: "Act when the screen is ready at", value: $settings.pilot.readyThreshold)
            ThresholdSlider(title: "A step is done at", value: $settings.pilot.doneThreshold)
            ThresholdSlider(title: "A step is clearly not done below", value: $settings.pilot.notDoneThreshold)
            ThresholdSlider(title: "Ask before steps whose risk is at least", value: $settings.pilot.riskThreshold)
            ThresholdSlider(title: "Skip the Brain when the route is at", value: $settings.pilot.routeThreshold)
            ThresholdSlider(title: "… and “one action only” is at", value: $settings.pilot.singleThreshold)
            Stepper(value: $settings.pilot.maxSteps, in: 1...50) {
                LabeledContent("Step budget", value: "\(settings.pilot.maxSteps)")
            }
            Stepper(value: timeLimit, in: 30...600, step: 30) {
                LabeledContent("Time limit", value: "\(timeLimit.wrappedValue) s")
            }
            Stepper(value: $settings.pilot.maxReplans, in: 0...5) {
                LabeledContent("Re-plans", value: "\(settings.pilot.maxReplans)")
            }
            LabeledContent("Type slowly in") {
                TextField("Bundle IDs", text: $slowTyping, prompt: Text("com.example.app, …"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Apps to type slowly in")
                    .onAppear { slowTyping = settings.pilot.slowTypingApps.joined(separator: ", ") }
                    .onChange(of: slowTyping) { _, text in settings.pilot.slowTypingApps = Self.bundleIDs(in: text) }
            }
            .help("Apps that drop characters typed at full speed get one character every 20 ms.")
            Button("Reset to defaults") { settings.resetThresholds() }
        }
        .padding(.vertical, 4)
    }

    private var timeLimit: Binding<Int> {
        Binding(get: { Int(settings.pilot.timeLimit.components.seconds) },
                set: { settings.pilot.timeLimit = .seconds($0) })
    }

    /// The bundle IDs in `text`, separated by commas or spaces.
    static func bundleIDs(in text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }
}

struct ThresholdSlider: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(value.formatted(.number.precision(.fractionLength(2)))).monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.callout)
            Slider(value: $value, in: 0...1, step: 0.05)
                .accessibilityLabel(title)
                .accessibilityValue(value.formatted(.number.precision(.fractionLength(2))))
        }
    }
}

/// User-editable list of bundle IDs or app names that always run in front even when background mode is on.
struct AlwaysInFrontEditor: View {
    @Binding var apps: [String]
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Always in front") {
                HStack(spacing: 6) {
                    TextField("App name or bundle ID", text: $draft, prompt: Text("e.g. Safari or com.example.app"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addDraft)
                        .accessibilityLabel("Always in front app name or bundle ID")
                    Button("Add", action: addDraft)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .help("Bundle IDs or app names that always run in front, even with background mode enabled.")
            if !apps.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(apps, id: \.self) { app in
                        HStack(spacing: 8) {
                            Text(app)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Button {
                                apps = AlwaysInFrontList.removing(app, from: apps)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(app)")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.quaternary.opacity(0.5)))
                    }
                }
            }
        }
    }

    private func addDraft() {
        let updated = AlwaysInFrontList.adding(draft, to: apps)
        apps = updated
        draft = ""
    }
}
