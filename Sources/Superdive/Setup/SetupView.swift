import AppKit
import SuperdiveMac
import SwiftUI
import enum SuperdiveCore.ReflexBackend
import enum SuperdiveCore.StartupVisionPromptPolicy

/// U7: a 480 pt window. One row per permission and key, each checked on its own, with live status.
struct SetupView: View {
    let permissions: PermissionCenter
    let keys: KeyCenter
    @Bindable var settings: SettingsStore
    /// Live state of on-device Apple Silicon MLX vision models.
    var visionState = LocalVisionUIState()
    /// Opens the startup Vision Model download assistant window.
    var openVisionSetup: () -> Void = {}
    /// Live state of on-device speech recognition models (Superscribe Lite / sherpa-onnx).
    var speechState = LocalSpeechUIState()
    /// Why a shortcut can't be used for a slot (the same check as Settings), or nil.
    let shortcutProblem: (Shortcut, HotKeyCenter.Slot) -> String?
    let recordingShortcut: (Bool) -> Void
    /// Whether a task is under way: Try it then waits, as a request would correct that task.
    let taskRunning: () -> Bool
    let tryIt: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                ForEach(SetupStep.allCases, id: \.self) { step in
                    SetupSection(title: step.title, footnote: step.footnote) { content(of: step) }
                }
                PrivacyNote()
                Text(SetupCopy.backgroundNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                tryRow
            }
            .padding(20)
        }
        .frame(width: 480)
        .frame(maxHeight: .infinity)
        .onAppear { permissions.refresh(); permissions.startPolling(); keys.reload(); speechState.refresh() }
        .onDisappear { permissions.stopPolling() }
    }

    @ViewBuilder
    private func content(of step: SetupStep) -> some View {
        switch step {
        case .permissions:
            let rows = Permission.setupRows.filter(\.isRequired)
            ForEach(rows, id: \.self) { permission in
                PermissionRow(permission: permission, status: permissions.status(permission),
                              reopen: permission == .screenRecording
                                  && permissions.askedThisLaunch.contains(permission) ? permissions.reopen : nil) {
                    permissions.openSettings(for: permission)
                }
                if permission != rows.last { Divider() }
            }
        case .keys:
            localVisionSetupRow
            Divider()
            ForEach(KeyKind.allCases.filter(\.isRequired), id: \.self) { kind in
                KeyRow(kind: kind, entry: keys.entry(kind), keys: keys)
            }
        case .shortcuts:
            // G23: the shortcut is picked here, with the same recorder and conflict check as Settings.
            ShortcutSetupRow(title: "Talk", detail: SetupCopy.talkDetail, symbol: "mic",
                             shortcut: $settings.app.talkShortcut, problem: { shortcutProblem($0, .talk) },
                             onRecording: recordingShortcut)
            Divider()
            ShortcutSetupRow(title: "Type", detail: SetupCopy.typeDetail, symbol: "keyboard",
                             shortcut: $settings.app.typeShortcut, problem: { shortcutProblem($0, .type) },
                             onRecording: recordingShortcut)
            Divider()
            ShortcutSetupRow(title: "Dictate", detail: SetupCopy.dictateDetail, symbol: "text.cursor",
                             shortcut: $settings.app.dictateShortcut, problem: { shortcutProblem($0, .dictate) },
                             onRecording: recordingShortcut)
        case .voice:
            // U7: the microphone and ElevenLabs wait until voice is used; Superdive asks for them then.
            ForEach(Permission.setupRows.filter { !$0.isRequired }, id: \.self) { permission in
                PermissionRow(permission: permission, status: permissions.status(permission)) {
                    permissions.openSettings(for: permission)
                }
                Divider()
            }
            SetupLocalSpeechRow(settings: settings, speechState: speechState)
            Divider()
            ForEach(KeyKind.allCases.filter(\.isVoiceKey), id: \.self) { kind in
                KeyRow(kind: kind, entry: keys.entry(kind), keys: keys)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: BrandMark.appIcon(size: 48))
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Set up Superdive").font(.title2.weight(.semibold))
                Text("Talk or type, and watch your Mac do it. You can take over at any moment.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var visionIsReady: Bool {
        StartupVisionPromptPolicy.isVisionReady(
            settings: settings.service.localVision,
            installedModelIDs: visionState.installedModelIDs,
            hasJevKey: keys.hasRequiredKeys,
            hasGroqKey: keys.entry(.groq).masked != nil
        )
    }

    private var localVisionSetupRow: some View {
        let local = settings.service.localVision
        let ready = visionIsReady
        let statusText: String = switch local.backend {
        case .localMLX:
            if visionState.areReady(local.requiredMLXModelIDs) {
                "Local Apple Silicon model ready (\(local.mlxProfile.label))"
            } else if visionState.isDownloadingAny {
                "Downloading local vision model…"
            } else if keys.hasRequiredKeys {
                "Using Jev Cloud fallback until local model is downloaded"
            } else {
                "Local vision model not downloaded yet (~\(LocalVisionUIState.formatBytes(local.estimatedDownloadBytes)))"
            }
        case .ollama:
            "Using Ollama server (\(local.ollamaModel))"
        case .groq:
            keys.entry(.groq).masked != nil
                ? "Using Groq Fast Cloud (\(local.groqModel))"
                : "Groq selected (add key in Settings → Vision & Reflexes)"
        case .jev:
            keys.hasRequiredKeys ? "Using Jev Cloud key" : "Jev Cloud selected (add key below)"
        }
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 15))
                .frame(width: 22)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Vision & Reflexes").font(.body.weight(.medium))
                    SetupRoleBadge(text: local.backend == .jev ? "Default" : "Your choice")
                }
                Text("Finds controls on the screen and checks each step. Jev Cloud unless you pick Groq, Local MLX or Ollama.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                StatusLabel(granted: ready, text: statusText)
            }
            Spacer(minLength: 8)
            if local.backend == .localMLX && !visionState.areReady(local.requiredMLXModelIDs) {
                Button(visionState.isDownloadingAny ? "Progress…" : "Download…", action: openVisionSetup)
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
            } else {
                Button("Configure…", action: openVisionSetup)
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }
        }
    }

    private var tryRow: some View {
        let blocker = FirstTask.blocker(ready: permissions.requiredGranted && visionIsReady,
                                        taskRunning: taskRunning())
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Try it").font(.headline)
                Text(blocker ?? FirstTask.ready)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(FirstTask.request, action: tryIt)
                .disabled(blocker != nil)
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .accessibilityHint("Runs a first task that only points, without clicking")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(
            .regular.tint(blocker == nil ? Color.accentColor.opacity(0.08) : nil),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
    }
}

struct SetupSection<Content: View>: View {
    let title: String
    let footnote: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
                .padding(.leading, 2)
            VStack(alignment: .leading, spacing: 12) { content() }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            Text(footnote)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
    }
}

struct PermissionRow: View {
    let permission: Permission
    let status: PermissionStatus
    /// Screen Recording, once asked: macOS applies a new grant after Superdive reopens.
    var reopen: (() -> Void)? = nil
    let open: () -> Void

    /// Only the microphone can say it was refused; the other checks can't tell refused from not asked yet.
    private var refused: Bool { status == .denied && permission == .microphone }
    private var label: String {
        status == .granted ? "Allowed" : refused ? "Not allowed" : "Not set up"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: permission.symbol)
                .font(.system(size: 15))
                .frame(width: 22)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(permission.title).font(.body.weight(.medium))
                    SetupRoleBadge(text: permission.isRequired ? "Required" : "For voice")
                }
                Text(permission.reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                StatusLabel(granted: status == .granted, text: label, warn: refused)
                ForEach(PermissionHelp.items(for: permission, status: status, app: Permissions.appToAdd()),
                        id: \.self) { help in
                    switch help {
                    case .instructions(let text): note(text)
                    case .dragApp(let app): AddAppHelper(permission: permission, app: app)
                    case .outsideApp: note(SetupCopy.outsideApp)
                    }
                }
                if let reopen {
                    HStack(spacing: 6) {
                        Text("Just allowed it? macOS applies it once Superdive reopens.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Reopen", action: reopen)
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .accessibilityHint("Quits and opens Superdive again")
                    }
                }
            }
            Spacer(minLength: 8)
            if status != .granted {
                Button(permission == .microphone && status == .notDetermined ? "Allow…" : "Open Settings", action: open)
                    .buttonStyle(.glass)
                    .accessibilityHint("Opens \(permission.title) in System Settings")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(permission.title), \(label)")
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct StatusLabel: View {
    let granted: Bool
    let text: String
    var warn = false

    var body: some View {
        Label(text, systemImage: granted ? "checkmark.circle.fill" : warn ? "xmark.circle.fill" : "circle.dashed")
            .font(.caption.weight(.medium))
            .foregroundStyle(granted ? Color.green : warn ? Color.red : Color.secondary)
            .labelStyle(.titleAndIcon)
    }
}

private struct SetupRoleBadge: View {
    let text: String
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(.quaternary.opacity(0.45))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        Color.primary.opacity(contrast == .increased ? 0.34 : 0.10),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
            )
    }
}

struct KeyRow: View {
    let kind: KeyKind
    let entry: KeyCenter.Entry
    let keys: KeyCenter
    @State private var replacing = false
    @State private var typed = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(kind.title).font(.body.weight(.medium))
                SetupRoleBadge(text: kind.roleBadge)
                Spacer()
                Text(entry.masked ?? "No key")
                    .font(entry.masked == nil ? .callout : .system(.callout, design: .monospaced))
                    .foregroundStyle(entry.masked == nil ? .secondary : .primary)
                    .accessibilityLabel(entry.masked == nil ? "No key saved" : "Key saved, ending in \(entry.masked!.suffix(4))")
            }
            Text(kind.purpose).font(.callout).foregroundStyle(.secondary)
            if replacing {
                GlassEffectContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        SecureField("Paste or type the \(kind.title) key", text: $typed)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(saveTyped)
                            .accessibilityLabel("New \(kind.title) key")
                            .unsaved(typed)
                        Button("Save", action: saveTyped)
                            .buttonStyle(.glassProminent)
                            .controlSize(.small)
                            .keyboardShortcut(.defaultAction)
                        Button("Cancel") { replacing = false; typed = "" }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    }
                }
            }
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button("Paste") { keys.paste(kind) }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .accessibilityLabel("Paste \(kind.title) key")
                        .accessibilityHint("Saves the \(kind.title) key on the clipboard and tests it")
                    Button("Test") { keys.test(kind) }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .disabled(entry.masked == nil || entry.isTesting)
                        .accessibilityLabel("Test \(kind.title) key")
                    Button(entry.masked == nil ? "Type…" : "Replace…") { replacing = true }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .accessibilityLabel(entry.masked == nil ? "Type \(kind.title) key" : "Replace \(kind.title) key")
                    Spacer()
                    if entry.isTesting { ProgressView().controlSize(.small) }
                }
            }
            if let message = entry.message {
                Label(message, systemImage: entry.isError ? "exclamationmark.triangle.fill"
                      : entry.verified ? "checkmark.circle.fill" : "info.circle")
                    .font(.caption)
                    .foregroundStyle(entry.isError ? Color.red : entry.verified ? Color.green : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func saveTyped() {
        keys.save(typed, for: kind)
        typed = ""
        replacing = false
    }
}

/// U8 and G24: who gets what, before first use, and whose rules apply to it.
struct PrivacyNote: View {
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            Label("Where your data goes", systemImage: "lock.shield").font(.headline)
            ForEach(SetupCopy.privacyNote, id: \.self) { paragraph in
                Text(paragraph)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(shape.fill(.quaternary.opacity(0.32)))
        .overlay(
            shape.strokeBorder(
                Color.primary.opacity(contrast == .increased ? 0.30 : 0.08),
                lineWidth: contrast == .increased ? 1 : 0.5
            )
        )
        .accessibilityElement(children: .combine)
    }
}

/// G23: one shortcut, picked with the recorder Settings uses. A conflict shows under the keys and keeps the old one.
struct ShortcutSetupRow: View {
    let title: String
    let detail: String
    let symbol: String
    @Binding var shortcut: Shortcut
    let problem: (Shortcut) -> String?
    let onRecording: (Bool) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .frame(width: 22)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium))
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            ShortcutRecorder(title: title, shortcut: $shortcut, problem: problem, onRecording: onRecording)
        }
        .accessibilityElement(children: .contain)
    }
}

/// G23: for a permission list Superdive is missing from. The app icon drags into the list in System Settings, and
/// Show in Finder shows the app there and opens the list.
struct AddAppHelper: View {
    let permission: Permission
    let app: URL
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        HStack(alignment: .center, spacing: 10) {
            AppDragSource(app: app)
                .frame(width: 36, height: 36)
                .help("Drag into the \(permission.title) list in System Settings")
                .accessibilityLabel("Superdive app icon")
                .accessibilityHint("Drag it into the \(permission.title) list in System Settings")
            VStack(alignment: .leading, spacing: 2) {
                Text(SetupCopy.dragHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Show in Finder") { Permissions.showForAdding(permission, app: app) }
                    .buttonStyle(.link)
                    .font(.caption)
                    .accessibilityHint("Shows Superdive in Finder and opens \(permission.title) in System Settings")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(shape.fill(.quaternary.opacity(0.28)))
        .overlay(
            shape.strokeBorder(
                Color.secondary.opacity(contrast == .increased ? 0.55 : 0.34),
                style: StrokeStyle(lineWidth: 1, dash: [4, 3])
            )
        )
    }
}

/// The app's icon as a drag source that puts the app's file URL on the pasteboard, as dragging it from Finder does,
/// which is what System Settings' permission lists take.
struct AppDragSource: NSViewRepresentable {
    let app: URL

    func makeNSView(context: Context) -> DragView { DragView(app: app) }

    func updateNSView(_ view: DragView, context: Context) {
        view.app = app
        view.needsDisplay = true
    }

    final class DragView: NSView, NSDraggingSource {
        var app: URL
        /// One drag per press: mouseDragged keeps coming until the session takes over the pointer.
        private var dragging = false

        init(app: URL) {
            self.app = app
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        private var icon: NSImage { NSWorkspace.shared.icon(forFile: app.path) }

        override var intrinsicContentSize: NSSize { NSSize(width: 36, height: 36) }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            icon.draw(in: bounds)
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        // Taken here, so the press starts a drag rather than reaching the window.
        override func mouseDown(with event: NSEvent) { dragging = false }

        override func mouseDragged(with event: NSEvent) {
            guard !dragging else { return }
            dragging = true
            let item = NSDraggingItem(pasteboardWriter: app as NSURL)
            item.setDraggingFrame(bounds, contents: icon)
            beginDraggingSession(with: [item], event: event, source: self)
        }

        func draggingSession(_ session: NSDraggingSession,
                             sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .outsideApplication ? [.copy, .link, .generic] : []
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            dragging = false
        }
    }
}
