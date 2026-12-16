import CoreGraphics
import Foundation
import ScreenCaptureKit
import SuperdiveCore
import Vision

/// Decodes T3 Code pairing QR codes from images or live ScreenCaptureKit display screenshots via Apple Vision.
public struct QRCodeScanner: Sendable {
    /// Captures one image per active display for QR code scanning. Tests inject a deterministic provider.
    public typealias ScreenCaptureProvider = @Sendable () async throws -> [CGImage]

    private let captureDisplays: ScreenCaptureProvider

    public init(captureDisplays: @escaping ScreenCaptureProvider = QRCodeScanner.liveCaptureDisplays) {
        self.captureDisplays = captureDisplays
    }

    // MARK: - Image Decoding

    /// Decodes all unique non-empty QR code string payloads found in `image` using `VNDetectBarcodesRequest`.
    public static func decodeQRPayloads(from image: CGImage) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        return extractPayloads(from: request)
    }

    /// Decodes all unique non-empty QR code string payloads found in encoded image `data` (PNG, JPEG, TIFF, etc.).
    public static func decodeQRPayloads(from imageData: Data) throws -> [String] {
        guard !imageData.isEmpty else { return [] }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(data: imageData, options: [:])
        try handler.perform([request])
        return extractPayloads(from: request)
    }

    /// Decodes the best T3 Code pairing link found in `image`, preferring explicit pairing links over bare tokens.
    public static func pairingLink(
        from image: CGImage,
        fallbackServerURL: String = T3CodeSettings.defaultServerURLString
    ) throws -> T3CodePairingLink? {
        let payloads = try decodeQRPayloads(from: image)
        return selectPairingLink(from: payloads, fallbackServerURL: fallbackServerURL)
    }

    /// Decodes the best T3 Code pairing link found in encoded image `data`.
    public static func pairingLink(
        from imageData: Data,
        fallbackServerURL: String = T3CodeSettings.defaultServerURLString
    ) throws -> T3CodePairingLink? {
        let payloads = try decodeQRPayloads(from: imageData)
        return selectPairingLink(from: payloads, fallbackServerURL: fallbackServerURL)
    }

    // MARK: - Screen Scanning

    /// Captures active displays (excluding Superdive's own windows) and scans for a T3 Code pairing QR code.
    ///
    /// Returns `nil` when no T3 Code pairing QR code is visible on any display.
    /// Throws `SuperdiveError.permission` if Screen Recording permission has not been granted.
    public func scanScreenForPairingLink(
        fallbackServerURL: String = T3CodeSettings.defaultServerURLString
    ) async throws -> T3CodePairingLink? {
        let images = try await captureDisplays()
        var allPayloads: [String] = []
        for image in images {
            let payloads = try Self.decodeQRPayloads(from: image)
            allPayloads.append(contentsOf: payloads)
        }
        return Self.selectPairingLink(from: allPayloads, fallbackServerURL: fallbackServerURL)
    }

    /// Convenience static entry point using live ScreenCaptureKit display capture.
    public static func scanScreenForPairingLink(
        fallbackServerURL: String = T3CodeSettings.defaultServerURLString
    ) async throws -> T3CodePairingLink? {
        try await QRCodeScanner().scanScreenForPairingLink(fallbackServerURL: fallbackServerURL)
    }

    // MARK: - Live ScreenCaptureKit Capture

    /// Captures one screenshot per active display via `SCScreenshotManager.captureImage(contentFilter:configuration:)`,
    /// excluding Superdive's own windows so Settings never obscures a QR code behind it.
    public static func liveCaptureDisplays() async throws -> [CGImage] {
        guard CGPreflightScreenCaptureAccess() else {
            throw SuperdiveError.permission(Permission.screenRecording.title)
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw mapCaptureError(error)
        }

        guard !content.displays.isEmpty else {
            throw SuperdiveError.refused("No active display available to scan for a QR code.")
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        var images: [CGImage] = []
        var firstError: (any Error)?

        for display in content.displays {
            let filter = DisplayRouter.makeContentFilter(
                for: display,
                in: content,
                ownPID: ownPID,
                excludeOwnWindows: true
            )
            let config = screenshotConfiguration(for: display)
            do {
                let image = try await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: config
                )
                images.append(image)
            } catch {
                firstError = firstError ?? error
            }
        }

        if images.isEmpty, let firstError {
            throw mapCaptureError(firstError)
        }
        return images
    }

    // MARK: - Helpers

    private static func screenshotConfiguration(for display: SCDisplay) -> SCStreamConfiguration {
        let physical = DisplayRouter.physicalPixelSize(for: display)
        let maxLongSide: CGFloat = 3840
        let longSide = max(physical.width, physical.height)
        let scale = longSide > maxLongSide ? (maxLongSide / longSide) : 1.0
        let width = max(2, Int((physical.width * scale).rounded()))
        let height = max(2, Int((physical.height * scale).rounded()))

        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.showsCursor = false
        config.capturesAudio = false
        config.scalesToFit = true
        config.captureResolution = .best
        return config
    }

    private static func extractPayloads(from request: VNDetectBarcodesRequest) -> [String] {
        var seen = Set<String>()
        var payloads: [String] = []
        for observation in request.results ?? [] {
            guard let raw = observation.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  seen.insert(raw).inserted else {
                continue
            }
            payloads.append(raw)
        }
        return payloads
    }

    private static func selectPairingLink(
        from payloads: [String],
        fallbackServerURL: String
    ) -> T3CodePairingLink? {
        // Prefer explicit pairing links (t3code://, http(s)://.../pair#token=..., JSON) over bare tokens.
        for payload in payloads {
            if let explicit = T3CodePairingLink.parseExplicit(payload, fallbackServerURL: fallbackServerURL) {
                return explicit
            }
        }
        for payload in payloads {
            if let bare = T3CodePairingLink.parse(payload, fallbackServerURL: fallbackServerURL) {
                return bare
            }
        }
        return nil
    }

    private static func mapCaptureError(_ error: any Error) -> SuperdiveError {
        if let superdive = error as? SuperdiveError { return superdive }
        if !CGPreflightScreenCaptureAccess() {
            return .permission(Permission.screenRecording.title)
        }
        return .refused("Couldn't capture the screen for QR scanning: \((error as NSError).localizedDescription)")
    }
}
