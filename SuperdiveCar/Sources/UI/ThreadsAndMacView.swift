import SuperdiveCore
import SwiftUI
import UIKit

// MARK: - T3 Code Threads Tab

/// Lists paired T3 Code threads with live status, project badges, new-thread creation,
/// and per-thread message, voice reply, and interrupt actions.
struct T3ThreadsView: View {
    let controller: CarAppController
    var onOpenSettings: (() -> Void)? = nil

    @State private var showingNewThreadSheet = false
    @State private var selectedThread: T3CodeThread?
    @State private var newThreadProjectID = ""
    @State private var newThreadPrompt = ""
    @State private var isCreatingThread = false

    var body: some View {
        NavigationStack {
            Group {
                if !controller.isT3Paired {
                    unpairedStateView
                } else {
                    threadsListView
                }
            }
            .navigationTitle("T3 Code")
            .toolbar {
                if controller.isT3Paired {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            Task { await controller.refreshT3Code() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("Refresh T3 Code threads")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            prepareNewThreadSheet()
                        } label: {
                            Label("New Thread", systemImage: "plus")
                        }
                    }
                }
            }
            .sheet(isPresented: $showingNewThreadSheet) {
                newThreadSheet
            }
            .sheet(item: $selectedThread) { thread in
                T3ThreadActionSheet(
                    thread: thread,
                    projectName: projectName(for: thread),
                    controller: controller
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
    }

    // MARK: - Unpaired Empty State

    private var unpairedStateView: some View {
        ContentUnavailableView {
            Label("T3 Code Not Paired", systemImage: "qrcode.viewfinder")
        } description: {
            Text("Scan T3 Code's pairing QR code or paste a pairing link in Settings to view and steer threads directly from your iPhone or CarPlay.")
        } actions: {
            if let onOpenSettings {
                Button {
                    onOpenSettings()
                } label: {
                    Label("Open Settings", systemImage: "gear")
                        .font(.headline)
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }

    // MARK: - Threads List

    private var threadsListView: some View {
        List {
            if let error = controller.t3Error, !error.isEmpty {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                    }
                }
            }

            if controller.t3Snapshot.threads.isEmpty {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "terminal")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("No Active Threads")
                            .font(.headline)
                        Text("Pull to refresh or start a new T3 Code thread right from here.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button {
                            prepareNewThreadSheet()
                        } label: {
                            Label("New Thread", systemImage: "plus")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                }
            } else {
                Section {
                    ForEach(controller.t3Snapshot.threads) { thread in
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            selectedThread = thread
                        } label: {
                            threadRow(thread)
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    HStack {
                        Text(threadsHeaderSummary)
                        Spacer()
                        Circle()
                            .fill(controller.t3Connected ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            await controller.refreshT3Code()
        }
    }

    private func threadRow(_ thread: T3CodeThread) -> some View {
        let isTargeted = controller.activeTargetThread?.id == thread.id
        let statusColor = Self.statusColor(for: thread.status)

        return HStack(alignment: .top, spacing: 12) {
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)
                .padding(.top, 6)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(thread.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    Spacer(minLength: 4)

                    if isTargeted {
                        Text("Active")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                }

                HStack(spacing: 6) {
                    if let project = projectName(for: thread) {
                        Text(project)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }

                    Text(thread.status.capitalized)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(statusColor)
                }

                if let summary = thread.latestTurnSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !summary.isEmpty {
                    Text(summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .padding(.top, 6)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    // MARK: - New Thread Sheet

    private var newThreadSheet: some View {
        NavigationStack {
            Form {
                if !controller.t3Snapshot.projects.isEmpty {
                    Section("Project") {
                        Picker("Project", selection: $newThreadProjectID) {
                            Text("Default / Automatic").tag("")
                            ForEach(controller.t3Snapshot.projects) { project in
                                Text(project.name).tag(project.id)
                            }
                        }
                    }
                }

                Section("Prompt") {
                    TextField("Describe what T3 Code should work on…", text: $newThreadPrompt, axis: .vertical)
                        .lineLimit(3...8)
                }
            }
            .navigationTitle("New Thread")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        showingNewThreadSheet = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        submitNewThread()
                    }
                    .fontWeight(.semibold)
                    .disabled(
                        newThreadPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isCreatingThread
                    )
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - Helpers

    private var threadsHeaderSummary: String {
        let count = controller.t3Snapshot.threads.count
        return count == 1 ? "1 Thread" : "\(count) Threads"
    }

    private func projectName(for thread: T3CodeThread) -> String? {
        guard let projectId = thread.projectId else { return nil }
        return controller.t3Snapshot.projects.first(where: { $0.id == projectId })?.name
    }

    private func prepareNewThreadSheet() {
        newThreadProjectID = controller.settings.t3Code.defaultProjectID ?? ""
        newThreadPrompt = ""
        showingNewThreadSheet = true
    }

    private func submitNewThread() {
        let prompt = newThreadPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        let projectID = newThreadProjectID.isEmpty ? nil : newThreadProjectID
        isCreatingThread = true
        Task {
            await controller.createT3Thread(prompt: prompt, projectID: projectID)
            isCreatingThread = false
            showingNewThreadSheet = false
        }
    }

    static func statusColor(for rawStatus: String) -> Color {
        switch rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "running", "working", "active", "streaming", "in_progress", "executing":
            return .green
        case "waiting", "pending", "queued", "review", "confirming", "needs_input":
            return .orange
        case "error", "failed", "crashed":
            return .red
        default:
            return .secondary
        }
    }
}

// MARK: - Thread Action Sheet

private struct T3ThreadActionSheet: View {
    let thread: T3CodeThread
    let projectName: String?
    let controller: CarAppController

    @Environment(\.dismiss) private var dismiss
    @State private var messageText = ""
    @State private var isSending = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(T3ThreadsView.statusColor(for: thread.status))
                                .frame(width: 10, height: 10)
                            Text(thread.status.capitalized)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(T3ThreadsView.statusColor(for: thread.status))

                            if let projectName {
                                Text(projectName)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                            }
                        }

                        Text(thread.title)
                            .font(.title3.weight(.bold))

                        if let summary = thread.latestTurnSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !summary.isEmpty {
                            Text(summary)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Send Message")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)

                        TextField("Write instructions for this thread…", text: $messageText, axis: .vertical)
                            .lineLimit(2...5)
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Color(.secondarySystemGroupedBackground))
                            )

                        Button {
                            sendMessage()
                        } label: {
                            HStack {
                                if isSending {
                                    ProgressView()
                                        .tint(.white)
                                } else {
                                    Image(systemName: "paperplane.fill")
                                }
                                Text("Send Message")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 46)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSending)
                    }

                    VStack(spacing: 10) {
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            dismiss()
                            controller.startListening(targetThreadID: thread.id)
                        } label: {
                            Label("Voice Reply to Thread", systemImage: "mic.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 48)
                        }
                        .buttonStyle(.bordered)
                        .tint(.accentColor)

                        Button(role: .destructive) {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            Task {
                                await controller.interruptT3Thread(thread.id)
                                dismiss()
                            }
                        } label: {
                            Label("Stop / Interrupt Thread", systemImage: "stop.circle.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 48)
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                    }
                }
                .padding(20)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("Thread Actions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    private func sendMessage() {
        let trimmed = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSending = true
        Task {
            _ = await controller.submitCommand(
                trimmed,
                targetThreadID: thread.id,
                forceTarget: .t3Code,
                source: "thread_sheet"
            )
            isSending = false
            dismiss()
        }
    }
}

// MARK: - Mac Remote Tab

/// Live Mac Superdive remote status, safety review approval, direct command bar, and transport controls.
struct MacRemoteView: View {
    let controller: CarAppController
    var onOpenSettings: (() -> Void)? = nil

    @State private var macCommandText = ""
    @FocusState private var isMacFieldFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            Group {
                if !controller.isMacPaired {
                    unpairedStateView
                } else {
                    connectedMacView
                }
            }
            .navigationTitle("Mac")
            .toolbar {
                if controller.isMacPaired {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            Task { await controller.refreshMacStatus() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("Refresh Mac status")
                    }
                }
            }
        }
    }

    // MARK: - Unpaired Empty State

    private var unpairedStateView: some View {
        ContentUnavailableView {
            Label("Mac Not Paired", systemImage: "desktopcomputer")
        } description: {
            Text("Enable Remote Control in Mac Superdive Settings, then scan the pairing QR code in Settings to control your Mac from iPhone or CarPlay.")
        } actions: {
            if let onOpenSettings {
                Button {
                    onOpenSettings()
                } label: {
                    Label("Open Settings", systemImage: "gear")
                        .font(.headline)
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }

    // MARK: - Paired Mac View

    private var connectedMacView: some View {
        ScrollView {
            VStack(spacing: 16) {
                if let error = controller.macError, !error.isEmpty {
                    errorBanner(error)
                }

                liveMacCard

                if let review = controller.macStatus?.pendingReview {
                    pendingReviewCard(review)
                }

                commandMacCard

                controlButtonsCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .refreshable {
            await controller.refreshMacStatus()
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.red.opacity(colorScheme == .dark ? 0.20 : 0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.red.opacity(0.45), lineWidth: 1)
        )
    }

    private var liveMacCard: some View {
        let status = controller.macStatus
        let machineTitle = (status?.machineName.isEmpty == false ? status?.machineName : nil)
            ?? (controller.settings.macRemote.label.isEmpty ? nil : controller.settings.macRemote.label)
            ?? "Paired Mac"
        let stateText = (status?.state.isEmpty == false ? status?.state : nil)
            ?? (controller.macConnected ? "Connected" : "Offline")
        let stateColor = macStateColor(stateText)

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 44, height: 44)
                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(machineTitle)
                        .font(.headline.weight(.bold))
                    if let updatedAt = status?.updatedAt {
                        Text("Updated \(updatedAt, style: .relative) ago")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(controller.settings.macRemote.serverURL)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                HStack(spacing: 5) {
                    Circle()
                        .fill(stateColor)
                        .frame(width: 8, height: 8)
                    Text(stateText.capitalized)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(stateColor)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(stateColor.opacity(0.14), in: Capsule())
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                infoRow(
                    label: "Frontmost App",
                    value: status?.frontmostApp ?? "—",
                    systemImage: "macwindow"
                )

                if let activeRequest = status?.activeRequest, !activeRequest.isEmpty {
                    infoRow(
                        label: "Active Request",
                        value: activeRequest,
                        systemImage: "bolt.fill"
                    )
                }

                if let lastReply = status?.lastReply, !lastReply.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Last Reply", systemImage: "text.bubble.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(lastReply)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color(.tertiarySystemGroupedBackground))
                            )
                    }
                }

                if let lastError = status?.lastError, !lastError.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.red)
                        Text(lastError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private func infoRow(label: String, value: String, systemImage: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Label(label, systemImage: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func pendingReviewCard(_ review: RemotePendingReview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.orange)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Pending Approval")
                        .font(.subheadline.weight(.bold))
                    Text(review.summary)
                        .font(.callout.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)

                    if let app = review.app, !app.isEmpty {
                        Text("App: \(app)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let warning = review.warning, !warning.isEmpty {
                        Text(warning)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }

            HStack(spacing: 12) {
                Button(role: .destructive) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    Task { await controller.sendMacControl(.decline, review: review) }
                } label: {
                    Label("Decline", systemImage: "xmark")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 46)
                }
                .buttonStyle(.bordered)
                .tint(.red)

                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    Task { await controller.sendMacControl(.approve, review: review) }
                } label: {
                    Label("Approve", systemImage: "checkmark")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 46)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.orange.opacity(colorScheme == .dark ? 0.18 : 0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.65), lineWidth: 1.5)
        )
    }

    private var commandMacCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Command Mac")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                TextField("Ask your Mac…", text: $macCommandText)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .submitLabel(.send)
                    .focused($isMacFieldFocused)
                    .onSubmit { sendMacCommand() }

                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    controller.settings.routingMode = .macDesktop
                    controller.toggleListening()
                } label: {
                    Image(systemName: controller.isListening ? "waveform.circle.fill" : "mic.circle.fill")
                        .font(.title2)
                        .foregroundStyle(controller.isListening ? Color.red : Color.accentColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(controller.isListening ? "Stop listening and send to Mac" : "Speak a Mac command")

                Button {
                    sendMacCommand()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundStyle(canSendMacCommand ? Color.accentColor : Color(.tertiaryLabel))
                }
                .buttonStyle(.plain)
                .disabled(!canSendMacCommand)
                .accessibilityLabel("Send command to Mac")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(.tertiarySystemGroupedBackground))
            )
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private var controlButtonsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Session Controls")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                controlButton(title: "Pause", systemImage: "pause.fill", tint: .orange) {
                    Task { await controller.sendMacControl(.pause) }
                }

                controlButton(title: "Resume", systemImage: "play.fill", tint: .green) {
                    Task { await controller.sendMacControl(.resume) }
                }

                controlButton(title: "Stop", systemImage: "stop.fill", tint: .red) {
                    Task { await controller.sendMacControl(.stop) }
                }
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private func controlButton(
        title: String,
        systemImage: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            action()
        } label: {
            VStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.title3.weight(.semibold))
                Text(title)
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 62)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(tint.opacity(colorScheme == .dark ? 0.16 : 0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(tint.opacity(0.35), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Helpers

    private var canSendMacCommand: Bool {
        !macCommandText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !controller.isBusy
    }

    private func sendMacCommand() {
        let trimmed = macCommandText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        macCommandText = ""
        isMacFieldFocused = false
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task {
            _ = await controller.submitCommand(
                trimmed,
                targetThreadID: nil,
                forceTarget: .macDesktop,
                source: "mac_view"
            )
        }
    }

    private func macStateColor(_ state: String) -> Color {
        switch state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "acting", "planning", "routing", "waiting", "running", "connected":
            return .green
        case "confirming", "paused":
            return .orange
        case "failed", "offline", "error":
            return .red
        default:
            return controller.macConnected ? .blue : .secondary
        }
    }
}
