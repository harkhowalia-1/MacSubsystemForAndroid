// Mac Android Subsystem - Annex-B bitstream parser and AVCC/HVCC sample builder
// for H.264/AVC and H.265/HEVC VideoToolbox decoding.
//
// Splits Annex-B byte streams (3-byte 0x000001 and 4-byte 0x00000001 start codes)
// into NAL units, extracts VPS/SPS/PPS parameter sets to create Core Media format
// descriptions, and rewrites slice NALs into 4-byte length-prefixed CMBlockBuffers.
//
// Licensed under the GNU General Public License v3 or later.

import CoreMedia
import Foundation
import VideoToolbox

/// Video codecs recognized by the VideoToolbox bridge.
enum VTVideoCodec: Sendable, Equatable {
    case h264
    case hevc
    case vp9
    case av1

    init?(fourCC: UInt32) {
        switch fourCC {
        case VT_CODEC_AVC1.rawValue: self = .h264
        case VT_CODEC_HVC1.rawValue: self = .hevc
        case VT_CODEC_VP09.rawValue: self = .vp9
        case VT_CODEC_AV01.rawValue: self = .av1
        default: return nil
        }
    }

    var fourCC: UInt32 {
        switch self {
        case .h264: return VT_CODEC_AVC1.rawValue
        case .hevc: return VT_CODEC_HVC1.rawValue
        case .vp9: return VT_CODEC_VP09.rawValue
        case .av1: return VT_CODEC_AV01.rawValue
        }
    }

    var cmCodecType: CMVideoCodecType {
        switch self {
        case .h264: return kCMVideoCodecType_H264
        case .hevc: return kCMVideoCodecType_HEVC
        case .vp9: return kCMVideoCodecType_VP9
        case .av1: return kCMVideoCodecType_AV1
        }
    }

    /// True if this Mac's Media Engine supports hardware-accelerated decode for this codec.
    var isHardwareDecodeSupported: Bool {
        VTIsHardwareDecodeSupported(cmCodecType)
    }

    /// True if this codec uses Annex-B NAL framing (H.264 / HEVC).
    var usesAnnexB: Bool {
        switch self {
        case .h264, .hevc: return true
        case .vp9, .av1: return false
        }
    }
}

enum AnnexBError: Error, Equatable {
    case emptyBitstream
    case noStartCodes
    case incompleteParameterSets
    case invalidParameterSets(OSStatus)
    case blockBufferCreationFailed(OSStatus)
    case sampleBufferCreationFailed(OSStatus)
}

/// Stateless Annex-B byte-stream parser and AVCC/HVCC packetizer.
enum AnnexBParser {
    enum NALRole: Equatable {
        case vps
        case sps
        case pps
        case vclSlice
        case sei
        case skip // AUD, EOS, EOB, filler
        case other
    }

    /// Returns true if `data` contains at least one 3-byte (`00 00 01`) or
    /// 4-byte (`00 00 00 01`) Annex-B start code.
    static func containsStartCode(_ data: Data) -> Bool {
        guard data.count >= 3 else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            var i = 0
            while i + 2 < count {
                if bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                    return true
                }
                i += 1
            }
            return false
        }
    }

    /// Splits an Annex-B byte stream into raw NAL units (start codes stripped).
    /// Returns an empty array if no Annex-B start codes are present.
    static func splitNALUnits(in data: Data) -> [Data] {
        guard data.count >= 3 else { return [] }
        return data.withUnsafeBytes { raw -> [Data] in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            var units: [Data] = []
            var nalStart: Int? = nil
            var i = 0

            while i + 2 < count {
                if bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1 {
                    if let start = nalStart {
                        var end = i
                        // Strip any trailing zero bytes belonging to a 4-byte (or longer) start code.
                        while end > start && bytes[end - 1] == 0 {
                            end -= 1
                        }
                        if end > start {
                            units.append(Data(bytes[start..<end]))
                        }
                    }
                    i += 3
                    nalStart = i
                } else {
                    i += 1
                }
            }

            if let start = nalStart, start < count {
                var end = count
                while end > start && bytes[end - 1] == 0 {
                    end -= 1
                }
                if end > start {
                    units.append(Data(bytes[start..<end]))
                }
            }
            return units
        }
    }

    /// Classifies a single NAL unit (without start code) for H.264 or HEVC.
    static func classify(nal: Data, codec: VTVideoCodec) -> NALRole {
        guard let first = nal.first else { return .skip }
        switch codec {
        case .h264:
            // Forbidden zero bit must be 0 in valid H.264 NAL headers.
            guard (first & 0x80) == 0 else { return .other }
            let nalType = first & 0x1F
            switch nalType {
            case 1...5: return .vclSlice
            case 6: return .sei
            case 7: return .sps
            case 8: return .pps
            case 9, 10, 11, 12: return .skip // AUD, End of Seq, End of Stream, Filler
            default: return .other
            }

        case .hevc:
            guard nal.count >= 2, (first & 0x80) == 0 else { return .other }
            let nalType = (first >> 1) & 0x3F
            switch nalType {
            case 0...31: return .vclSlice
            case 32: return .vps
            case 33: return .sps
            case 34: return .pps
            case 35, 36, 37, 38: return .skip // AUD, EOS, EOB, Filler
            case 39, 40: return .sei
            default: return .other
            }

        case .vp9, .av1:
            return .other
        }
    }

    /// Returns true when a VCL slice NAL begins a new coded picture (first slice in picture).
    static func isFirstSliceOfPicture(nal: Data, codec: VTVideoCodec) -> Bool {
        switch codec {
        case .h264:
            // In H.264 slice headers, first_mb_in_slice is ue(v); value 0 is encoded as leading bit '1'.
            guard nal.count >= 2 else { return false }
            return (nal[1] & 0x80) != 0
        case .hevc:
            // In HEVC slice_segment_header, first_slice_segment_in_pic_flag is the MSB of byte 2.
            guard nal.count >= 3 else { return false }
            return (nal[2] & 0x80) != 0
        case .vp9, .av1:
            return true
        }
    }

    /// Splits a raw Annex-B elementary stream (such as a `.h264` or `.h265` file)
    /// into individual Access Units (one per coded video frame, retaining any
    /// preceding VPS/SPS/PPS/SEI NALs with the frame they apply to).
    static func splitAccessUnits(in elementaryStream: Data, codec: VTVideoCodec) -> [Data] {
        let nals = splitNALUnits(in: elementaryStream)
        guard !nals.isEmpty else { return [] }

        var accessUnits: [Data] = []
        var currentNALs: [Data] = []
        var currentHasVCL = false

        func flushCurrent() {
            guard currentHasVCL, !currentNALs.isEmpty else { return }
            var au = Data()
            let totalSize = currentNALs.reduce(0) { $0 + 4 + $1.count }
            au.reserveCapacity(totalSize)
            for nal in currentNALs {
                au.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
                au.append(nal)
            }
            accessUnits.append(au)
            currentNALs.removeAll(keepingCapacity: true)
            currentHasVCL = false
        }

        for nal in nals {
            let role = classify(nal: nal, codec: codec)
            switch role {
            case .skip:
                // AUD (or EOS/EOB) after a VCL slice closes the current Access Unit.
                if currentHasVCL {
                    flushCurrent()
                }
            case .vps, .sps, .pps, .sei:
                // Parameter sets / SEI appearing after a VCL slice start the next Access Unit.
                if currentHasVCL {
                    flushCurrent()
                }
                currentNALs.append(nal)
            case .vclSlice:
                if currentHasVCL && isFirstSliceOfPicture(nal: nal, codec: codec) {
                    flushCurrent()
                }
                currentNALs.append(nal)
                currentHasVCL = true
            case .other:
                currentNALs.append(nal)
            }
        }
        flushCurrent()
        return accessUnits
    }

    /// Rewrites NAL units (without start codes) into a 4-byte big-endian
    /// length-prefixed AVCC/HVCC `CMBlockBuffer`.
    static func makeLengthPrefixedBlockBuffer(from nalUnits: [Data]) throws -> (blockBuffer: CMBlockBuffer, length: Int) {
        let totalLength = nalUnits.reduce(0) { $0 + 4 + $1.count }
        guard totalLength > 0 else {
            throw AnnexBError.emptyBitstream
        }

        var contiguous = Data()
        contiguous.reserveCapacity(totalLength)
        for nal in nalUnits {
            var beLength = UInt32(nal.count).bigEndian
            Swift.withUnsafeBytes(of: &beLength) { contiguous.append(contentsOf: $0) }
            contiguous.append(nal)
        }

        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalLength,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == noErr, let blockBuffer else {
            throw AnnexBError.blockBufferCreationFailed(allocStatus)
        }

        let copyStatus = contiguous.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: totalLength
            )
        }
        guard copyStatus == noErr else {
            throw AnnexBError.blockBufferCreationFailed(copyStatus)
        }

        return (blockBuffer, totalLength)
    }

    /// Creates a `CMSampleBuffer` wrapping a length-prefixed `CMBlockBuffer`.
    static func makeSampleBuffer(
        blockBuffer: CMBlockBuffer,
        length: Int,
        formatDescription: CMVideoFormatDescription,
        ptsUs: Int64
    ) throws -> CMSampleBuffer {
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(ptsUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = length
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else {
            throw AnnexBError.sampleBufferCreationFailed(status)
        }
        return sampleBuffer
    }
}

/// Accumulates H.264 (SPS/PPS) or HEVC (VPS/SPS/PPS) parameter sets and builds
/// `CMVideoFormatDescription` instances whenever they change.
struct AnnexBParameterSetStore {
    let codec: VTVideoCodec
    private(set) var vps: [Data] = []
    private(set) var sps: [Data] = []
    private(set) var pps: [Data] = []
    private(set) var formatDescription: CMVideoFormatDescription?

    init(codec: VTVideoCodec) {
        self.codec = codec
    }

    var isComplete: Bool {
        switch codec {
        case .h264: return !sps.isEmpty && !pps.isEmpty
        case .hevc: return !vps.isEmpty && !sps.isEmpty && !pps.isEmpty
        case .vp9, .av1: return false
        }
    }

    /// Ingests parameter set NALs from `nalUnits`. Returns `(updated, anyParamSetFound)`.
    /// Rebuilds `formatDescription` if parameter sets changed or no format exists yet.
    mutating func ingest(nalUnits: [Data]) throws -> (formatChanged: Bool, sawParameterSets: Bool) {
        var newVPS: [Data] = []
        var newSPS: [Data] = []
        var newPPS: [Data] = []

        for nal in nalUnits {
            switch AnnexBParser.classify(nal: nal, codec: codec) {
            case .vps:
                if !newVPS.contains(nal) { newVPS.append(nal) }
            case .sps:
                if !newSPS.contains(nal) { newSPS.append(nal) }
            case .pps:
                if !newPPS.contains(nal) { newPPS.append(nal) }
            default:
                break
            }
        }

        let sawAny = !newVPS.isEmpty || !newSPS.isEmpty || !newPPS.isEmpty
        guard sawAny else { return (false, false) }

        var changed = false
        if !newVPS.isEmpty && newVPS != vps {
            vps = newVPS
            changed = true
        }
        if !newSPS.isEmpty && newSPS != sps {
            sps = newSPS
            changed = true
        }
        if !newPPS.isEmpty && newPPS != pps {
            pps = newPPS
            changed = true
        }

        guard isComplete else {
            return (false, true)
        }

        if changed || formatDescription == nil {
            let desc = try buildFormatDescription()
            formatDescription = desc
            return (true, true)
        }
        return (false, true)
    }

    private func buildFormatDescription() throws -> CMVideoFormatDescription {
        let allSets: [Data]
        switch codec {
        case .h264:
            guard !sps.isEmpty, !pps.isEmpty else { throw AnnexBError.incompleteParameterSets }
            allSets = sps + pps
        case .hevc:
            guard !vps.isEmpty, !sps.isEmpty, !pps.isEmpty else { throw AnnexBError.incompleteParameterSets }
            allSets = vps + sps + pps
        case .vp9, .av1:
            throw AnnexBError.incompleteParameterSets
        }

        // Copy pointers via stable heap buffers to avoid dangling UnsafePointer lifetimes.
        var buffers: [UnsafeMutablePointer<UInt8>] = []
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        buffers.reserveCapacity(allSets.count)
        pointers.reserveCapacity(allSets.count)
        sizes.reserveCapacity(allSets.count)
        defer {
            for buf in buffers { buf.deallocate() }
        }

        for set in allSets {
            guard !set.isEmpty else { throw AnnexBError.invalidParameterSets(kCMFormatDescriptionError_InvalidParameter) }
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            set.copyBytes(to: buf, count: set.count)
            buffers.append(buf)
            pointers.append(UnsafePointer(buf))
            sizes.append(set.count)
        }

        var description: CMVideoFormatDescription?
        let status: OSStatus
        switch codec {
        case .h264:
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                formatDescriptionOut: &description
            )
        case .hevc:
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: pointers.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: &description
            )
        case .vp9, .av1:
            status = kCMFormatDescriptionError_InvalidParameter
        }

        guard status == noErr, let description else {
            throw AnnexBError.invalidParameterSets(status)
        }
        return description
    }
}
