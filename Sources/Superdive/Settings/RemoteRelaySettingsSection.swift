import AppKit
import SuperdiveCore
import SuperdiveMac
import SwiftUI

/// Settings section for Superdive's opt-in Mac Remote Relay (`CarPlay & iPhone Remote`).
///
/// The relay server stays strictly off until enabled. Single-use pairing codes live only in memory, and paired device
/// bearer tokens are stored exclusively in macOS Keychain (`RemoteRelayTokenStore`).
struct RemoteRelaySettingsSection: View {
    private enum RelayState {
        case running
        case starting
        case error
        case off

        var label: String {
            switch self {
            case .running: "Running"
            case .starting: "Starting…"
            case .error: "Error"
            case .off: "Off"
            }
        }

        var symbol: String {
            switch self {
            case .running: "checkmark.circle.fill"
            case .starting: "clock.arrow.circlepath"
            case .error: "exclamationmark.triangle.fill"
            case .off: "circle"
            }
        }

        var color: Color {
            switch self {
            case .running: .green
            case .starting: .orange
            case .error: .red
            case .off: .secondary
            }
        }
    }

    private struct FeedbackMessage: Equatable {
        var text: String
        var isError: Bool
    }

    @Binding var settings: RemoteRelaySettings
    let isRunning: Bool
    let listeningPort: UInt16?
    let pairingToken: String?
    let pairedCount: Int
    let serverError: String?
    let onRegenerateQR: @MainActor () async -> Void
    let onRevokeAll: @MainActor () async -> Void
    let onCopyPairingLink: (@MainActor (String) -> Void)?

    private let explicitResolvedHost: LocalNetworkAddress.ResolvedHost?

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var detectedHost: LocalNetworkAddress.ResolvedHost
    @State private var portText: String
    @State private var portValidationError: String?
    @State private var isBusy = false
    @State private var feedback: FeedbackMessage?
    @State private var actionTask: Task<Void, Never>?
    @State private var feedbackClearTask: Task<Void, Never>?

    init(
        settings: Binding<RemoteRelaySettings>,
        isRunning: Bool,
        listeningPort: UInt16? = nil,
        pairingToken: String? = nil,
        pairedCount: Int,
        resolvedHost: LocalNetworkAddress.ResolvedHost? = nil,
        serverError: String? = nil,
        onRegenerateQR: @escaping @MainActor () async -> Void,
        onRevokeAll: @escaping @MainActor () async -> Void,
        onCopyPairingLink: (@MainActor (String) -> Void)? = nil
    ) {
        _settings = settings
        self.isRunning = isRunning
        self.listeningPort = listeningPort
        self.pairingToken = pairingToken
        self.pairedCount = max(0, pairedCount)
        self.explicitResolvedHost = resolvedHost
        self.serverError = serverError
        self.onRegenerateQR = onRegenerateQR
        self.onRevokeAll = onRevokeAll
        self.onCopyPairingLink = onCopyPairingLink
        _detectedHost = State(initialValue: resolvedHost ?? LocalNetworkAddress.resolvedHost)
        _portText = State(initialValue: String(settings.wrappedValue.port))
    }

    var body: some View {
        Section {
            statusRow

            Toggle("Allow CarPlay & iPhone remote control", isOn: $settings.enabled)
                .help("Opens a local HTTP relay on this Mac so your paired iPhone or CarPlay can check status and send voice commands.")

            Toggle("Allow approving review cards from CarPlay", isOn: $settings.allowRemoteApproval)
                .help("When off, approve requests from CarPlay or iPhone are rejected with HTTP 403 and must be approved directly on this Mac.")

            portRow

            if let serverError, !serverError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errorBanner(serverError)
            }

            if settings.enabled && isRunning {
                reachableURLRow
                pairingQRCodeCard
                runningActionsRow
            } else if pairedCount > 0 {
                HStack {
                    Spacer()
                    revokeButton
                }
            }

            if let feedback {
                feedbackRow(feedback)
            }
        } header: {
            Text("CarPlay & iPhone Remote")
        } footer: {
            Text("Zero ports are open when off. Pairing uses single-use QR codes that expire after 10 minutes and burn on first use. Paired device bearer tokens are stored only in macOS Keychain. Install Tailscale on your Mac and iPhone to command Superdive from the car while away from home Wi-Fi.")
        }
        .onAppear {
            portText = String(settings.port)
            refreshDetectedHost()
        }
        .onChange(of: settings.port) { _, newPort in
            let formatted = String(newPort)
            if portText != formatted {
                portText = formatted
                portValidationError = nil
            }
        }
        .onChange(of: isRunning) { _, running in
            if running {
                refreshDetectedHost()
            }
        }
        .onDisappear {
            actionTask?.cancel()
            actionTask = nil
            feedbackClearTask?.cancel()
            feedbackClearTask = nil
        }
    }

    // MARK: - Subviews

    private var statusRow: some View {
        LabeledContent("Status") {
            HStack(spacing: 8) {
                statusBadge
                Text(pairedSummaryText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private var statusBadge: some View {
        let state = relayState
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
            .accessibilityLabel("Remote relay status: \(state.label)")
    }

    private var portRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent("Port") {
                TextField(
                    "Port",
                    text: portFieldBinding,
                    prompt: Text(String(RemoteRelaySettings.defaultPort))
                )
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
                .frame(width: 96)
                .multilineTextAlignment(.trailing)
                .accessibilityLabel("Remote relay TCP port")
            }
            if let portValidationError {
                Text(portValidationError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private var reachableURLRow: some View {
        if let url = reachableURL {
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Reachable URL") {
                    HStack(spacing: 8) {
                        Text(url.absoluteString)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                        networkBadge
                    }
                }
                Text(networkExplanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var networkBadge: some View {
        let (title, symbol, color): (String, String, Color) = switch effectiveHost.kind {
        case .tailscale:
            ("Tailscale", "network", .blue)
        case .localWiFi:
            ("Local Wi-Fi", "wifi", .secondary)
        case .hostName:
            ("Local host", "desktopcomputer", .secondary)
        }
        return Label(title, systemImage: symbol)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .glassEffect(.regular.tint(color.opacity(0.14)), in: .capsule)
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        color.opacity(contrast == .increased ? 0.50 : 0.20),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
            )
    }

    @ViewBuilder
    private var pairingQRCodeCard: some View {
        if let link = pairingLink, let qrImage = Self.makeQRNSImage(for: link.qrPayloadString) {
            let frameShape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            VStack(spacing: 10) {
                Image(nsImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 180, height: 180)
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.white)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.75)
                    )
                    .padding(8)
                    .glassEffect(.regular, in: frameShape)
                    .overlay(
                        frameShape.strokeBorder(
                            Color.primary.opacity(contrast == .increased ? 0.35 : 0.10),
                            lineWidth: contrast == .increased ? 1 : 0.5
                        )
                    )
                    .accessibilityLabel("CarPlay and iPhone pairing QR code")

                Text("Scan with your iPhone Camera or Superdive iOS to pair this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        } else {
            HStack(spacing: 8) {
                Image(systemName: "qrcode")
                    .foregroundStyle(.secondary)
                Text("Generate a new single-use QR code to pair an iPhone or CarPlay device.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    private var runningActionsRow: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    copyPairingLink()
                } label: {
                    Label("Copy Pairing Link", systemImage: "doc.on.doc")
                }
                .buttonStyle(.glassProminent)
                .disabled(isBusy || pairingLink == nil)

                Button {
                    regenerateQR()
                } label: {
                    Label("New QR Code", systemImage: "qrcode")
                }
                .buttonStyle(.glass)
                .disabled(isBusy)

                Spacer(minLength: 4)

                revokeButton
            }
            .controlSize(.small)
        }
    }

    private var revokeButton: some View {
        Button("Revoke Paired Devices (\(pairedCount))", role: .destructive) {
            revokeAllDevices()
        }
        .buttonStyle(.glass)
        .disabled(isBusy || pairedCount == 0)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func feedbackRow(_ item: FeedbackMessage) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: item.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(item.isError ? Color.red : Color.green)
            Text(item.text)
                .font(.callout)
                .foregroundStyle(item.isError ? Color.red : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Derived State

    private var relayState: RelayState {
        if let serverError, !serverError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .error
        }
        if settings.enabled {
            return isRunning ? .running : .starting
        }
        return .off
    }

    private var effectiveHost: LocalNetworkAddress.ResolvedHost {
        explicitResolvedHost ?? detectedHost
    }

    private var effectivePort: UInt16 {
        if let listeningPort, listeningPort > 0 {
            return listeningPort
        }
        return settings.port > 0 ? settings.port : RemoteRelaySettings.defaultPort
    }

    private var reachableURL: URL? {
        var host = effectiveHost.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return nil }
        if host.contains(":"), !host.hasPrefix("["), !host.hasSuffix("]") {
            host = "[\(host)]"
        }
        return URL(string: "http://\(host):\(effectivePort)")
    }

    private var pairingLink: RemotePairingLink? {
        guard let url = reachableURL,
              let token = pairingToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return nil
        }
        let customLabel = settings.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = customLabel.isEmpty ? RemoteRelayServer.defaultMachineName() : customLabel
        return RemotePairingLink(serverURL: url, token: token, label: label)
    }

    private var pairedSummaryText: String {
        pairedCount == 1 ? "1 paired device" : "\(pairedCount) paired devices"
    }

    private var networkExplanation: String {
        switch effectiveHost.kind {
        case .tailscale:
            return "Using your Tailscale IP so CarPlay can reach this Mac while driving away from home."
        case .localWiFi:
            return "Using local Wi-Fi only. Enable Tailscale on your Mac and iPhone to connect away from home."
        case .hostName:
            return "Using local hostname fallback. Connect to Wi-Fi or Tailscale for a direct IP address."
        }
    }

    private var portFieldBinding: Binding<String> {
        Binding(
            get: { portText },
            set: { newValue in
                let filtered = newValue.filter(\.isNumber)
                portText = filtered
                if filtered.isEmpty {
                    portValidationError = "Enter a port between 1 and 65535."
                    return
                }
                guard let parsed = UInt16(filtered), parsed > 0 else {
                    portValidationError = "Port must be between 1 and 65535."
                    return
                }
                portValidationError = nil
                if settings.port != parsed {
                    settings.port = parsed
                }
            }
        )
    }

    // MARK: - Actions

    private func refreshDetectedHost() {
        guard explicitResolvedHost == nil else { return }
        detectedHost = LocalNetworkAddress.resolvedHost
    }

    private func copyPairingLink() {
        guard let payload = pairingLink?.qrPayloadString else { return }
        if let onCopyPairingLink {
            onCopyPairingLink(payload)
        } else {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(payload, forType: .string)
        }
        showTemporaryFeedback("Copied single-use pairing link.")
    }

    private func regenerateQR() {
        guard !isBusy else { return }
        refreshDetectedHost()
        isBusy = true
        actionTask?.cancel()
        actionTask = Task {
            await onRegenerateQR()
            guard !Task.isCancelled else { return }
            isBusy = false
            showTemporaryFeedback("Generated a new single-use QR code.")
        }
    }

    private func revokeAllDevices() {
        guard !isBusy, pairedCount > 0 else { return }
        isBusy = true
        actionTask?.cancel()
        actionTask = Task {
            await onRevokeAll()
            guard !Task.isCancelled else { return }
            isBusy = false
            showTemporaryFeedback("Revoked all paired devices.")
        }
    }

    private func showTemporaryFeedback(_ text: String, isError: Bool = false) {
        feedback = FeedbackMessage(text: text, isError: isError)
        feedbackClearTask?.cancel()
        feedbackClearTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            feedback = nil
        }
    }

    private static func makeQRNSImage(for payload: String) -> NSImage? {
        guard let cgImage = QRCodeGenerator.qrImage(for: payload, size: 360) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: 180, height: 180))
    }
}
