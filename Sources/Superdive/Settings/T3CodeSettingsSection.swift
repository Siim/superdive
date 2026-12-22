import SuperdiveCore
import SuperdiveMac
import SwiftUI

/// Settings section for direct T3 Code server pairing, QR scanning, and default project/thread selection.
///
/// Bearer tokens are never stored in `T3CodeSettings`; pairing callbacks persist them only in Keychain.
struct T3CodeSettingsSection: View {
    private enum ConnectionState {
        case connected
        case paired
        /// Paired, with "Enable T3 Code control" off.
        case off
        case notConnected

        var label: String {
            switch self {
            case .connected: "Connected"
            case .paired: "Paired"
            case .off: "Off"
            case .notConnected: "Not connected"
            }
        }

        var symbol: String {
            switch self {
            case .connected: "checkmark.circle.fill"
            case .paired: "link.circle.fill"
            case .off, .notConnected: "circle"
            }
        }

        var color: Color {
            switch self {
            case .connected: .green
            case .paired: .accentColor
            case .off, .notConnected: .secondary
            }
        }
    }

    private enum BusyAction {
        case pairing
        case scanning
        case refreshing

        var label: String {
            switch self {
            case .pairing: "Pairing…"
            case .scanning: "Scanning screen…"
            case .refreshing: "Refreshing threads…"
            }
        }
    }

    private struct FeedbackMessage: Equatable {
        var text: String
        var isError: Bool
    }

    @Binding var settings: T3CodeSettings
    let isPaired: Bool
    let onPair: @MainActor (T3CodePairingLink) async -> Result<T3CodeSnapshot, any Error>
    let onScanQR: @MainActor () async -> Result<T3CodePairingLink, any Error>
    let onRefresh: @MainActor () async -> Result<T3CodeSnapshot, any Error>
    let onDisconnect: @MainActor () -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var pairingInput = ""
    @State private var snapshot: T3CodeSnapshot?
    @State private var busyAction: BusyAction?
    @State private var feedback: FeedbackMessage?
    @State private var activeTask: Task<Void, Never>?

    init(
        settings: Binding<T3CodeSettings>,
        isPaired: Bool,
        initialSnapshot: T3CodeSnapshot? = nil,
        onPair: @escaping @MainActor (T3CodePairingLink) async -> Result<T3CodeSnapshot, any Error>,
        onScanQR: @escaping @MainActor () async -> Result<T3CodePairingLink, any Error>,
        onRefresh: @escaping @MainActor () async -> Result<T3CodeSnapshot, any Error>,
        onDisconnect: @escaping @MainActor () -> Void
    ) {
        _settings = settings
        self.isPaired = isPaired
        _snapshot = State(initialValue: initialSnapshot)
        self.onPair = onPair
        self.onScanQR = onScanQR
        self.onRefresh = onRefresh
        self.onDisconnect = onDisconnect
    }

    var body: some View {
        Section {
            statusRow

            Toggle("Enable T3 Code control", isOn: $settings.enabled)
                .help("Route spoken and typed T3 Code thread commands directly to your paired T3 Code server. Off: nothing goes to it and nothing is asked of it. The pairing stays.")

            LabeledContent("Server URL") {
                TextField(
                    "Server URL",
                    text: $settings.serverURL,
                    prompt: Text(T3CodeSettings.defaultServerURLString)
                )
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .accessibilityLabel("T3 Code server URL")
            }

            LabeledContent("Label") {
                TextField(
                    "Label",
                    text: $settings.label,
                    prompt: Text("Optional host name (e.g. Local Mac)")
                )
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .accessibilityLabel("T3 Code server label")
            }

            LabeledContent("Pairing link or code") {
                TextField(
                    "Pairing link or code",
                    text: $pairingInput,
                    prompt: Text("Paste t3code://pair?…, http://…/pair#token=…, or code")
                )
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .accessibilityLabel("T3 Code pairing link or authorization code")
                .onSubmit { pairFromInput() }
                .unsaved(pairingInput)
            }

            pairingActionsRow

            if let feedback {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: feedback.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(feedback.isError ? Color.red : Color.green)
                    Text(feedback.text)
                        .font(.callout)
                        .foregroundStyle(feedback.isError ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if isPaired || snapshot != nil {
                defaultSelectionPickers
            }

            connectionActionsRow
        } header: {
            Text("T3 Code")
        } footer: {
            Text("Pair directly with a running T3 Code server by pasting a pairing link or authorization code, or scanning a QR code on screen. Your bearer token is stored only in macOS Keychain. Say “list t3 threads”, “tell t3 code …” or “new t3 thread: …”. These go to the server above at once, without a review card.")
        }
        .onChange(of: isPaired) { _, paired in
            if !paired {
                snapshot = nil
            }
        }
        .onDisappear {
            activeTask?.cancel()
            activeTask = nil
        }
    }

    // MARK: - Subviews

    private var statusRow: some View {
        LabeledContent("Status") {
            HStack(spacing: 8) {
                statusBadge
                if let snapshot, isPaired {
                    Text(snapshotSummary(snapshot))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
    }

    private var statusBadge: some View {
        let state = connectionState
        return Label(state.label, systemImage: state.symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(state.color)
            .padding(.horizontal, 9)
            .padding(.vertical, 3.5)
            .glassEffect(.regular.tint(state.color.opacity(0.16)), in: .capsule)
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        state.color.opacity(contrast == .increased ? 0.55 : 0.22),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
            )
            .accessibilityLabel("T3 Code status: \(state.label)")
    }

    private var pairingActionsRow: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button("Pair") {
                    pairFromInput()
                }
                .buttonStyle(.glassProminent)
                .disabled(isBusy || parsedInputLink == nil)

                Button {
                    scanAndPair()
                } label: {
                    Label("Scan QR on Screen", systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(.glass)
                .disabled(isBusy)

                Spacer()

                if let busyAction {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text(busyAction.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var defaultSelectionPickers: some View {
        let projects = snapshot?.projects ?? []
        let threads = filteredThreads

        Picker("Default project", selection: defaultProjectBinding) {
            Text("Automatic").tag("")
            ForEach(projects) { project in
                Text(project.name).tag(project.id)
            }
            if let saved = settings.defaultProjectID, !saved.isEmpty,
               !projects.contains(where: { $0.id == saved }) {
                Text(saved).tag(saved)
            }
        }
        .accessibilityLabel("Default T3 Code project")

        Picker("Default thread", selection: defaultThreadBinding) {
            Text("Most recent").tag("")
            ForEach(threads) { thread in
                Text(threadDisplayTitle(thread, projects: projects)).tag(thread.id)
            }
            if let saved = settings.defaultThreadID, !saved.isEmpty,
               !threads.contains(where: { $0.id == saved }) {
                Text(saved).tag(saved)
            }
        }
        .accessibilityLabel("Default T3 Code thread")
    }

    private var connectionActionsRow: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    refreshThreads()
                } label: {
                    Label("Refresh Threads", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.glass)
                .disabled(isBusy || !isPaired || !settings.enabled)

                Spacer()

                Button("Disconnect", role: .destructive) {
                    disconnect()
                }
                .buttonStyle(.glass)
                .disabled(isBusy || !isPaired)
            }
        }
    }

    // MARK: - Derived State & Bindings

    private var connectionState: ConnectionState {
        if isPaired {
            guard settings.enabled else { return .off }
            return snapshot != nil ? .connected : .paired
        }
        return .notConnected
    }

    private var isBusy: Bool {
        busyAction != nil
    }

    private var effectiveFallbackServerURL: String {
        let trimmed = settings.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? T3CodeSettings.defaultServerURLString : trimmed
    }

    private var parsedInputLink: T3CodePairingLink? {
        T3CodePairingLink.parse(pairingInput, fallbackServerURL: effectiveFallbackServerURL)
    }

    private var filteredThreads: [T3CodeThread] {
        guard let allThreads = snapshot?.threads else { return [] }
        guard let selectedProjectID = settings.defaultProjectID, !selectedProjectID.isEmpty else {
            return allThreads
        }
        let matching = allThreads.filter { $0.projectId == selectedProjectID }
        return matching.isEmpty ? allThreads : matching
    }

    private var defaultProjectBinding: Binding<String> {
        Binding(
            get: { settings.defaultProjectID ?? "" },
            set: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                settings.defaultProjectID = trimmed.isEmpty ? nil : trimmed
                if let currentThreadID = settings.defaultThreadID,
                   let selectedProject = settings.defaultProjectID,
                   let thread = snapshot?.threads.first(where: { $0.id == currentThreadID }),
                   let threadProject = thread.projectId,
                   threadProject != selectedProject {
                    settings.defaultThreadID = nil
                }
            }
        )
    }

    private var defaultThreadBinding: Binding<String> {
        Binding(
            get: { settings.defaultThreadID ?? "" },
            set: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                settings.defaultThreadID = trimmed.isEmpty ? nil : trimmed
            }
        )
    }

    // MARK: - Actions

    private func pairFromInput() {
        guard !isBusy else { return }
        guard let link = parsedInputLink else {
            feedback = FeedbackMessage(
                text: "Paste a valid T3 Code pairing link (t3code://pair?… or http://…/pair#token=…) or authorization code.",
                isError: true
            )
            return
        }
        startPairing(with: link)
    }

    private func scanAndPair() {
        guard !isBusy else { return }
        feedback = nil
        busyAction = .scanning
        activeTask?.cancel()
        activeTask = Task {
            let scanResult = await onScanQR()
            guard !Task.isCancelled else { return }
            switch scanResult {
            case .success(let link):
                await completePairing(with: link)
            case .failure(let error):
                busyAction = nil
                feedback = FeedbackMessage(text: Self.userMessage(for: error), isError: true)
            }
        }
    }

    private func startPairing(with link: T3CodePairingLink) {
        feedback = nil
        busyAction = .pairing
        activeTask?.cancel()
        activeTask = Task {
            await completePairing(with: link)
        }
    }

    private func completePairing(with link: T3CodePairingLink) async {
        busyAction = .pairing
        let result = await onPair(link)
        guard !Task.isCancelled else { return }
        busyAction = nil

        switch result {
        case .success(let loadedSnapshot):
            settings.serverURL = link.serverURL.absoluteString
            if let label = link.label, !label.isEmpty,
               settings.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                settings.label = label
            }
            settings.enabled = true
            pairingInput = ""
            snapshot = loadedSnapshot
            feedback = FeedbackMessage(
                text: "Paired with \(link.serverURL.host ?? link.serverURL.absoluteString) (\(snapshotSummary(loadedSnapshot))).",
                isError: false
            )
        case .failure(let error):
            feedback = FeedbackMessage(text: Self.userMessage(for: error), isError: true)
        }
    }

    private func refreshThreads() {
        guard !isBusy, isPaired else { return }
        feedback = nil
        busyAction = .refreshing
        activeTask?.cancel()
        activeTask = Task {
            let result = await onRefresh()
            guard !Task.isCancelled else { return }
            busyAction = nil

            switch result {
            case .success(let loadedSnapshot):
                snapshot = loadedSnapshot
                feedback = FeedbackMessage(
                    text: "Updated: \(snapshotSummary(loadedSnapshot)).",
                    isError: false
                )
            case .failure(let error):
                feedback = FeedbackMessage(text: Self.userMessage(for: error), isError: true)
            }
        }
    }

    private func disconnect() {
        activeTask?.cancel()
        activeTask = nil
        busyAction = nil
        pairingInput = ""
        snapshot = nil
        feedback = nil
        settings.enabled = false
        settings.defaultProjectID = nil
        settings.defaultThreadID = nil
        onDisconnect()
    }

    // MARK: - Formatting

    private func snapshotSummary(_ snapshot: T3CodeSnapshot) -> String {
        let projectCount = snapshot.projects.count
        let threadCount = snapshot.threads.count
        let projectWord = projectCount == 1 ? "project" : "projects"
        let threadWord = threadCount == 1 ? "thread" : "threads"
        return "\(projectCount) \(projectWord), \(threadCount) \(threadWord)"
    }

    private func threadDisplayTitle(_ thread: T3CodeThread, projects: [T3CodeProject]) -> String {
        var parts = [thread.title]
        if settings.defaultProjectID == nil,
           let projectId = thread.projectId,
           let projectName = projects.first(where: { $0.id == projectId })?.name {
            parts.append("(\(projectName))")
        }
        let status = thread.status.trimmingCharacters(in: .whitespacesAndNewlines)
        if !status.isEmpty, status.lowercased() != "idle" {
            parts.append("· \(status)")
        }
        return parts.joined(separator: " ")
    }

    private static func userMessage(for error: any Error) -> String {
        if let superdive = error as? SuperdiveError {
            return superdive.description
        }
        if let keychain = error as? KeychainError {
            return keychain.description
        }
        return error.localizedDescription
    }
}
