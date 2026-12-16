import AVFoundation
import SwiftUI
import UIKit

/// Native QR code scanner sheet with live `AVCaptureSession` camera preview and a seamless
/// Simulator / permission-denied fallback ("Paste Pairing Link" + "Pair").
struct CameraQRScannerView: View {
    let title: String
    let subtitle: String
    let placeholder: String
    let onCodeScanned: @MainActor @Sendable (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var cameraState: CameraState = .checking
    @State private var manualEntryMode = false
    @State private var manualLink = ""
    @State private var torchEnabled = false
    @State private var torchAvailable = false
    @State private var hasDeliveredResult = false
    @State private var scanLineActive = false

    private enum CameraState: Equatable {
        case checking
        case ready
        case unavailable
        case denied
    }

    init(
        title: String = "Scan QR Code",
        subtitle: String = "Point your camera at the pairing QR code.",
        placeholder: String = "Paste pairing link…",
        onCodeScanned: @escaping @MainActor @Sendable (String) -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.placeholder = placeholder
        self.onCodeScanned = onCodeScanned
    }

    var body: some View {
        NavigationStack {
            Group {
                if manualEntryMode || cameraState == .unavailable || cameraState == .denied {
                    fallbackPasteView
                } else if cameraState == .ready {
                    liveCameraView
                } else {
                    ProgressView("Preparing camera…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                if cameraState == .ready {
                    ToolbarItem(placement: .primaryAction) {
                        Button(manualEntryMode ? "Camera" : "Paste Link") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                manualEntryMode.toggle()
                            }
                        }
                    }
                }
            }
        }
        .task {
            await checkCameraAvailability()
        }
    }

    // MARK: - Live Camera View

    private var liveCameraView: some View {
        ZStack {
            QRScannerCameraRepresentable(
                torchEnabled: torchEnabled,
                onTorchAvailabilityChange: { available in
                    torchAvailable = available
                },
                onCodeScanned: { code in
                    deliverCode(code)
                }
            )
            .ignoresSafeArea()

            // Darkened mask outside viewfinder cutout
            GeometryReader { proxy in
                let side = min(proxy.size.width * 0.70, 270)
                ZStack {
                    Color.black.opacity(0.48)
                        .mask(
                            Rectangle()
                                .overlay(
                                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                                        .frame(width: side, height: side)
                                        .blendMode(.destinationOut)
                                )
                                .compositingGroup()
                        )
                        .ignoresSafeArea()

                    reticleView(side: side)
                }
            }
            .allowsHitTesting(false)

            VStack {
                Spacer()

                VStack(spacing: 14) {
                    Text(subtitle)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)

                    HStack(spacing: 12) {
                        if torchAvailable {
                            Button {
                                torchEnabled.toggle()
                            } label: {
                                Label(
                                    torchEnabled ? "Light On" : "Flashlight",
                                    systemImage: torchEnabled ? "flashlight.on.fill" : "flashlight.off.fill"
                                )
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(.ultraThinMaterial, in: Capsule())
                                .foregroundStyle(.white)
                            }
                        }

                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                manualEntryMode = true
                            }
                        } label: {
                            Label("Paste Link", systemImage: "doc.on.clipboard")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(.ultraThinMaterial, in: Capsule())
                                .foregroundStyle(.white)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 18)
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(.black.opacity(0.62))
                        .overlay(
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .strokeBorder(.white.opacity(0.16), lineWidth: 1)
                        )
                )
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
            }
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) {
                scanLineActive = true
            }
        }
        .onDisappear {
            torchEnabled = false
            scanLineActive = false
        }
    }

    private func reticleView(side: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(.white.opacity(0.88), lineWidth: 2.5)
                .frame(width: side, height: side)

            if !reduceMotion {
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [.clear, Color.accentColor, .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: side - 32, height: 2.5)
                    .offset(y: scanLineActive ? (side / 2 - 22) : -(side / 2 - 22))
            }
        }
    }

    // MARK: - Simulator / Fallback Paste View

    private var fallbackPasteView: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 10) {
                    Image(systemName: cameraState == .denied ? "camera.fill" : "qrcode.viewfinder")
                        .font(.system(size: 42, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 78, height: 78)
                        .background(Color.accentColor.opacity(0.12), in: Circle())

                    Text(fallbackHeadline)
                        .font(.title3.weight(.semibold))
                        .multilineTextAlignment(.center)

                    Text(fallbackBody)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 24)

                VStack(alignment: .leading, spacing: 10) {
                    Text("Paste Pairing Link")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)

                    TextField(placeholder, text: $manualLink, axis: .vertical)
                        .lineLimit(2...5)
                        .font(.callout.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.done)
                        .padding(14)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color(.secondarySystemGroupedBackground))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color(.separator).opacity(0.5), lineWidth: 1)
                        )
                        .onSubmit { submitManualLink() }

                    HStack(spacing: 12) {
                        Button {
                            if let pasted = UIPasteboard.general.string {
                                manualLink = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        } label: {
                            Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)

                        Button {
                            submitManualLink()
                        } label: {
                            Text("Pair")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(trimmedManualLink.isEmpty)
                    }
                }
                .padding(18)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(.tertiarySystemGroupedBackground))
                )

                if cameraState == .denied {
                    Button {
                        if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(settingsURL)
                        }
                    } label: {
                        Label("Open iOS Settings for Camera", systemImage: "gear")
                            .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 28)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }

    private var fallbackHeadline: String {
        if cameraState == .denied {
            return "Camera Access Needed"
        }
        if manualEntryMode && cameraState == .ready {
            return "Enter Pairing Link"
        }
        return "Camera Unavailable"
    }

    private var fallbackBody: String {
        if cameraState == .denied {
            return "Enable camera permission in iOS Settings to scan QR codes, or paste your pairing link below."
        }
        if manualEntryMode && cameraState == .ready {
            return subtitle
        }
        return "This device or Simulator doesn't have an active camera. Paste the pairing link or token below to pair immediately."
    }

    private var trimmedManualLink: String {
        manualLink.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Actions & Permissions

    private func submitManualLink() {
        let code = trimmedManualLink
        guard !code.isEmpty else { return }
        deliverCode(code)
    }

    private func deliverCode(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !hasDeliveredResult else { return }
        hasDeliveredResult = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onCodeScanned(trimmed)
        dismiss()
    }

    private func checkCameraAvailability() async {
        #if targetEnvironment(simulator)
        cameraState = .unavailable
        #else
        guard AVCaptureDevice.default(for: .video) != nil else {
            cameraState = .unavailable
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraState = .ready
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            cameraState = granted ? .ready : .denied
        case .denied, .restricted:
            cameraState = .denied
        @unknown default:
            cameraState = .unavailable
        }
        #endif
    }
}

// MARK: - UIViewControllerRepresentable Camera Scanner

private struct QRScannerCameraRepresentable: UIViewControllerRepresentable {
    let torchEnabled: Bool
    let onTorchAvailabilityChange: @MainActor @Sendable (Bool) -> Void
    let onCodeScanned: @MainActor @Sendable (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let controller = QRScannerViewController(
            onTorchAvailabilityChange: onTorchAvailabilityChange,
            onCodeScanned: onCodeScanned
        )
        return controller
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {
        uiViewController.setTorch(enabled: torchEnabled)
    }
}

@MainActor
private final class QRScannerViewController: UIViewController {
    private let coordinator: QRSessionCoordinator
    private var previewLayer: AVCaptureVideoPreviewLayer?

    init(
        onTorchAvailabilityChange: @escaping @MainActor @Sendable (Bool) -> Void,
        onCodeScanned: @escaping @MainActor @Sendable (String) -> Void
    ) {
        self.coordinator = QRSessionCoordinator(
            onTorchAvailabilityChange: onTorchAvailabilityChange,
            onCodeScanned: onCodeScanned
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let layer = AVCaptureVideoPreviewLayer(session: coordinator.session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer

        coordinator.configureAndStart()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        coordinator.startIfConfigured()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        coordinator.stop()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    func setTorch(enabled: Bool) {
        coordinator.setTorch(enabled: enabled)
    }
}

/// Thread-safe AVFoundation capture session coordinator (Swift 6 strict-concurrency safe).
private final class QRSessionCoordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    let session = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "com.superdive.car.qrscanner.session")
    private let onTorchAvailabilityChange: @MainActor @Sendable (Bool) -> Void
    private let onCodeScanned: @MainActor @Sendable (String) -> Void
    private var isConfigured = false
    private var hasEmittedCode = false
    private var videoDevice: AVCaptureDevice?

    init(
        onTorchAvailabilityChange: @escaping @MainActor @Sendable (Bool) -> Void,
        onCodeScanned: @escaping @MainActor @Sendable (String) -> Void
    ) {
        self.onTorchAvailabilityChange = onTorchAvailabilityChange
        self.onCodeScanned = onCodeScanned
        super.init()
    }

    func configureAndStart() {
        sessionQueue.async { [weak self] in
            guard let self, !self.isConfigured else { return }

            self.session.beginConfiguration()
            defer { self.session.commitConfiguration() }

            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  self.session.canAddInput(input) else {
                return
            }

            self.videoDevice = device
            self.session.addInput(input)

            let metadataOutput = AVCaptureMetadataOutput()
            guard self.session.canAddOutput(metadataOutput) else { return }
            self.session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: self.sessionQueue)
            if metadataOutput.availableMetadataObjectTypes.contains(.qr) {
                metadataOutput.metadataObjectTypes = [.qr]
            }

            self.isConfigured = true
            let hasTorch = device.hasTorch
            Task { @MainActor [onTorchAvailabilityChange = self.onTorchAvailabilityChange] in
                onTorchAvailabilityChange(hasTorch)
            }

            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    func startIfConfigured() {
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, !self.hasEmittedCode, !self.session.isRunning else { return }
            self.session.startRunning()
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.applyTorch(enabled: false)
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func setTorch(enabled: Bool) {
        sessionQueue.async { [weak self] in
            self?.applyTorch(enabled: enabled)
        }
    }

    private func applyTorch(enabled: Bool) {
        guard let device = videoDevice, device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            device.torchMode = enabled ? .on : .off
            device.unlockForConfiguration()
        } catch {
            // Ignore transient torch lock errors.
        }
    }

    nonisolated func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        // Guaranteed to run on `sessionQueue`.
        guard !hasEmittedCode else { return }
        for object in metadataObjects {
            guard let readable = object as? AVMetadataMachineReadableCodeObject,
                  readable.type == .qr,
                  let code = readable.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !code.isEmpty else {
                continue
            }
            hasEmittedCode = true
            applyTorch(enabled: false)
            if session.isRunning {
                session.stopRunning()
            }
            Task { @MainActor [onCodeScanned = self.onCodeScanned] in
                onCodeScanned(code)
            }
            break
        }
    }
}
