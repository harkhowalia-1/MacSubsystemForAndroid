// Mac Android Subsystem - Swift protocol helpers around core/protocol/vt_protocol.h.
//
// Provides little-endian binary serialization/deserialization and validation for
// the shared VideoToolbox virtio-serial framing protocol.
//
// Licensed under the GNU General Public License v3 or later.

import Foundation

enum VTProtocolConstants {
    static let magic: UInt32 = VT_PACKET_MAGIC
    static let version: UInt16 = VT_PROTOCOL_VERSION
    static let headerSize: Int = Int(VT_PACKET_HEADER_SIZE)
    static let openStreamPayloadSize: Int = Int(VT_OPEN_STREAM_PAYLOAD_SIZE)
    static let openEncoderPayloadSize: Int = Int(VT_OPEN_ENCODER_PAYLOAD_SIZE)
    static let encodeConfigPayloadSize: Int = Int(VT_ENCODE_CONFIG_PAYLOAD_SIZE)
    static let openAckPayloadSize: Int = Int(VT_OPEN_ACK_PAYLOAD_SIZE)
    static let outputFrameHeaderSize: Int = Int(VT_OUTPUT_FRAME_HEADER_SIZE)
    static let capsAckPayloadSize: Int = Int(VT_CAPS_ACK_PAYLOAD_SIZE)
    static let shmDescriptorSize: Int = Int(VT_SHM_DESCRIPTOR_SIZE)
    static let releaseSlotSize: Int = Int(VT_RELEASE_SLOT_SIZE)
    static let maxPayloadLength: UInt32 = VT_MAX_PAYLOAD_LEN
    static let maxVideoWidth: UInt32 = VT_MAX_VIDEO_WIDTH
    static let maxVideoHeight: UInt32 = VT_MAX_VIDEO_HEIGHT
    static let virtioPortName: String = VT_VIRTIO_PORT_NAME

    /// Magic bytes in little-endian wire order (`0x4D415356` -> `[0x56, 0x53, 0x41, 0x4D]`).
    static let magicBytes: [UInt8] = [
        UInt8(truncatingIfNeeded: magic),
        UInt8(truncatingIfNeeded: magic >> 8),
        UInt8(truncatingIfNeeded: magic >> 16),
        UInt8(truncatingIfNeeded: magic >> 24),
    ]
}

/// Swift representation of `VTPacketHeader` (28 bytes on wire, little-endian).
struct VTHeader: Sendable, Equatable {
    var magic: UInt32
    var version: UInt16
    var msgType: UInt16
    var streamID: UInt32
    var flags: UInt32
    var ptsUs: Int64
    var payloadLength: UInt32

    init(
        msgType: VTMsgType,
        streamID: UInt32,
        flags: UInt32 = VT_FLAG_NONE.rawValue,
        ptsUs: Int64 = 0,
        payloadLength: UInt32 = 0
    ) {
        self.magic = VTProtocolConstants.magic
        self.version = VTProtocolConstants.version
        self.msgType = UInt16(msgType.rawValue)
        self.streamID = streamID
        self.flags = flags
        self.ptsUs = ptsUs
        self.payloadLength = payloadLength
    }

    init(
        magic: UInt32,
        version: UInt16,
        msgType: UInt16,
        streamID: UInt32,
        flags: UInt32,
        ptsUs: Int64,
        payloadLength: UInt32
    ) {
        self.magic = magic
        self.version = version
        self.msgType = msgType
        self.streamID = streamID
        self.flags = flags
        self.ptsUs = ptsUs
        self.payloadLength = payloadLength
    }

    init(cHeader: VTPacketHeader) {
        self.magic = cHeader.magic
        self.version = cHeader.version
        self.msgType = cHeader.msg_type
        self.streamID = cHeader.stream_id
        self.flags = cHeader.flags
        self.ptsUs = cHeader.pts_us
        self.payloadLength = cHeader.payload_len
    }

    var messageType: VTMsgType? {
        VTMsgType(rawValue: UInt32(msgType))
    }

    func validate() -> VTStatus {
        guard magic == VTProtocolConstants.magic else { return VT_STATUS_ERR_PROTOCOL }
        guard version == VTProtocolConstants.version else { return VT_STATUS_ERR_PROTOCOL }
        guard payloadLength <= VTProtocolConstants.maxPayloadLength else { return VT_STATUS_ERR_INVALID_PARAM }
        return VT_STATUS_OK
    }

    func serialize() -> Data {
        var data = Data()
        data.reserveCapacity(VTProtocolConstants.headerSize)
        data.appendLE(magic)
        data.appendLE(version)
        data.appendLE(msgType)
        data.appendLE(streamID)
        data.appendLE(flags)
        data.appendLE(ptsUs)
        data.appendLE(payloadLength)
        return data
    }

    static func deserialize(from bytes: UnsafeRawBufferPointer) -> VTHeader? {
        guard bytes.count >= VTProtocolConstants.headerSize else { return nil }
        return VTHeader(
            magic: bytes.loadLE(UInt32.self, at: 0),
            version: bytes.loadLE(UInt16.self, at: 4),
            msgType: bytes.loadLE(UInt16.self, at: 6),
            streamID: bytes.loadLE(UInt32.self, at: 8),
            flags: bytes.loadLE(UInt32.self, at: 12),
            ptsUs: bytes.loadLE(Int64.self, at: 16),
            payloadLength: bytes.loadLE(UInt32.self, at: 24)
        )
    }

    static func deserialize(from data: Data) -> VTHeader? {
        data.withUnsafeBytes { Self.deserialize(from: $0) }
    }
}

/// Swift representation of `VTOpenStreamPayload` (12 bytes on wire, little-endian).
struct VTOpenStreamRequest: Sendable, Equatable {
    var codecFourCC: UInt32
    var width: UInt32
    var height: UInt32

    func serialize() -> Data {
        var data = Data()
        data.reserveCapacity(VTProtocolConstants.openStreamPayloadSize)
        data.appendLE(codecFourCC)
        data.appendLE(width)
        data.appendLE(height)
        return data
    }

    static func deserialize(from data: Data) -> VTOpenStreamRequest? {
        guard data.count == VTProtocolConstants.openStreamPayloadSize else { return nil }
        return data.withUnsafeBytes { bytes in
            VTOpenStreamRequest(
                codecFourCC: bytes.loadLE(UInt32.self, at: 0),
                width: bytes.loadLE(UInt32.self, at: 4),
                height: bytes.loadLE(UInt32.self, at: 8)
            )
        }
    }

    var isKnownCodec: Bool {
        switch codecFourCC {
        case VT_CODEC_AVC1.rawValue,
             VT_CODEC_HVC1.rawValue,
             VT_CODEC_VP09.rawValue,
             VT_CODEC_AV01.rawValue,
             VT_CODEC_ECHO.rawValue:
            return true
        default:
            return false
        }
    }

    var isDimensionsValid: Bool {
        width <= VTProtocolConstants.maxVideoWidth && height <= VTProtocolConstants.maxVideoHeight
    }
}

/// Swift representation of `VTOpenAckPayload` (4 bytes on wire, little-endian).
struct VTOpenAckResponse: Sendable, Equatable {
    var status: Int32

    init(status: VTStatus) {
        self.status = status.rawValue
    }

    init(rawStatus: Int32) {
        self.status = rawStatus
    }

    func serialize() -> Data {
        var data = Data()
        data.reserveCapacity(VTProtocolConstants.openAckPayloadSize)
        data.appendLE(status)
        return data
    }

    static func deserialize(from data: Data) -> VTOpenAckResponse? {
        guard data.count == VTProtocolConstants.openAckPayloadSize else { return nil }
        return data.withUnsafeBytes { bytes in
            VTOpenAckResponse(rawStatus: bytes.loadLE(Int32.self, at: 0))
        }
    }
}

/// Swift representation of `VTCapsAckPayload` (16 bytes on wire, little-endian).
struct VTCapsResponse: Sendable, Equatable {
    var codecMask: UInt32
    var maxWidth: UInt32
    var maxHeight: UInt32
    var maxFPS: UInt32

    func serialize() -> Data {
        var data = Data()
        data.reserveCapacity(VTProtocolConstants.capsAckPayloadSize)
        data.appendLE(codecMask)
        data.appendLE(maxWidth)
        data.appendLE(maxHeight)
        data.appendLE(maxFPS)
        return data
    }

    static func deserialize(from data: Data) -> VTCapsResponse? {
        guard data.count == VTProtocolConstants.capsAckPayloadSize else { return nil }
        return data.withUnsafeBytes { bytes in
            VTCapsResponse(
                codecMask: bytes.loadLE(UInt32.self, at: 0),
                maxWidth: bytes.loadLE(UInt32.self, at: 4),
                maxHeight: bytes.loadLE(UInt32.self, at: 8),
                maxFPS: bytes.loadLE(UInt32.self, at: 12)
            )
        }
    }
}

/// Swift representation of `VTOutputFrameShmDescriptor` (32 bytes on wire, little-endian).
struct VTShmFrameDescriptor: Sendable, Equatable {
    var slotIndex: UInt32
    var generation: UInt32
    var byteOffset: UInt32
    var byteLength: UInt32
    var width: UInt32
    var height: UInt32
    var strideY: UInt32
    var strideUV: UInt32

    func serialize() -> Data {
        var data = Data()
        data.reserveCapacity(VTProtocolConstants.shmDescriptorSize)
        data.appendLE(slotIndex)
        data.appendLE(generation)
        data.appendLE(byteOffset)
        data.appendLE(byteLength)
        data.appendLE(width)
        data.appendLE(height)
        data.appendLE(strideY)
        data.appendLE(strideUV)
        return data
    }

    static func deserialize(from data: Data) -> VTShmFrameDescriptor? {
        guard data.count == VTProtocolConstants.shmDescriptorSize else { return nil }
        return data.withUnsafeBytes { bytes in
            VTShmFrameDescriptor(
                slotIndex: bytes.loadLE(UInt32.self, at: 0),
                generation: bytes.loadLE(UInt32.self, at: 4),
                byteOffset: bytes.loadLE(UInt32.self, at: 8),
                byteLength: bytes.loadLE(UInt32.self, at: 12),
                width: bytes.loadLE(UInt32.self, at: 16),
                height: bytes.loadLE(UInt32.self, at: 20),
                strideY: bytes.loadLE(UInt32.self, at: 24),
                strideUV: bytes.loadLE(UInt32.self, at: 28)
            )
        }
    }
}

/// Swift representation of `VTReleaseSlotPayload` (8 bytes on wire, little-endian).
struct VTReleaseSlotRequest: Sendable, Equatable {
    var slotIndex: UInt32
    var generation: UInt32

    func serialize() -> Data {
        var data = Data()
        data.reserveCapacity(VTProtocolConstants.releaseSlotSize)
        data.appendLE(slotIndex)
        data.appendLE(generation)
        return data
    }

    static func deserialize(from data: Data) -> VTReleaseSlotRequest? {
        guard data.count == VTProtocolConstants.releaseSlotSize else { return nil }
        return data.withUnsafeBytes { bytes in
            VTReleaseSlotRequest(
                slotIndex: bytes.loadLE(UInt32.self, at: 0),
                generation: bytes.loadLE(UInt32.self, at: 4)
            )
        }
    }
}

/// Swift representation of `VTOpenEncoderPayload` (28 bytes on wire, little-endian).
struct VTOpenEncoderRequest: Sendable, Equatable {
    var codecFourCC: UInt32
    var width: UInt32
    var height: UInt32
    var bitrateBps: UInt32
    var fpsNum: UInt32
    var keyframeIntervalFrames: UInt32
    var profileFlags: UInt32

    func serialize() -> Data {
        var data = Data()
        data.reserveCapacity(VTProtocolConstants.openEncoderPayloadSize)
        data.appendLE(codecFourCC)
        data.appendLE(width)
        data.appendLE(height)
        data.appendLE(bitrateBps)
        data.appendLE(fpsNum)
        data.appendLE(keyframeIntervalFrames)
        data.appendLE(profileFlags)
        return data
    }

    static func deserialize(from data: Data) -> VTOpenEncoderRequest? {
        guard data.count == VTProtocolConstants.openEncoderPayloadSize else { return nil }
        return data.withUnsafeBytes { bytes in
            VTOpenEncoderRequest(
                codecFourCC: bytes.loadLE(UInt32.self, at: 0),
                width: bytes.loadLE(UInt32.self, at: 4),
                height: bytes.loadLE(UInt32.self, at: 8),
                bitrateBps: bytes.loadLE(UInt32.self, at: 12),
                fpsNum: bytes.loadLE(UInt32.self, at: 16),
                keyframeIntervalFrames: bytes.loadLE(UInt32.self, at: 20),
                profileFlags: bytes.loadLE(UInt32.self, at: 24)
            )
        }
    }

    var isSupportedEncoderCodec: Bool {
        codecFourCC == VT_CODEC_AVC1.rawValue || codecFourCC == VT_CODEC_HVC1.rawValue
    }

    var isDimensionsValid: Bool {
        width >= 16 && height >= 16 &&
        width <= VTProtocolConstants.maxVideoWidth &&
        height <= VTProtocolConstants.maxVideoHeight
    }
}

/// Swift representation of `VTEncodeConfigPayload` (16 bytes on wire, little-endian).
struct VTEncodeConfigUpdate: Sendable, Equatable {
    var updateMask: UInt32
    var bitrateBps: UInt32
    var fpsNum: UInt32
    var keyframeIntervalFrames: UInt32

    func serialize() -> Data {
        var data = Data()
        data.reserveCapacity(VTProtocolConstants.encodeConfigPayloadSize)
        data.appendLE(updateMask)
        data.appendLE(bitrateBps)
        data.appendLE(fpsNum)
        data.appendLE(keyframeIntervalFrames)
        return data
    }

    static func deserialize(from data: Data) -> VTEncodeConfigUpdate? {
        guard data.count == VTProtocolConstants.encodeConfigPayloadSize else { return nil }
        return data.withUnsafeBytes { bytes in
            VTEncodeConfigUpdate(
                updateMask: bytes.loadLE(UInt32.self, at: 0),
                bitrateBps: bytes.loadLE(UInt32.self, at: 4),
                fpsNum: bytes.loadLE(UInt32.self, at: 8),
                keyframeIntervalFrames: bytes.loadLE(UInt32.self, at: 12)
            )
        }
    }
}

/// Complete framed packet (header + payload).
struct VTPacket: Sendable, Equatable {
    var header: VTHeader
    var payload: Data

    init(
        msgType: VTMsgType,
        streamID: UInt32,
        flags: UInt32 = VT_FLAG_NONE.rawValue,
        ptsUs: Int64 = 0,
        payload: Data = Data()
    ) {
        self.header = VTHeader(
            msgType: msgType,
            streamID: streamID,
            flags: flags,
            ptsUs: ptsUs,
            payloadLength: UInt32(payload.count)
        )
        self.payload = payload
    }

    init(header: VTHeader, payload: Data) {
        self.header = header
        self.payload = payload
    }

    func serialize() -> Data {
        var data = Data()
        data.reserveCapacity(VTProtocolConstants.headerSize + payload.count)
        var wireHeader = header
        wireHeader.payloadLength = UInt32(payload.count)
        data.append(wireHeader.serialize())
        data.append(payload)
        return data
    }
}

// MARK: - Unaligned Little-Endian Byte Helpers

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}

private extension UnsafeRawBufferPointer {
    func loadLE<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        var value: T = 0
        withUnsafeMutableBytes(of: &value) { dst in
            let src = UnsafeRawBufferPointer(rebasing: self[offset..<(offset + MemoryLayout<T>.size)])
            dst.copyMemory(from: src)
        }
        return T(littleEndian: value)
    }
}
