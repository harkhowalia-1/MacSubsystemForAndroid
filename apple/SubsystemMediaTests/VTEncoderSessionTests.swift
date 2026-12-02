// Mac Android Subsystem - XCTest suite for macOS VideoToolbox hardware video
// encoding (VTEncoderSession, VTCapabilities encoder probing, and round-trip
// H.264/HEVC encode -> VTDecoderSession decode).
//
// Licensed under the GNU General Public License v3 or later.

import Foundation
import XCTest

final class VTEncoderSessionTests: XCTestCase {

    private func makeSyntheticNV12(width: Int, height: Int, frameIndex: Int) -> Data {
        let uvHeight = (height + 1) / 2
        var data = Data(count: width * height + width * uvHeight)
        data.withUnsafeMutableBytes { raw in
            let dst = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                let rowVal = UInt8((16 + ((y + frameIndex * 7) % 200)) & 0xFF)
                memset(dst.advanced(by: y * width), Int32(rowVal), width)
            }
            let uvBase = dst.advanced(by: width * height)
            for y in 0..<uvHeight {
                let uVal = UInt8((80 + ((frameIndex * 5 + y) % 90)) & 0xFF)
                let vVal = UInt8((140 + ((frameIndex * 3 + y) % 80)) & 0xFF)
                var x = 0
                while x < width {
                    uvBase[y * width + x] = uVal
                    uvBase[y * width + x + 1] = vVal
                    x += 2
                }
            }
        }
        return data
    }

    private func makeSyntheticRGBA(width: Int, height: Int, frameIndex: Int) -> Data {
        let rowBytes = width * 4
        var data = Data(count: rowBytes * height)
        data.withUnsafeMutableBytes { raw in
            let dst = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                let r = UInt8((30 + (frameIndex * 11 + y) % 180) & 0xFF)
                let g = UInt8((60 + (frameIndex * 7 + y) % 150) & 0xFF)
                let b = UInt8((100 + (frameIndex * 5 + y) % 120) & 0xFF)
                let row = dst.advanced(by: y * rowBytes)
                var x = 0
                while x < rowBytes {
                    row[x] = r
                    row[x + 1] = g
                    row[x + 2] = b
                    row[x + 3] = 255
                    x += 4
                }
            }
        }
        return data
    }

    func testEncoderHardwareCapabilitiesProbed() {
        let mask = VTCapabilities.hostHardwareCodecMask()
        XCTAssertTrue((mask & VT_CAP_ENC_AVC1.rawValue) != 0, "Expected H.264 hardware encoder on Apple Silicon")
        XCTAssertTrue((mask & VT_CAP_ENC_HVC1.rawValue) != 0, "Expected HEVC hardware encoder on Apple Silicon")
        XCTAssertTrue(VTCapabilities.isHardwareEncodeSupported(fourCC: VT_CODEC_AVC1.rawValue))
        XCTAssertTrue(VTCapabilities.isHardwareEncodeSupported(fourCC: VT_CODEC_HVC1.rawValue))
    }

    func testH264_720pNV12_HardwareEncodeAndRoundTripDecode() throws {
        let width = 1280
        let height = 720
        let frameCount = 15
        let lock = NSLock()
        var csdPackets: [VTEncodedPacket] = []
        var framePackets: [VTEncodedPacket] = []

        let encoder = try VTEncoderSession(
            codecFourCC: VT_CODEC_AVC1.rawValue,
            width: UInt32(width),
            height: UInt32(height),
            bitrateBps: 4_000_000,
            fpsNum: 60,
            keyframeIntervalFrames: 30,
            requireHardware: true
        ) { pkt in
            lock.withLock {
                if (pkt.flags & VT_FLAG_CSD.rawValue) != 0 {
                    csdPackets.append(pkt)
                } else {
                    framePackets.append(pkt)
                }
            }
        }

        for i in 0..<frameCount {
            let nv12 = makeSyntheticNV12(width: width, height: height, frameIndex: i)
            var flags: UInt32 = VT_FLAG_NONE.rawValue
            if i == 8 { flags |= VT_FLAG_KEYFRAME.rawValue }
            if i == frameCount - 1 { flags |= VT_FLAG_EOS.rawValue }
            if i == 5 {
                encoder.updateConfig(bitrateBps: 6_000_000, fpsNum: nil, keyframeIntervalFrames: nil)
            }
            let st = nv12.withUnsafeBytes { raw in
                encoder.encodeFrame(
                    bytes: raw,
                    width: UInt32(width),
                    height: UInt32(height),
                    strideY: UInt32(width),
                    strideUV: UInt32(width),
                    pixelFormat: .nv12,
                    ptsUs: Int64(i) * 16_666,
                    flags: flags
                )
            }
            XCTAssertEqual(st, VT_STATUS_OK, "Encode frame \(i) failed")
        }
        encoder.invalidate()

        XCTAssertFalse(csdPackets.isEmpty, "Expected H.264 SPS/PPS CSD packet")
        XCTAssertEqual(framePackets.count, frameCount, "Expected 1 encoded packet per input frame")
        XCTAssertTrue((framePackets[0].flags & VT_FLAG_KEYFRAME.rawValue) != 0, "First frame must be IDR")
        XCTAssertTrue((framePackets[8].flags & VT_FLAG_KEYFRAME.rawValue) != 0, "Forced keyframe at index 8 must be IDR")

        // Round-trip decode through VTDecoderSession to prove valid Annex-B bitstream.
        var decodedCount = 0
        let decoder = try VTDecoderSession(codecFourCC: VT_CODEC_AVC1.rawValue, requireHardware: true) { frame in
            XCTAssertEqual(frame.width, width)
            XCTAssertEqual(frame.height, height)
            lock.withLock { decodedCount += 1 }
        }
        XCTAssertEqual(decoder.configure(csdData: csdPackets[0].data), VT_STATUS_OK)
        for (idx, pkt) in framePackets.enumerated() {
            let flags = idx == framePackets.count - 1 ? VT_FLAG_EOS.rawValue : VT_FLAG_NONE.rawValue
            XCTAssertEqual(decoder.decode(annexBData: pkt.data, ptsUs: pkt.ptsUs, flags: flags), VT_STATUS_OK)
        }
        decoder.invalidate()
        XCTAssertEqual(decodedCount, frameCount, "Round-trip H.264 decode should recover all \(frameCount) frames")
    }

    func testHEVC_1080pRGBA_HardwareEncodeAndRoundTripDecode() throws {
        // Simulates Android SurfaceFlinger RGBA_8888 virtual display input (scrcpy path).
        let width = 1496
        let height = 800
        let frameCount = 12
        let lock = NSLock()
        var csdPackets: [VTEncodedPacket] = []
        var framePackets: [VTEncodedPacket] = []

        let encoder = try VTEncoderSession(
            codecFourCC: VT_CODEC_HVC1.rawValue,
            width: UInt32(width),
            height: UInt32(height),
            bitrateBps: 12_000_000,
            fpsNum: 60,
            keyframeIntervalFrames: 60,
            requireHardware: true
        ) { pkt in
            lock.withLock {
                if (pkt.flags & VT_FLAG_CSD.rawValue) != 0 {
                    csdPackets.append(pkt)
                } else {
                    framePackets.append(pkt)
                }
            }
        }

        for i in 0..<frameCount {
            let rgba = makeSyntheticRGBA(width: width, height: height, frameIndex: i)
            var flags: UInt32 = VT_FLAG_PIXEL_RGBA.rawValue
            if i == frameCount - 1 { flags |= VT_FLAG_EOS.rawValue }
            let st = rgba.withUnsafeBytes { raw in
                encoder.encodeFrame(
                    bytes: raw,
                    width: UInt32(width),
                    height: UInt32(height),
                    strideY: UInt32(width * 4),
                    strideUV: 0,
                    pixelFormat: .rgba,
                    ptsUs: Int64(i) * 16_666,
                    flags: flags
                )
            }
            XCTAssertEqual(st, VT_STATUS_OK, "HEVC RGBA encode frame \(i) failed")
        }
        encoder.invalidate()

        XCTAssertFalse(csdPackets.isEmpty, "Expected HEVC VPS/SPS/PPS CSD packet")
        XCTAssertEqual(framePackets.count, frameCount, "Expected 1 encoded HEVC packet per input frame")
        XCTAssertTrue((framePackets[0].flags & VT_FLAG_KEYFRAME.rawValue) != 0, "First HEVC frame must be IDR")

        var decodedCount = 0
        let decoder = try VTDecoderSession(codecFourCC: VT_CODEC_HVC1.rawValue, requireHardware: true) { frame in
            XCTAssertEqual(frame.width, width)
            XCTAssertEqual(frame.height, height)
            lock.withLock { decodedCount += 1 }
        }
        XCTAssertEqual(decoder.configure(csdData: csdPackets[0].data), VT_STATUS_OK)
        for (idx, pkt) in framePackets.enumerated() {
            let flags = idx == framePackets.count - 1 ? VT_FLAG_EOS.rawValue : VT_FLAG_NONE.rawValue
            XCTAssertEqual(decoder.decode(annexBData: pkt.data, ptsUs: pkt.ptsUs, flags: flags), VT_STATUS_OK)
        }
        decoder.invalidate()
        XCTAssertEqual(decodedCount, frameCount, "Round-trip HEVC decode should recover all \(frameCount) frames")
    }
}
