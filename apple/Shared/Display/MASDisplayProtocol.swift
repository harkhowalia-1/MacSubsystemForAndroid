// Mac Android Subsystem - Pure-Swift codec for `core/protocol/mas_display_protocol.h`.
//
// Shared by both `Subsystem` (`MASDisplayBridge`) and `AndroidAppHost`
// (`MASDisplaySession`) so neither target needs duplicate framing logic.
//
// Licensed under the GNU General Public License v3 or later.

import Foundation

enum MASDisplayConstants {
    static let virtioPortName = "com.mas.display"
    static let magic: UInt32 = 0x4D41_5344 // "MASD"
    static let version: UInt16 = 1
    static let headerSize = 24
    static let maxPayloadLength: UInt32 = 40 * 1024 * 1024
    static let maxWidth: UInt32 = 4096
    static let maxHeight: UInt32 = 2160

    static let shmMagic: UInt32 = 0x4D41_5344 // "MASD"
    static let shmVersion: UInt32 = 1
    static let shmHeaderSize = 64
    static let shmDaxHeaderOffset = 2 * 1024 * 1024 // 2 MiB mirror header for /dev/dax*
    static let shmRegionSize = 256 * 1024 * 1024 // 256 MiB
    static let shmSlotOffset = 4 * 1024 * 1024   // 4 MiB
    static let shmSlotSize = 36 * 1024 * 1024    // 36 MiB (fits 4096x2160 RGBA_8888)
    static let shmSlotCount = 7

    static let capSHM: UInt32 = 1 << 0
    static let capUHID: UInt32 = 1 << 1
    static let capClipboard: UInt32 = 1 << 2
    static let capOrientation: UInt32 = 1 << 3

    static let openFlagShowSoftKeyboard: UInt32 = 1 << 0
    static let openFlagSystemDecorations: UInt32 = 1 << 1
}

enum MASDisplayPixelFormat: UInt32, Sendable {
    case rgba8888 = 1
    case bgra8888 = 2
    case rgbx8888 = 3
}

enum MASDisplayOrientation: UInt32, Sendable {
    case unspecified = 0
    case portrait = 1
    case landscape = 2
}

enum MASDisplayMsgType: UInt16, Sendable {
    // Host -> Guest
    case ping = 0x0001
    case openWindow = 0x0002
    case closeWindow = 0x0003
    case resizeWindow = 0x0004
    case releaseFrameSlot = 0x0005
    case injectTouch = 0x0006
    case injectScroll = 0x0007
    case injectKey = 0x0008
    case injectText = 0x0009
    case setClipboard = 0x000A
    case requestCopy = 0x000B
    case uhidCreate = 0x000C
    case uhidInput = 0x000D
    case uhidDestroy = 0x000E
    case startApp = 0x000F
    case backOrScreenOn = 0x0010

    // Guest -> Host
    case pong = 0x0081
    case windowOpened = 0x0082
    case windowClosed = 0x0083
    case frameReadyShm = 0x0084
    case frameInline = 0x0085
    case clipboardChanged = 0x0086
    case orientationChanged = 0x0087
}

struct MASDisplayHeader: Sendable, Equatable {
    var magic: UInt32 = MASDisplayConstants.magic
    var version: UInt16 = MASDisplayConstants.version
    var msgType: UInt16
    var windowID: UInt32
    var flags: UInt32 = 0
    var payloadLength: UInt32
    var seq: UInt32 = 0

    var messageType: MASDisplayMsgType? { MASDisplayMsgType(rawValue: msgType) }

    init(
        msgType: MASDisplayMsgType,
        windowID: UInt32 = 0,
        flags: UInt32 = 0,
        payloadLength: UInt32 = 0,
        seq: UInt32 = 0
    ) {
        self.msgType = msgType.rawValue
        self.windowID = windowID
        self.flags = flags
        self.payloadLength = payloadLength
        self.seq = seq
    }

    init?(wireData: Data) {
        guard wireData.count >= MASDisplayConstants.headerSize else { return nil }
        let m = wireData.masLE32(0)
        let v = wireData.masLE16(4)
        guard m == MASDisplayConstants.magic, v == MASDisplayConstants.version else { return nil }
        let len = wireData.masLE32(16)
        guard len <= MASDisplayConstants.maxPayloadLength else { return nil }
        self.magic = m
        self.version = v
        self.msgType = wireData.masLE16(6)
        self.windowID = wireData.masLE32(8)
        self.flags = wireData.masLE32(12)
        self.payloadLength = len
        self.seq = wireData.masLE32(20)
    }

    func serialize() -> Data {
        var out = Data(capacity: MASDisplayConstants.headerSize)
        out.masAppendLE(magic)
        out.masAppendLE(version)
        out.masAppendLE(msgType)
        out.masAppendLE(windowID)
        out.masAppendLE(flags)
        out.masAppendLE(payloadLength)
        out.masAppendLE(seq)
        return out
    }
}

struct MASDisplayPacket: Sendable, Equatable {
    var header: MASDisplayHeader
    var payload: Data

    init(
        msgType: MASDisplayMsgType,
        windowID: UInt32 = 0,
        flags: UInt32 = 0,
        seq: UInt32 = 0,
        payload: Data = Data()
    ) {
        self.header = MASDisplayHeader(
            msgType: msgType,
            windowID: windowID,
            flags: flags,
            payloadLength: UInt32(payload.count),
            seq: seq
        )
        self.payload = payload
    }

    init(header: MASDisplayHeader, payload: Data) {
        self.header = header
        self.payload = payload
    }

    func serialize() -> Data {
        var out = Data(capacity: MASDisplayConstants.headerSize + payload.count)
        out.append(header.serialize())
        out.append(payload)
        return out
    }
}

// MARK: - Payloads

struct MASDisplayPong: Sendable, Equatable {
    var capabilities: UInt32
    var shmSlotCount: UInt32
    var maxWidth: UInt32
    var maxHeight: UInt32

    init(capabilities: UInt32, shmSlotCount: UInt32, maxWidth: UInt32, maxHeight: UInt32) {
        self.capabilities = capabilities
        self.shmSlotCount = shmSlotCount
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
    }

    init?(payload: Data) {
        guard payload.count >= 16 else { return nil }
        capabilities = payload.masLE32(0)
        shmSlotCount = payload.masLE32(4)
        maxWidth = payload.masLE32(8)
        maxHeight = payload.masLE32(12)
    }

    func serialize() -> Data {
        var out = Data(capacity: 16)
        out.masAppendLE(capabilities)
        out.masAppendLE(shmSlotCount)
        out.masAppendLE(maxWidth)
        out.masAppendLE(maxHeight)
        return out
    }
}

struct MASDisplayOpenWindow: Sendable, Equatable {
    var width: UInt32
    var height: UInt32
    var dpi: UInt32
    var maxFPS: UInt32
    var openFlags: UInt32
    var packageName: String

    init(width: UInt32, height: UInt32, dpi: UInt32, maxFPS: UInt32, openFlags: UInt32, packageName: String) {
        self.width = width
        self.height = height
        self.dpi = dpi
        self.maxFPS = maxFPS
        self.openFlags = openFlags
        self.packageName = packageName
    }

    init?(payload: Data) {
        guard payload.count >= 20 else { return nil }
        width = payload.masLE32(0)
        height = payload.masLE32(4)
        dpi = payload.masLE32(8)
        maxFPS = payload.masLE32(12)
        openFlags = payload.masLE32(16)
        if payload.count > 20 {
            let start = payload.index(payload.startIndex, offsetBy: 20)
            packageName = String(decoding: payload[start...], as: UTF8.self)
        } else {
            packageName = ""
        }
    }

    func serialize() -> Data {
        let pkgBytes = Data(packageName.utf8)
        var out = Data(capacity: 20 + pkgBytes.count)
        out.masAppendLE(width)
        out.masAppendLE(height)
        out.masAppendLE(dpi)
        out.masAppendLE(maxFPS)
        out.masAppendLE(openFlags)
        out.append(pkgBytes)
        return out
    }
}

struct MASDisplayWindowOpened: Sendable, Equatable {
    var displayID: UInt32
    var width: UInt32
    var height: UInt32
    var status: Int32

    init(displayID: UInt32, width: UInt32, height: UInt32, status: Int32) {
        self.displayID = displayID
        self.width = width
        self.height = height
        self.status = status
    }

    init?(payload: Data) {
        guard payload.count >= 16 else { return nil }
        displayID = payload.masLE32(0)
        width = payload.masLE32(4)
        height = payload.masLE32(8)
        status = Int32(bitPattern: payload.masLE32(12))
    }

    func serialize() -> Data {
        var out = Data(capacity: 16)
        out.masAppendLE(displayID)
        out.masAppendLE(width)
        out.masAppendLE(height)
        out.masAppendLE(UInt32(bitPattern: status))
        return out
    }
}

struct MASDisplayResize: Sendable, Equatable {
    var width: UInt32
    var height: UInt32
    var dpi: UInt32

    func serialize() -> Data {
        var out = Data(capacity: 12)
        out.masAppendLE(width)
        out.masAppendLE(height)
        out.masAppendLE(dpi)
        return out
    }
}

struct MASDisplayFrameShm: Sendable, Equatable {
    var slotIndex: UInt32
    var generation: UInt32
    var width: UInt32
    var height: UInt32
    var strideBytes: UInt32
    var pixelFormat: MASDisplayPixelFormat
    var ptsUs: Int64
    var dirtyX: UInt32
    var dirtyY: UInt32
    var dirtyW: UInt32
    var dirtyH: UInt32

    init(
        slotIndex: UInt32,
        generation: UInt32,
        width: UInt32,
        height: UInt32,
        strideBytes: UInt32,
        pixelFormat: MASDisplayPixelFormat,
        ptsUs: Int64,
        dirtyX: UInt32 = 0,
        dirtyY: UInt32 = 0,
        dirtyW: UInt32 = 0,
        dirtyH: UInt32 = 0
    ) {
        self.slotIndex = slotIndex
        self.generation = generation
        self.width = width
        self.height = height
        self.strideBytes = strideBytes
        self.pixelFormat = pixelFormat
        self.ptsUs = ptsUs
        self.dirtyX = dirtyX
        self.dirtyY = dirtyY
        self.dirtyW = dirtyW
        self.dirtyH = dirtyH
    }

    init?(payload: Data) {
        guard payload.count >= 48 else { return nil }
        slotIndex = payload.masLE32(0)
        generation = payload.masLE32(4)
        width = payload.masLE32(8)
        height = payload.masLE32(12)
        strideBytes = payload.masLE32(16)
        pixelFormat = MASDisplayPixelFormat(rawValue: payload.masLE32(20)) ?? .rgba8888
        ptsUs = Int64(bitPattern: payload.masLE64(24))
        dirtyX = payload.masLE32(32)
        dirtyY = payload.masLE32(36)
        dirtyW = payload.masLE32(40)
        dirtyH = payload.masLE32(44)
    }

    func serialize() -> Data {
        var out = Data(capacity: 48)
        out.masAppendLE(slotIndex)
        out.masAppendLE(generation)
        out.masAppendLE(width)
        out.masAppendLE(height)
        out.masAppendLE(strideBytes)
        out.masAppendLE(pixelFormat.rawValue)
        out.masAppendLE(UInt64(bitPattern: ptsUs))
        out.masAppendLE(dirtyX)
        out.masAppendLE(dirtyY)
        out.masAppendLE(dirtyW)
        out.masAppendLE(dirtyH)
        return out
    }
}

struct MASDisplayReleaseSlot: Sendable, Equatable {
    var slotIndex: UInt32
    var generation: UInt32

    init(slotIndex: UInt32, generation: UInt32) {
        self.slotIndex = slotIndex
        self.generation = generation
    }

    init?(payload: Data) {
        guard payload.count >= 8 else { return nil }
        slotIndex = payload.masLE32(0)
        generation = payload.masLE32(4)
    }

    func serialize() -> Data {
        var out = Data(capacity: 8)
        out.masAppendLE(slotIndex)
        out.masAppendLE(generation)
        return out
    }
}

struct MASDisplayTouch: Sendable, Equatable {
    var action: UInt8
    var pressureU16: UInt16
    var pointerID: UInt64
    var x: Int32
    var y: Int32
    var width: UInt16
    var height: UInt16
    var actionButton: UInt32
    var buttons: UInt32

    func serialize() -> Data {
        var out = Data(capacity: 36)
        out.append(action)
        out.append(0)
        out.masAppendLE(pressureU16)
        out.masAppendLE(UInt32(0))
        out.masAppendLE(pointerID)
        out.masAppendLE(UInt32(bitPattern: x))
        out.masAppendLE(UInt32(bitPattern: y))
        out.masAppendLE(width)
        out.masAppendLE(height)
        out.masAppendLE(actionButton)
        out.masAppendLE(buttons)
        return out
    }
}

struct MASDisplayScroll: Sendable, Equatable {
    var x: Int32
    var y: Int32
    var width: UInt16
    var height: UInt16
    var hScrollI16: Int16
    var vScrollI16: Int16
    var buttons: UInt32

    func serialize() -> Data {
        var out = Data(capacity: 20)
        out.masAppendLE(UInt32(bitPattern: x))
        out.masAppendLE(UInt32(bitPattern: y))
        out.masAppendLE(width)
        out.masAppendLE(height)
        out.masAppendLE(UInt16(bitPattern: hScrollI16))
        out.masAppendLE(UInt16(bitPattern: vScrollI16))
        out.masAppendLE(buttons)
        return out
    }
}

struct MASDisplayKey: Sendable, Equatable {
    var action: UInt8
    var keycode: Int32
    var repeatCount: Int32
    var metaState: Int32

    func serialize() -> Data {
        var out = Data(capacity: 16)
        out.append(action)
        out.append(contentsOf: [0, 0, 0])
        out.masAppendLE(UInt32(bitPattern: keycode))
        out.masAppendLE(UInt32(bitPattern: repeatCount))
        out.masAppendLE(UInt32(bitPattern: metaState))
        return out
    }
}

// MARK: - Little-endian Data helpers

extension Data {
    func masLE16(_ offset: Int) -> UInt16 {
        let s = index(startIndex, offsetBy: offset)
        return UInt16(self[s]) | (UInt16(self[index(after: s)]) << 8)
    }

    func masLE32(_ offset: Int) -> UInt32 {
        let s = index(startIndex, offsetBy: offset)
        return UInt32(self[s])
            | (UInt32(self[index(s, offsetBy: 1)]) << 8)
            | (UInt32(self[index(s, offsetBy: 2)]) << 16)
            | (UInt32(self[index(s, offsetBy: 3)]) << 24)
    }

    func masLE64(_ offset: Int) -> UInt64 {
        let lo = UInt64(masLE32(offset))
        let hi = UInt64(masLE32(offset + 4))
        return lo | (hi << 32)
    }

    mutating func masAppendLE(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func masAppendLE(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func masAppendLE(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
