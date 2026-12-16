import Accelerate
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

/// Persistent hardware-accelerated Apple Silicon JPEG encoder (`kCMVideoCodecType_JPEG` / `ajpeg`)
/// with lock-striped per-size session concurrency, single-pass `vImage` Lanczos crop+scale into
/// shared encoder-pool IOSurfaces, and reusable hardware `VTPixelTransferSession` fallback for
/// non-`420f` pixel formats.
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
        let slot: CompressionSlot
    }

    private struct CropBufferEntry: Sendable {
        let key: CropBufferKey
        let buffer: SendablePixelBuffer
    }

    private struct CropRect: Sendable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    /// Global metadata guarded by `cacheState` for nanoseconds only (never held across I/O, scaling, or encoding).
    private struct CacheState: Sendable {
        /// Persistent sessions warmed via `warmUp` (e.g. `.glance`, `.look`, `(280, 280)` crops),
        /// isolated from the dynamic crop LRU so arbitrary crops never evict warm full-frame sessions.
        var pinnedSessions: [SessionEntry] = []
        var sessions: [SessionEntry] = []
        /// Check-out / check-in pool for rare non-IOSurface / odd-dimension fallback crops.
        var fallbackCropBuffers: [CropBufferEntry] = []
        /// Lazily initialized persistent hardware pixel transfer session for cropped `420v` / `32BGRA` / `32ARGB`.
        var cropTransferSession: ManagedTransferSession?
        /// Lazily initialized persistent hardware pixel transfer session for full-frame `420v` / `32BGRA` / `32ARGB`.
        var fullTransferSession: ManagedTransferSession?
    }

    private static let maxPinnedSessions = 12
    private static let maxSlotRetryAttempts = 3

    // MARK: - Zero-allocation C-callback bridge (allocated once per session, not per frame)

    private final class CallbackBox: Sendable {
        private struct CallbackState: Sendable {
            var expectedGeneration: UInt = 0
            var outcome: Result<Data, EncoderError>?
        }

        private let state = Mutex(CallbackState())

        func prepare(generation: UInt) {
            state.withLock { s in
                s.expectedGeneration = generation
                s.outcome = nil
            }
        }

        func complete(generation: UInt, outcome: Result<Data, EncoderError>) {
            state.withLock { s in
                if s.expectedGeneration == generation {
                    s.outcome = outcome
                }
            }
        }

        func takeResult(generation: UInt) -> Result<Data, EncoderError>? {
            state.withLock { s in
                guard s.expectedGeneration == generation else { return nil }
                let result = s.outcome
                s.outcome = nil
                return result
            }
        }

        /// Static C callback avoids per-frame Swift closure capture, `Block_copy`, and heap box allocations.
        static let outputCallback: VTCompressionOutputCallback = { outputRefCon, sourceFrameRefCon, status, _, sampleBuffer in
            guard let outputRefCon else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(outputRefCon).takeUnretainedValue()
            let generation = UInt(bitPattern: sourceFrameRefCon)

            guard status == noErr else {
                box.complete(generation: generation, outcome: .failure(.encodeFailed(status)))
                return
            }
            guard let sampleBuffer, let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                box.complete(generation: generation, outcome: .failure(.emptyOutput))
                return
            }

            var lengthAtOffset = 0
            var totalLength = 0
            var dataPointer: UnsafeMutablePointer<CChar>?
            let ptrStatus = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: &lengthAtOffset,
                totalLengthOut: &totalLength,
                dataPointerOut: &dataPointer
            )

            if ptrStatus == kCMBlockBufferNoErr,
               let dataPointer,
               totalLength > 0,
               lengthAtOffset == totalLength {
                box.complete(generation: generation, outcome: .success(Data(bytes: dataPointer, count: totalLength)))
                return
            }

            let length = CMBlockBufferGetDataLength(blockBuffer)
            guard length > 0 else {
                box.complete(generation: generation, outcome: .failure(.emptyOutput))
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
                box.complete(generation: generation, outcome: .success(data))
            } else {
                box.complete(generation: generation, outcome: .failure(.encodeFailed(copyStatus)))
            }
        }
    }

    // MARK: - Reusable 64-byte-aligned vImage scratch buffer (zero per-frame malloc/free)

    private final class ScratchBuffer: @unchecked Sendable {
        private var pointer: UnsafeMutableRawPointer?
        private var capacity: Int = 0

        func ensureCapacity(_ requiredBytes: Int) -> UnsafeMutableRawPointer? {
            guard requiredBytes > 0 else { return nil }
            if requiredBytes <= capacity, let pointer {
                return pointer
            }
            pointer?.deallocate()
            let allocated = UnsafeMutableRawPointer.allocate(byteCount: requiredBytes, alignment: 64)
            pointer = allocated
            capacity = requiredBytes
            return allocated
        }

        func release() {
            pointer?.deallocate()
            pointer = nil
            capacity = 0
        }

        deinit {
            pointer?.deallocate()
        }
    }

    // MARK: - Persistent reusable hardware VTPixelTransferSession

    private final class ManagedTransferSession: @unchecked Sendable {
        private let session: VTPixelTransferSession
        private let lock = Mutex<Bool>(false) // true once invalidated

        init?(scalingMode: CFString) {
            var raw: VTPixelTransferSession?
            let status = VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &raw)
            guard status == noErr, let session = raw else { return nil }
            let props: [CFString: Any] = [
                kVTPixelTransferPropertyKey_ScalingMode: scalingMode,
                kVTPixelTransferPropertyKey_RealTime: kCFBooleanTrue as Any,
                // JPEG (JFIF) decodes YCbCr with BT.601; ensure RGB/420v -> 420f transfer uses BT.601.
                kVTPixelTransferPropertyKey_DestinationYCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4,
            ]
            VTSessionSetProperties(session, propertyDictionary: props as CFDictionary)
            self.session = session
        }

        func transfer(from source: CVPixelBuffer, to destination: CVPixelBuffer) -> OSStatus {
            lock.withLock { invalidated in
                guard !invalidated else { return kVTInvalidSessionErr }
                return VTPixelTransferSessionTransferImage(session, from: source, to: destination)
            }
        }

        func invalidate() {
            lock.withLock { invalidated in
                guard !invalidated else { return }
                invalidated = true
                VTPixelTransferSessionInvalidate(session)
            }
        }

        deinit {
            invalidate()
        }
    }

    // MARK: - Per-session lock-striped hardware JPEG compression slot

    private enum SlotEncodeOutcome: Sendable {
        case encoded(Data)
        case invalidated
    }

    private final class CompressionSlot: @unchecked Sendable {
        private struct SlotState: Sendable {
            var isInvalidated: Bool = false
            var nextPTS: Int64 = 1
            var generation: UInt = 0
            /// Reusable encoder-pool IOSurface-backed `420f` staging buffer matching `(width, height)` exactly.
            /// Allows `ajpeg` to encode directly with zero internal pixel-transfer pass.
            var stagingBuffer: SendablePixelBuffer?
            /// Reusable 64-byte-aligned scratch buffer for `vImageScale_Planar8` / `vImageScale_CbCr8`.
            let vImageScratch = ScratchBuffer()
        }

        let width: Int
        let height: Int
        private let managed: ManagedCompressionSession
        /// Stored on `CompressionSlot` so it outlives all C callbacks; `invalidate()`/`deinit` always
        /// flushes and invalidates `managed` before `callbackBox` is released.
        private let callbackBox: CallbackBox
        private let lock = Mutex(SlotState())

        init(width: Int, height: Int, quality: Float) throws {
            let box = CallbackBox()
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
                outputCallback: CallbackBox.outputCallback,
                refcon: Unmanaged.passUnretained(box).toOpaque(),
                compressionSessionOut: &rawSession
            )

            guard createStatus == noErr, let session = rawSession else {
                throw EncoderError.sessionCreationFailed(createStatus)
            }

            let transferProps: [CFString: Any] = [
                kVTPixelTransferPropertyKey_ScalingMode: kVTScalingMode_Normal,
                kVTPixelTransferPropertyKey_RealTime: kCFBooleanTrue as Any,
            ]
            let sessionProps: [CFString: Any] = [
                kVTCompressionPropertyKey_Quality: NSNumber(value: quality),
                kVTCompressionPropertyKey_RealTime: kCFBooleanTrue as Any,
                kVTCompressionPropertyKey_MaximizePowerEfficiency: kCFBooleanFalse as Any,
                kVTCompressionPropertyKey_PixelTransferProperties: transferProps as CFDictionary,
            ]
            VTSessionSetProperties(session, propertyDictionary: sessionProps as CFDictionary)
            VTCompressionSessionPrepareToEncodeFrames(session)

            self.width = width
            self.height = height
            self.callbackBox = box
            self.managed = ManagedCompressionSession(session)
        }

        deinit {
            invalidate()
        }

        func prewarmStagingBuffer() {
            guard (width & 1) == 0, (height & 1) == 0 else { return }
            lock.withLock { state in
                guard !state.isInvalidated else { return }
                _ = acquireStagingBufferLocked(&state)
            }
        }

        func releaseScratch() {
            lock.withLock { state in
                state.stagingBuffer = nil
                state.vImageScratch.release()
            }
        }

        func invalidate() {
            lock.withLock { state in
                guard !state.isInvalidated else { return }
                state.isInvalidated = true
                VTCompressionSessionCompleteFrames(managed.session, untilPresentationTimeStamp: .invalid)
                managed.invalidate()
                state.stagingBuffer = nil
                state.vImageScratch.release()
            }
        }

        /// Full-frame encode (or already-cropped fallback buffer) through this session.
        func encodeFullFrame(
            _ src: CVPixelBuffer,
            transferSession: ManagedTransferSession?
        ) throws -> SlotEncodeOutcome {
            try lock.withLock { state -> SlotEncodeOutcome in
                guard !state.isInvalidated else { return .invalidated }

                let srcW = CVPixelBufferGetWidth(src)
                let srcH = CVPixelBufferGetHeight(src)
                let format = CVPixelBufferGetPixelFormatType(src)

                let bufferToEncode: CVPixelBuffer
                if format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
                    if srcW == width, srcH == height, CVPixelBufferGetIOSurface(src) != nil {
                        // True zero-copy fast path: IOSurface already matches encoder dimensions & format.
                        bufferToEncode = src
                    } else if (srcW & 1) == 0, (srcH & 1) == 0,
                              (width & 1) == 0, (height & 1) == 0,
                              CVPixelBufferGetPlaneCount(src) == 2,
                              let dst = acquireStagingBufferLocked(&state),
                              try Self.prepare420fSubRect(
                                  from: src,
                                  crop: CropRect(x: 0, y: 0, width: srcW, height: srcH),
                                  to: dst,
                                  dstWidth: width,
                                  dstHeight: height,
                                  scratch: state.vImageScratch
                              ) {
                        bufferToEncode = dst
                    } else {
                        bufferToEncode = src
                    }
                } else if (width & 1) == 0, (height & 1) == 0,
                          let transferSession,
                          let dst = acquireStagingBufferLocked(&state) {
                    CVBufferRemoveAllAttachments(dst)
                    if transferSession.transfer(from: src, to: dst) == noErr {
                        CVBufferRemoveAttachment(dst, kCVImageBufferCleanApertureKey)
                        bufferToEncode = dst
                    } else {
                        bufferToEncode = src
                    }
                } else {
                    bufferToEncode = src
                }

                let data = try encodeSynchronouslyLocked(&state, pixelBuffer: bufferToEncode)
                return .encoded(data)
            }
        }

        /// Single-pass crop (+ optional scale) directly into the session's shared-pool `420f` IOSurface.
        /// Returns `nil` when caller should fall back to an explicit non-IOSurface crop buffer.
        func encodeDirectCrop(
            _ src: CVPixelBuffer,
            crop: CropRect,
            transferSession: ManagedTransferSession?
        ) throws -> SlotEncodeOutcome? {
            try lock.withLock { state -> SlotEncodeOutcome? in
                guard !state.isInvalidated else { return .invalidated }
                guard (width & 1) == 0, (height & 1) == 0 else { return nil }

                let format = CVPixelBufferGetPixelFormatType(src)

                if format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                   (crop.x & 1) == 0, (crop.y & 1) == 0,
                   (crop.width & 1) == 0, (crop.height & 1) == 0,
                   CVPixelBufferGetPlaneCount(src) == 2,
                   let dst = acquireStagingBufferLocked(&state),
                   try Self.prepare420fSubRect(
                       from: src,
                       crop: crop,
                       to: dst,
                       dstWidth: width,
                       dstHeight: height,
                       scratch: state.vImageScratch
                   ) {
                    let data = try encodeSynchronouslyLocked(&state, pixelBuffer: dst)
                    return .encoded(data)
                }

                // Zero-copy IOSurface alias + reusable hardware VTPixelTransferSession for 420v / 32BGRA / 32ARGB
                // (crops in hardware before scaling and converts directly to encoder-native 420f without CPU locks).
                if let transferSession,
                   let dst = acquireStagingBufferLocked(&state),
                   let alias = Self.makeCleanApertureAlias(from: src, crop: crop) {
                    CVBufferRemoveAllAttachments(dst)
                    if transferSession.transfer(from: alias, to: dst) == noErr {
                        CVBufferRemoveAttachment(dst, kCVImageBufferCleanApertureKey)
                        let data = try encodeSynchronouslyLocked(&state, pixelBuffer: dst)
                        return .encoded(data)
                    }
                }

                return nil
            }
        }

        // MARK: - Slot internals (called under `lock`)

        private func encodeSynchronouslyLocked(
            _ state: inout SlotState,
            pixelBuffer: CVPixelBuffer
        ) throws -> Data {
            let ptsValue = state.nextPTS
            state.nextPTS += 1
            let pts = CMTime(value: ptsValue, timescale: 1000)

            state.generation &+= 1
            if state.generation == 0 {
                state.generation = 1
            }
            let generation = state.generation
            callbackBox.prepare(generation: generation)

            let encodeStatus = VTCompressionSessionEncodeFrame(
                managed.session,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: pts,
                duration: .invalid,
                frameProperties: nil,
                sourceFrameRefcon: UnsafeMutableRawPointer(bitPattern: generation),
                infoFlagsOut: nil
            )
            guard encodeStatus == noErr else {
                throw EncoderError.encodeFailed(encodeStatus)
            }

            let completeStatus = VTCompressionSessionCompleteFrames(managed.session, untilPresentationTimeStamp: pts)
            guard completeStatus == noErr else {
                throw EncoderError.encodeFailed(completeStatus)
            }

            guard let outcome = callbackBox.takeResult(generation: generation) else {
                throw EncoderError.emptyOutput
            }
            return try outcome.get()
        }

        private func acquireStagingBufferLocked(_ state: inout SlotState) -> CVPixelBuffer? {
            if let existing = state.stagingBuffer {
                return existing.buffer
            }

            if let pool = VTCompressionSessionGetPixelBufferPool(managed.session) {
                var pooled: CVPixelBuffer?
                if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pooled) == kCVReturnSuccess,
                   let buffer = pooled,
                   CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                   CVPixelBufferGetWidth(buffer) == width,
                   CVPixelBufferGetHeight(buffer) == height {
                    state.stagingBuffer = SendablePixelBuffer(buffer: buffer)
                    return buffer
                }
            }

            let attrs: [CFString: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                kCVPixelBufferBytesPerRowAlignmentKey: 32,
                kCVPixelBufferPlaneAlignmentKey: 16,
            ]
            var created: CVPixelBuffer?
            guard CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                attrs as CFDictionary,
                &created
            ) == kCVReturnSuccess, let buffer = created else {
                return nil
            }

            state.stagingBuffer = SendablePixelBuffer(buffer: buffer)
            return buffer
        }

        /// Crops and optionally Lanczos-scales a `420f` sub-rect directly into `dst` in a single pass.
        /// Holds `.readOnly` lock on `src` only for the microsecond `vImage` operation and unlocks before JPEG encode.
        private static func prepare420fSubRect(
            from src: CVPixelBuffer,
            crop: CropRect,
            to dst: CVPixelBuffer,
            dstWidth: Int,
            dstHeight: Int,
            scratch: ScratchBuffer
        ) throws -> Bool {
            guard crop.x >= 0, crop.y >= 0, crop.width >= 2, crop.height >= 2,
                  dstWidth >= 2, dstHeight >= 2,
                  CVPixelBufferGetPlaneCount(dst) == 2,
                  crop.x + crop.width <= CVPixelBufferGetWidthOfPlane(src, 0),
                  crop.y + crop.height <= CVPixelBufferGetHeightOfPlane(src, 0),
                  (crop.x / 2) + (crop.width / 2) <= CVPixelBufferGetWidthOfPlane(src, 1),
                  (crop.y / 2) + (crop.height / 2) <= CVPixelBufferGetHeightOfPlane(src, 1),
                  CVPixelBufferGetWidthOfPlane(dst, 0) == dstWidth,
                  CVPixelBufferGetHeightOfPlane(dst, 0) == dstHeight,
                  CVPixelBufferGetWidthOfPlane(dst, 1) == dstWidth / 2,
                  CVPixelBufferGetHeightOfPlane(dst, 1) == dstHeight / 2 else {
                return false
            }

            // Reset stale color/ICC attachments on the reused staging buffer, then mirror `src` color metadata.
            CVBufferRemoveAllAttachments(dst)
            CVBufferPropagateAttachments(src, dst)
            CVBufferRemoveAttachment(dst, kCVImageBufferCleanApertureKey)

            let srcLock = CVPixelBufferLockBaseAddress(src, .readOnly)
            guard srcLock == kCVReturnSuccess else {
                throw EncoderError.cropBufferCreationFailed(srcLock)
            }
            defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }

            let dstLock = CVPixelBufferLockBaseAddress(dst, [])
            guard dstLock == kCVReturnSuccess else {
                throw EncoderError.cropBufferCreationFailed(dstLock)
            }
            defer { CVPixelBufferUnlockBaseAddress(dst, []) }

            guard let srcYBase = CVPixelBufferGetBaseAddressOfPlane(src, 0),
                  let dstYBase = CVPixelBufferGetBaseAddressOfPlane(dst, 0),
                  let srcUVBase = CVPixelBufferGetBaseAddressOfPlane(src, 1),
                  let dstUVBase = CVPixelBufferGetBaseAddressOfPlane(dst, 1) else {
                return false
            }

            let srcYStride = CVPixelBufferGetBytesPerRowOfPlane(src, 0)
            let dstYStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 0)
            let srcUVStride = CVPixelBufferGetBytesPerRowOfPlane(src, 1)
            let dstUVStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 1)

            var srcY = vImage_Buffer(
                data: srcYBase.advanced(by: crop.y * srcYStride + crop.x),
                height: vImagePixelCount(crop.height),
                width: vImagePixelCount(crop.width),
                rowBytes: srcYStride
            )
            var dstY = vImage_Buffer(
                data: dstYBase,
                height: vImagePixelCount(dstHeight),
                width: vImagePixelCount(dstWidth),
                rowBytes: dstYStride
            )

            // Each interleaved CbCr pair is 2 bytes, so horizontal byte offset is `(crop.x / 2) * 2 == crop.x`.
            var srcUV = vImage_Buffer(
                data: srcUVBase.advanced(by: (crop.y / 2) * srcUVStride + crop.x),
                height: vImagePixelCount(crop.height / 2),
                width: vImagePixelCount(crop.width / 2),
                rowBytes: srcUVStride
            )
            var dstUV = vImage_Buffer(
                data: dstUVBase,
                height: vImagePixelCount(dstHeight / 2),
                width: vImagePixelCount(dstWidth / 2),
                rowBytes: dstUVStride
            )

            if crop.width == dstWidth && crop.height == dstHeight {
                // Fast 1:1 crop copy without resampling.
                let copyFlags = vImage_Flags(kvImageDoNotTile)
                guard vImageCopyBuffer(&srcY, &dstY, 1, copyFlags) == kvImageNoError,
                      vImageCopyBuffer(&srcUV, &dstUV, 2, copyFlags) == kvImageNoError else {
                    return false
                }
                return true
            }

            // Single-pass crop + Lanczos-3 resampling for sharp UI text readability with zero per-frame mallocs.
            let scaleFlags = vImage_Flags(kvImageHighQualityResampling | kvImageDoNotTile)
            let queryFlags = scaleFlags | vImage_Flags(kvImageGetTempBufferSize)
            let yTempBytes = vImageScale_Planar8(&srcY, &dstY, nil, queryFlags)
            let uvTempBytes = vImageScale_CbCr8(&srcUV, &dstUV, nil, queryFlags)
            guard yTempBytes >= 0, uvTempBytes >= 0 else {
                return false
            }

            let tempPtr = scratch.ensureCapacity(max(yTempBytes, uvTempBytes))
            guard vImageScale_Planar8(&srcY, &dstY, tempPtr, scaleFlags) == kvImageNoError,
                  vImageScale_CbCr8(&srcUV, &dstUV, tempPtr, scaleFlags) == kvImageNoError else {
                return false
            }
            return true
        }

        /// Creates a lightweight zero-copy `CVPixelBuffer` wrapper over `src`'s IOSurface with a
        /// non-propagating `CleanAperture` attachment so `src` remains strictly immutable across threads.
        private static func makeCleanApertureAlias(from src: CVPixelBuffer, crop: CropRect) -> CVPixelBuffer? {
            guard let ioSurface = CVPixelBufferGetIOSurface(src)?.takeUnretainedValue() else { return nil }
            var aliasOut: Unmanaged<CVPixelBuffer>?
            let status = CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, ioSurface, nil, &aliasOut)
            guard status == kCVReturnSuccess, let alias = aliasOut?.takeRetainedValue() else { return nil }

            let srcW = CVPixelBufferGetWidth(src)
            let srcH = CVPixelBufferGetHeight(src)
            let hOffset = Double(2 * crop.x + crop.width - srcW) / 2.0
            let vOffset = Double(2 * crop.y + crop.height - srcH) / 2.0
            let cleanAperture: [CFString: Any] = [
                kCVImageBufferCleanApertureWidthKey: crop.width,
                kCVImageBufferCleanApertureHeightKey: crop.height,
                kCVImageBufferCleanApertureHorizontalOffsetKey: hOffset,
                kCVImageBufferCleanApertureVerticalOffsetKey: vOffset,
            ]
            // `.shouldNotPropagate` attaches strictly to `alias` without touching the shared IOSurface or `src`.
            CVBufferSetAttachment(alias, kCVImageBufferCleanApertureKey, cleanAperture as CFDictionary, .shouldNotPropagate)
            return alias
        }
    }

    // MARK: - Instance properties & lifecycle

    private let cacheState = Mutex<CacheState>(CacheState())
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

    deinit {
        invalidateAll()
    }

    /// Pre-warms and pins a persistent hardware JPEG `VTCompressionSession` for `(width, height)`.
    /// Calling this on `start()` for `.glance`, `.look`, and `(280, 280)` removes cold-start latency
    /// and protects those sessions from eviction by arbitrary crop sizes.
    func warmUp(width: Int, height: Int, quality: Float? = nil) throws {
        try autoreleasepool {
            let q = min(max(quality ?? defaultQuality, 0.1), 1.0)
            let key = SessionKey(width: width, height: height, qualityBits: q.bitPattern)
            let slot = try acquireOrCreateSlot(key: key, quality: q, pin: true)
            slot.prewarmStagingBuffer()
        }
    }

    /// Releases scratch crop/staging pixel buffers and vImage temp buffers while keeping warm
    /// `VTCompressionSession`s alive until `deinit`.
    func releaseScratchBuffers() {
        let liveSlots = cacheState.withLock { state -> [CompressionSlot] in
            state.fallbackCropBuffers.removeAll(keepingCapacity: false)
            return state.pinnedSessions.map(\.slot) + state.sessions.map(\.slot)
        }
        for slot in liveSlots {
            slot.releaseScratch()
        }
    }

    /// Invalidates all cached `VTCompressionSession` and `VTPixelTransferSession` instances
    /// and releases all scratch buffers.
    func invalidateAll() {
        let (evictedSlots, cropTransfer, fullTransfer) = cacheState.withLock {
            state -> ([CompressionSlot], ManagedTransferSession?, ManagedTransferSession?) in
            let oldSlots = state.pinnedSessions.map(\.slot) + state.sessions.map(\.slot)
            let oldCropTransfer = state.cropTransferSession
            let oldFullTransfer = state.fullTransferSession
            state.pinnedSessions.removeAll(keepingCapacity: false)
            state.sessions.removeAll(keepingCapacity: false)
            state.fallbackCropBuffers.removeAll(keepingCapacity: false)
            state.cropTransferSession = nil
            state.fullTransferSession = nil
            return (oldSlots, oldCropTransfer, oldFullTransfer)
        }
        for slot in evictedSlots {
            slot.invalidate()
        }
        cropTransfer?.invalidate()
        fullTransfer?.invalidate()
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

        let data = try autoreleasepool {
            try encodeFullFrameWithRetry(wrappedBuffer.buffer, key: key, quality: q)
        }

        let elapsedMs = start.duration(to: .now).milliseconds
        return (data, elapsedMs)
    }

    /// Cuts `sourcePixelRect` (even-aligned) from the in-RAM `CVPixelBuffer` and encodes it to JPEG
    /// at `(targetWidth, targetHeight)`. Crops strictly before scaling so pixels outside the crop rect
    /// are never scaled or allocated.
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

        let data = try autoreleasepool { () -> Data in
            if cropX == 0 && cropY == 0 && cropW == srcW && cropH == srcH {
                return try encodeFullFrameWithRetry(src, key: key, quality: q)
            }

            let format = CVPixelBufferGetPixelFormatType(src)
            guard Self.isSupportedCropPixelFormat(format) else {
                throw EncoderError.unsupportedPixelFormat(format)
            }

            let crop = CropRect(x: cropX, y: cropY, width: cropW, height: cropH)
            let needsTransfer = format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                && CVPixelBufferGetIOSurface(src) != nil
            let transferSession = needsTransfer ? acquireOrCreateCropTransferSession() : nil

            for _ in 0..<Self.maxSlotRetryAttempts {
                let slot = try acquireOrCreateSlot(key: key, quality: q, pin: false)
                if let outcome = try slot.encodeDirectCrop(src, crop: crop, transferSession: transferSession) {
                    switch outcome {
                    case .encoded(let encoded):
                        return encoded
                    case .invalidated:
                        continue
                    }
                }
                // Non-IOSurface non-420f or odd-dimension fallback: copy strictly the crop rect into a pooled buffer.
                return try encodeFallbackCrop(src: src, crop: crop, format: format, key: key, quality: q)
            }

            // Final fallback if extreme concurrent eviction occurred.
            let freshSlot = try CompressionSlot(width: key.width, height: key.height, quality: q)
            defer { freshSlot.invalidate() }
            if let outcome = try freshSlot.encodeDirectCrop(src, crop: crop, transferSession: transferSession),
               case .encoded(let encoded) = outcome {
                return encoded
            }
            return try encodeFallbackCrop(src: src, crop: crop, format: format, key: key, quality: q)
        }

        let elapsedMs = start.duration(to: .now).milliseconds
        return (data, elapsedMs)
    }

    // MARK: - Private session & pool management (global lock held only for nanoseconds)

    private func encodeFullFrameWithRetry(
        _ src: CVPixelBuffer,
        key: SessionKey,
        quality: Float
    ) throws -> Data {
        let needsTransfer = CVPixelBufferGetPixelFormatType(src) != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            && (key.width & 1) == 0 && (key.height & 1) == 0
        let transferSession = needsTransfer ? acquireOrCreateFullTransferSession() : nil

        for _ in 0..<Self.maxSlotRetryAttempts {
            let slot = try acquireOrCreateSlot(key: key, quality: quality, pin: false)
            switch try slot.encodeFullFrame(src, transferSession: transferSession) {
            case .encoded(let data):
                return data
            case .invalidated:
                continue
            }
        }
        let freshSlot = try CompressionSlot(width: key.width, height: key.height, quality: quality)
        defer { freshSlot.invalidate() }
        switch try freshSlot.encodeFullFrame(src, transferSession: transferSession) {
        case .encoded(let data):
            return data
        case .invalidated:
            throw EncoderError.emptyOutput
        }
    }

    private func acquireOrCreateSlot(
        key: SessionKey,
        quality: Float,
        pin: Bool
    ) throws -> CompressionSlot {
        // Fast path: cache hit under nanosecond metadata lock.
        let (hit, evictedOnPromote) = cacheState.withLock { state -> (CompressionSlot?, CompressionSlot?) in
            if let idx = state.pinnedSessions.firstIndex(where: { $0.key == key }) {
                let entry = state.pinnedSessions.remove(at: idx)
                state.pinnedSessions.append(entry)
                return (entry.slot, nil)
            }
            if let idx = state.sessions.firstIndex(where: { $0.key == key }) {
                let entry = state.sessions.remove(at: idx)
                if pin {
                    var evicted: CompressionSlot?
                    if state.pinnedSessions.count >= Self.maxPinnedSessions {
                        evicted = state.pinnedSessions.removeFirst().slot
                    }
                    state.pinnedSessions.append(entry)
                    return (entry.slot, evicted)
                } else {
                    state.sessions.append(entry)
                    return (entry.slot, nil)
                }
            }
            return (nil, nil)
        }
        evictedOnPromote?.invalidate()
        if let hit {
            return hit
        }

        // Slow path: construct & prepare VTCompressionSession OUTSIDE the global cache lock.
        let created = try CompressionSlot(width: key.width, height: key.height, quality: quality)

        let (winner, disposeA, disposeB) = cacheState.withLock { state -> (CompressionSlot, CompressionSlot?, CompressionSlot?) in
            // Re-check in case another thread created the same key concurrently.
            if let idx = state.pinnedSessions.firstIndex(where: { $0.key == key }) {
                let entry = state.pinnedSessions.remove(at: idx)
                state.pinnedSessions.append(entry)
                return (entry.slot, created, nil)
            }
            if let idx = state.sessions.firstIndex(where: { $0.key == key }) {
                let entry = state.sessions.remove(at: idx)
                if pin {
                    let evicted = state.pinnedSessions.count >= Self.maxPinnedSessions
                        ? state.pinnedSessions.removeFirst().slot
                        : nil
                    state.pinnedSessions.append(entry)
                    return (entry.slot, created, evicted)
                } else {
                    state.sessions.append(entry)
                    return (entry.slot, created, nil)
                }
            }

            var evicted: CompressionSlot?
            if pin {
                if state.pinnedSessions.count >= Self.maxPinnedSessions {
                    evicted = state.pinnedSessions.removeFirst().slot
                }
                state.pinnedSessions.append(SessionEntry(key: key, slot: created))
            } else {
                if state.sessions.count >= maxCachedSessions {
                    evicted = state.sessions.removeFirst().slot
                }
                state.sessions.append(SessionEntry(key: key, slot: created))
            }
            return (created, evicted, nil)
        }

        disposeA?.invalidate()
        disposeB?.invalidate()
        return winner
    }

    private func acquireOrCreateCropTransferSession() -> ManagedTransferSession? {
        if let existing = cacheState.withLock({ $0.cropTransferSession }) {
            return existing
        }
        guard let created = ManagedTransferSession(scalingMode: kVTScalingMode_CropSourceToCleanAperture) else {
            return nil
        }
        let (winner, duplicate) = cacheState.withLock { state -> (ManagedTransferSession, ManagedTransferSession?) in
            if let existing = state.cropTransferSession {
                return (existing, created)
            }
            state.cropTransferSession = created
            return (created, nil)
        }
        duplicate?.invalidate()
        return winner
    }

    private func acquireOrCreateFullTransferSession() -> ManagedTransferSession? {
        if let existing = cacheState.withLock({ $0.fullTransferSession }) {
            return existing
        }
        guard let created = ManagedTransferSession(scalingMode: kVTScalingMode_Normal) else {
            return nil
        }
        let (winner, duplicate) = cacheState.withLock { state -> (ManagedTransferSession, ManagedTransferSession?) in
            if let existing = state.fullTransferSession {
                return (existing, created)
            }
            state.fullTransferSession = created
            return (created, nil)
        }
        duplicate?.invalidate()
        return winner
    }

    // MARK: - Fallback crop buffer pool (used only for non-IOSurface / odd-dim crops)

    private static func isSupportedCropPixelFormat(_ format: OSType) -> Bool {
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_32BGRA,
             kCVPixelFormatType_32ARGB:
            return true
        default:
            return false
        }
    }

    private func encodeFallbackCrop(
        src: CVPixelBuffer,
        crop: CropRect,
        format: OSType,
        key: SessionKey,
        quality: Float
    ) throws -> Data {
        let cropKey = CropBufferKey(width: crop.width, height: crop.height, pixelFormat: format)
        let dstWrapped = try checkoutFallbackCropBuffer(key: cropKey)
        defer { checkinFallbackCropBuffer(key: cropKey, buffer: dstWrapped) }

        try Self.copySubRect(from: src, crop: crop, to: dstWrapped.buffer)
        return try encodeFullFrameWithRetry(dstWrapped.buffer, key: key, quality: quality)
    }

    private func checkoutFallbackCropBuffer(key: CropBufferKey) throws -> SendablePixelBuffer {
        if let pooled = cacheState.withLock({ state -> SendablePixelBuffer? in
            guard let idx = state.fallbackCropBuffers.firstIndex(where: { $0.key == key }) else { return nil }
            return state.fallbackCropBuffers.remove(at: idx).buffer
        }) {
            return pooled
        }

        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferWidthKey: key.width,
            kCVPixelBufferHeightKey: key.height,
            kCVPixelBufferPixelFormatTypeKey: key.pixelFormat,
            kCVPixelBufferBytesPerRowAlignmentKey: 32,
            kCVPixelBufferPlaneAlignmentKey: 16,
        ]
        var created: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            key.width,
            key.height,
            key.pixelFormat,
            attrs as CFDictionary,
            &created
        )
        guard status == kCVReturnSuccess, let buffer = created else {
            throw EncoderError.cropBufferCreationFailed(status)
        }
        return SendablePixelBuffer(buffer: buffer)
    }

    private func checkinFallbackCropBuffer(key: CropBufferKey, buffer: SendablePixelBuffer) {
        cacheState.withLock { state in
            if state.fallbackCropBuffers.count >= maxCachedCropBuffers {
                state.fallbackCropBuffers.removeFirst()
            }
            state.fallbackCropBuffers.append(CropBufferEntry(key: key, buffer: buffer))
        }
    }

    private static func copySubRect(
        from src: CVPixelBuffer,
        crop: CropRect,
        to dst: CVPixelBuffer
    ) throws {
        CVBufferRemoveAllAttachments(dst)
        CVBufferPropagateAttachments(src, dst)
        CVBufferRemoveAttachment(dst, kCVImageBufferCleanApertureKey)

        let format = CVPixelBufferGetPixelFormatType(src)

        let srcLock = CVPixelBufferLockBaseAddress(src, .readOnly)
        guard srcLock == kCVReturnSuccess else {
            throw EncoderError.cropBufferCreationFailed(srcLock)
        }
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }

        let dstLock = CVPixelBufferLockBaseAddress(dst, [])
        guard dstLock == kCVReturnSuccess else {
            throw EncoderError.cropBufferCreationFailed(dstLock)
        }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }

        let copyFlags = vImage_Flags(kvImageDoNotTile)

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
            var sY = vImage_Buffer(
                data: srcY.advanced(by: crop.y * srcYStride + crop.x),
                height: vImagePixelCount(crop.height),
                width: vImagePixelCount(crop.width),
                rowBytes: srcYStride
            )
            var dY = vImage_Buffer(
                data: dstY,
                height: vImagePixelCount(crop.height),
                width: vImagePixelCount(crop.width),
                rowBytes: dstYStride
            )
            guard vImageCopyBuffer(&sY, &dY, 1, copyFlags) == kvImageNoError else {
                throw EncoderError.cropBufferCreationFailed(kCVReturnInvalidPixelBufferAttributes)
            }

            let srcUVStride = CVPixelBufferGetBytesPerRowOfPlane(src, 1)
            let dstUVStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 1)
            var sUV = vImage_Buffer(
                data: srcUV.advanced(by: (crop.y / 2) * srcUVStride + crop.x),
                height: vImagePixelCount(crop.height / 2),
                width: vImagePixelCount(crop.width / 2),
                rowBytes: srcUVStride
            )
            var dUV = vImage_Buffer(
                data: dstUV,
                height: vImagePixelCount(crop.height / 2),
                width: vImagePixelCount(crop.width / 2),
                rowBytes: dstUVStride
            )
            guard vImageCopyBuffer(&sUV, &dUV, 2, copyFlags) == kvImageNoError else {
                throw EncoderError.cropBufferCreationFailed(kCVReturnInvalidPixelBufferAttributes)
            }

        case kCVPixelFormatType_32BGRA, kCVPixelFormatType_32ARGB:
            guard let srcBase = CVPixelBufferGetBaseAddress(src),
                  let dstBase = CVPixelBufferGetBaseAddress(dst) else {
                throw EncoderError.cropBufferCreationFailed(kCVReturnInvalidPixelBufferAttributes)
            }
            let srcStride = CVPixelBufferGetBytesPerRow(src)
            let dstStride = CVPixelBufferGetBytesPerRow(dst)
            var sImg = vImage_Buffer(
                data: srcBase.advanced(by: crop.y * srcStride + crop.x * 4),
                height: vImagePixelCount(crop.height),
                width: vImagePixelCount(crop.width),
                rowBytes: srcStride
            )
            var dImg = vImage_Buffer(
                data: dstBase,
                height: vImagePixelCount(crop.height),
                width: vImagePixelCount(crop.width),
                rowBytes: dstStride
            )
            guard vImageCopyBuffer(&sImg, &dImg, 4, copyFlags) == kvImageNoError else {
                throw EncoderError.cropBufferCreationFailed(kCVReturnInvalidPixelBufferAttributes)
            }

        default:
            throw EncoderError.unsupportedPixelFormat(format)
        }
    }
}
