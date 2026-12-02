// Mac Android Subsystem - IVF container demuxer and VP9/AV1 format description
// & sample packetization helpers for macOS VideoToolbox.
//
// Builds Core Media CMVideoFormatDescriptions with `vpcC` (VP9) and `av1C` (AV1)
// configuration atoms and wraps raw VP9/AV1 frames into CMBlockBuffer/CMSampleBuffer.
//
// Licensed under the GNU General Public License v3 or later.

import CoreMedia
import Foundation

// MARK: - IVF Container Demuxer (for standalone testing & raw IVF streams)

struct IVFFrame: Sendable {
    let pts: Int64
    let data: Data
}

struct IVFStream: Sendable {
    let fourCC: UInt32
    let width: Int
    let height: Int
    let timebaseDen: UInt32
    let timebaseNum: UInt32
    let frames: [IVFFrame]
}

enum IVFParser {
    /// Parses a standard IVF container (32-byte header starting with `"DKIF"`,
    /// followed by 12-byte frame headers `[uint32 size][int64 pts]` + raw frame bytes).
    static func parse(_ data: Data) -> IVFStream? {
        guard data.count >= 32 else { return nil }
        return data.withUnsafeBytes { raw -> IVFStream? in
            let bytes = raw.bindMemory(to: UInt8.self)
            // Signature "DKIF"
            guard bytes[0] == 0x44, bytes[1] == 0x4B, bytes[2] == 0x49, bytes[3] == 0x46 else {
                return nil
            }
            let headerLen = Int(UInt16(bytes[6]) | (UInt16(bytes[7]) << 8))
            guard headerLen >= 32, headerLen <= data.count else { return nil }

            // Big-endian FourCC value matching CMVideoCodecType / ASCII order
            let fourCC = (UInt32(bytes[8]) << 24) | (UInt32(bytes[9]) << 16) |
                         (UInt32(bytes[10]) << 8) | UInt32(bytes[11])
            let width = Int(UInt16(bytes[12]) | (UInt16(bytes[13]) << 8))
            let height = Int(UInt16(bytes[14]) | (UInt16(bytes[15]) << 8))
            let timebaseDen = raw.loadUnaligned(fromByteOffset: 16, as: UInt32.self).littleEndian
            let timebaseNum = raw.loadUnaligned(fromByteOffset: 20, as: UInt32.self).littleEndian

            var frames: [IVFFrame] = []
            var offset = headerLen
            while offset + 12 <= data.count {
                let frameSize = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian)
                let pts = raw.loadUnaligned(fromByteOffset: offset + 4, as: Int64.self).littleEndian
                offset += 12
                guard frameSize >= 0, offset + frameSize <= data.count else { break }
                let frameData = data.subdata(in: offset..<(offset + frameSize))
                frames.append(IVFFrame(pts: pts, data: frameData))
                offset += frameSize
            }

            return IVFStream(
                fourCC: fourCC,
                width: width,
                height: height,
                timebaseDen: timebaseDen,
                timebaseNum: timebaseNum,
                frames: frames
            )
        }
    }
}

// MARK: - VP9 Format Description & Frame Packetization

enum VP9Packetizer {
    struct KeyframeInfo {
        var profile: UInt8 = 0
        var bitDepth: UInt8 = 8
        var fullRange: Bool = false
        var width: Int = 0
        var height: Int = 0
    }

    /// Parses basic profile/dimensions from a VP9 uncompressed frame header if it is a keyframe.
    static func parseKeyframeHeader(_ frame: Data) -> KeyframeInfo? {
        guard frame.count >= 12 else { return nil }
        var reader = BitReader(frame)
        guard let frameMarker = reader.readBits(2), frameMarker == 2 else { return nil }
        guard let profileLow = reader.readBits(1), let profileHigh = reader.readBits(1) else { return nil }
        var profile = UInt8((profileHigh << 1) | profileLow)
        if profile == 3 {
            guard let extra = reader.readBits(1) else { return nil }
            profile += UInt8(extra)
        }
        guard let showExisting = reader.readBits(1), showExisting == 0 else { return nil }
        guard let frameType = reader.readBits(1), frameType == 0 else { return nil } // 0 = keyframe
        _ = reader.readBits(2) // show_frame, error_resilient_mode

        // VP9 keyframe sync code: 0x49 0x83 0x42
        guard let s0 = reader.readBits(8), let s1 = reader.readBits(8), let s2 = reader.readBits(8),
              s0 == 0x49, s1 == 0x83, s2 == 0x42 else {
            return nil
        }

        var bitDepth: UInt8 = 8
        if profile >= 2 {
            guard let tenOrTwelve = reader.readBits(1) else { return nil }
            bitDepth = (tenOrTwelve == 1) ? 12 : 10
        }
        guard let colorSpace = reader.readBits(3) else { return nil }
        var fullRange = false
        if colorSpace != 7 { // not CS_RGB
            guard let rangeBit = reader.readBits(1) else { return nil }
            fullRange = (rangeBit == 1)
            if profile == 1 || profile == 3 {
                _ = reader.readBits(3) // subsampling_x, subsampling_y, reserved
            }
        } else if profile == 1 || profile == 3 {
            _ = reader.readBits(1)
        }

        guard let wMinus1 = reader.readBits(16), let hMinus1 = reader.readBits(16) else { return nil }
        return KeyframeInfo(
            profile: profile,
            bitDepth: bitDepth,
            fullRange: fullRange,
            width: Int(wMinus1) + 1,
            height: Int(hMinus1) + 1
        )
    }

    /// Builds an ISO BMFF `vpcC` (VPCodecConfigurationBox v1, 12 bytes) atom.
    static func makeVPCCAtom(
        profile: UInt8 = 0,
        level: UInt8 = 41,
        bitDepth: UInt8 = 8,
        chromaSubsampling: UInt8 = 1,
        fullRange: Bool = false
    ) -> Data {
        let packed: UInt8 = (bitDepth << 4) | ((chromaSubsampling & 0x07) << 1) | (fullRange ? 1 : 0)
        return Data([
            0x01,             // version = 1
            0x00, 0x00, 0x00, // flags = 0
            profile,          // profile (0 = 8-bit 4:2:0, 2 = 10-bit 4:2:0)
            level,            // level
            packed,           // bitDepth(4) | chromaSubsampling(3) | fullRange(1)
            0x01,             // colourPrimaries = BT.709
            0x01,             // transferCharacteristics = BT.709
            0x01,             // matrixCoefficients = BT.709
            0x00, 0x00,       // codecIntializationDataSize = 0
        ])
    }

    /// Creates a Core Media `CMVideoFormatDescription` for VP9 (`kCMVideoCodecType_VP9`).
    static func makeFormatDescription(
        width: Int32,
        height: Int32,
        vpccAtom: Data? = nil
    ) throws -> CMVideoFormatDescription {
        guard width > 0, height > 0 else {
            throw AnnexBError.invalidParameterSets(kCMFormatDescriptionError_InvalidParameter)
        }
        let vpcc = (vpccAtom != nil && vpccAtom!.count >= 12) ? vpccAtom! : makeVPCCAtom()
        let atoms: [CFString: Any] = ["vpcC" as CFString: vpcc as CFData]
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms as CFDictionary,
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]
        var desc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_VP9,
            width: width,
            height: height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &desc
        )
        guard status == noErr, let desc else {
            throw AnnexBError.invalidParameterSets(status)
        }
        return desc
    }

    /// Wraps raw VP9 frame bytes directly into a `CMBlockBuffer` + `CMSampleBuffer`.
    static func makeSampleBuffer(
        frameData: Data,
        formatDescription: CMVideoFormatDescription,
        ptsUs: Int64
    ) throws -> CMSampleBuffer {
        try RawFramePacketizer.makeSampleBuffer(
            frameData: frameData,
            formatDescription: formatDescription,
            ptsUs: ptsUs
        )
    }
}

// MARK: - AV1 OBU / av1C Format Description & Frame Packetization

enum AV1Packetizer {
    struct SequenceHeaderInfo {
        var seqProfile: UInt8 = 0
        var seqLevelIdx0: UInt8 = 8
        var seqTier0: UInt8 = 0
        var highBitdepth: Bool = false
        var twelveBit: Bool = false
        var monochrome: Bool = false
        var chromaSubsamplingX: Bool = true
        var chromaSubsamplingY: Bool = true
        var width: Int = 0
        var height: Int = 0
        var rawOBU: Data = Data()
    }

    /// Scans an AV1 temporal unit (low-overhead OBU stream) for `OBU_SEQUENCE_HEADER` (type 1)
    /// and extracts profile, level, dimensions, and the raw Sequence Header OBU bytes.
    static func extractSequenceHeader(from obuStream: Data) -> SequenceHeaderInfo? {
        let bytes = [UInt8](obuStream)
        var offset = 0

        while offset < bytes.count {
            let obuStart = offset
            let header = bytes[offset]
            offset += 1

            // obu_forbidden_bit must be 0
            guard (header & 0x80) == 0 else { return nil }
            let obuType = (header >> 3) & 0x0F
            let hasExtension = (header & 0x04) != 0
            let hasSizeField = (header & 0x02) != 0

            if hasExtension {
                guard offset < bytes.count else { return nil }
                offset += 1
            }

            let payloadSize: Int
            if hasSizeField {
                guard let (val, consumed) = readLEB128(bytes, at: offset) else { return nil }
                offset += consumed
                payloadSize = Int(val)
            } else {
                payloadSize = bytes.count - offset
            }

            guard payloadSize >= 0, offset + payloadSize <= bytes.count else { return nil }
            let payloadEnd = offset + payloadSize

            if obuType == 1 { // OBU_SEQUENCE_HEADER
                let payload = Data(bytes[offset..<payloadEnd])
                let rawOBU = Data(bytes[obuStart..<payloadEnd])
                if var info = parseSequenceHeaderPayload(payload) {
                    info.rawOBU = rawOBU
                    return info
                }
            }
            offset = payloadEnd
        }
        return nil
    }

    /// Builds an ISO BMFF `av1C` (AV1CodecConfigurationRecord) atom from a parsed Sequence Header.
    static func makeAV1CAtom(from info: SequenceHeaderInfo) -> Data {
        var atom = Data()
        atom.reserveCapacity(4 + info.rawOBU.count)
        atom.append(0x81) // marker(1)=1 | version(7)=1
        atom.append(((info.seqProfile & 0x07) << 5) | (info.seqLevelIdx0 & 0x1F))
        let flags: UInt8 =
            ((info.seqTier0 & 0x01) << 7) |
            ((info.highBitdepth ? 1 : 0) << 6) |
            ((info.twelveBit ? 1 : 0) << 5) |
            ((info.monochrome ? 1 : 0) << 4) |
            ((info.chromaSubsamplingX ? 1 : 0) << 3) |
            ((info.chromaSubsamplingY ? 1 : 0) << 2)
        atom.append(flags)
        atom.append(0x00) // initial_presentation_delay_present = 0
        atom.append(info.rawOBU)
        return atom
    }

    /// Creates a Core Media `CMVideoFormatDescription` for AV1 (`kCMVideoCodecType_AV1`).
    static func makeFormatDescription(
        width: Int32,
        height: Int32,
        av1cAtom: Data
    ) throws -> CMVideoFormatDescription {
        guard width > 0, height > 0, av1cAtom.count >= 4, av1cAtom[0] == 0x81 else {
            throw AnnexBError.invalidParameterSets(kCMFormatDescriptionError_InvalidParameter)
        }
        let atoms: [CFString: Any] = ["av1C" as CFString: av1cAtom as CFData]
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms as CFDictionary,
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]
        var desc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_AV1,
            width: width,
            height: height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &desc
        )
        guard status == noErr, let desc else {
            throw AnnexBError.invalidParameterSets(status)
        }
        return desc
    }

    static func makeSampleBuffer(
        frameData: Data,
        formatDescription: CMVideoFormatDescription,
        ptsUs: Int64
    ) throws -> CMSampleBuffer {
        try RawFramePacketizer.makeSampleBuffer(
            frameData: frameData,
            formatDescription: formatDescription,
            ptsUs: ptsUs
        )
    }

    // MARK: Private AV1 Sequence Header Bitstream Parser

    private static func readLEB128(_ bytes: [UInt8], at start: Int) -> (UInt64, Int)? {
        var value: UInt64 = 0
        for i in 0..<8 {
            guard start + i < bytes.count else { return nil }
            let b = bytes[start + i]
            value |= UInt64(b & 0x7F) << (i * 7)
            if (b & 0x80) == 0 {
                return (value, i + 1)
            }
        }
        return nil
    }

    private static func parseSequenceHeaderPayload(_ payload: Data) -> SequenceHeaderInfo? {
        var r = BitReader(payload)
        var info = SequenceHeaderInfo()

        guard let seqProfile = r.readBits(3),
              let stillPicture = r.readBits(1),
              let reducedStillPicture = r.readBits(1) else {
            return nil
        }
        _ = stillPicture
        info.seqProfile = UInt8(seqProfile)

        if reducedStillPicture == 1 {
            guard let level = r.readBits(5) else { return nil }
            info.seqLevelIdx0 = UInt8(level)
        } else {
            guard let timingInfoPresent = r.readBits(1) else { return nil }
            var decoderModelPresent = false
            var bufferDelayLenMinus1 = 0
            if timingInfoPresent == 1 {
                _ = r.readBits(32) // num_units_in_display_tick
                _ = r.readBits(32) // time_scale
                guard let equalPicInterval = r.readBits(1) else { return nil }
                if equalPicInterval == 1 {
                    guard r.skipUVLC() else { return nil }
                }
                guard let dmp = r.readBits(1) else { return nil }
                decoderModelPresent = (dmp == 1)
                if decoderModelPresent {
                    guard let bdl = r.readBits(5) else { return nil }
                    bufferDelayLenMinus1 = Int(bdl)
                    _ = r.readBits(32) // num_units_in_decoding_tick
                    _ = r.readBits(10) // buffer_removal_time_length + frame_presentation_time_length
                }
            }
            guard let initialDisplayDelayPresent = r.readBits(1),
                  let opPointsCntMinus1 = r.readBits(5) else { return nil }
            for i in 0...Int(opPointsCntMinus1) {
                _ = r.readBits(12) // operating_point_idc
                guard let level = r.readBits(5) else { return nil }
                var tier: UInt32 = 0
                if level > 7 {
                    guard let t = r.readBits(1) else { return nil }
                    tier = t
                }
                if i == 0 {
                    info.seqLevelIdx0 = UInt8(level)
                    info.seqTier0 = UInt8(tier)
                }
                if decoderModelPresent {
                    guard let dmPresentForOp = r.readBits(1) else { return nil }
                    if dmPresentForOp == 1 {
                        _ = r.readBits(bufferDelayLenMinus1 + 1)
                        _ = r.readBits(bufferDelayLenMinus1 + 1)
                        _ = r.readBits(1)
                    }
                }
                if initialDisplayDelayPresent == 1 {
                    guard let iddForOp = r.readBits(1) else { return nil }
                    if iddForOp == 1 {
                        _ = r.readBits(4)
                    }
                }
            }
        }

        guard let frameWidthBitsMinus1 = r.readBits(4),
              let frameHeightBitsMinus1 = r.readBits(4),
              let maxWidthMinus1 = r.readBits(Int(frameWidthBitsMinus1) + 1),
              let maxHeightMinus1 = r.readBits(Int(frameHeightBitsMinus1) + 1) else {
            return nil
        }
        info.width = Int(maxWidthMinus1) + 1
        info.height = Int(maxHeightMinus1) + 1
        return info
    }
}

// MARK: - Shared Raw Frame CMBlockBuffer / CMSampleBuffer Helper

enum RawFramePacketizer {
    static func makeSampleBuffer(
        frameData: Data,
        formatDescription: CMVideoFormatDescription,
        ptsUs: Int64
    ) throws -> CMSampleBuffer {
        let length = frameData.count
        guard length > 0 else {
            throw AnnexBError.emptyBitstream
        }

        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == noErr, let blockBuffer else {
            throw AnnexBError.blockBufferCreationFailed(allocStatus)
        }

        let copyStatus = frameData.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: length
            )
        }
        guard copyStatus == noErr else {
            throw AnnexBError.blockBufferCreationFailed(copyStatus)
        }

        return try AnnexBParser.makeSampleBuffer(
            blockBuffer: blockBuffer,
            length: length,
            formatDescription: formatDescription,
            ptsUs: ptsUs
        )
    }
}

// MARK: - Minimal MSB-First BitReader

private struct BitReader {
    private let bytes: [UInt8]
    private var bitOffset: Int = 0

    init(_ data: Data) {
        self.bytes = [UInt8](data)
    }

    mutating func readBits(_ count: Int) -> UInt32? {
        guard count >= 0, count <= 32, bitOffset + count <= bytes.count * 8 else { return nil }
        var result: UInt32 = 0
        for _ in 0..<count {
            let byteIndex = bitOffset >> 3
            let bitIndex = 7 - (bitOffset & 7)
            let bit = UInt32((bytes[byteIndex] >> bitIndex) & 1)
            result = (result << 1) | bit
            bitOffset += 1
        }
        return result
    }

    mutating func skipUVLC() -> Bool {
        var leadingZeros = 0
        while true {
            guard let bit = readBits(1) else { return false }
            if bit == 1 { break }
            leadingZeros += 1
            if leadingZeros >= 32 { return true }
        }
        return readBits(leadingZeros) != nil
    }
}
