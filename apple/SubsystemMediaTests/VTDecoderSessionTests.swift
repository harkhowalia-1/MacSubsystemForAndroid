// Mac Android Subsystem - Stage 2 XCTest suite for AnnexBParser,
// VTDecoderSession, VTCapabilities, and VideoToolboxBridge decode integration.
//
// Covers:
//   - AT-2.1 (H.264 720p High profile with B-frames -> exact frame count + valid NV12)
//   - AT-2.2 (HEVC 1080p Main profile -> exact frame count + accurate pts_us + valid NV12)
//   - AT-2.3 (Corrupted NAL data & unsupported codec FourCC -> negative status, no crash)
//   - End-to-end VideoToolboxBridge Unix-socket decode test (Stage 1 + Stage 2)
//
// Licensed under the GNU General Public License v3 or later.

import CoreMedia
import Foundation
import XCTest

final class VTDecoderSessionTests: XCTestCase {

    // MARK: - Helpers

    private func loadFixture(named name: String, ext: String) throws -> Data {
        let bundle = Bundle(for: Self.self)
        if let url = bundle.url(forResource: name, withExtension: ext) ??
            bundle.url(forResource: name, withExtension: ext, subdirectory: "Fixtures") {
            return try Data(contentsOf: url)
        }
        // Fallback for direct source tree lookup if run outside bundle resources.
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
            .appendingPathComponent("\(name).\(ext)")
        return try Data(contentsOf: sourceURL)
    }

    /// Verifies that an NV12 frame has expected dimensions, valid plane sizes,
    /// and non-trivial (non-zero, non-constant) Y and UV plane data.
    private func assertValidNV12Frame(
        _ frame: VTDecodedFrame,
        expectedWidth: Int,
        expectedHeight: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(frame.width, expectedWidth, file: file, line: line)
        XCTAssertEqual(frame.height, expectedHeight, file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.strideY, expectedWidth, file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.strideUV, expectedWidth, file: file, line: line)

        let expectedTotal = frame.yPlaneByteCount + frame.uvPlaneByteCount
        XCTAssertEqual(frame.nv12Data.count, expectedTotal, file: file, line: line)

        let yNonZero = frame.nv12Data.prefix(frame.yPlaneByteCount).contains { $0 != 0 }
        let uvSlice = frame.nv12Data.dropFirst(frame.yPlaneByteCount).prefix(frame.uvPlaneByteCount)
        let uvNonZero = uvSlice.contains { $0 != 0 }
        // Chroma neutral is 128; testsrc2 color bars must contain non-128 chroma values too.
        let uvHasColor = uvSlice.contains { $0 != 0 && $0 != 128 }

        XCTAssertTrue(yNonZero, "Y plane must contain non-zero luma samples", file: file, line: line)
        XCTAssertTrue(uvNonZero, "UV plane must contain non-zero chroma samples", file: file, line: line)
        XCTAssertTrue(uvHasColor, "UV plane must contain actual color chroma variance", file: file, line: line)
    }

    // MARK: - AnnexBParser Unit Tests

    func testAnnexBSplitNALUnitsHandles3And4ByteStartCodes() {
        let stream = Data([
            0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x1F, // 4-byte start code + SPS
            0x00, 0x00, 0x01, 0x68, 0xEE, 0x3C, 0x80,       // 3-byte start code + PPS
            0x00, 0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, // leading zero + 4-byte start code + IDR
        ])

        let nals = AnnexBParser.splitNALUnits(in: stream)
        XCTAssertEqual(nals.count, 3)
        XCTAssertEqual(nals[0], Data([0x67, 0x64, 0x00, 0x1F]))
        XCTAssertEqual(nals[1], Data([0x68, 0xEE, 0x3C, 0x80]))
        XCTAssertEqual(nals[2], Data([0x65, 0x88, 0x84]))

        XCTAssertEqual(AnnexBParser.classify(nal: nals[0], codec: .h264), .sps)
        XCTAssertEqual(AnnexBParser.classify(nal: nals[1], codec: .h264), .pps)
        XCTAssertEqual(AnnexBParser.classify(nal: nals[2], codec: .h264), .vclSlice)
    }

    func testHardwareCapabilityProbing() {
        XCTAssertTrue(VTCapabilities.isSupported(fourCC: VT_CODEC_AVC1.rawValue),
                      "Apple Silicon hosts must report hardware H.264 decode support")
        XCTAssertTrue(VTCapabilities.isSupported(fourCC: VT_CODEC_HVC1.rawValue),
                      "Apple Silicon hosts must report hardware HEVC decode support")
        XCTAssertFalse(VTCapabilities.isSupported(fourCC: 0x58585858),
                       "Unknown codec FourCC must be rejected")
    }

    // MARK: - AT-2.1: H.264 720p High Profile with B-frames

    func testAT2_1_H264_720pWithBFrames() throws {
        let rawStream = try loadFixture(named: "test_720p_h264_bframes", ext: "h264")
        let accessUnits = AnnexBParser.splitAccessUnits(in: rawStream, codec: .h264)
        XCTAssertEqual(accessUnits.count, 24, "Expected exactly 24 H.264 access units in 720p fixture")

        let lock = NSLock()
        var decodedFrames: [VTDecodedFrame] = []

        let decoder = try VTDecoderSession(
            codecFourCC: VT_CODEC_AVC1.rawValue,
            width: 1280,
            height: 720,
            requireHardware: true
        ) { frame in
            lock.withLock { decodedFrames.append(frame) }
        }
        defer { decoder.invalidate() }

        var sentPts: [Int64] = []
        for (index, au) in accessUnits.enumerated() {
            let pts = Int64(index) * 33_333
            sentPts.append(pts)
            let flags = (index == accessUnits.count - 1) ? VT_FLAG_EOS.rawValue : VT_FLAG_NONE.rawValue
            let status = decoder.decode(annexBData: au, ptsUs: pts, flags: flags)
            XCTAssertEqual(status, VT_STATUS_OK, "H.264 decode failed on AU #\(index)")
        }

        let frames = lock.withLock { decodedFrames }
        XCTAssertEqual(frames.count, 24, "AT-2.1: Expected exact 24 decoded NV12 frames (including drained B-frames)")
        XCTAssertEqual(Set(frames.map(\.ptsUs)), Set(sentPts), "Every input PTS must appear in decoded output")

        for frame in frames {
            assertValidNV12Frame(frame, expectedWidth: 1280, expectedHeight: 720)
        }
    }

    // MARK: - AT-2.2: HEVC 1080p Main Profile

    func testAT2_2_HEVC_1080pMainProfile() throws {
        let rawStream = try loadFixture(named: "test_1080p_hevc_main", ext: "h265")
        let accessUnits = AnnexBParser.splitAccessUnits(in: rawStream, codec: .hevc)
        XCTAssertEqual(accessUnits.count, 24, "Expected exactly 24 HEVC access units in 1080p fixture")

        let lock = NSLock()
        var decodedFrames: [VTDecodedFrame] = []

        let decoder = try VTDecoderSession(
            codecFourCC: VT_CODEC_HVC1.rawValue,
            width: 1920,
            height: 1080,
            requireHardware: true
        ) { frame in
            lock.withLock { decodedFrames.append(frame) }
        }
        defer { decoder.invalidate() }

        // Assign distinct, non-zero microsecond PTS values and verify exact preservation.
        var sentPts: [Int64] = []
        for (index, au) in accessUnits.enumerated() {
            let pts = Int64(1_000_000) + Int64(index) * 33_333
            sentPts.append(pts)
            let status = decoder.decode(annexBData: au, ptsUs: pts)
            XCTAssertEqual(status, VT_STATUS_OK, "HEVC decode failed on AU #\(index)")
        }
        XCTAssertEqual(decoder.drain(), VT_STATUS_OK, "HEVC drain() must succeed")

        let frames = lock.withLock { decodedFrames }
        XCTAssertEqual(frames.count, 24, "AT-2.2: Expected exact 24 decoded 1080p HEVC NV12 frames")
        XCTAssertEqual(Set(frames.map(\.ptsUs)), Set(sentPts), "AT-2.2: Output pts_us metadata must match input exactly")

        for frame in frames {
            assertValidNV12Frame(frame, expectedWidth: 1920, expectedHeight: 1080)
        }
    }

    // MARK: - AT-2.3: Graceful Error Handling

    func testAT2_3_UnsupportedCodecReturnsNegativeStatus() {
        let unsupportedFourCC: UInt32 = 0x58585858 // 'XXXX'
        XCTAssertThrowsError(
            try VTDecoderSession(codecFourCC: unsupportedFourCC, width: 1280, height: 720) { _ in }
        ) { error in
            guard let vtErr = error as? VTDecoderError else {
                XCTFail("Expected VTDecoderError, got \(error)")
                return
            }
            XCTAssertLessThan(vtErr.vtStatus.rawValue, 0)
            XCTAssertEqual(vtErr.vtStatus, VT_STATUS_ERR_UNSUPPORTED)
        }
    }

    func testAT2_3_OversizedDimensionsRejected() {
        XCTAssertThrowsError(
            try VTDecoderSession(codecFourCC: VT_CODEC_AVC1.rawValue, width: 16384, height: 8640) { _ in }
        ) { error in
            guard let vtErr = error as? VTDecoderError else {
                XCTFail("Expected VTDecoderError, got \(error)")
                return
            }
            XCTAssertLessThan(vtErr.vtStatus.rawValue, 0)
            XCTAssertEqual(vtErr.vtStatus, VT_STATUS_ERR_INVALID_PARAM)
        }
    }

    func testAT2_3_CorruptedNALDataReturnsNegativeStatusWithoutCrashing() throws {
        let rawStream = try loadFixture(named: "test_720p_h264_bframes", ext: "h264")
        let accessUnits = AnnexBParser.splitAccessUnits(in: rawStream, codec: .h264)
        let firstAU = try XCTUnwrap(accessUnits.first)

        let decoder = try VTDecoderSession(codecFourCC: VT_CODEC_AVC1.rawValue, width: 1280, height: 720) { _ in }
        defer { decoder.invalidate() }

        // 1. Random bytes with no start codes before CSD.
        let garbageNoStartCodes = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x11, 0x22, 0x33, 0x44])
        XCTAssertLessThan(decoder.decode(annexBData: garbageNoStartCodes, ptsUs: 0).rawValue, 0)

        // 2. Malformed SPS/PPS CSD.
        let malformedCSD = Data([
            0x00, 0x00, 0x00, 0x01, 0x67, 0xFF, 0xFF,
            0x00, 0x00, 0x00, 0x01, 0x68, 0xFF,
        ])
        XCTAssertLessThan(decoder.configure(csdData: malformedCSD).rawValue, 0)

        // 3. Configure valid SPS/PPS from first AU, then feed a corrupted IDR slice NAL.
        XCTAssertEqual(decoder.configure(csdData: firstAU), VT_STATUS_OK)
        let corruptedIDR = Data([0x00, 0x00, 0x00, 0x01, 0x65]) + Data(repeating: 0xFF, count: 64)
        let status = decoder.decode(annexBData: corruptedIDR, ptsUs: 1000)
        XCTAssertLessThan(status.rawValue, 0, "Corrupted slice NAL must return negative VTStatus")
    }

    // MARK: - Flush / Lifecycle

    func testFlushAndReconfigureDoesNotCrash() throws {
        let rawStream = try loadFixture(named: "test_720p_h264_bframes", ext: "h264")
        let accessUnits = AnnexBParser.splitAccessUnits(in: rawStream, codec: .h264)

        let lock = NSLock()
        var postFlushFrames: [VTDecodedFrame] = []
        var recording = false

        let decoder = try VTDecoderSession(codecFourCC: VT_CODEC_AVC1.rawValue, width: 1280, height: 720) { frame in
            lock.withLock {
                if recording { postFlushFrames.append(frame) }
            }
        }
        defer { decoder.invalidate() }

        // Feed first 6 frames, then flush mid-GOP (simulating seek).
        for i in 0..<6 {
            XCTAssertEqual(decoder.decode(annexBData: accessUnits[i], ptsUs: Int64(i) * 33_333), VT_STATUS_OK)
        }
        decoder.flush()

        // Seek back to IDR at index 0 and decode full stream cleanly.
        lock.withLock { recording = true }
        for (i, au) in accessUnits.enumerated() {
            let flags = (i == accessUnits.count - 1) ? VT_FLAG_EOS.rawValue : VT_FLAG_NONE.rawValue
            XCTAssertEqual(decoder.decode(annexBData: au, ptsUs: Int64(5_000_000 + i * 33_333), flags: flags), VT_STATUS_OK)
        }
        let frames = lock.withLock { postFlushFrames }
        XCTAssertEqual(frames.count, 24)
        XCTAssertTrue(frames.allSatisfy { $0.ptsUs >= 5_000_000 })
    }

    // MARK: - End-to-End VideoToolboxBridge Integration (Socket -> VTDecoderSession -> NV12 Packet)

    func testBridgeEndToEndH264DecodeAndUnsupportedRejection() throws {
        let sockPath = "/tmp/mas_stage2_bridge_\(getpid())_\(UInt32.random(in: 1...99999)).sock"
        let bridge = VideoToolboxBridge(socketURL: URL(fileURLWithPath: sockPath), echoMode: false)
        try bridge.start()
        defer { bridge.stop() }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(sockPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            bytes.withUnsafeBytes { raw.copyMemory(from: $0) }
        }
        let connRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(connRes, 0)

        // 1. AT-2.3 over wire: unsupported codec returns negative MSG_OPEN_ACK.
        let badOpen = VTOpenStreamRequest(codecFourCC: 0x58585858, width: 1280, height: 720)
        sendAll(fd, VTPacket(msgType: VT_MSG_OPEN_STREAM, streamID: 1, payload: badOpen.serialize()).serialize())
        let badAckPkt = recvPacket(fd)
        XCTAssertEqual(badAckPkt.header.msgType, UInt16(VT_MSG_OPEN_ACK.rawValue))
        let badAck = VTOpenAckResponse.deserialize(from: badAckPkt.payload)
        XCTAssertEqual(badAck?.status, VT_STATUS_ERR_UNSUPPORTED.rawValue)

        // 2. Open valid H.264 stream and decode 24-frame 720p fixture over the wire.
        let openReq = VTOpenStreamRequest(codecFourCC: VT_CODEC_AVC1.rawValue, width: 1280, height: 720)
        sendAll(fd, VTPacket(msgType: VT_MSG_OPEN_STREAM, streamID: 2, payload: openReq.serialize()).serialize())
        let ackPkt = recvPacket(fd)
        XCTAssertEqual(ackPkt.header.msgType, UInt16(VT_MSG_OPEN_ACK.rawValue))
        XCTAssertEqual(VTOpenAckResponse.deserialize(from: ackPkt.payload)?.status, VT_STATUS_OK.rawValue)

        let rawStream = try loadFixture(named: "test_720p_h264_bframes", ext: "h264")
        let accessUnits = AnnexBParser.splitAccessUnits(in: rawStream, codec: .h264)
        XCTAssertEqual(accessUnits.count, 24)

        // Send frames on a background queue while reading decoded NV12 packets concurrently
        // (avoids Unix socket buffer backpressure deadlock when 24 x 1.38 MB NV12 frames return).
        let sendGroup = DispatchGroup()
        sendGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            for (i, au) in accessUnits.enumerated() {
                let flags = (i == accessUnits.count - 1) ? VT_FLAG_EOS.rawValue : VT_FLAG_NONE.rawValue
                let pkt = VTPacket(
                    msgType: VT_MSG_INPUT_FRAME,
                    streamID: 2,
                    flags: flags,
                    ptsUs: Int64(i) * 33_333,
                    payload: au
                )
                self.sendAll(fd, pkt.serialize())
            }
            sendGroup.leave()
        }

        var receivedCount = 0
        for _ in 0..<24 {
            let outPkt = recvPacket(fd)
            XCTAssertEqual(outPkt.header.msgType, UInt16(VT_MSG_OUTPUT_FRAME.rawValue))
            XCTAssertEqual(outPkt.header.streamID, 2)
            XCTAssertGreaterThan(outPkt.payload.count, VTProtocolConstants.outputFrameHeaderSize)
            outPkt.payload.withUnsafeBytes { raw in
                let width = raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian
                let height = raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
                let strideY = raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian
                let strideUV = raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian
                XCTAssertEqual(width, 1280)
                XCTAssertEqual(height, 720)
                XCTAssertGreaterThanOrEqual(strideY, 1280)
                XCTAssertGreaterThanOrEqual(strideUV, 1280)
            }
            receivedCount += 1
        }
        sendGroup.wait()
        XCTAssertEqual(receivedCount, 24)

        sendAll(fd, VTPacket(msgType: VT_MSG_CLOSE_STREAM, streamID: 2).serialize())
    }

    // MARK: - Stage 4: VP9 & AV1 Hardware Decode, Capability Gating (AT-4.1), Performance Modes

    func testStage4_VP9_720pHardwareDecode() throws {
        guard VTCapabilities.isHardwareDecodeSupported(fourCC: VT_CODEC_VP09.rawValue) else {
            throw XCTSkip("Host Mac does not support hardware VP9 decode")
        }

        let ivfData = try loadFixture(named: "test_720p_vp9", ext: "ivf")
        let ivf = try XCTUnwrap(IVFParser.parse(ivfData), "Failed to parse VP9 IVF fixture")
        XCTAssertEqual(ivf.width, 1280)
        XCTAssertEqual(ivf.height, 720)
        XCTAssertEqual(ivf.frames.count, 16)

        let lock = NSLock()
        var decodedFrames: [VTDecodedFrame] = []

        let decoder = try VTDecoderSession(
            codecFourCC: VT_CODEC_VP09.rawValue,
            width: UInt32(ivf.width),
            height: UInt32(ivf.height),
            requireHardware: true
        ) { frame in
            lock.withLock { decodedFrames.append(frame) }
        }
        defer { decoder.invalidate() }

        var sentPts: [Int64] = []
        for (i, ivfFrame) in ivf.frames.enumerated() {
            let pts = Int64(i) * 33_333
            sentPts.append(pts)
            let flags = (i == ivf.frames.count - 1) ? VT_FLAG_EOS.rawValue : VT_FLAG_NONE.rawValue
            let status = decoder.decode(annexBData: ivfFrame.data, ptsUs: pts, flags: flags)
            XCTAssertEqual(status, VT_STATUS_OK, "VP9 decode failed on frame #\(i)")
        }

        let frames = lock.withLock { decodedFrames }
        XCTAssertEqual(frames.count, 16, "Expected all 16 VP9 frames decoded")
        XCTAssertEqual(Set(frames.map(\.ptsUs)), Set(sentPts))
        for frame in frames {
            assertValidNV12Frame(frame, expectedWidth: 1280, expectedHeight: 720)
        }
    }

    func testStage4_AV1_720pHardwareDecode() throws {
        guard VTCapabilities.isHardwareDecodeSupported(fourCC: VT_CODEC_AV01.rawValue) else {
            throw XCTSkip("Host Mac (e.g. M1/M2) does not support hardware AV1 decode")
        }

        let ivfData = try loadFixture(named: "test_720p_av1", ext: "ivf")
        let ivf = try XCTUnwrap(IVFParser.parse(ivfData), "Failed to parse AV1 IVF fixture")
        XCTAssertEqual(ivf.width, 1280)
        XCTAssertEqual(ivf.height, 720)
        XCTAssertEqual(ivf.frames.count, 16)

        let lock = NSLock()
        var decodedFrames: [VTDecodedFrame] = []

        let decoder = try VTDecoderSession(
            codecFourCC: VT_CODEC_AV01.rawValue,
            width: UInt32(ivf.width),
            height: UInt32(ivf.height),
            requireHardware: true
        ) { frame in
            lock.withLock { decodedFrames.append(frame) }
        }
        defer { decoder.invalidate() }

        var sentPts: [Int64] = []
        for (i, ivfFrame) in ivf.frames.enumerated() {
            let pts = Int64(2_000_000) + Int64(i) * 33_333
            sentPts.append(pts)
            let flags = (i == ivf.frames.count - 1) ? VT_FLAG_EOS.rawValue : VT_FLAG_NONE.rawValue
            let status = decoder.decode(annexBData: ivfFrame.data, ptsUs: pts, flags: flags)
            XCTAssertEqual(status, VT_STATUS_OK, "AV1 decode failed on frame #\(i)")
        }

        let frames = lock.withLock { decodedFrames }
        XCTAssertEqual(frames.count, 16, "Expected all 16 AV1 frames decoded on M3+ host")
        XCTAssertEqual(Set(frames.map(\.ptsUs)), Set(sentPts))
        for frame in frames {
            assertValidNV12Frame(frame, expectedWidth: 1280, expectedHeight: 720)
        }
    }

    func testAT4_1_HostCapabilityGatingAndPerformanceModes() throws {
        // Simulate an M1/M2 host: AVC1 + HVC1 + VP09 supported, AV01 NOT supported.
        let m1m2Mask = VT_CAP_AVC1.rawValue | VT_CAP_HVC1.rawValue | VT_CAP_VP09.rawValue
        let sockPath = "/tmp/mas_stage4_caps_\(getpid())_\(UInt32.random(in: 1...99999)).sock"
        let bridge = VideoToolboxBridge(
            socketURL: URL(fileURLWithPath: sockPath),
            echoMode: false,
            capabilityMaskOverride: m1m2Mask
        )
        bridge.applyPerformanceLevel(.saver)
        try bridge.start()
        defer { bridge.stop() }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(sockPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            bytes.withUnsafeBytes { raw.copyMemory(from: $0) }
        }
        let connRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(connRes, 0)

        // 1. Query capabilities in Power Saver mode -> AV1 hidden (bit 0) & maxFPS == 30.
        sendAll(fd, VTPacket(msgType: VT_MSG_QUERY_CAPS, streamID: 0).serialize())
        let capsPkt1 = recvPacket(fd)
        XCTAssertEqual(capsPkt1.header.msgType, UInt16(VT_MSG_CAPS_ACK.rawValue))
        let caps1 = try XCTUnwrap(VTCapsResponse.deserialize(from: capsPkt1.payload))
        XCTAssertEqual(caps1.codecMask, m1m2Mask)
        XCTAssertEqual(caps1.codecMask & VT_CAP_AV01.rawValue, 0, "AV1 bit must be 0 on simulated M1/M2 host")
        XCTAssertEqual(caps1.maxFPS, 30, "Saver mode must report 30 fps target")

        // 2. Switch to Performance mode live -> maxFPS updates to 120.
        bridge.applyPerformanceLevel(.performance)
        sendAll(fd, VTPacket(msgType: VT_MSG_QUERY_CAPS, streamID: 0).serialize())
        let capsPkt2 = recvPacket(fd)
        let caps2 = try XCTUnwrap(VTCapsResponse.deserialize(from: capsPkt2.payload))
        XCTAssertEqual(caps2.maxFPS, 120, "Performance mode must report 120 fps target")

        // 3. Opening an AV1 stream on simulated M1/M2 host must be rejected with VT_STATUS_ERR_UNSUPPORTED.
        let av1Open = VTOpenStreamRequest(codecFourCC: VT_CODEC_AV01.rawValue, width: 1280, height: 720)
        sendAll(fd, VTPacket(msgType: VT_MSG_OPEN_STREAM, streamID: 10, payload: av1Open.serialize()).serialize())
        let av1Ack = recvPacket(fd)
        XCTAssertEqual(av1Ack.header.msgType, UInt16(VT_MSG_OPEN_ACK.rawValue))
        XCTAssertEqual(VTOpenAckResponse.deserialize(from: av1Ack.payload)?.status, VT_STATUS_ERR_UNSUPPORTED.rawValue)
    }

    // MARK: - Stage 5: AT-5.1 Zero-Copy Shared Memory Dual 4K30 Benchmark

    func testAT5_1_ZeroCopySharedMemoryDual4K30Streams() throws {
        let shmPath = "/tmp/mas_stage5_shm_\(getpid())_\(UInt32.random(in: 1...99999)).bin"
        let sockPath = "/tmp/mas_stage5_vt_\(getpid())_\(UInt32.random(in: 1...99999)).sock"
        let shmPool = try VTSharedMemoryPool(fileURL: URL(fileURLWithPath: shmPath))
        defer { shmPool.close(unlinkFile: true) }

        let bridge = VideoToolboxBridge(
            socketURL: URL(fileURLWithPath: sockPath),
            echoMode: false,
            sharedMemoryPool: shmPool
        )
        bridge.applyPerformanceLevel(.performance)
        try bridge.start()
        defer { bridge.stop() }

        // Map the shared-memory file read-only on the simulated guest side (identical to ivshmem BAR2).
        let shmFD = Darwin.open(shmPath, O_RDONLY)
        XCTAssertGreaterThanOrEqual(shmFD, 0)
        let mappedPtr = mmap(nil, VTSharedMemoryPool.defaultRegionSize, PROT_READ, MAP_SHARED, shmFD, 0)
        Darwin.close(shmFD)
        XCTAssertNotEqual(mappedPtr, MAP_FAILED)
        let guestShmBase = try XCTUnwrap(mappedPtr)
        defer { munmap(guestShmBase, VTSharedMemoryPool.defaultRegionSize) }

        // Validate VTShmRegionHeader at offset 0.
        let shmHeader = guestShmBase.load(as: VTShmRegionHeader.self)
        XCTAssertEqual(shmHeader.magic, VT_SHM_MAGIC)
        XCTAssertEqual(shmHeader.slot_count, VT_SHM_DEFAULT_SLOTS)

        // Connect guest socket.
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(sockPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            pathBytes.withUnsafeBytes { raw.copyMemory(from: $0) }
        }
        let connRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(connRes, 0)

        // Verify VT_CAP_SHM_RING is advertised in VT_MSG_CAPS_ACK.
        sendAll(fd, VTPacket(msgType: VT_MSG_QUERY_CAPS, streamID: 0).serialize())
        let capsPkt = recvPacket(fd)
        let caps = try XCTUnwrap(VTCapsResponse.deserialize(from: capsPkt.payload))
        XCTAssertNotEqual(caps.codecMask & VT_CAP_SHM_RING.rawValue, 0, "VT_CAP_SHM_RING must be advertised")

        // Open TWO simultaneous 4K30 HEVC streams with VT_FLAG_SHM_READY negotiated.
        let open4k = VTOpenStreamRequest(codecFourCC: VT_CODEC_HVC1.rawValue, width: 3840, height: 2160)
        for sid: UInt32 in [101, 102] {
            sendAll(fd, VTPacket(msgType: VT_MSG_OPEN_STREAM, streamID: sid, flags: VT_FLAG_SHM_READY.rawValue, payload: open4k.serialize()).serialize())
            let ackPkt = recvPacket(fd)
            XCTAssertEqual(VTOpenAckResponse.deserialize(from: ackPkt.payload)?.status, VT_STATUS_OK.rawValue)
        }

        let raw4k = try loadFixture(named: "test_4k30_hevc", ext: "h265")
        let accessUnits = AnnexBParser.splitAccessUnits(in: raw4k, codec: .hevc)
        XCTAssertEqual(accessUnits.count, 30, "Expected 30 4K HEVC access units")

        let writeLock = NSLock()
        let sendPacketSafe: (Data) -> Void = { data in
            writeLock.withLock { self.sendAll(fd, data) }
        }

        // Send interleaved dual 4K30 frames from a background queue while receiving 32-byte SHM descriptors.
        let totalExpectedFrames = accessUnits.count * 2
        let sendGroup = DispatchGroup()
        sendGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            for (i, au) in accessUnits.enumerated() {
                let flags = (i == accessUnits.count - 1) ? VT_FLAG_EOS.rawValue : VT_FLAG_NONE.rawValue
                let pts = Int64(i) * 33_333
                for sid: UInt32 in [101, 102] {
                    let pkt = VTPacket(msgType: VT_MSG_INPUT_FRAME, streamID: sid, flags: flags, ptsUs: pts, payload: au)
                    sendPacketSafe(pkt.serialize())
                }
            }
            sendGroup.leave()
        }

        var receivedPerStream: [UInt32: Int] = [101: 0, 102: 0]
        var transferSamplesMs: [Double] = []
        transferSamplesMs.reserveCapacity(totalExpectedFrames)
        let benchStartNs = DispatchTime.now().uptimeNanoseconds

        for _ in 0..<totalExpectedFrames {
            let outPkt = recvPacket(fd)

            XCTAssertEqual(outPkt.header.msgType, UInt16(VT_MSG_OUTPUT_FRAME_SHM.rawValue),
                           "Expected zero-copy VT_MSG_OUTPUT_FRAME_SHM descriptor")
            XCTAssertEqual(outPkt.payload.count, VTProtocolConstants.shmDescriptorSize,
                           "Shared-memory descriptor payload must be exactly 32 bytes")

            let desc = try XCTUnwrap(VTShmFrameDescriptor.deserialize(from: outPkt.payload))
            XCTAssertEqual(desc.width, 3840)
            XCTAssertEqual(desc.height, 2160)
            XCTAssertGreaterThanOrEqual(desc.strideY, 3840)
            XCTAssertGreaterThanOrEqual(desc.strideUV, 3840)

            // Verify real non-zero Y & UV pixels directly in the mapped shared-memory slot.
            let slotPtr = guestShmBase.advanced(by: Int(desc.byteOffset)).assumingMemoryBound(to: UInt8.self)
            var yNonZero = false
            for idx in stride(from: 0, to: min(Int(desc.strideY) * 16, Int(desc.byteLength)), by: 64) {
                if slotPtr[idx] != 0 { yNonZero = true; break }
            }
            XCTAssertTrue(yNonZero, "4K shared-memory Y plane must contain decoded luma")

            // Exact host-to-guest transfer latency: from host slot acquire + CVPixelBuffer write
            // through 32-byte descriptor socket delivery + guest SHM read.
            let arrivedNs = DispatchTime.now().uptimeNanoseconds
            let hostWriteStartNs = shmPool.acquiredTimestampNs(forSlot: desc.slotIndex)
            if hostWriteStartNs > 0 && arrivedNs >= hostWriteStartNs {
                transferSamplesMs.append(Double(arrivedNs - hostWriteStartNs) / 1_000_000.0)
            }

            receivedPerStream[outPkt.header.streamID, default: 0] += 1

            // Release slot back to host ring buffer.
            let release = VTReleaseSlotRequest(slotIndex: desc.slotIndex, generation: desc.generation)
            sendPacketSafe(VTPacket(msgType: VT_MSG_RELEASE_SLOT, streamID: outPkt.header.streamID, payload: release.serialize()).serialize())
        }
        sendGroup.wait()
        let benchElapsedSec = Double(DispatchTime.now().uptimeNanoseconds - benchStartNs) / 1_000_000_000.0
        let aggregateFPS = Double(totalExpectedFrames) / max(benchElapsedSec, 0.0001)

        for sid: UInt32 in [101, 102] {
            sendPacketSafe(VTPacket(msgType: VT_MSG_CLOSE_STREAM, streamID: sid).serialize())
        }

        XCTAssertEqual(receivedPerStream[101], 30)
        XCTAssertEqual(receivedPerStream[102], 30)

        let stats = shmPool.stats
        let sortedTransfers = transferSamplesMs.sorted()
        let medianTransferMs = sortedTransfers.isEmpty ? 0.0 : sortedTransfers[sortedTransfers.count / 2]
        let avgTransferMs = transferSamplesMs.isEmpty ? 0.0 : transferSamplesMs.reduce(0, +) / Double(transferSamplesMs.count)
        print(String(format: "AT-5.1 Dual 4K30 SHM: %d frames (%.1f fps aggregate), peakSlots=%d/%d, exhaustions=%llu, medianTransfer=%.3f ms, avgTransfer=%.3f ms",
                     totalExpectedFrames, aggregateFPS, stats.peakSlots, shmPool.slotCount, stats.exhaustionCount, medianTransferMs, avgTransferMs))

        XCTAssertEqual(stats.exhaustionCount, 0, "AT-5.1: Dual 4K30 must have zero shared-memory buffer exhaustion")
        XCTAssertGreaterThanOrEqual(aggregateFPS, 60.0, "AT-5.1: Dual 4K30 must sustain >= 60 fps aggregate")
        XCTAssertLessThan(medianTransferMs, 2.0, "AT-5.1: Median per-frame host-to-guest transfer latency must be < 2 ms")
        XCTAssertLessThan(avgTransferMs, 5.0, "AT-5.1: Mean per-frame host-to-guest transfer latency must stay < 5 ms under load")
    }

    // MARK: - Socket Test Helpers

    private func sendAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                XCTAssertGreaterThan(n, 0, "send() failed with errno \(errno)")
                if n <= 0 { return }
                sent += n
            }
        }
    }

    private func recvExact(_ fd: Int32, count: Int) -> Data {
        var out = Data(count: count)
        out.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var got = 0
            while got < count {
                let n = Darwin.recv(fd, base.advanced(by: got), count - got, 0)
                XCTAssertGreaterThan(n, 0, "recv() failed/EOF after \(got)/\(count) bytes")
                if n <= 0 { return }
                got += n
            }
        }
        return out
    }

    private func recvPacket(_ fd: Int32) -> VTPacket {
        let hdrData = recvExact(fd, count: VTProtocolConstants.headerSize)
        let hdr = VTHeader.deserialize(from: hdrData)!
        XCTAssertEqual(hdr.magic, VTProtocolConstants.magic)
        let payload = hdr.payloadLength > 0 ? recvExact(fd, count: Int(hdr.payloadLength)) : Data()
        return VTPacket(header: hdr, payload: payload)
    }
}
