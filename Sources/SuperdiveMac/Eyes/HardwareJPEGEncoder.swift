import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import SuperdiveCore
import Synchronization
import VideoToolbox

internal enum EncoderError: Error, Sendable {
    case sessionCreationFailed(OSStatus)
    case encodeFailed(OSStatus)
    case emptyOutput
    case cropBufferCreationFailed(CVReturn)
    case unsupportedPixelFormat(OSType)
}

/// Persistent hardware-accelerated VideoToolbox JPEG encoder (`kCMVideoCodecType_JPEG`)
/// with LRU session caching per `(width, height, quality)` and fast in-RAM 420f/BGRA sub-rect cropping.
internal final class HardwareJPEGEncoder: Sendable {
    private struct SessionKey: Hashable, Sendable {
        let width: Int
        let height: Int
        let qualityBits: UInt32
    }

    private struct CropBufferKey: Hashable, Sendable {
        let width: Int
        let height: Int
        let pixelFormat: OSType
    }

    private struct SessionEntry: Sendable {
        let key: SessionKey
        let managed: ManagedCompressionSession
    }

    private struct CropBufferEntry: Sendable {
        let key: CropBufferKey
        let buffer: SendablePixelBuffer
    }

    private struct State: Sendable {
        /// Persistent sessions warmed via `warmUp` (e.g. `.glance`, `.look`, `(280, 280)` crops),
        /// isolated from the dynamic crop LRU so arbitrary crops never evict warm full-frame sessions.
        var pinnedSessions: [SessionEntry] = []
        var sessions: [SessionEntry] = []
        var cropBuffers: [CropBufferEntry] = []
        var nextPTS: Int64 = 1
    }

    private static let maxPinnedSessions = 12

    /// Tiny thread-safe box to bridge the VideoToolbox C completion block cleanly under Swift 6.
    private final class EncodeResultBox: Sendable {
        let result = Mutex<Result<Data, EncoderError>?>(nil)
    }

    private let state = Mutex<State>(State())
    private let maxCachedSessions: Int
    private let maxCachedCropBuffers: Int
    let defaultQuality: Float

    init(
        quality: Float = EyesLimits.defaultQuality,
        maxCachedSessions: Int = 6,
        maxCachedCropBuffers: Int = 4
    ) {
        self.defaultQuality = min(max(quality, 0.1), 1.0)
        self.maxCachedSessions = max(2, maxCachedSessions)
        self.maxCachedCropBuffers = max(1, maxCachedCropBuffers)
    }

    /// Pre-warms and pins a persistent hardware JPEG `VTCompressionSession` for `(width, height)`.
    /// Calling this on `start()` for `.glance`, `.look`, and `(280, 280)` removes cold-start latency
    /// and protects those sessions from eviction by arbitrary crop sizes.
    func warmUp(width: Int, height: Int, quality: Float? = nil) throws {
        let q = min(max(quality ?? defaultQuality, 0.1), 1.0)
        let key = SessionKey(width: width, height: height, qualityBits: q.bitPattern)
        try state.withLock { state in
            _ = try acquireSessionLocked(&state, key: key, quality: q, pin: true)
        }
    }

    /// Releases scratch crop pixel buffers while keeping warm `VTCompressionSession`s alive until `deinit`.
    func releaseScratchBuffers() {
        state.withLock { state in
            state.cropBuffers.removeAll(keepingCapacity: false)
        }
    }

    /// Invalidates all cached `VTCompressionSession` instances and releases scratch crop buffers.
    func invalidateAll() {
        let evicted = state.withLock { state -> [ManagedCompressionSession] in
            let old = state.pinnedSessions.map(\.managed) + state.sessions.map(\.managed)
            state.pinnedSessions.removeAll(keepingCapacity: false)
            state.sessions.removeAll(keepingCapacity: false)
            state.cropBuffers.removeAll(keepingCapacity: false)
            return old
        }
        for managed in evicted {
            managed.invalidate()
        }
    }

    /// Encodes `pixelBuffer` to JPEG at `(targetWidth, targetHeight)` using a persistent hardware `VTCompressionSession`.
    /// Returns the JPEG bytes and the elapsed encode duration in milliseconds.
    func encode(
        _ wrappedBuffer: SendablePixelBuffer,
        targetWidth: Int,
        targetHeight: Int,
        quality: Float? = nil
    ) throws -> (data: Data, encodeMs: Double) {
        let start = ContinuousClock.now
        let q = min(max(quality ?? defaultQuality, 0.1), 1.0)
        let key = SessionKey(width: targetWidth, height: targetHeight, qualityBits: q.bitPattern)

        let data = try state.withLock { state -> Data in
            let managed = try acquireSessionLocked(&state, key: key, quality: q)
            let ptsValue = state.nextPTS
            state.nextPTS += 1
            return try encodeLocked(
                session: managed.session,
                pixelBuffer: wrappedBuffer.buffer,
                pts: CMTime(value: ptsValue, timescale: 1000)
            )
        }

        let elapsedMs = start.duration(to: .now).milliseconds
        return (data, elapsedMs)
    }

    /// Cuts `sourcePixelRect` (even-aligned) from the in-RAM `CVPixelBuffer` and encodes it to JPEG
    /// at `(targetWidth, targetHeight)`.
    func encodeCrop(
        _ wrappedBuffer: SendablePixelBuffer,
        sourcePixelRect: CGRect,
        targetWidth: Int,
        targetHeight: Int,
        quality: Float? = nil
    ) throws -> (data: Data, encodeMs: Double) {
        let start = ContinuousClock.now
        let src = wrappedBuffer.buffer
        let srcW = CVPixelBufferGetWidth(src)
        let srcH = CVPixelBufferGetHeight(src)

        let cropX = max(0, min(srcW - 2, Int(sourcePixelRect.minX.rounded()) & ~1))
        let cropY = max(0, min(srcH - 2, Int(sourcePixelRect.minY.rounded()) & ~1))
        let cropW = max(2, min(srcW - cropX, Int(sourcePixelRect.width.rounded()) & ~1))
        let cropH = max(2, min(srcH - cropY, Int(sourcePixelRect.height.rounded()) & ~1))

        let q = min(max(quality ?? defaultQuality, 0.1), 1.0)
        let key = SessionKey(width: targetWidth, height: targetHeight, qualityBits: q.bitPattern)

        let data = try state.withLock { state -> Data in
            let bufferToEncode: CVPixelBuffer
            if cropX == 0 && cropY == 0 && cropW == srcW && cropH == srcH {
                bufferToEncode = src
            } else {
                let format = CVPixelBufferGetPixelFormatType(src)
                let dst = try acquireCropBufferLocked(&state, width: cropW, height: cropH, pixelFormat: format)
                try copySubRect(from: src, x: cropX, y: cropY, width: cropW, height: cropH, to: dst)
                bufferToEncode = dst
            }

            let managed = try acquireSessionLocked(&state, key: key, quality: q)
            let ptsValue = state.nextPTS
            state.nextPTS += 1
            return try encodeLocked(
                session: managed.session,
                pixelBuffer: bufferToEncode,
                pts: CMTime(value: ptsValue, timescale: 1000)
            )
        }

        let elapsedMs = start.duration(to: .now).milliseconds
        return (data, elapsedMs)
    }

    // MARK: - Private helpers (called under `state` lock)

    private func acquireSessionLocked(
        _ state: inout State,
        key: SessionKey,
        quality: Float,
        pin: Bool = false
    ) throws -> ManagedCompressionSession {
        if let idx = state.pinnedSessions.firstIndex(where: { $0.key == key }) {
            let entry = state.pinnedSessions.remove(at: idx)
            state.pinnedSessions.append(entry)
            return entry.managed
        }

        if let idx = state.sessions.firstIndex(where: { $0.key == key }) {
            let entry = state.sessions.remove(at: idx)
            if pin {
                if state.pinnedSessions.count >= Self.maxPinnedSessions {
                    let evicted = state.pinnedSessions.removeFirst()
                    evicted.managed.invalidate()
                }
                state.pinnedSessions.append(entry)
            } else {
                state.sessions.append(entry) // Mark most-recently-used
            }
            return entry.managed
        }

        let created = try createSession(width: key.width, height: key.height, quality: quality)
        if pin {
            if state.pinnedSessions.count >= Self.maxPinnedSessions {
                let evicted = state.pinnedSessions.removeFirst()
                evicted.managed.invalidate()
            }
            state.pinnedSessions.append(SessionEntry(key: key, managed: created))
        } else {
            if state.sessions.count >= maxCachedSessions {
                let evicted = state.sessions.removeFirst()
                evicted.managed.invalidate()
            }
            state.sessions.append(SessionEntry(key: key, managed: created))
        }
        return created
    }

    private func createSession(width: Int, height: Int, quality: Float) throws -> ManagedCompressionSession {
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: kCFBooleanTrue as Any,
        ]

        var rawSession: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_JPEG,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &rawSession
        )

        guard createStatus == noErr, let session = rawSession else {
            throw EncoderError.sessionCreationFailed(createStatus)
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: quality))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)

        let transferProps: [CFString: Any] = [
            kVTPixelTransferPropertyKey_ScalingMode: kVTScalingMode_Normal,
        ]
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_PixelTransferProperties,
            value: transferProps as CFDictionary
        )

        VTCompressionSessionPrepareToEncodeFrames(session)
        return ManagedCompressionSession(session)
    }

    private func encodeLocked(
        session: VTCompressionSession,
        pixelBuffer: CVPixelBuffer,
        pts: CMTime
    ) throws -> Data {
        let box = EncodeResultBox()

        let encodeStatus = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: nil,
            infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            guard status == noErr else {
                box.result.withLock { $0 = .failure(.encodeFailed(status)) }
                return
            }
            guard let sampleBuffer, let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                box.result.withLock { $0 = .failure(.emptyOutput) }
                return
            }

            var totalLength = 0
            var dataPointer: UnsafeMutablePointer<CChar>?
            let ptrStatus = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: nil,
                totalLengthOut: &totalLength,
                dataPointerOut: &dataPointer
            )

            if ptrStatus == kCMBlockBufferNoErr, let dataPointer, totalLength > 0 {
                let data = Data(bytes: dataPointer, count: totalLength)
                box.result.withLock { $0 = .success(data) }
                return
            }

            let length = CMBlockBufferGetDataLength(blockBuffer)
            guard length > 0 else {
                box.result.withLock { $0 = .failure(.emptyOutput) }
                return
            }

            var data = Data(count: length)
            let copyStatus = data.withUnsafeMutableBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferCopyDataBytes(
                    blockBuffer,
                    atOffset: 0,
                    dataLength: length,
                    destination: base
                )
            }
            if copyStatus == kCMBlockBufferNoErr {
                box.result.withLock { $0 = .success(data) }
            } else {
                box.result.withLock { $0 = .failure(.encodeFailed(copyStatus)) }
            }
        }

        guard encodeStatus == noErr else {
            throw EncoderError.encodeFailed(encodeStatus)
        }

        let completeStatus = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: pts)
        guard completeStatus == noErr else {
            throw EncoderError.encodeFailed(completeStatus)
        }

        guard let outcome = box.result.withLock({ $0 }) else {
            throw EncoderError.emptyOutput
        }
        return try outcome.get()
    }

    private func acquireCropBufferLocked(
        _ state: inout State,
        width: Int,
        height: Int,
        pixelFormat: OSType
    ) throws -> CVPixelBuffer {
        let key = CropBufferKey(width: width, height: height, pixelFormat: pixelFormat)
        if let idx = state.cropBuffers.firstIndex(where: { $0.key == key }) {
            let entry = state.cropBuffers.remove(at: idx)
            state.cropBuffers.append(entry)
            return entry.buffer.buffer
        }

        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
        ]
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            pixelFormat,
            attrs as CFDictionary,
            &created
        )
        guard status == kCVReturnSuccess, let buffer = created else {
            throw EncoderError.cropBufferCreationFailed(status)
        }

        if state.cropBuffers.count >= maxCachedCropBuffers {
            state.cropBuffers.removeFirst()
        }
        state.cropBuffers.append(CropBufferEntry(key: key, buffer: SendablePixelBuffer(buffer: buffer)))
        return buffer
    }

    private func copySubRect(
        from src: CVPixelBuffer,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        to dst: CVPixelBuffer
    ) throws {
        // Propagate color attachments so JPEG color reproduction matches the full frame.
        CVBufferPropagateAttachments(src, dst)
        // Never carry a source clean aperture onto the freshly cropped buffer.
        CVBufferRemoveAttachment(dst, kCVImageBufferCleanApertureKey)

        let format = CVPixelBufferGetPixelFormatType(src)

        CVPixelBufferLockBaseAddress(src, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }

        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            guard let srcY = CVPixelBufferGetBaseAddressOfPlane(src, 0),
                  let dstY = CVPixelBufferGetBaseAddressOfPlane(dst, 0),
                  let srcUV = CVPixelBufferGetBaseAddressOfPlane(src, 1),
                  let dstUV = CVPixelBufferGetBaseAddressOfPlane(dst, 1) else {
                throw EncoderError.cropBufferCreationFailed(kCVReturnInvalidPixelBufferAttributes)
            }

            let srcYStride = CVPixelBufferGetBytesPerRowOfPlane(src, 0)
            let dstYStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 0)
            for row in 0..<height {
                let s = srcY.advanced(by: (y + row) * srcYStride + x)
                let d = dstY.advanced(by: row * dstYStride)
                memcpy(d, s, width)
            }

            let srcUVStride = CVPixelBufferGetBytesPerRowOfPlane(src, 1)
            let dstUVStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 1)
            let uvHeight = height / 2
            let uvY = y / 2
            // Each CbCr pair is 2 bytes, so horizontal byte offset is (x / 2) * 2 == x and byte width is (width / 2) * 2 == width.
            for row in 0..<uvHeight {
                let s = srcUV.advanced(by: (uvY + row) * srcUVStride + x)
                let d = dstUV.advanced(by: row * dstUVStride)
                memcpy(d, s, width)
            }

        case kCVPixelFormatType_32BGRA, kCVPixelFormatType_32ARGB:
            guard let srcBase = CVPixelBufferGetBaseAddress(src),
                  let dstBase = CVPixelBufferGetBaseAddress(dst) else {
                throw EncoderError.cropBufferCreationFailed(kCVReturnInvalidPixelBufferAttributes)
            }
            let srcStride = CVPixelBufferGetBytesPerRow(src)
            let dstStride = CVPixelBufferGetBytesPerRow(dst)
            let rowBytes = width * 4
            let xOffset = x * 4
            for row in 0..<height {
                let s = srcBase.advanced(by: (y + row) * srcStride + xOffset)
                let d = dstBase.advanced(by: row * dstStride)
                memcpy(d, s, rowBytes)
            }

        default:
            throw EncoderError.unsupportedPixelFormat(format)
        }
    }
}
