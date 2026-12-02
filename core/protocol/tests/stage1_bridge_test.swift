// Mac Android Subsystem - Stage 1 VideoToolboxBridge test harness & standalone daemon.
//
// Modes:
//   --test <vt_ping_test_bin>   Runs automated Stage 1 host-side verification:
//                                 1) Wire struct size & endianness checks
//                                 2) Socket 0600 permissions check
//                                 3) AT-1.2: 1,000 x 64 KB round-trip echo via vt_ping_test
//                                 4) AT-1.3: Reconnect resilience, stale stream replacement,
//                                            zero FD leaks, and garbage-byte resync
//                                 5) Security bounds (oversized payload > 16 MB, > 8K dims, bad codec)
//   --serve <socket_path>       Runs VideoToolboxBridge on <socket_path> until SIGINT/SIGTERM
//                               (used for live QEMU/Android VM end-to-end Stage 1 testing).
//
// Licensed under the GNU General Public License v3 or later.

import Foundation

// Minimal shim when compiled standalone outside Subsystem.app (SubsystemPaths is in apple/Shared).
private func countOpenFDs() -> Int {
    (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
}

private func assertTrue(_ cond: @autoclosure () -> Bool, _ message: String) {
    if !cond() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func connectUnix(_ path: String) -> Int32 {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    assertTrue(fd >= 0, "socket() failed")
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8CString)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        bytes.withUnsafeBytes { raw.copyMemory(from: $0) }
    }
    let res = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    assertTrue(res == 0, "connect(\(path)) failed with errno \(errno)")
    return fd
}

private func sendAll(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var sent = 0
        while sent < raw.count {
            let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
            assertTrue(n > 0, "send() failed (errno \(errno))")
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
            assertTrue(n > 0, "recv() failed/EOF after \(got)/\(count) bytes")
            got += n
        }
    }
    return out
}

private func recvPacket(_ fd: Int32) -> VTPacket {
    let hdrData = recvExact(fd, count: VTProtocolConstants.headerSize)
    guard let hdr = VTHeader.deserialize(from: hdrData) else {
        fputs("FAIL: could not deserialize header\n", stderr)
        exit(1)
    }
    assertTrue(hdr.magic == VTProtocolConstants.magic, "invalid response magic")
    let payload = hdr.payloadLength > 0 ? recvExact(fd, count: Int(hdr.payloadLength)) : Data()
    return VTPacket(header: hdr, payload: payload)
}

private func waitUntil(timeout: TimeInterval = 2.0, _ predicate: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if predicate() { return true }
        usleep(10_000)
    }
    return predicate()
}

private func runProcess(_ executable: String, args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = args
    try! p.run()
    p.waitUntilExit()
    return p.terminationStatus
}

private func runAutomatedTests(pingBin: String) {
    print("=== Stage 1 VideoToolboxBridge Automated Verification ===")

    // 1. Wire struct layout checks
    assertTrue(MemoryLayout<VTPacketHeader>.size == 28, "VTPacketHeader must be 28 bytes")
    assertTrue(MemoryLayout<VTOpenStreamPayload>.size == 12, "VTOpenStreamPayload must be 12 bytes")
    assertTrue(MemoryLayout<VTOpenAckPayload>.size == 4, "VTOpenAckPayload must be 4 bytes")
    assertTrue(MemoryLayout<VTOutputFrameHeader>.size == 16, "VTOutputFrameHeader must be 16 bytes")
    print("[PASS] Wire struct sizes verified (header=28B, open=12B, ack=4B, out_hdr=16B)")

    let sockPath = "/tmp/mas_vt_test_\(getpid()).sock"
    let sockURL = URL(fileURLWithPath: sockPath)
    let bridge = VideoToolboxBridge(socketURL: sockURL, echoMode: true)
    try! bridge.start()
    defer { bridge.stop() }

    // 2. Socket permissions check (must be 0600)
    var st = stat()
    assertTrue(stat(sockPath, &st) == 0, "vt.sock was not created")
    let perms = st.st_mode & 0o777
    assertTrue(perms == 0o600, String(format: "Expected 0600 socket permissions, got %04o", perms))
    print("[PASS] Socket created with strict 0600 permissions at \(sockPath)")

    let baselineFDs = countOpenFDs()

    // 3. AT-1.2: 1,000 x 64 KB round-trip echo test via C++ vt_ping_test
    let status1 = runProcess(pingBin, args: ["--unix", sockPath, "--count", "1000", "--payload-size", "65536"])
    assertTrue(status1 == 0, "vt_ping_test AT-1.2 failed with status \(status1)")
    assertTrue(waitUntil { bridge.activeConnectionCount == 0 && bridge.activeStreamCount == 0 },
               "bridge did not clean up after AT-1.2")
    print("[PASS] AT-1.2 (host): 1,000 MSG_OPEN_STREAM + 64 KB MSG_INPUT_FRAME echo passed")

    // 4. AT-1.3: Reconnect resilience (5 cycles with --no-close + FD leak check)
    for cycle in 1...5 {
        let rc = runProcess(pingBin, args: [
            "--unix", sockPath,
            "--count", "10",
            "--payload-size", "4096",
            "--stream-id", "42",
            "--single-stream",
            "--no-close",
        ])
        assertTrue(rc == 0, "Reconnect cycle \(cycle) failed")
        assertTrue(waitUntil { bridge.activeConnectionCount == 0 && bridge.activeStreamCount == 0 },
                   "Stale stream/connection leaked after reconnect cycle \(cycle)")
    }
    let afterReconnectFDs = countOpenFDs()
    assertTrue(afterReconnectFDs <= baselineFDs + 1,
               "FD leak detected: baseline=\(baselineFDs), after=\(afterReconnectFDs)")
    print("[PASS] AT-1.3 (disconnect reconnect): 5 no-close restarts cleaned up with 0 FD leaks (\(baselineFDs) -> \(afterReconnectFDs) FDs)")

    // 4b. Persistent virtio-serial channel simulation: guest restarts reusing stream_id=7 + garbage prefix resync
    do {
        let fd = connectUnix(sockPath)
        defer { Darwin.close(fd) }

        let openReq = VTOpenStreamRequest(codecFourCC: VT_CODEC_AVC1.rawValue, width: 1920, height: 1080)
        sendAll(fd, VTPacket(msgType: VT_MSG_OPEN_STREAM, streamID: 7, payload: openReq.serialize()).serialize())
        let ack1 = recvPacket(fd)
        assertTrue(ack1.header.msgType == UInt16(VT_MSG_OPEN_ACK.rawValue), "Expected OPEN_ACK")
        assertTrue(VTOpenAckResponse.deserialize(from: ack1.payload)?.status == VT_STATUS_OK.rawValue, "Expected OK")
        assertTrue(bridge.activeStreamIDs == [7], "Expected active stream [7]")

        // Simulate guest crash mid-write (garbage bytes) followed by new guest reopening stream_id=7
        sendAll(fd, Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03]))
        sendAll(fd, VTPacket(msgType: VT_MSG_OPEN_STREAM, streamID: 7, payload: openReq.serialize()).serialize())
        let ack2 = recvPacket(fd)
        assertTrue(ack2.header.msgType == UInt16(VT_MSG_OPEN_ACK.rawValue), "Expected resynced OPEN_ACK")
        assertTrue(VTOpenAckResponse.deserialize(from: ack2.payload)?.status == VT_STATUS_OK.rawValue, "Expected OK after resync")
        assertTrue(bridge.activeStreamIDs == [7], "Stale stream #7 should have been replaced, not duplicated")

        // Flush check
        sendAll(fd, VTPacket(msgType: VT_MSG_FLUSH, streamID: 7).serialize())
        let flushAck = recvPacket(fd)
        assertTrue(flushAck.header.msgType == UInt16(VT_MSG_FLUSH_ACK.rawValue), "Expected FLUSH_ACK")
        assertTrue(VTOpenAckResponse.deserialize(from: flushAck.payload)?.status == VT_STATUS_OK.rawValue, "Expected FLUSH OK")

        // Close stream check
        sendAll(fd, VTPacket(msgType: VT_MSG_CLOSE_STREAM, streamID: 7).serialize())
        assertTrue(waitUntil { bridge.activeStreamCount == 0 }, "Stream #7 not removed after CLOSE_STREAM")
    }
    assertTrue(waitUntil { bridge.activeConnectionCount == 0 }, "Persistent test connection did not close")
    print("[PASS] AT-1.3 (persistent channel): magic resync, stale stream replacement, FLUSH, and CLOSE verified")

    // 5. Security bounds & negative checks
    do {
        let fd = connectUnix(sockPath)
        defer { Darwin.close(fd) }

        // Oversized video dimensions (> 7680x4320)
        let badDims = VTOpenStreamRequest(codecFourCC: VT_CODEC_AVC1.rawValue, width: 8192, height: 4320)
        sendAll(fd, VTPacket(msgType: VT_MSG_OPEN_STREAM, streamID: 99, payload: badDims.serialize()).serialize())
        let ackBadDims = recvPacket(fd)
        assertTrue(VTOpenAckResponse.deserialize(from: ackBadDims.payload)?.status == VT_STATUS_ERR_INVALID_PARAM.rawValue,
                   "Expected INVALID_PARAM for >8K dimensions")

        // Unknown codec FourCC
        let badCodec = VTOpenStreamRequest(codecFourCC: 0x31323334, width: 1280, height: 720)
        sendAll(fd, VTPacket(msgType: VT_MSG_OPEN_STREAM, streamID: 100, payload: badCodec.serialize()).serialize())
        let ackBadCodec = recvPacket(fd)
        assertTrue(VTOpenAckResponse.deserialize(from: ackBadCodec.payload)?.status == VT_STATUS_ERR_UNSUPPORTED.rawValue,
                   "Expected UNSUPPORTED for unknown codec FourCC")

        // Oversized payload_len (> 16 MiB)
        let hugeHeader = VTHeader(msgType: VT_MSG_INPUT_FRAME, streamID: 101, payloadLength: VT_MAX_PAYLOAD_LEN + 1)
        sendAll(fd, hugeHeader.serialize())
        let errPkt = recvPacket(fd)
        assertTrue(errPkt.header.msgType == UInt16(VT_MSG_ERROR.rawValue), "Expected ERROR for >16 MiB payload")
        assertTrue(VTOpenAckResponse.deserialize(from: errPkt.payload)?.status == VT_STATUS_ERR_INVALID_PARAM.rawValue,
                   "Expected INVALID_PARAM for >16 MiB payload")
    }
    assertTrue(waitUntil { bridge.activeConnectionCount == 0 && bridge.activeStreamCount == 0 },
               "Security test connection did not close cleanly")
    print("[PASS] Security validation: >8K dims, unknown codec, and >16 MiB payload rejected cleanly")

    print("=== ALL HOST-SIDE STAGE 1 TESTS PASSED ===")
}

private func runServer(socketPath: String, echoMode: Bool, shmPath: String? = nil) {
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let shmPool: VTSharedMemoryPool? = shmPath.map { try! VTSharedMemoryPool(fileURL: URL(fileURLWithPath: $0)) }
    let bridge = VideoToolboxBridge(
        socketURL: URL(fileURLWithPath: socketPath),
        echoMode: echoMode,
        sharedMemoryPool: shmPool
    )
    try! bridge.start()
    print("READY \(socketPath)")
    fflush(stdout)

    let sem = DispatchSemaphore(value: 0)
    let sigQueue = DispatchQueue.global(qos: .userInitiated)
    let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: sigQueue)
    let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: sigQueue)
    sigInt.setEventHandler { sem.signal() }
    sigTerm.setEventHandler { sem.signal() }
    sigInt.resume()
    sigTerm.resume()

    sem.wait()
    if let stats = shmPool?.stats {
        print("SHM_STATS active=\(stats.activeSlots) peak=\(stats.peakSlots) allocs=\(stats.totalAllocations) exhaustions=\(stats.exhaustionCount)")
    }
    print("STATS connections=\(bridge.activeConnectionCount) streams=\(bridge.activeStreamCount)")
    bridge.stop()
    shmPool?.close(unlinkFile: true)
}

@main
struct Stage1BridgeTestMain {
    static func main() {
        let args = CommandLine.arguments
        if args.count == 3 && args[1] == "--test" {
            runAutomatedTests(pingBin: args[2])
        } else if args.count == 3 && args[1] == "--serve" {
            runServer(socketPath: args[2], echoMode: true)
        } else if args.count == 3 && args[1] == "--serve-decode" {
            runServer(socketPath: args[2], echoMode: false)
        } else if args.count == 4 && args[1] == "--serve-shm" {
            runServer(socketPath: args[2], echoMode: false, shmPath: args[3])
        } else {
            fputs("Usage: \(args[0]) --test <vt_ping_test_bin> | --serve <sock> | --serve-decode <sock> | --serve-shm <sock> <shm_file>\n", stderr)
            exit(2)
        }
    }
}
