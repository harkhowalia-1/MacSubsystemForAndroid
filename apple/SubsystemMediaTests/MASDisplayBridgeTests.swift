// Mac Android Subsystem - XCTest suite for the raw-SHM display & window control
// stack (`MASDisplayProtocol`, `MASDisplayShmPool`, `MASDisplayBridge`, and
// `MASDisplaySession`).
//
// Licensed under the GNU General Public License v3 or later.

import Darwin
import Foundation
import XCTest

final class MASDisplayBridgeTests: XCTestCase {

    func testProtocolWireSizesMatchCHeader() {
        XCTAssertEqual(MemoryLayout<MASDisplayShmHeader>.size, MASDisplayConstants.shmHeaderSize)
        XCTAssertEqual(MemoryLayout<MASDisplayPacketHeader>.size, MASDisplayConstants.headerSize)
        XCTAssertEqual(MemoryLayout<MASDisplayPongPayload>.size, 16)
        XCTAssertEqual(MemoryLayout<MASDisplayOpenWindowPayload>.size, 20)
        XCTAssertEqual(MemoryLayout<MASDisplayWindowOpenedPayload>.size, 16)
        XCTAssertEqual(MemoryLayout<MASDisplayResizePayload>.size, 12)
        XCTAssertEqual(MemoryLayout<MASDisplayFrameShmPayload>.size, 48)
        XCTAssertEqual(MemoryLayout<MASDisplayReleaseSlotPayload>.size, 8)
        XCTAssertEqual(MemoryLayout<MASDisplayTouchPayload>.size, 36)
        XCTAssertEqual(MemoryLayout<MASDisplayScrollPayload>.size, 20)
        XCTAssertEqual(MemoryLayout<MASDisplayKeyPayload>.size, 16)

        let hdr = MASDisplayHeader(msgType: .frameReadyShm, windowID: 42, flags: 3, payloadLength: 48, seq: 99)
        let decoded = MASDisplayHeader(wireData: hdr.serialize())
        XCTAssertEqual(decoded, hdr)

        let frame = MASDisplayFrameShm(
            slotIndex: 5, generation: 12, width: 1386, height: 1496,
            strideBytes: 5632, pixelFormat: .rgba8888, ptsUs: 123_456_789,
            dirtyX: 0, dirtyY: 0, dirtyW: 1386, dirtyH: 1496
        )
        XCTAssertEqual(MASDisplayFrameShm(payload: frame.serialize()), frame)
    }

    func testShmPoolWriteAndReadOnlyMapping() throws {
        let shmURL = URL(fileURLWithPath: "/tmp/mas_disp_shm_test_\(getpid())_\(Int.random(in: 1000...9999)).bin")
        defer { unlink(shmURL.path) }

        // Use a compact 16 MiB test pool (4 slots x 3 MiB + 4 MiB header) for fast unit testing.
        let writer = try MASDisplayShmPool(
            url: shmURL,
            regionSize: 16 * 1024 * 1024,
            slotOffset: 4 * 1024 * 1024,
            slotSize: 3 * 1024 * 1024,
            slotCount: 4
        )
        defer { writer.close(unlinkFile: true) }

        let reader = try MASDisplayShmPool(readOnlyURL: shmURL)
        defer { reader.close(unlinkFile: false) }

        XCTAssertEqual(reader.slotCount, 4)
        XCTAssertEqual(reader.slotSize, 3 * 1024 * 1024)
        XCTAssertNotNil(reader.mappedBasePointer)

        // Write unique RGBA pattern into each slot via writer's base pointer and verify via reader.
        for slot in 0..<4 {
            let offset = try XCTUnwrap(writer.byteOffset(forSlot: slot))
            let base = try XCTUnwrap(writer.mappedBasePointer)
            let sampleSize = 4096
            var pattern = Data(count: sampleSize)
            pattern.withUnsafeMutableBytes { raw in
                let p = raw.bindMemory(to: UInt8.self).baseAddress!
                for i in 0..<sampleSize { p[i] = UInt8((i + slot * 37) & 0xFF) }
            }
            pattern.withUnsafeBytes { raw in
                memcpy(base.advanced(by: offset), raw.baseAddress!, sampleSize)
            }

            let matched: Bool = reader.withSlotBytes(index: slot, byteCount: sampleSize) { raw in
                Data(bytes: raw.baseAddress!, count: raw.count) == pattern
            } ?? false
            XCTAssertTrue(matched, "Slot \(slot) read-only mmap mismatch")
        }
    }

    func testEndToEndBridgeWindowMultiplexingFramesAndControl() throws {
        let tag = "\(getpid())_\(Int.random(in: 1000...9999))"
        let guestSock = URL(fileURLWithPath: "/tmp/mas_disp_g_\(tag).sock")
        let hostSock = URL(fileURLWithPath: "/tmp/mas_disp_h_\(tag).sock")
        let shmURL = URL(fileURLWithPath: "/tmp/mas_disp_s_\(tag).bin")
        defer {
            unlink(guestSock.path)
            unlink(hostSock.path)
            unlink(shmURL.path)
        }

        let shmPool = try MASDisplayShmPool(
            url: shmURL,
            regionSize: 16 * 1024 * 1024,
            slotOffset: 4 * 1024 * 1024,
            slotSize: 3 * 1024 * 1024,
            slotCount: 4
        )
        defer { shmPool.close(unlinkFile: true) }

        let bridge = MASDisplayBridge()
        bridge.sharedMemoryPool = shmPool
        try bridge.start(guestSocketURL: guestSock, hostSocketURL: hostSock)
        defer { bridge.stop() }

        // Connect simulated Android guest daemon to guestSock.
        let guestFD = try connectUnix(path: guestSock.path)
        defer { Darwin.close(guestFD) }

        let lock = NSLock()
        var receivedOpenCount = 0
        var receivedTouchCount = 0
        var receivedReleaseCount = 0
        var receivedCloseCount = 0
        let allFramesReleased = expectation(description: "All 12 SHM frames released back to guest")
        let closeNotified = expectation(description: "CLOSE_WINDOW sent to guest on host disconnect")
        let clipboardReceived = expectation(description: "Clipboard broadcast reached MASDisplaySession")
        let orientationReceived = expectation(description: "Orientation change reached MASDisplaySession")

        let slotSem = DispatchSemaphore(value: 4)
        // Background simulated guest loop.
        DispatchQueue.global(qos: .userInitiated).async {
            while let pkt = Self.readPacket(fd: guestFD) {
                guard let msg = pkt.header.messageType else { continue }
                switch msg {
                case .ping:
                    let pong = MASDisplayPong(
                        capabilities: MASDisplayConstants.capSHM | MASDisplayConstants.capUHID | MASDisplayConstants.capClipboard | MASDisplayConstants.capOrientation,
                        shmSlotCount: 4,
                        maxWidth: 4096,
                        maxHeight: 2160
                    )
                    _ = Self.writeAll(fd: guestFD, data: MASDisplayPacket(msgType: .pong, windowID: pkt.header.windowID, seq: pkt.header.seq, payload: pong.serialize()).serialize())

                case .openWindow:
                    lock.withLock { receivedOpenCount += 1 }
                    let req = MASDisplayOpenWindow(payload: pkt.payload)!
                    let opened = MASDisplayWindowOpened(displayID: 10 + pkt.header.windowID, width: req.width, height: req.height, status: 0)
                    _ = Self.writeAll(fd: guestFD, data: MASDisplayPacket(msgType: .windowOpened, windowID: pkt.header.windowID, seq: pkt.header.seq, payload: opened.serialize()).serialize())

                    // Stream 12 RGBA frames on a separate producer queue respecting 4-slot flow control.
                    let wid = pkt.header.windowID
                    DispatchQueue.global(qos: .userInitiated).async {
                        let w = 256
                        let h = 128
                        let stride = 1024
                        for frameIdx in 0..<12 {
                            slotSem.wait()
                            let slot = UInt32(frameIdx % 4)
                            if let off = shmPool.byteOffset(forSlot: Int(slot)), let base = shmPool.mappedBasePointer {
                                memset(base.advanced(by: off), Int32((frameIdx + 1) * 17 & 0xFF), stride * h)
                            }
                            let desc = MASDisplayFrameShm(
                                slotIndex: slot,
                                generation: UInt32(frameIdx + 1),
                                width: UInt32(w),
                                height: UInt32(h),
                                strideBytes: UInt32(stride),
                                pixelFormat: .rgba8888,
                                ptsUs: Int64(frameIdx) * 16_666
                            )
                            _ = Self.writeAll(fd: guestFD, data: MASDisplayPacket(msgType: .frameReadyShm, windowID: wid, payload: desc.serialize()).serialize())
                        }
                        // Also push clipboard & landscape orientation events.
                        _ = Self.writeAll(fd: guestFD, data: MASDisplayPacket(msgType: .clipboardChanged, windowID: 0, payload: Data("hello from android".utf8)).serialize())
                        var orient = Data(capacity: 4)
                        orient.masAppendLE(MASDisplayOrientation.landscape.rawValue)
                        _ = Self.writeAll(fd: guestFD, data: MASDisplayPacket(msgType: .orientationChanged, windowID: wid, payload: orient).serialize())
                    }

                case .injectTouch:
                    lock.withLock { receivedTouchCount += 1 }

                case .releaseFrameSlot:
                    slotSem.signal()
                    let count: Int = lock.withLock {
                        receivedReleaseCount += 1
                        return receivedReleaseCount
                    }
                    if count == 12 { allFramesReleased.fulfill() }

                case .closeWindow:
                    let count: Int = lock.withLock {
                        receivedCloseCount += 1
                        return receivedCloseCount
                    }
                    if count == 1 { closeNotified.fulfill() }

                default:
                    break
                }
            }
        }

        // Wait briefly for guest PING/PONG handshake to complete.
        Thread.sleep(forTimeInterval: 0.1)

        // Connect a real MASDisplaySession client (as AndroidAppHost does).
        let session = MASDisplaySession(
            configuration: .init(package: "com.android.settings", width: 800, height: 600, dpi: 320),
            socketURL: hostSock,
            shmURL: shmURL
        )

        var framesReceived = 0
        var pixelChecksPassed = 0
        session.onShmFrame = { [weak session] frame, pool in
            let byteCount = Int(frame.strideBytes * frame.height)
            let expectedByte = UInt8((Int(frame.generation) * 17) & 0xFF)
            let ok = pool.withSlotBytes(index: Int(frame.slotIndex), byteCount: byteCount) { raw in
                raw[0] == expectedByte
            } ?? false
            lock.withLock {
                framesReceived += 1
                if ok { pixelChecksPassed += 1 }
            }
            session?.releaseFrameSlot(index: frame.slotIndex, generation: frame.generation)
        }
        session.onClipboard = { text in
            if text == "hello from android" { clipboardReceived.fulfill() }
        }
        session.onOrientation = { landscape in
            if landscape == true { orientationReceived.fulfill() }
        }

        try session.start()
        session.injectTouch(.down, x: 100, y: 120, buttons: 1)
        session.injectTouch(.up, x: 100, y: 120, buttons: 0)

        wait(for: [allFramesReleased, clipboardReceived, orientationReceived], timeout: 5.0)
        session.stop()
        wait(for: [closeNotified], timeout: 3.0)

        XCTAssertEqual(lock.withLock { receivedOpenCount }, 1)
        XCTAssertEqual(lock.withLock { framesReceived }, 12)
        XCTAssertEqual(lock.withLock { pixelChecksPassed }, 12)
        XCTAssertGreaterThanOrEqual(lock.withLock { receivedTouchCount }, 2)
        XCTAssertEqual(lock.withLock { receivedCloseCount }, 1)
    }

    // MARK: - Socket test helpers

    private func connectUnix(path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathBytes = MemoryLayout.size(ofValue: addr.sun_path)
        path.withCString { cstr in
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: maxPathBytes) { dest in
                    strncpy(dest, cstr, maxPathBytes - 1)
                }
            }
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(rc, 0, "connect(\(path)) failed errno=\(errno)")
        return fd
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if n > 0 { sent += n } else if errno == EINTR { continue } else { return false }
            }
            return true
        }
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        var buf = Data(count: count)
        let ok = buf.withUnsafeMutableBytes { raw in
            var got = 0
            while got < count {
                let n = Darwin.read(fd, raw.baseAddress!.advanced(by: got), count - got)
                if n > 0 { got += n } else if n == 0 { return false } else if errno == EINTR { continue } else { return false }
            }
            return true
        }
        return ok ? buf : nil
    }

    private static func readPacket(fd: Int32) -> MASDisplayPacket? {
        guard let hBytes = readExact(fd: fd, count: MASDisplayConstants.headerSize),
              let hdr = MASDisplayHeader(wireData: hBytes) else { return nil }
        let body = hdr.payloadLength > 0 ? readExact(fd: fd, count: Int(hdr.payloadLength)) : Data()
        guard let body else { return nil }
        return MASDisplayPacket(header: hdr, payload: body)
    }
}
