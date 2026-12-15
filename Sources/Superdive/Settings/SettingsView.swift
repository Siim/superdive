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
        } header: {
            Text("Staying in control")
        } footer: {
            Text(approvalIsCountdown.wrappedValue
                 ? "Escape, Cancel or touching the mouse stops the countdown. Steps in a re-plan, Terminal, password managers and System Settings always ask."
                 : "Superdive shows what it's about to do and waits for you. Return never approves. \(settings.app.cursorSpeed.detail)")
        }
    }

    private var listeningSection: some View {
        Section {
            Toggle("Listen to computer audio", isOn: $settings.app.listenToComputerAudio)
        } header: {
            Text("Listening")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let problem = computerAudioProblem(), !settings.app.listenToComputerAudio {
                    Text(problem).foregroundStyle(.red)
                }
                Text("Lets you say “reply to what she just said”. What the computer says is transcribed by ElevenLabs and kept in memory for 5 minutes only. Turning this off forgets it.")
            }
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
            Text("Talk starts or stops listening, and stops a running task. Press it again before you speak to minimize the panel to the orb, or to bring it back. Type opens the text field.")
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
            Button("Reset to defaults") { settings.resetThresholds() }
        }
        .padding(.vertical, 4)
    }

    private var timeLimit: Binding<Int> {
        Binding(get: { Int(settings.pilot.timeLimit.components.seconds) },
                set: { settings.pilot.timeLimit = .seconds($0) })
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
