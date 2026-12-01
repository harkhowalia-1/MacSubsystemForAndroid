// Mac Android Subsystem - VideoToolbox hardware video decoder session.
//
// Wraps Apple's VTDecompressionSession for H.264/AVC, H.265/HEVC, VP9, and AV1
// hardware decoding into NV12 (kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
// pixel buffers aligned with Android HAL_PIXEL_FORMAT_YCbCr_420_SP.
//
// Licensed under the GNU General Public License v3 or later.

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import os.log

/// Decoded NV12 video frame ready for transmission over the virtio-serial wire protocol.
struct VTDecodedFrame: Sendable {
    let ptsUs: Int64
    let width: Int
    let height: Int
    let strideY: Int
    let strideUV: Int
    /// Contiguous NV12 bytes: Y plane (`strideY * height`) followed by
    /// interleaved UV plane (`strideUV * ((height + 1) / 2)`).
    let nv12Data: Data

    var yPlaneByteCount: Int { strideY * height }
    var uvPlaneHeight: Int { (height + 1) / 2 }
    var uvPlaneByteCount: Int { strideUV * uvPlaneHeight }

    /// Serializes `VTOutputFrameHeader` (16 bytes LE) followed by `nv12Data`.
    func serializeWirePayload() -> Data {
        var data = Data()
        data.reserveCapacity(VTProtocolConstants.outputFrameHeaderSize + nv12Data.count)
        var w = UInt32(width).littleEndian
        var h = UInt32(height).littleEndian
        var sy = UInt32(strideY).littleEndian
        var suv = UInt32(strideUV).littleEndian
        Swift.withUnsafeBytes(of: &w) { data.append(contentsOf: $0) }
        Swift.withUnsafeBytes(of: &h) { data.append(contentsOf: $0) }
        Swift.withUnsafeBytes(of: &sy) { data.append(contentsOf: $0) }
        Swift.withUnsafeBytes(of: &suv) { data.append(contentsOf: $0) }
        data.append(nv12Data)
        return data
    }
}

/// Capability probing helper backed by `VTIsHardwareDecodeSupported`.
enum VTCapabilities {
    private static let registerOnce: Void = {
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_AV1)
    }()

    /// Ensures macOS supplemental VideoToolbox decoders (VP9/AV1) are registered.
    static func registerSupplementalDecoders() {
        _ = registerOnce
    }

    /// Maps a codec FourCC to its `VTCapabilityFlags` bit.
    static func capabilityBit(for fourCC: UInt32) -> UInt32 {
        switch fourCC {
        case VT_CODEC_AVC1.rawValue: return VT_CAP_AVC1.rawValue
        case VT_CODEC_HVC1.rawValue: return VT_CAP_HVC1.rawValue
        case VT_CODEC_VP09.rawValue: return VT_CAP_VP09.rawValue
        case VT_CODEC_AV01.rawValue: return VT_CAP_AV01.rawValue
        default: return 0
        }
    }

    private static let encoderHardwareMaskOnce: UInt32 = {
        var mask: UInt32 = VT_CAP_NONE.rawValue
        var list: CFArray?
        if VTCopyVideoEncoderList(nil, &list) == noErr, let entries = list as? [[CFString: Any]] {
            for entry in entries {
                let isHW = (entry[kVTVideoEncoderList_IsHardwareAccelerated] as? Bool) ?? false
                guard isHW, let codecNum = entry[kVTVideoEncoderList_CodecType] as? NSNumber else { continue }
                let codecType = CMVideoCodecType(codecNum.uint32Value)
                if codecType == kCMVideoCodecType_H264 { mask |= VT_CAP_ENC_AVC1.rawValue }
                if codecType == kCMVideoCodecType_HEVC { mask |= VT_CAP_ENC_HVC1.rawValue }
            }
        }
        return mask
    }()

    /// Probes the current Apple Silicon host for hardware decode (H.264, HEVC,
    /// VP9, AV1) and hardware encode (H.264, HEVC) support, returning a
    /// `VTCapabilityFlags` bitmask.
    static func hostHardwareCodecMask() -> UInt32 {
        registerSupplementalDecoders()
        var mask: UInt32 = VT_CAP_NONE.rawValue
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) { mask |= VT_CAP_AVC1.rawValue }
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) { mask |= VT_CAP_HVC1.rawValue }
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9) { mask |= VT_CAP_VP09.rawValue }
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1) { mask |= VT_CAP_AV01.rawValue }
        mask |= encoderHardwareMaskOnce
        return mask
    }

    /// Returns true if hardware encoding for `fourCC` is supported by the host.
    static func isHardwareEncodeSupported(fourCC: UInt32) -> Bool {
        guard let codec = VTEncoderCodec(fourCC: fourCC) else { return false }
        return (encoderHardwareMaskOnce & codec.capabilityBit) != 0
    }

    /// Returns true if the codec is implemented in the decoder engine AND supported
    /// by the host capability mask (defaults to live `VTIsHardwareDecodeSupported`).
    static func isSupported(
        fourCC: UInt32,
        requireHardware: Bool = true,
        capabilityMask: UInt32? = nil
    ) -> Bool {
        guard let codec = VTVideoCodec(fourCC: fourCC) else { return false }
        if let mask = capabilityMask {
            return (mask & capabilityBit(for: fourCC)) != 0
        }
        registerSupplementalDecoders()
        return requireHardware ? codec.isHardwareDecodeSupported : true
    }

    /// Probes hardware decode capability for any known FourCC directly via VideoToolbox.
    static func isHardwareDecodeSupported(fourCC: UInt32) -> Bool {
        registerSupplementalDecoders()
        guard let codec = VTVideoCodec(fourCC: fourCC) else { return false }
        return codec.isHardwareDecodeSupported
    }
}

enum VTDecoderError: Error, Equatable {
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

/// Zero-copy shared-memory output notification emitted when `VTDecoderSession`
/// writes decoded NV12 planes directly into a `VTSharedMemoryPool` slot.
struct VTShmOutputEvent: Sendable {
    let ptsUs: Int64
    let descriptor: VTShmFrameDescriptor
}

/// Manages a single `VTDecompressionSession` for an active H.264, HEVC, VP9, or AV1 stream.
final class VTDecoderSession: @unchecked Sendable {
    typealias OutputHandler = @Sendable (VTDecodedFrame) -> Void
    typealias ShmOutputHandler = @Sendable (VTShmOutputEvent) -> Void
    typealias DroppedFrameHandler = @Sendable (Int64) -> Void

    let codec: VTVideoCodec
    let requireHardware: Bool

    private static let logger = Logger(subsystem: "io.github.harkhowalia1.msa", category: "VTDecoderSession")
    /// Reorder window (in frames) for H.264/HEVC streams with B-frames so decoded
    /// frames are delivered to Android MediaCodec in monotonic presentation order.
    private static let annexBReorderDepth = 4

    private let lock = NSLock()
    private let onOutput: OutputHandler
    private let streamID: UInt32
    private let sharedMemoryPool: VTSharedMemoryPool?
    private let onShmOutput: ShmOutputHandler?
    private let onDroppedFrame: DroppedFrameHandler?
    private var parameterSets: AnnexBParameterSetStore
    private var rawFormatDescription: CMVideoFormatDescription?
    private var vp9ConfigAtom: Data?
    private var av1ConfigAtom: Data?
    private var configuredWidth: Int32
    private var configuredHeight: Int32
    private var performanceLevel: PerformanceLevel
    private var session: VTDecompressionSession?
    private var invalidated = false
    private var flushGeneration: UInt64 = 0
    private var lastCallbackStatus: OSStatus = noErr
    private var reorderQueue: [(ptsUs: Int64, presentationTimeStamp: CMTime, pixelBuffer: CVPixelBuffer)] = []

    init(
        codecFourCC: UInt32,
        width: UInt32 = 0,
        height: UInt32 = 0,
        requireHardware: Bool = true,
        capabilityMask: UInt32? = nil,
        performanceLevel: PerformanceLevel = .standard,
        streamID: UInt32 = 0,
        sharedMemoryPool: VTSharedMemoryPool? = nil,
        onShmOutput: ShmOutputHandler? = nil,
        onDroppedFrame: DroppedFrameHandler? = nil,
        onOutput: @escaping OutputHandler
    ) throws {
        guard width <= VTProtocolConstants.maxVideoWidth,
              height <= VTProtocolConstants.maxVideoHeight else {
            throw VTDecoderError.invalidDimensions(width, height)
        }
        guard VTCapabilities.isSupported(
            fourCC: codecFourCC,
            requireHardware: requireHardware,
            capabilityMask: capabilityMask
        ), let codec = VTVideoCodec(fourCC: codecFourCC) else {
            throw VTDecoderError.unsupportedCodec(codecFourCC)
        }
        VTCapabilities.registerSupplementalDecoders()
        self.codec = codec
        self.requireHardware = requireHardware
        self.streamID = streamID
        self.sharedMemoryPool = sharedMemoryPool
        self.onShmOutput = onShmOutput
        self.onDroppedFrame = onDroppedFrame
        self.configuredWidth = Int32(width)
        self.configuredHeight = Int32(height)
        self.performanceLevel = performanceLevel
        self.parameterSets = AnnexBParameterSetStore(codec: codec)
        self.onOutput = onOutput
    }

    deinit {
        invalidate()
    }

    /// Current format dimensions parsed from SPS / Sequence Header / openStream.
    var currentDimensions: CMVideoDimensions? {
        lock.withLock {
            let desc = codec.usesAnnexB ? parameterSets.formatDescription : rawFormatDescription
            return desc.map { CMVideoFormatDescriptionGetDimensions($0) }
        }
    }

    /// Applies MAS performance-mode hints (`RealTime` / `MaximizePowerEfficiency`)
    /// live to this decompression session.
    func applyPerformanceLevel(_ level: PerformanceLevel) {
        lock.lock()
        performanceLevel = level
        let activeSession = invalidated ? nil : session
        lock.unlock()

        if let activeSession {
            Self.applyPerformanceProperties(level, to: activeSession)
        }
    }

    /// Configures the decoder with Codec-Specific Data:
    ///   - H.264 / HEVC: Annex-B SPS/PPS(/VPS)
    ///   - VP9: `vpcC` atom (12 bytes) or initial keyframe header
    ///   - AV1: `av1C` record (starting with `0x81`) or Sequence Header OBU
    @discardableResult
    func configure(csdData: Data) -> VTStatus {
        guard !csdData.isEmpty else { return VT_STATUS_ERR_INVALID_PARAM }

        if codec.usesAnnexB {
            return configureAnnexB(csdData: csdData)
        }

        lock.lock()
        defer { lock.unlock() }
        guard !invalidated else { return VT_STATUS_ERR_INTERNAL }

        do {
            switch codec {
            case .vp9:
                if csdData.count >= 12 && csdData[0] == 0x01 && csdData[1] == 0x00 {
                    // ISO BMFF vpcC FullBox (version=1, flags=0x000000).
                    vp9ConfigAtom = csdData
                } else if let kf = VP9Packetizer.parseKeyframeHeader(csdData) {
                    configuredWidth = Int32(kf.width)
                    configuredHeight = Int32(kf.height)
                    vp9ConfigAtom = VP9Packetizer.makeVPCCAtom(
                        profile: kf.profile,
                        bitDepth: kf.bitDepth,
                        fullRange: kf.fullRange
                    )
                } else if let matroskaVPCC = Self.parseMatroskaVP9CodecPrivate(csdData) {
                    // WebM/Matroska CodecPrivate TLV (used by Android MediaExtractor for VP9).
                    vp9ConfigAtom = matroskaVPCC
                } else {
                    // Defer format description creation to the first VP9 keyframe header.
                    return VT_STATUS_OK
                }
                if configuredWidth > 0 && configuredHeight > 0 {
                    rawFormatDescription = try VP9Packetizer.makeFormatDescription(
                        width: configuredWidth,
                        height: configuredHeight,
                        vpccAtom: vp9ConfigAtom
                    )
                    try rebuildSessionLocked(formatDescription: rawFormatDescription!)
                }
                return VT_STATUS_OK

            case .av1:
                if csdData.count >= 4 && csdData[0] == 0x81 {
                    av1ConfigAtom = csdData
                    if csdData.count > 4,
                       let seq = AV1Packetizer.extractSequenceHeader(from: csdData.dropFirst(4)) {
                        configuredWidth = Int32(seq.width)
                        configuredHeight = Int32(seq.height)
                    }
                } else if let seq = AV1Packetizer.extractSequenceHeader(from: csdData) {
                    configuredWidth = Int32(seq.width)
                    configuredHeight = Int32(seq.height)
                    av1ConfigAtom = AV1Packetizer.makeAV1CAtom(from: seq)
                } else {
                    return VT_STATUS_ERR_DECODE
                }
                guard let av1c = av1ConfigAtom, configuredWidth > 0, configuredHeight > 0 else {
                    return VT_STATUS_ERR_INVALID_PARAM
                }
                rawFormatDescription = try AV1Packetizer.makeFormatDescription(
                    width: configuredWidth,
                    height: configuredHeight,
                    av1cAtom: av1c
                )
                try rebuildSessionLocked(formatDescription: rawFormatDescription!)
                return VT_STATUS_OK

            case .h264, .hevc:
                return VT_STATUS_ERR_INTERNAL
            }
        } catch {
            Self.logger.error("Failed to configure \(String(describing: self.codec), privacy: .public) CSD: \(String(describing: error), privacy: .public)")
            return VT_STATUS_ERR_DECODE
        }
    }

    /// Feeds one compressed frame into VideoToolbox:
    ///   - H.264 / HEVC: Annex-B access unit
    ///   - VP9: raw VP9 frame / superframe
    ///   - AV1: raw AV1 temporal unit (OBUs)
    @discardableResult
    func decode(annexBData: Data, ptsUs: Int64, flags: UInt32 = VT_FLAG_NONE.rawValue) -> VTStatus {
        let isEOS = (flags & VT_FLAG_EOS.rawValue) != 0
        if annexBData.isEmpty {
            return isEOS ? drain() : VT_STATUS_ERR_INVALID_PARAM
        }
        if codec.usesAnnexB {
            return decodeAnnexB(annexBData: annexBData, ptsUs: ptsUs, isEOS: isEOS)
        }
        return decodeRawFrame(frameData: annexBData, ptsUs: ptsUs, isEOS: isEOS)
    }

    /// Drains all delayed/reordered frames (e.g., B-frames) and emits them in
    /// ascending PTS order to `onOutput`.
    @discardableResult
    func drain() -> VTStatus {
        let activeSession: VTDecompressionSession? = lock.withLock {
            invalidated ? nil : session
        }
        var vtError = false
        if let activeSession {
            let finishStatus = VTDecompressionSessionFinishDelayedFrames(activeSession)
            let waitStatus = VTDecompressionSessionWaitForAsynchronousFrames(activeSession)
            vtError = (finishStatus != noErr || waitStatus != noErr)
        }
        let pending: [(ptsUs: Int64, presentationTimeStamp: CMTime, pixelBuffer: CVPixelBuffer)] = lock.withLock {
            let items = reorderQueue
            reorderQueue.removeAll(keepingCapacity: true)
            return items
        }
        for item in pending {
            emitDecodedPixelBuffer(
                item.pixelBuffer,
                presentationTimeStamp: item.presentationTimeStamp,
                fallbackPtsUs: item.ptsUs
            )
        }
        return vtError ? VT_STATUS_ERR_DECODE : VT_STATUS_OK
    }

    /// Flushes and discards pending reorder frames (used on seek / `VT_MSG_FLUSH`).
    func flush() {
        let activeSession: VTDecompressionSession? = lock.withLock {
            flushGeneration &+= 1
            lastCallbackStatus = noErr
            reorderQueue.removeAll(keepingCapacity: true)
            return invalidated ? nil : session
        }
        guard let activeSession else { return }
        _ = VTDecompressionSessionFinishDelayedFrames(activeSession)
        _ = VTDecompressionSessionWaitForAsynchronousFrames(activeSession)
        lock.withLock {
            lastCallbackStatus = noErr
            reorderQueue.removeAll(keepingCapacity: true)
        }
    }

    /// Tears down the underlying `VTDecompressionSession`.
    func invalidate() {
        let sessionToTearDown: VTDecompressionSession? = lock.withLock {
            guard !invalidated else { return nil }
            invalidated = true
            flushGeneration &+= 1
            reorderQueue.removeAll()
            let s = session
            session = nil
            return s
        }
        if let sessionToTearDown {
            VTDecompressionSessionInvalidate(sessionToTearDown)
        }
    }

    // MARK: - Annex-B (H.264 / HEVC) Path

    private func configureAnnexB(csdData: Data) -> VTStatus {
        let nals = AnnexBParser.splitNALUnits(in: csdData)
        guard !nals.isEmpty else { return VT_STATUS_ERR_DECODE }

        lock.lock()
        defer { lock.unlock() }
        guard !invalidated else { return VT_STATUS_ERR_INTERNAL }

        do {
            let (formatChanged, sawParamSets) = try parameterSets.ingest(nalUnits: nals)
            guard sawParamSets else { return VT_STATUS_ERR_INVALID_PARAM }
            if let desc = parameterSets.formatDescription, (formatChanged || session == nil) {
                try rebuildSessionLocked(formatDescription: desc)
            }
            return VT_STATUS_OK
        } catch {
            Self.logger.error("Failed to configure CSD: \(String(describing: error), privacy: .public)")
            return VT_STATUS_ERR_DECODE
        }
    }

    private func decodeAnnexB(annexBData: Data, ptsUs: Int64, isEOS: Bool) -> VTStatus {
        let nals = AnnexBParser.splitNALUnits(in: annexBData)
        guard !nals.isEmpty else { return VT_STATUS_ERR_DECODE }

        lock.lock()
        guard !invalidated else {
            lock.unlock()
            return VT_STATUS_ERR_INTERNAL
        }

        var sawParamSets = false
        do {
            let result = try parameterSets.ingest(nalUnits: nals)
            sawParamSets = result.sawParameterSets
            if let desc = parameterSets.formatDescription, (result.formatChanged || session == nil) {
                try rebuildSessionLocked(formatDescription: desc)
            }
        } catch {
            lock.unlock()
            Self.logger.error("Invalid in-band parameter sets: \(String(describing: error), privacy: .public)")
            return VT_STATUS_ERR_DECODE
        }

        var sampleNALs: [Data] = []
        var hasVCL = false
        for nal in nals {
            switch AnnexBParser.classify(nal: nal, codec: codec) {
            case .vclSlice:
                sampleNALs.append(nal)
                hasVCL = true
            case .sei:
                sampleNALs.append(nal)
            case .vps, .sps, .pps, .skip, .other:
                break
            }
        }

        if !hasVCL {
            lock.unlock()
            if isEOS { return drain() }
            if sawParamSets {
                onDroppedFrame?(ptsUs)
                return VT_STATUS_OK
            }
            return VT_STATUS_ERR_DECODE
        }

        guard let activeSession = session, let formatDescription = parameterSets.formatDescription else {
            lock.unlock()
            return VT_STATUS_ERR_DECODE
        }

        let sampleBuffer: CMSampleBuffer
        do {
            let (blockBuffer, length) = try AnnexBParser.makeLengthPrefixedBlockBuffer(from: sampleNALs)
            sampleBuffer = try AnnexBParser.makeSampleBuffer(
                blockBuffer: blockBuffer,
                length: length,
                formatDescription: formatDescription,
                ptsUs: ptsUs
            )
        } catch {
            lock.unlock()
            Self.logger.error("Failed to build CMSampleBuffer: \(String(describing: error), privacy: .public)")
            return VT_STATUS_ERR_DECODE
        }

        let currentGeneration = flushGeneration
        lastCallbackStatus = noErr
        lock.unlock()

        return submitSample(sampleBuffer, to: activeSession, ptsUs: ptsUs, generation: currentGeneration, isEOS: isEOS)
    }

    // MARK: - Raw Frame (VP9 / AV1) Path

    private func decodeRawFrame(frameData: Data, ptsUs: Int64, isEOS: Bool) -> VTStatus {
        lock.lock()
        guard !invalidated else {
            lock.unlock()
            return VT_STATUS_ERR_INTERNAL
        }

        do {
            switch codec {
            case .vp9:
                if let kf = VP9Packetizer.parseKeyframeHeader(frameData) {
                    let vpcc = VP9Packetizer.makeVPCCAtom(
                        profile: kf.profile,
                        bitDepth: kf.bitDepth,
                        fullRange: kf.fullRange
                    )
                    if Int32(kf.width) != configuredWidth || Int32(kf.height) != configuredHeight ||
                        vpcc != vp9ConfigAtom || rawFormatDescription == nil {
                        configuredWidth = Int32(kf.width)
                        configuredHeight = Int32(kf.height)
                        vp9ConfigAtom = vpcc
                        rawFormatDescription = try VP9Packetizer.makeFormatDescription(
                            width: configuredWidth,
                            height: configuredHeight,
                            vpccAtom: vpcc
                        )
                        try rebuildSessionLocked(formatDescription: rawFormatDescription!)
                    }
                } else if rawFormatDescription == nil && configuredWidth > 0 && configuredHeight > 0 {
                    rawFormatDescription = try VP9Packetizer.makeFormatDescription(
                        width: configuredWidth,
                        height: configuredHeight,
                        vpccAtom: vp9ConfigAtom
                    )
                    try rebuildSessionLocked(formatDescription: rawFormatDescription!)
                }

            case .av1:
                if let seq = AV1Packetizer.extractSequenceHeader(from: frameData) {
                    let av1c = AV1Packetizer.makeAV1CAtom(from: seq)
                    if Int32(seq.width) != configuredWidth || Int32(seq.height) != configuredHeight ||
                        av1c != av1ConfigAtom || rawFormatDescription == nil {
                        configuredWidth = Int32(seq.width)
                        configuredHeight = Int32(seq.height)
                        av1ConfigAtom = av1c
                        rawFormatDescription = try AV1Packetizer.makeFormatDescription(
                            width: configuredWidth,
                            height: configuredHeight,
                            av1cAtom: av1c
                        )
                        try rebuildSessionLocked(formatDescription: rawFormatDescription!)
                    }
                } else if rawFormatDescription == nil, let av1c = av1ConfigAtom,
                          configuredWidth > 0, configuredHeight > 0 {
                    rawFormatDescription = try AV1Packetizer.makeFormatDescription(
                        width: configuredWidth,
                        height: configuredHeight,
                        av1cAtom: av1c
                    )
                    try rebuildSessionLocked(formatDescription: rawFormatDescription!)
                }

            case .h264, .hevc:
                lock.unlock()
                return VT_STATUS_ERR_INTERNAL
            }
        } catch {
            lock.unlock()
            Self.logger.error("Failed to configure raw frame format: \(String(describing: error), privacy: .public)")
            return VT_STATUS_ERR_DECODE
        }

        guard let activeSession = session, let formatDescription = rawFormatDescription else {
            lock.unlock()
            return VT_STATUS_ERR_DECODE
        }

        let sampleBuffer: CMSampleBuffer
        do {
            sampleBuffer = try RawFramePacketizer.makeSampleBuffer(
                frameData: frameData,
                formatDescription: formatDescription,
                ptsUs: ptsUs
            )
        } catch {
            lock.unlock()
            return VT_STATUS_ERR_DECODE
        }

        let currentGeneration = flushGeneration
        lastCallbackStatus = noErr
        lock.unlock()

        return submitSample(sampleBuffer, to: activeSession, ptsUs: ptsUs, generation: currentGeneration, isEOS: isEOS)
    }

    // MARK: - Submission & Session Lifecycle

    private func submitSample(
        _ sampleBuffer: CMSampleBuffer,
        to activeSession: VTDecompressionSession,
        ptsUs: Int64,
        generation: UInt64,
        isEOS: Bool
    ) -> VTStatus {
        let dropNotifiedLock = NSLock()
        var dropNotified = false
        var infoFlags = VTDecodeInfoFlags()
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            activeSession,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { [weak self] status, callbackFlags, imageBuffer, presentationTimeStamp, _ in
            guard let self else { return }
            let didDrop = self.handleDecodedOutput(
                status: status,
                flags: callbackFlags,
                imageBuffer: imageBuffer,
                presentationTimeStamp: presentationTimeStamp,
                fallbackPtsUs: ptsUs,
                expectedGeneration: generation
            )
            if didDrop {
                dropNotifiedLock.withLock { dropNotified = true }
            }
        }

        let callbackError: OSStatus = lock.withLock { lastCallbackStatus }

        if decodeStatus != noErr && decodeStatus != kVTVideoDecoderReferenceMissingErr {
            Self.logger.error("VTDecompressionSessionDecodeFrame failed: \(decodeStatus)")
            return VT_STATUS_ERR_DECODE
        }
        if decodeStatus == kVTVideoDecoderReferenceMissingErr {
            Self.logger.debug("Skipping frame with missing reference (status=\(decodeStatus))")
            let alreadyNotified = dropNotifiedLock.withLock { dropNotified }
            if !alreadyNotified {
                let stillActive = lock.withLock { !invalidated && flushGeneration == generation }
                if stillActive {
                    onDroppedFrame?(ptsUs)
                }
            }
        }
        if callbackError != noErr {
            Self.logger.error("VTDecompressionSession output callback failed: \(callbackError)")
            return VT_STATUS_ERR_DECODE
        }

        return isEOS ? drain() : VT_STATUS_OK
    }

    private func rebuildSessionLocked(formatDescription: CMVideoFormatDescription) throws {
        if let existing = session,
           VTDecompressionSessionCanAcceptFormatDescription(existing, formatDescription: formatDescription) {
            return
        }

        let dims = CMVideoFormatDescriptionGetDimensions(formatDescription)
        guard dims.width > 0, dims.height > 0,
              UInt32(dims.width) <= VTProtocolConstants.maxVideoWidth,
              UInt32(dims.height) <= VTProtocolConstants.maxVideoHeight else {
            throw VTDecoderError.invalidDimensions(UInt32(max(0, dims.width)), UInt32(max(0, dims.height)))
        }

        if let oldSession = session {
            session = nil
            lock.unlock()
            _ = VTDecompressionSessionFinishDelayedFrames(oldSession)
            _ = VTDecompressionSessionWaitForAsynchronousFrames(oldSession)
            VTDecompressionSessionInvalidate(oldSession)
            lock.lock()
            if invalidated { return }
        }

        var decoderSpec: [CFString: Any] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true,
        ]
        if requireHardware {
            decoderSpec[kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder] = true
        }

        let imageBufferAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]

        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: decoderSpec as CFDictionary,
            imageBufferAttributes: imageBufferAttributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard status == noErr, let newSession else {
            throw VTDecoderError.sessionCreationFailed(status)
        }

        Self.applyPerformanceProperties(performanceLevel, to: newSession)
        session = newSession
    }

    private static func applyPerformanceProperties(_ level: PerformanceLevel, to session: VTDecompressionSession) {
        let realTime: CFBoolean = (level == .saver) ? kCFBooleanFalse : kCFBooleanTrue
        let powerEfficient: CFBoolean = (level == .saver || level == .balanced) ? kCFBooleanTrue : kCFBooleanFalse
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: realTime)
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_MaximizePowerEfficiency, value: powerEfficient)
    }

    @discardableResult
    private func handleDecodedOutput(
        status: OSStatus,
        flags: VTDecodeInfoFlags,
        imageBuffer: CVImageBuffer?,
        presentationTimeStamp: CMTime,
        fallbackPtsUs: Int64,
        expectedGeneration: UInt64
    ) -> Bool {
        let outcome: (deliver: Bool, dropped: Bool) = lock.withLock {
            guard !invalidated && flushGeneration == expectedGeneration else {
                return (false, false)
            }
            if status == kVTVideoDecoderReferenceMissingErr || flags.contains(.frameDropped) {
                // Non-fatal: expected for leading RASL/B-frames after seeking or
                // flushing to an open-GOP random-access keyframe (e.g., HEVC CRA).
                return (false, true)
            }
            if status != noErr {
                lastCallbackStatus = status
                return (false, false)
            }
            if imageBuffer == nil {
                return (false, true)
            }
            return (true, false)
        }
        let ptsUs: Int64
        if presentationTimeStamp.isValid && presentationTimeStamp.isNumeric {
            ptsUs = CMTimeConvertScale(presentationTimeStamp, timescale: 1_000_000, method: .roundHalfAwayFromZero).value
        } else {
            ptsUs = fallbackPtsUs
        }
        if outcome.dropped {
            if status == kVTVideoDecoderReferenceMissingErr {
                Self.logger.debug("Dropped open-GOP leading frame missing reference (pts=\(ptsUs))")
            }
            onDroppedFrame?(ptsUs)
            return true
        }
        guard outcome.deliver, let pixelBuffer = imageBuffer else { return false }

        if codec.usesAnnexB {
            // VideoToolbox invokes output callbacks in decode order (DTS); maintain a small
            // zero-copy CVPixelBuffer reorder window so B-frame streams emit monotonic PTS.
            let readyToEmit: (ptsUs: Int64, presentationTimeStamp: CMTime, pixelBuffer: CVPixelBuffer)? = lock.withLock {
                guard !invalidated && flushGeneration == expectedGeneration else { return nil }
                let insertIdx = reorderQueue.firstIndex(where: { $0.ptsUs > ptsUs }) ?? reorderQueue.endIndex
                reorderQueue.insert((ptsUs, presentationTimeStamp, pixelBuffer), at: insertIdx)
                if reorderQueue.count > Self.annexBReorderDepth {
                    return reorderQueue.removeFirst()
                }
                return nil
            }
            if let item = readyToEmit {
                emitDecodedPixelBuffer(
                    item.pixelBuffer,
                    presentationTimeStamp: item.presentationTimeStamp,
                    fallbackPtsUs: item.ptsUs
                )
            }
            return false
        }

        emitDecodedPixelBuffer(
            pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            fallbackPtsUs: ptsUs
        )
        return false
    }

    private func emitDecodedPixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime,
        fallbackPtsUs: Int64
    ) {
        // Stage 5 fast path: write CVPixelBuffer NV12 planes directly into the
        // shared-memory ring buffer slot with zero intermediate heap allocation.
        if let pool = sharedMemoryPool, let shmHandler = onShmOutput {
            if let event = Self.writeNV12DirectToSharedMemory(
                from: pixelBuffer,
                into: pool,
                streamID: streamID,
                presentationTimeStamp: presentationTimeStamp,
                fallbackPtsUs: fallbackPtsUs
            ) {
                shmHandler(event)
                return
            }
        }

        // Inline fallback path over virtio-serial.
        guard let frame = Self.extractNV12(
            from: pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            fallbackPtsUs: fallbackPtsUs
        ) else {
            lock.withLock { lastCallbackStatus = kVTVideoDecoderBadDataErr }
            return
        }
        onOutput(frame)
    }

    private static func writeNV12DirectToSharedMemory(
        from pixelBuffer: CVPixelBuffer,
        into pool: VTSharedMemoryPool,
        streamID: UInt32,
        presentationTimeStamp: CMTime,
        fallbackPtsUs: Int64
    ) -> VTShmOutputEvent? {
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
              pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferGetPlaneCount(pixelBuffer) == 2 else {
            return nil
        }

        let lockStatus = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockStatus == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let strideY = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let strideUV = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let uvHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1),
              width > 0, height > 0, strideY >= width, strideUV >= width, uvHeight > 0 else {
            return nil
        }

        let yBytes = strideY * height
        let uvBytes = strideUV * uvHeight
        let totalBytes = yBytes + uvBytes

        guard let slot = pool.acquireSlot(forStreamID: streamID, requiredBytes: totalBytes) else {
            return nil
        }

        // Copy directly from IOSurface-backed CVPixelBuffer into guest-visible shared memory.
        slot.pointer.copyMemory(from: yBase, byteCount: yBytes)
        slot.pointer.advanced(by: yBytes).copyMemory(from: uvBase, byteCount: uvBytes)

        let ptsUs: Int64
        if presentationTimeStamp.isValid && presentationTimeStamp.isNumeric {
            let scaled = CMTimeConvertScale(presentationTimeStamp, timescale: 1_000_000, method: .roundHalfAwayFromZero)
            ptsUs = scaled.value
        } else {
            ptsUs = fallbackPtsUs
        }

        let desc = VTShmFrameDescriptor(
            slotIndex: slot.slotIndex,
            generation: slot.generation,
            byteOffset: slot.byteOffset,
            byteLength: UInt32(totalBytes),
            width: UInt32(width),
            height: UInt32(height),
            strideY: UInt32(strideY),
            strideUV: UInt32(strideUV)
        )
        return VTShmOutputEvent(ptsUs: ptsUs, descriptor: desc)
    }

    private static func extractNV12(
        from pixelBuffer: CVPixelBuffer,
        presentationTimeStamp: CMTime,
        fallbackPtsUs: Int64
    ) -> VTDecodedFrame? {
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
              pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else {
            logger.error("Unexpected CVPixelBuffer format: \(pixelFormat)")
            return nil
        }
        guard CVPixelBufferGetPlaneCount(pixelBuffer) == 2 else { return nil }

        let lockStatus = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockStatus == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let strideY = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let strideUV = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let uvHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1),
              width > 0, height > 0, strideY >= width, strideUV >= width, uvHeight > 0 else {
            return nil
        }

        let yBytes = strideY * height
        let uvBytes = strideUV * uvHeight
        var nv12 = Data()
        nv12.reserveCapacity(yBytes + uvBytes)
        nv12.append(yBase.assumingMemoryBound(to: UInt8.self), count: yBytes)
        nv12.append(uvBase.assumingMemoryBound(to: UInt8.self), count: uvBytes)

        let ptsUs: Int64
        if presentationTimeStamp.isValid && presentationTimeStamp.isNumeric {
            let scaled = CMTimeConvertScale(presentationTimeStamp, timescale: 1_000_000, method: .roundHalfAwayFromZero)
            ptsUs = scaled.value
        } else {
            ptsUs = fallbackPtsUs
        }

        return VTDecodedFrame(
            ptsUs: ptsUs,
            width: width,
            height: height,
            strideY: strideY,
            strideUV: strideUV,
            nv12Data: nv12
        )
    }

    /// Parses Matroska/WebM VP9 `CodecPrivate` TLV records (sent by Android's
    /// `MediaExtractor` as `csd-0`): `[id:1][len:1][value:len]` where
    /// id 1 = profile, id 2 = level, id 3 = bitDepth, id 4 = chromaSubsampling.
    private static func parseMatroskaVP9CodecPrivate(_ data: Data) -> Data? {
        guard data.count >= 3 else { return nil }
        var profile: UInt8 = 0
        var level: UInt8 = 10
        var bitDepth: UInt8 = 8
        var chromaSubsampling: UInt8 = 1
        var sawField = false
        var idx = data.startIndex
        while idx + 2 <= data.endIndex {
            let id = data[idx]
            let len = Int(data[idx + 1])
            idx += 2
            guard len == 1, idx + len <= data.endIndex else { return nil }
            let val = data[idx]
            idx += len
            switch id {
            case 1: profile = val; sawField = true
            case 2: level = val; sawField = true
            case 3: bitDepth = val; sawField = true
            case 4: chromaSubsampling = val; sawField = true
            default: return nil
            }
        }
        guard sawField, idx == data.endIndex else { return nil }
        return VP9Packetizer.makeVPCCAtom(
            profile: profile,
            level: level,
            bitDepth: bitDepth,
            chromaSubsampling: chromaSubsampling
        )
    }
}
