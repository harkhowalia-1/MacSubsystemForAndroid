// Mac Android Subsystem - Standalone macOS VideoToolbox hardware video encoder
// engine supporting H.264 (AVC) and H.265 (HEVC) via VTCompressionSession.
//
// Accepts raw NV12, BGRA, or RGBA frames (from NVDIMM shared memory or inline
// virtio-serial packets), encodes them on Apple Silicon's hardware Media Engine
// with zero B-frame latency, and emits Annex-B CSD (SPS/PPS/VPS) and bitstream
// NAL units back to Android's Codec2 HAL (c2.mas.{avc,hevc}.encoder).
//
// Licensed under the GNU General Public License v3 or later.

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import os.log

/// Encoded Annex-B bitstream packet emitted by `VTEncoderSession`.
struct VTEncodedPacket: Sendable {
    let data: Data
    let ptsUs: Int64
    let flags: UInt32
}

/// Raw pixel layout accepted by `VTEncoderSession`.
enum VTEncoderInputPixelFormat: Sendable {
    case nv12
    case bgra
    case rgba
}

enum VTEncoderCodec: Sendable, Equatable {
    case h264
    case hevc

    init?(fourCC: UInt32) {
        switch fourCC {
        case VT_CODEC_AVC1.rawValue: self = .h264
        case VT_CODEC_HVC1.rawValue: self = .hevc
        default: return nil
        }
    }

    var cmCodecType: CMVideoCodecType {
        switch self {
        case .h264: return kCMVideoCodecType_H264
        case .hevc: return kCMVideoCodecType_HEVC
        }
    }

    var fourCC: UInt32 {
        switch self {
        case .h264: return VT_CODEC_AVC1.rawValue
        case .hevc: return VT_CODEC_HVC1.rawValue
        }
    }

    var capabilityBit: UInt32 {
        switch self {
        case .h264: return VT_CAP_ENC_AVC1.rawValue
        case .hevc: return VT_CAP_ENC_HVC1.rawValue
        }
    }
}

enum VTEncoderError: Error, Equatable {
    case unsupportedCodec(UInt32)
    case invalidDimensions(UInt32, UInt32)
    case sessionCreationFailed(OSStatus)

    var vtStatus: VTStatus {
        switch self {
        case .unsupportedCodec: return VT_STATUS_ERR_UNSUPPORTED
        case .invalidDimensions: return VT_STATUS_ERR_INVALID_PARAM
        case .sessionCreationFailed: return VT_STATUS_ERR_DECODE
        }
    }
}

/// Manages a single `VTCompressionSession` for an active H.264 or HEVC encode stream.
final class VTEncoderSession: @unchecked Sendable {
    typealias OutputHandler = @Sendable (VTEncodedPacket) -> Void

    private static let logger = Logger(subsystem: "io.github.harkhowalia1.msa", category: "VTEncoderSession")
    private static let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]

    let codec: VTEncoderCodec
    let width: Int32
    let height: Int32
    let requireHardware: Bool

    private let lock = NSLock()
    private let onOutput: OutputHandler
    private var session: VTCompressionSession?
    private var nv12Pool: CVPixelBufferPool?
    private var bgraPool: CVPixelBufferPool?
    private var lastCSD: Data = Data()
    private var currentBitrateBps: Int
    private var currentFPS: Int
    private var currentKeyframeInterval: Int
    private var cbrHint: Bool
    private var invalidated = false
    private var flushGeneration: UInt64 = 0
    private var lastCallbackStatus: OSStatus = noErr

    init(
        codecFourCC: UInt32,
        width: UInt32,
        height: UInt32,
        bitrateBps: UInt32 = 0,
        fpsNum: UInt32 = 60,
        keyframeIntervalFrames: UInt32 = 0,
        profileFlags: UInt32 = 0,
        requireHardware: Bool = true,
        capabilityMask: UInt32? = nil,
        onOutput: @escaping OutputHandler
    ) throws {
        guard width >= 16, height >= 16,
              width <= VTProtocolConstants.maxVideoWidth,
              height <= VTProtocolConstants.maxVideoHeight else {
            throw VTEncoderError.invalidDimensions(width, height)
        }
        guard let codec = VTEncoderCodec(fourCC: codecFourCC) else {
            throw VTEncoderError.unsupportedCodec(codecFourCC)
        }
        if let mask = capabilityMask, (mask & codec.capabilityBit) == 0 {
            throw VTEncoderError.unsupportedCodec(codecFourCC)
        }

        self.codec = codec
        self.width = Int32(width)
        self.height = Int32(height)
        self.requireHardware = requireHardware
        self.onOutput = onOutput

        let fps = max(1, min(Int(fpsNum == 0 ? 60 : fpsNum), 240))
        let defaultBitrate = max(Int(width) * Int(height) * 4, 2_000_000)
        let clampedBitrate = max(100_000, min(Int(bitrateBps == 0 ? UInt32(defaultBitrate) : bitrateBps), 120_000_000))
        let kfInterval = max(1, Int(keyframeIntervalFrames == 0 ? UInt32(fps * 2) : keyframeIntervalFrames))

        self.currentFPS = fps
        self.currentBitrateBps = clampedBitrate
        self.currentKeyframeInterval = kfInterval
        self.cbrHint = (profileFlags & 1) != 0

        var encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]
        if requireHardware {
            encoderSpec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
        }

        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: self.width,
            height: self.height,
            codecType: codec.cmCodecType,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let created else {
            Self.logger.error("VTCompressionSessionCreate failed (codec=\(codecFourCC), \(width)x\(height), status=\(status))")
            throw VTEncoderError.sessionCreationFailed(status)
        }

        Self.configureSessionProperties(
            created,
            codec: codec,
            bitrateBps: clampedBitrate,
            fps: fps,
            keyframeInterval: kfInterval,
            profileFlags: profileFlags
        )

        let prepStatus = VTCompressionSessionPrepareToEncodeFrames(created)
        if prepStatus != noErr {
            VTCompressionSessionInvalidate(created)
            throw VTEncoderError.sessionCreationFailed(prepStatus)
        }

        self.session = created
    }

    deinit {
        invalidate()
    }

    /// Updates target bitrate, expected framerate, or keyframe interval dynamically.
    func updateConfig(bitrateBps: UInt32?, fpsNum: UInt32?, keyframeIntervalFrames: UInt32?) {
        lock.lock()
        guard !invalidated, let activeSession = session else {
            lock.unlock()
            return
        }
        if let br = bitrateBps, br > 0 {
            currentBitrateBps = max(100_000, min(Int(br), 120_000_000))
            VTSessionSetProperty(activeSession, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: currentBitrateBps))
            if cbrHint {
                let bytesPerSec = max(12_500, currentBitrateBps / 8)
                let limits: [NSNumber] = [NSNumber(value: bytesPerSec), NSNumber(value: 1.0)]
                VTSessionSetProperty(activeSession, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
            }
        }
        if let fps = fpsNum, fps > 0 {
            currentFPS = max(1, min(Int(fps), 240))
            VTSessionSetProperty(activeSession, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: currentFPS))
        }
        if let kf = keyframeIntervalFrames, kf > 0 {
            currentKeyframeInterval = max(1, Int(kf))
            VTSessionSetProperty(activeSession, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: currentKeyframeInterval))
            let dur = Double(currentKeyframeInterval) / Double(max(1, currentFPS))
            VTSessionSetProperty(activeSession, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: dur))
        }
        lock.unlock()
    }

    /// Encodes one raw NV12 / BGRA / RGBA frame into Annex-B H.264/HEVC.
    @discardableResult
    func encodeFrame(
        bytes: UnsafeRawBufferPointer,
        width frameWidth: UInt32,
        height frameHeight: UInt32,
        strideY: UInt32,
        strideUV: UInt32,
        pixelFormat: VTEncoderInputPixelFormat,
        ptsUs: Int64,
        flags: UInt32
    ) -> VTStatus {
        let isEOS = (flags & VT_FLAG_EOS.rawValue) != 0
        if bytes.isEmpty {
            return isEOS ? drain() : VT_STATUS_ERR_INVALID_PARAM
        }
        guard frameWidth == UInt32(self.width), frameHeight == UInt32(self.height) else {
            return VT_STATUS_ERR_INVALID_PARAM
        }

        lock.lock()
        guard !invalidated, let activeSession = session else {
            lock.unlock()
            return VT_STATUS_ERR_INTERNAL
        }
        let generation = flushGeneration
        lastCallbackStatus = noErr
        let fps = currentFPS
        lock.unlock()

        guard let pixelBuffer = copyIntoPixelBuffer(
            bytes: bytes,
            width: Int(frameWidth),
            height: Int(frameHeight),
            strideY: Int(strideY),
            strideUV: Int(strideUV),
            pixelFormat: pixelFormat
        ) else {
            return VT_STATUS_ERR_INVALID_PARAM
        }

        let pts = CMTime(value: ptsUs, timescale: 1_000_000)
        let duration = CMTime(value: 1_000_000 / Int64(max(1, fps)), timescale: 1_000_000)
        let forceKeyFrame = (flags & VT_FLAG_KEYFRAME.rawValue) != 0
        let frameProps: CFDictionary? = forceKeyFrame
            ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary)
            : nil

        var infoFlags = VTEncodeInfoFlags()
        let encodeStatus = VTCompressionSessionEncodeFrame(
            activeSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProps,
            infoFlagsOut: &infoFlags
        ) { [weak self] status, callbackFlags, sampleBuffer in
            guard let self else { return }
            self.handleEncodedOutput(
                status: status,
                flags: callbackFlags,
                sampleBuffer: sampleBuffer,
                fallbackPtsUs: ptsUs,
                expectedGeneration: generation
            )
        }

        if encodeStatus != noErr {
            Self.logger.error("VTCompressionSessionEncodeFrame failed: \(encodeStatus)")
            return VT_STATUS_ERR_DECODE
        }

        let cbError = lock.withLock { lastCallbackStatus }
        if cbError != noErr {
            Self.logger.error("VTCompressionSession output callback failed: \(cbError)")
            return VT_STATUS_ERR_DECODE
        }

        return isEOS ? drain() : VT_STATUS_OK
    }

    /// Completes all in-flight encoded frames and emits them in order.
    @discardableResult
    func drain() -> VTStatus {
        let activeSession: VTCompressionSession? = lock.withLock {
            invalidated ? nil : session
        }
        guard let activeSession else { return VT_STATUS_OK }
        let st = VTCompressionSessionCompleteFrames(activeSession, untilPresentationTimeStamp: .invalid)
        return st == noErr ? VT_STATUS_OK : VT_STATUS_ERR_DECODE
    }

    /// Flushes and discards pending encoded frames (used on reset/flush).
    func flush() {
        let activeSession: VTCompressionSession? = lock.withLock {
            flushGeneration &+= 1
            lastCallbackStatus = noErr
            return invalidated ? nil : session
        }
        guard let activeSession else { return }
        _ = VTCompressionSessionCompleteFrames(activeSession, untilPresentationTimeStamp: .invalid)
        lock.withLock {
            lastCallbackStatus = noErr
        }
    }

    /// Tears down the underlying `VTCompressionSession` and pixel buffer pools.
    func invalidate() {
        let toTearDown: VTCompressionSession? = lock.withLock {
            guard !invalidated else { return nil }
            invalidated = true
            flushGeneration &+= 1
            let s = session
            session = nil
            nv12Pool = nil
            bgraPool = nil
            return s
        }
        if let toTearDown {
            VTCompressionSessionInvalidate(toTearDown)
        }
    }

    // MARK: - Private Helpers

    private static func configureSessionProperties(
        _ session: VTCompressionSession,
        codec: VTEncoderCodec,
        bitrateBps: Int,
        fps: Int,
        keyframeInterval: Int,
        profileFlags: UInt32
    ) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateBps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: keyframeInterval))
        let durationSec = Double(keyframeInterval) / Double(max(1, fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: durationSec))

        if (profileFlags & 1) != 0 {
            let bytesPerSec = max(12_500, bitrateBps / 8)
            let limits: [NSNumber] = [NSNumber(value: bytesPerSec), NSNumber(value: 1.0)]
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
        }

        switch codec {
        case .h264:
            let profileSel = (profileFlags >> 1) & 0x7
            switch profileSel {
            case 1:
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CAVLC)
            case 2:
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
            default:
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
            }
        case .hevc:
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        }
    }

    private func pixelBufferPool(for cvPixelFormat: OSType) -> CVPixelBufferPool? {
        lock.lock()
        defer { lock.unlock() }
        guard !invalidated else { return nil }
        if cvPixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            if let existing = nv12Pool { return existing }
        } else {
            if let existing = bgraPool { return existing }
        }

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: cvPixelFormat,
            kCVPixelBufferWidthKey: Int(width),
            kCVPixelBufferHeightKey: Int(height),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var created: CVPixelBufferPool?
        let st = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &created)
        guard st == kCVReturnSuccess, let created else { return nil }
        if cvPixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            nv12Pool = created
        } else {
            bgraPool = created
        }
        return created
    }

    private func copyIntoPixelBuffer(
        bytes: UnsafeRawBufferPointer,
        width: Int,
        height: Int,
        strideY: Int,
        strideUV: Int,
        pixelFormat: VTEncoderInputPixelFormat
    ) -> CVPixelBuffer? {
        guard let srcBase = bytes.baseAddress else { return nil }

        switch pixelFormat {
        case .nv12:
            let uvHeight = (height + 1) / 2
            guard strideY >= width, strideUV >= width,
                  bytes.count >= strideY * height + strideUV * uvHeight else {
                return nil
            }
            guard let pool = pixelBufferPool(for: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) else {
                return nil
            }
            var pbOut: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOut) == kCVReturnSuccess,
                  let pb = pbOut else {
                return nil
            }
            guard CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }

            guard let dstY = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
                  let dstUV = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else {
                return nil
            }
            let dstStrideY = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let dstStrideUV = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)

            if strideY == dstStrideY {
                dstY.copyMemory(from: srcBase, byteCount: strideY * height)
            } else {
                for row in 0..<height {
                    dstY.advanced(by: row * dstStrideY)
                        .copyMemory(from: srcBase.advanced(by: row * strideY), byteCount: width)
                }
            }

            let srcUV = srcBase.advanced(by: strideY * height)
            if strideUV == dstStrideUV {
                dstUV.copyMemory(from: srcUV, byteCount: strideUV * uvHeight)
            } else {
                let uvCopyBytes = ((width + 1) / 2) * 2
                for row in 0..<uvHeight {
                    dstUV.advanced(by: row * dstStrideUV)
                        .copyMemory(from: srcUV.advanced(by: row * strideUV), byteCount: uvCopyBytes)
                }
            }
            return pb

        case .bgra, .rgba:
            let rowBytes = width * 4
            guard strideY >= rowBytes, bytes.count >= strideY * height else { return nil }
            guard let pool = pixelBufferPool(for: kCVPixelFormatType_32BGRA) else { return nil }
            var pbOut: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOut) == kCVReturnSuccess,
                  let pb = pbOut else {
                return nil
            }
            guard CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }

            guard let dstBase = CVPixelBufferGetBaseAddress(pb) else { return nil }
            let dstStride = CVPixelBufferGetBytesPerRow(pb)

            if pixelFormat == .bgra {
                if strideY == dstStride {
                    dstBase.copyMemory(from: srcBase, byteCount: strideY * height)
                } else {
                    for row in 0..<height {
                        dstBase.advanced(by: row * dstStride)
                            .copyMemory(from: srcBase.advanced(by: row * strideY), byteCount: rowBytes)
                    }
                }
            } else {
                // RGBA -> BGRA swizzle (swap R and B channels).
                let srcU8 = srcBase.assumingMemoryBound(to: UInt8.self)
                let dstU8 = dstBase.assumingMemoryBound(to: UInt8.self)
                for row in 0..<height {
                    let sRow = srcU8.advanced(by: row * strideY)
                    let dRow = dstU8.advanced(by: row * dstStride)
                    var x = 0
                    while x < rowBytes {
                        dRow[x]     = sRow[x + 2]
                        dRow[x + 1] = sRow[x + 1]
                        dRow[x + 2] = sRow[x]
                        dRow[x + 3] = sRow[x + 3]
                        x += 4
                    }
                }
            }
            return pb
        }
    }

    private func handleEncodedOutput(
        status: OSStatus,
        flags: VTEncodeInfoFlags,
        sampleBuffer: CMSampleBuffer?,
        fallbackPtsUs: Int64,
        expectedGeneration: UInt64
    ) {
        enum OutputDisposition {
            case deliver
            case dropped
            case ignore
        }

        let disposition: OutputDisposition = lock.withLock {
            guard !invalidated && flushGeneration == expectedGeneration else { return .ignore }
            if flags.contains(.frameDropped) { return .dropped }
            if status != noErr {
                lastCallbackStatus = status
                return .ignore
            }
            if sampleBuffer == nil { return .dropped }
            return .deliver
        }
        switch disposition {
        case .ignore:
            return
        case .dropped:
            onOutput(VTEncodedPacket(data: Data(), ptsUs: fallbackPtsUs, flags: VT_FLAG_DROPPED.rawValue))
            return
        case .deliver:
            break
        }
        guard let sampleBuffer, CMSampleBufferDataIsReady(sampleBuffer) else {
            onOutput(VTEncodedPacket(data: Data(), ptsUs: fallbackPtsUs, flags: VT_FLAG_DROPPED.rawValue))
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsUs: Int64
        if pts.isValid && pts.isNumeric {
            ptsUs = CMTimeConvertScale(pts, timescale: 1_000_000, method: .roundHalfAwayFromZero).value
        } else {
            ptsUs = fallbackPtsUs
        }

        let isKeyframe = Self.isSyncSample(sampleBuffer)
        var csdToEmit: Data? = nil
        var activeCSD = Data()

        if let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
           let extractedCSD = Self.extractAnnexBParameterSets(from: fmt, codec: codec),
           !extractedCSD.isEmpty {
            activeCSD = extractedCSD
            lock.withLock {
                if lastCSD != extractedCSD {
                    lastCSD = extractedCSD
                    csdToEmit = extractedCSD
                }
            }
        } else {
            activeCSD = lock.withLock { lastCSD }
        }

        if let csd = csdToEmit {
            onOutput(VTEncodedPacket(data: csd, ptsUs: ptsUs, flags: VT_FLAG_CSD.rawValue))
        }

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer),
              let annexB = Self.convertLengthPrefixedToAnnexB(
                  blockBuffer: blockBuffer,
                  prependCSD: isKeyframe ? activeCSD : nil
              ),
              !annexB.isEmpty else {
            return
        }

        let outFlags = isKeyframe ? VT_FLAG_KEYFRAME.rawValue : VT_FLAG_NONE.rawValue
        onOutput(VTEncodedPacket(data: annexB, ptsUs: ptsUs, flags: outFlags))
    }

    private static func isSyncSample(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else {
            return true
        }
        if let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            return !notSync
        }
        return true
    }

    private static func extractAnnexBParameterSets(
        from formatDescription: CMFormatDescription,
        codec: VTEncoderCodec
    ) -> Data? {
        var out = Data()
        switch codec {
        case .h264:
            var count = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            ) == noErr, count > 0 else {
                return nil
            }
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDescription,
                    parameterSetIndex: i,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                ) == noErr, let ptr, size > 0 {
                    out.append(contentsOf: startCode)
                    out.append(ptr, count: size)
                }
            }
        case .hevc:
            var count = 0
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            ) == noErr, count > 0 else {
                return nil
            }
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDescription,
                    parameterSetIndex: i,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                ) == noErr, let ptr, size > 0 {
                    out.append(contentsOf: startCode)
                    out.append(ptr, count: size)
                }
            }
        }
        return out.isEmpty ? nil : out
    }

    private static func convertLengthPrefixedToAnnexB(
        blockBuffer: CMBlockBuffer,
        prependCSD: Data?
    ) -> Data? {
        var totalLength = 0
        var lengthAtOffset = 0
        var dataPointer: UnsafeMutablePointer<CChar>?
        let st = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard st == kCMBlockBufferNoErr, totalLength > 4 else { return nil }

        let contiguous: Data
        if let dataPointer, lengthAtOffset == totalLength {
            contiguous = Data(bytesNoCopy: dataPointer, count: totalLength, deallocator: .none)
        } else {
            var copy = Data(count: totalLength)
            let copyStatus = copy.withUnsafeMutableBytes { dst -> OSStatus in
                guard let base = dst.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: totalLength, destination: base)
            }
            guard copyStatus == kCMBlockBufferNoErr else { return nil }
            contiguous = copy
        }

        var out = Data()
        out.reserveCapacity((prependCSD?.count ?? 0) + totalLength + 16)
        if let prependCSD, !prependCSD.isEmpty {
            out.append(prependCSD)
        }

        var offset = 0
        contiguous.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            while offset + 4 <= totalLength {
                let nalLen = (Int(base[offset]) << 24)
                    | (Int(base[offset + 1]) << 16)
                    | (Int(base[offset + 2]) << 8)
                    | Int(base[offset + 3])
                offset += 4
                guard nalLen > 0, offset + nalLen <= totalLength else { break }
                out.append(contentsOf: startCode)
                out.append(base.advanced(by: offset), count: nalLen)
                offset += nalLen
            }
        }
        return out.isEmpty ? nil : out
    }
}
