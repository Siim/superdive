import SuperdiveMac
import SwiftUI

/// U7: a 480 pt window. One row per permission and key, each checked on its own, with live status.
struct SetupView: View {
    let permissions: PermissionCenter
    let keys: KeyCenter
    /// Whether a task is under way: Try it then waits, as a request would correct that task.
    let taskRunning: () -> Bool
    let tryIt: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                SetupSection(title: "Permissions", footnote: "Screen Recording, Accessibility and Input Monitoring are needed before Superdive acts; allowing Accessibility usually covers Input Monitoring. Superdive asks for each when it starts, and status updates when you come back from System Settings.") {
                    let rows = Permission.setupRows.filter(\.isRequired)
                    ForEach(rows, id: \.self) { permission in
                        PermissionRow(permission: permission, status: permissions.status(permission),
                                      reopen: permission == .screenRecording
                                          && permissions.askedThisLaunch.contains(permission) ? permissions.reopen : nil) {
                            permissions.openSettings(for: permission)
                        }
                        if permission != rows.last { Divider() }
                    }
                }
                SetupSection(title: "Keys", footnote: "Keys you paste are kept in your Keychain, never in files. The superdive command-line tool reads the same keys.") {
                    ForEach(KeyKind.allCases.filter(\.isRequired), id: \.self) { kind in
                        KeyRow(kind: kind, entry: keys.entry(kind), keys: keys)
                    }
                }
                // U7: the microphone and ElevenLabs wait until voice is used; Superdive asks for them then.
                SetupSection(title: "Voice (optional)", footnote: "Only to talk to Superdive or let it hear your computer's audio. You can skip this: Superdive asks the first time you use voice.") {
                    ForEach(Permission.setupRows.filter { !$0.isRequired }, id: \.self) { permission in
                        PermissionRow(permission: permission, status: permissions.status(permission)) {
                            permissions.openSettings(for: permission)
                        }
                        Divider()
                    }
                    ForEach(KeyKind.allCases.filter { !$0.isRequired }, id: \.self) { kind in
                        KeyRow(kind: kind, entry: keys.entry(kind), keys: keys)
                    }
                }
                PrivacyNote()
                tryRow
            }
            .padding(20)
        }
        .frame(width: 480)
        .frame(maxHeight: .infinity)
        .onAppear { permissions.refresh(); permissions.startPolling(); keys.reload() }
        .onDisappear { permissions.stopPolling() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: BrandMark.appIcon(size: 48))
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

    private var tryRow: some View {
        let blocker = FirstTask.blocker(ready: permissions.requiredGranted && keys.hasRequiredKeys,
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
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityHint("Runs a first task that only points, without clicking")
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.quaternary.opacity(0.5)))
    }
}

struct SetupSection<Content: View>: View {
    let title: String
    let footnote: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 10) { content() }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.quaternary.opacity(0.5)))
            Text(footnote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
                    Text(permission.isRequired ? "Required" : "For voice")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(.quaternary))
                }
                Text(permission.reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                StatusLabel(granted: status == .granted, text: label, warn: refused)
                if let reopen {
                    HStack(spacing: 6) {
                        Text("Just allowed it? macOS applies it once Superdive reopens.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Reopen", action: reopen)
                            .controlSize(.small)
                            .accessibilityHint("Quits and opens Superdive again")
                    }
                }
            }
            Spacer(minLength: 8)
            if status != .granted {
                Button(permission == .microphone && status == .notDetermined ? "Allow…" : "Open Settings", action: open)
                    .accessibilityHint("Opens \(permission.title) in System Settings")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(permission.title), \(label)")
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
                Text(kind.isRequired ? "Required" : "For voice")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(.quaternary))
                Spacer()
                Text(entry.masked ?? "No key")
                    .font(entry.masked == nil ? .callout : .system(.callout, design: .monospaced))
                    .foregroundStyle(entry.masked == nil ? .secondary : .primary)
                    .accessibilityLabel(entry.masked == nil ? "No key saved" : "Key saved, ending in \(entry.masked!.suffix(4))")
            }
            Text(kind.purpose).font(.callout).foregroundStyle(.secondary)
            if replacing {
                HStack {
                    SecureField("Paste or type the \(kind.title) key", text: $typed)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(saveTyped)
                        .accessibilityLabel("New \(kind.title) key")
                    Button("Save", action: saveTyped).keyboardShortcut(.defaultAction)
                    Button("Cancel") { replacing = false; typed = "" }
                }
            }
            HStack(spacing: 8) {
                Button("Paste") { keys.paste(kind) }
                    .accessibilityLabel("Paste \(kind.title) key")
                    .accessibilityHint("Saves the \(kind.title) key on the clipboard and tests it")
                Button("Test") { keys.test(kind) }
                    .disabled(entry.masked == nil || entry.isTesting)
                    .accessibilityLabel("Test \(kind.title) key")
                Button(entry.masked == nil ? "Type…" : "Replace…") { replacing = true }
                    .accessibilityLabel(entry.masked == nil ? "Type \(kind.title) key" : "Replace \(kind.title) key")
                Spacer()
                if entry.isTesting { ProgressView().controlSize(.small) }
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

/// U8: who gets what, before first use.
struct PrivacyNote: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Where your data goes", systemImage: "lock.shield").font(.headline)
            Text("While a task runs, screen frames go to Jev (TypeSafe) to find controls and check each step; Jev also gets your request as text with your installed app names, to sort simple commands. When you talk, your microphone audio goes to ElevenLabs Scribe, and computer audio too if you turn that on. Each time the Brain you choose (Claude Code, Codex or Antigravity) plans, it gets your request as text, the names and text of the front window's controls, what the computer said recently when listening to computer audio is on, and, for Claude Code and Codex, a screenshot. To save time, Superdive starts planning while you are still talking: once your words hold still, screen capture starts and the Brain may get your words so far with what is on screen, even if you then stop; capture stops again if no request follows. Frames and audio stay in memory and are never saved, except the screenshot Codex needs, kept in a private temporary file until Codex answers. Otherwise the screen is captured only while a task runs, and capture stops when it pauses or ends.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
