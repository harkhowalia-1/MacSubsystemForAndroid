// Mac Android Subsystem - Unix domain socket server & stream muxer for the
// VideoToolbox MediaCodec bridge.
//
// Listens on `vt.sock` (0600 permissions) for QEMU's virtio-serial chardev
// connection (`com.mas.videotoolbox`), parses framed `VTPacketHeader` packets,
// tracks active `stream_id` sessions per connection, and dispatches packets.
//
// In Stage 1 (transport bring-up), streams operate in loopback/echo mode:
//   - VT_MSG_OPEN_STREAM  -> validates bounds, registers stream_id, replies VT_MSG_OPEN_ACK(0)
//   - VT_MSG_INPUT_FRAME  -> echoes matching VT_MSG_OUTPUT_FRAME with identical payload & metadata
//   - VT_MSG_FLUSH        -> resets stream state, replies VT_MSG_FLUSH_ACK(0)
//   - VT_MSG_CLOSE_STREAM -> tears down stream_id cleanly
//
// Licensed under the GNU General Public License v3 or later.

import Foundation
import os.log

final class VideoToolboxBridge: @unchecked Sendable {
    static let shared = VideoToolboxBridge()

    enum BridgeError: LocalizedError {
        case pathTooLong(String)
        case socketCreationFailed(Int32)
        case bindFailed(String, Int32)
        case listenFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .pathTooLong(let path):
                return "Unix socket path exceeds 103-byte sun_path limit: \(path)"
            case .socketCreationFailed(let code):
                return "Failed to create Unix socket (errno \(code))"
            case .bindFailed(let path, let code):
                return "Failed to bind Unix socket at \(path) (errno \(code))"
            case .listenFailed(let code):
                return "Failed to listen on Unix socket (errno \(code))"
            }
        }
    }

    struct StreamSession: @unchecked Sendable {
        let streamID: UInt32
        let codecFourCC: UInt32
        let width: UInt32
        let height: UInt32
        let isEcho: Bool
        let decodeQueue: DispatchQueue
        var decoder: VTDecoderSession?
        var encoder: VTEncoderSession?
        var csdData: Data
        var framesReceived: UInt64
    }

    /// Socket path under Application Support (per ARCHITECTURE.md §7), falling
    /// back to `SubsystemPaths.runtime` if the user's home path would exceed the
    /// 104-byte macOS `sockaddr_un.sun_path` limit.
    static var socketURL: URL {
        let preferred = SubsystemPaths.support.appendingPathComponent("vt.sock")
        let maxPathBytes = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        if preferred.path.utf8CString.count <= maxPathBytes {
            return preferred
        }
        return SubsystemPaths.runtime.appendingPathComponent("vt.sock")
    }

    let socketURL: URL
    /// When true (Stage 1), all valid streams echo `VT_MSG_INPUT_FRAME` as `VT_MSG_OUTPUT_FRAME`.
    let echoMode: Bool
    /// Optional capability bitmask override (e.g., to simulate M1/M2 hosts without AV1 in tests).
    let capabilityMaskOverride: UInt32?
    /// Optional zero-copy shared-memory pool (Stage 5, QEMU ivshmem-plain).
    var sharedMemoryPool: VTSharedMemoryPool? {
        get { lock.withLock { _sharedMemoryPool } }
        set { lock.withLock { _sharedMemoryPool = newValue } }
    }

    private static let logger = Logger(subsystem: "io.github.harkhowalia1.msa", category: "VideoToolboxBridge")

    private let lock = NSLock()
    private let acceptQueue: DispatchQueue
    private var _sharedMemoryPool: VTSharedMemoryPool?
    private var serverFD: Int32 = -1
    private var running = false
    private var performanceLevel: PerformanceLevel = .standard
    private var nextConnectionID: UInt64 = 1
    private var connections: [UInt64: ClientConnection] = [:]

    init(
        socketURL: URL = VideoToolboxBridge.socketURL,
        echoMode: Bool = false,
        capabilityMaskOverride: UInt32? = nil,
        sharedMemoryPool: VTSharedMemoryPool? = nil
    ) {
        self.socketURL = socketURL
        self.echoMode = echoMode
        self.capabilityMaskOverride = capabilityMaskOverride
        self._sharedMemoryPool = sharedMemoryPool
        self.acceptQueue = DispatchQueue(label: "msa.videotoolbox.accept", qos: .userInitiated)
    }

    /// Updates active and future VideoToolbox decoder sessions to match MAS's live performance mode.
    func applyPerformanceLevel(_ level: PerformanceLevel) {
        let activeClients: [ClientConnection] = lock.withLock {
            performanceLevel = level
            return Array(connections.values)
        }
        for client in activeClients {
            client.applyPerformanceLevel(level)
        }
    }

    var effectiveCapabilityMask: UInt32 {
        var mask = capabilityMaskOverride ?? VTCapabilities.hostHardwareCodecMask()
        if sharedMemoryPool != nil {
            mask |= VT_CAP_SHM_RING.rawValue
        }
        return mask
    }

    deinit {
        stop()
    }

    // MARK: - Diagnostics (used by tests and status checks)

    var isRunning: Bool {
        lock.withLock { running }
    }

    var activeConnectionCount: Int {
        lock.withLock { connections.count }
    }

    var activeStreamCount: Int {
        lock.withLock {
            connections.values.reduce(0) { $0 + $1.activeStreamCount }
        }
    }

    var activeStreamIDs: [UInt32] {
        lock.withLock {
            connections.values.flatMap(\.activeStreamIDs).sorted()
        }
    }

    // MARK: - Lifecycle

    func start() throws {
        lock.lock()
        if running {
            lock.unlock()
            return
        }

        let parent = socketURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        unlink(socketURL.path)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            let err = errno
            lock.unlock()
            throw BridgeError.socketCreationFailed(err)
        }

        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketURL.path.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(fd)
            lock.unlock()
            throw BridgeError.pathTooLong(socketURL.path)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            pathBytes.withUnsafeBytes { raw.copyMemory(from: $0) }
        }

        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            lock.unlock()
            throw BridgeError.bindFailed(socketURL.path, err)
        }

        // Restrict socket to owner read/write only (ARCHITECTURE.md §7).
        chmod(socketURL.path, 0o600)

        guard Darwin.listen(fd, 8) == 0 else {
            let err = errno
            Darwin.close(fd)
            unlink(socketURL.path)
            lock.unlock()
            throw BridgeError.listenFailed(err)
        }

        serverFD = fd
        running = true
        lock.unlock()

        Self.logger.info("Listening on \(self.socketURL.path, privacy: .public)")

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    func stop() {
        let fdToClose: Int32
        let activeClients: [ClientConnection]

        lock.lock()
        guard running || serverFD >= 0 else {
            lock.unlock()
            return
        }
        running = false
        fdToClose = serverFD
        serverFD = -1
        activeClients = Array(connections.values)
        connections.removeAll()
        lock.unlock()

        if fdToClose >= 0 {
            Darwin.shutdown(fdToClose, SHUT_RDWR)
            Darwin.close(fdToClose)
        }
        for client in activeClients {
            client.close()
        }
        unlink(socketURL.path)
        Self.logger.info("Stopped VideoToolboxBridge")
    }

    // MARK: - Accept Loop

    private func acceptLoop(listenFD: Int32) {
        while true {
            var addr = sockaddr_un()
            var addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &addrLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                if !isRunning { break }
                if errno == EBADF || errno == EINVAL { break }
                Self.logger.error("accept() failed with errno \(errno)")
                usleep(50_000)
                continue
            }

            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            var yes: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

            let connectionID: UInt64 = lock.withLock {
                let id = nextConnectionID
                nextConnectionID += 1
                return id
            }

            let client = ClientConnection(id: connectionID, fd: clientFD)
            lock.withLock {
                guard running else {
                    client.close()
                    return
                }
                connections[connectionID] = client
            }

            guard isRunning else { break }

            Self.logger.info("Accepted client connection #\(connectionID)")
            let clientQueue = DispatchQueue(label: "msa.videotoolbox.client.\(connectionID)", qos: .userInitiated)
            clientQueue.async { [weak self] in
                self?.serve(client: client)
            }
        }
    }

    // MARK: - Client Framing & Dispatch

    private func serve(client: ClientConnection) {
        defer {
            let cleanedStreams = client.close()
            sharedMemoryPool?.releaseAllSlots()
            lock.withLock {
                _ = connections.removeValue(forKey: client.id)
            }
            Self.logger.info("Closed client connection #\(client.id) (cleaned \(cleanedStreams) stream(s))")
        }

        var reader = FramedStreamReader(fd: client.fd)

        while isRunning {
            switch reader.nextPacket() {
            case .packet(let header, let payload):
                handlePacket(header: header, payload: payload, on: client)
            case .invalidPayloadLength(let header):
                Self.logger.error("Rejected packet with oversized payload \(header.payloadLength) on stream \(header.streamID)")
                _ = sendAck(msgType: VT_MSG_ERROR, streamID: header.streamID, status: VT_STATUS_ERR_INVALID_PARAM, on: client)
                return
            case .eof:
                return
            case .readError(let err):
                if isRunning && err != EBADF && err != ECONNRESET {
                    Self.logger.error("Read error on connection #\(client.id): errno \(err)")
                }
                return
            }
        }
    }

    private func handlePacket(header: VTHeader, payload: Data, on client: ClientConnection) {
        guard let msgType = header.messageType else {
            Self.logger.warning("Unknown message type \(header.msgType) for stream \(header.streamID)")
            _ = sendAck(msgType: VT_MSG_ERROR, streamID: header.streamID, status: VT_STATUS_ERR_PROTOCOL, on: client)
            return
        }

        switch msgType {
        case VT_MSG_OPEN_STREAM:
            handleOpenStream(header: header, payload: payload, on: client)
        case VT_MSG_CSD_DATA:
            handleCSDData(header: header, payload: payload, on: client)
        case VT_MSG_INPUT_FRAME:
            handleInputFrame(header: header, payload: payload, on: client)
        case VT_MSG_FLUSH:
            handleFlush(header: header, on: client)
        case VT_MSG_CLOSE_STREAM:
            handleCloseStream(header: header, on: client)
        case VT_MSG_QUERY_CAPS:
            handleQueryCaps(header: header, on: client)
        case VT_MSG_RELEASE_SLOT:
            handleReleaseSlot(payload: payload)
        case VT_MSG_OPEN_ENCODER:
            handleOpenEncoder(header: header, payload: payload, on: client)
        case VT_MSG_INPUT_FRAME_SHM:
            handleInputFrameShm(header: header, payload: payload, on: client)
        case VT_MSG_ENCODE_CONFIG:
            handleEncodeConfig(header: header, payload: payload, on: client)
        default:
            Self.logger.warning("Unhandled guest message type \(msgType.rawValue) for stream \(header.streamID)")
            _ = sendAck(msgType: VT_MSG_ERROR, streamID: header.streamID, status: VT_STATUS_ERR_UNSUPPORTED, on: client)
        }
    }

    private func handleOpenStream(header: VTHeader, payload: Data, on client: ClientConnection) {
        guard let request = VTOpenStreamRequest.deserialize(from: payload) else {
            _ = sendAck(msgType: VT_MSG_OPEN_ACK, streamID: header.streamID, status: VT_STATUS_ERR_INVALID_PARAM, on: client)
            return
        }
        guard request.isDimensionsValid else {
            _ = sendAck(msgType: VT_MSG_OPEN_ACK, streamID: header.streamID, status: VT_STATUS_ERR_INVALID_PARAM, on: client)
            return
        }
        guard request.isKnownCodec else {
            _ = sendAck(msgType: VT_MSG_OPEN_ACK, streamID: header.streamID, status: VT_STATUS_ERR_UNSUPPORTED, on: client)
            return
        }

        let isEchoStream = echoMode || request.codecFourCC == VT_CODEC_ECHO.rawValue
        var decoderSession: VTDecoderSession? = nil

        if !isEchoStream {
            let capMask = effectiveCapabilityMask
            let level = lock.withLock { performanceLevel }
            guard VTCapabilities.isSupported(fourCC: request.codecFourCC, capabilityMask: capMask) else {
                _ = sendAck(msgType: VT_MSG_OPEN_ACK, streamID: header.streamID, status: VT_STATUS_ERR_UNSUPPORTED, on: client)
                return
            }
            let streamID = header.streamID
            let guestShmReady = (header.flags & VT_FLAG_SHM_READY.rawValue) != 0
            let guestSupportsDropNotify = (header.flags & VT_FLAG_DROPPED.rawValue) != 0
            let shmPool = guestShmReady ? sharedMemoryPool : nil
            do {
                var shmHandler: VTDecoderSession.ShmOutputHandler? = nil
                if let shmPool {
                    shmHandler = { [weak client, weak shmPool] event in
                        guard let client else {
                            shmPool?.releaseSlot(index: event.descriptor.slotIndex, generation: event.descriptor.generation)
                            return
                        }
                        let packet = VTPacket(
                            msgType: VT_MSG_OUTPUT_FRAME_SHM,
                            streamID: streamID,
                            flags: VT_FLAG_NONE.rawValue,
                            ptsUs: event.ptsUs,
                            payload: event.descriptor.serialize()
                        )
                        if !client.send(packet.serialize()) {
                            shmPool?.releaseSlot(index: event.descriptor.slotIndex, generation: event.descriptor.generation)
                        }
                    }
                }
                var droppedHandler: VTDecoderSession.DroppedFrameHandler? = nil
                if guestSupportsDropNotify {
                    droppedHandler = { [weak client] ptsUs in
                        guard let client else { return }
                        let packet = VTPacket(
                            msgType: VT_MSG_OUTPUT_FRAME,
                            streamID: streamID,
                            flags: VT_FLAG_DROPPED.rawValue,
                            ptsUs: ptsUs,
                            payload: Data()
                        )
                        _ = client.send(packet.serialize())
                    }
                }
                decoderSession = try VTDecoderSession(
                    codecFourCC: request.codecFourCC,
                    width: request.width,
                    height: request.height,
                    requireHardware: true,
                    capabilityMask: capMask,
                    performanceLevel: level,
                    streamID: streamID,
                    sharedMemoryPool: shmPool,
                    onShmOutput: shmHandler,
                    onDroppedFrame: droppedHandler
                ) { [weak client] frame in
                    guard let client else { return }
                    let packet = VTPacket(
                        msgType: VT_MSG_OUTPUT_FRAME,
                        streamID: streamID,
                        flags: VT_FLAG_NONE.rawValue,
                        ptsUs: frame.ptsUs,
                        payload: frame.serializeWirePayload()
                    )
                    _ = client.send(packet.serialize())
                }
            } catch let err as VTDecoderError {
                _ = sendAck(msgType: VT_MSG_OPEN_ACK, streamID: header.streamID, status: err.vtStatus, on: client)
                return
            } catch {
                _ = sendAck(msgType: VT_MSG_OPEN_ACK, streamID: header.streamID, status: VT_STATUS_ERR_INTERNAL, on: client)
                return
            }
        }

        let session = StreamSession(
            streamID: header.streamID,
            codecFourCC: request.codecFourCC,
            width: request.width,
            height: request.height,
            isEcho: isEchoStream,
            decodeQueue: DispatchQueue(label: "msa.videotoolbox.stream.\(client.id).\(header.streamID)", qos: .userInitiated),
            decoder: decoderSession,
            encoder: nil,
            csdData: Data(),
            framesReceived: 0
        )

        // If a guest restarted without sending CLOSE_STREAM, replace the stale session cleanly.
        if let oldSession = client.replaceStream(session) {
            oldSession.decoder?.invalidate()
            oldSession.encoder?.invalidate()
            sharedMemoryPool?.releaseAllSlots(forStreamID: header.streamID)
            Self.logger.info("Replaced stale stream #\(header.streamID) on connection #\(client.id)")
        }

        _ = sendAck(msgType: VT_MSG_OPEN_ACK, streamID: header.streamID, status: VT_STATUS_OK, on: client)
    }

    private func handleOpenEncoder(header: VTHeader, payload: Data, on client: ClientConnection) {
        guard let request = VTOpenEncoderRequest.deserialize(from: payload) else {
            _ = sendAck(msgType: VT_MSG_OPEN_ACK, streamID: header.streamID, status: VT_STATUS_ERR_INVALID_PARAM, on: client)
            return
        }
        guard request.isDimensionsValid else {
            _ = sendAck(msgType: VT_MSG_OPEN_ACK, streamID: header.streamID, status: VT_STATUS_ERR_INVALID_PARAM, on: client)
            return
        }
        guard request.isSupportedEncoderCodec else {
            _ = sendAck(msgType: VT_MSG_OPEN_ACK, streamID: header.streamID, status: VT_STATUS_ERR_UNSUPPORTED, on: client)
            return
        }

        let capMask = effectiveCapabilityMask
        let streamID = header.streamID
        let encoderSession: VTEncoderSession
        do {
            encoderSession = try VTEncoderSession(
                codecFourCC: request.codecFourCC,
                width: request.width,
                height: request.height,
                bitrateBps: request.bitrateBps,
                fpsNum: request.fpsNum,
                keyframeIntervalFrames: request.keyframeIntervalFrames,
                profileFlags: request.profileFlags,
                requireHardware: true,
                capabilityMask: capMask
            ) { [weak client] encoded in
                guard let client else { return }
                let packet = VTPacket(
                    msgType: VT_MSG_OUTPUT_BITSTREAM,
                    streamID: streamID,
                    flags: encoded.flags,
                    ptsUs: encoded.ptsUs,
                    payload: encoded.data
                )
                _ = client.send(packet.serialize())
            }
        } catch let err as VTEncoderError {
            _ = sendAck(msgType: VT_MSG_OPEN_ACK, streamID: streamID, status: err.vtStatus, on: client)
            return
        } catch {
            _ = sendAck(msgType: VT_MSG_OPEN_ACK, streamID: streamID, status: VT_STATUS_ERR_INTERNAL, on: client)
            return
        }

        let session = StreamSession(
            streamID: streamID,
            codecFourCC: request.codecFourCC,
            width: request.width,
            height: request.height,
            isEcho: false,
            decodeQueue: DispatchQueue(label: "msa.videotoolbox.enc.\(client.id).\(streamID)", qos: .userInitiated),
            decoder: nil,
            encoder: encoderSession,
            csdData: Data(),
            framesReceived: 0
        )

        if let oldSession = client.replaceStream(session) {
            oldSession.decoder?.invalidate()
            oldSession.encoder?.invalidate()
            sharedMemoryPool?.releaseAllSlots(forStreamID: streamID)
            Self.logger.info("Replaced stale stream #\(streamID) on connection #\(client.id)")
        }

        _ = sendAck(msgType: VT_MSG_OPEN_ACK, streamID: streamID, status: VT_STATUS_OK, on: client)
    }

    private func handleInputFrameShm(header: VTHeader, payload: Data, on client: ClientConnection) {
        guard let desc = VTShmFrameDescriptor.deserialize(from: payload) else {
            _ = sendAck(msgType: VT_MSG_ERROR, streamID: header.streamID, status: VT_STATUS_ERR_PROTOCOL, on: client)
            return
        }
        var encoder: VTEncoderSession?
        var queue: DispatchQueue?
        let updated = client.updateStream(id: header.streamID) { session in
            session.framesReceived += 1
            encoder = session.encoder
            queue = session.decodeQueue
        }
        let releaseInputSlot: @Sendable () -> Void = { [weak client] in
            guard let client else { return }
            let rel = VTReleaseSlotRequest(slotIndex: desc.slotIndex, generation: desc.generation)
            let pkt = VTPacket(msgType: VT_MSG_RELEASE_INPUT_SLOT, streamID: header.streamID, payload: rel.serialize())
            _ = client.send(pkt.serialize())
        }
        guard updated, let encoder, let queue, let shmPool = sharedMemoryPool else {
            releaseInputSlot()
            _ = sendAck(msgType: VT_MSG_ERROR, streamID: header.streamID, status: VT_STATUS_ERR_STREAM_NOT_FOUND, on: client)
            return
        }

        let streamID = header.streamID
        let ptsUs = header.ptsUs
        let flags = header.flags
        let pixelFormat: VTEncoderInputPixelFormat =
            (flags & VT_FLAG_PIXEL_BGRA.rawValue) != 0 ? .bgra :
            ((flags & VT_FLAG_PIXEL_RGBA.rawValue) != 0 ? .rgba : .nv12)

        queue.async { [weak self, weak client] in
            guard let self, let client else {
                releaseInputSlot()
                return
            }
            let status: VTStatus = shmPool.withEncodeSlotBytes(
                slotIndex: desc.slotIndex,
                byteOffset: desc.byteOffset,
                byteLength: desc.byteLength
            ) { rawBytes in
                encoder.encodeFrame(
                    bytes: rawBytes,
                    width: desc.width,
                    height: desc.height,
                    strideY: desc.strideY,
                    strideUV: desc.strideUV,
                    pixelFormat: pixelFormat,
                    ptsUs: ptsUs,
                    flags: flags
                )
            } ?? VT_STATUS_ERR_INVALID_PARAM

            releaseInputSlot()
            if status != VT_STATUS_OK {
                _ = self.sendAck(msgType: VT_MSG_ERROR, streamID: streamID, status: status, on: client)
            }
        }
    }

    private func handleEncodeConfig(header: VTHeader, payload: Data, on client: ClientConnection) {
        guard let cfg = VTEncodeConfigUpdate.deserialize(from: payload) else {
            _ = sendAck(msgType: VT_MSG_ERROR, streamID: header.streamID, status: VT_STATUS_ERR_PROTOCOL, on: client)
            return
        }
        var encoder: VTEncoderSession?
        var queue: DispatchQueue?
        let exists = client.updateStream(id: header.streamID) { session in
            encoder = session.encoder
            queue = session.decodeQueue
        }
        guard exists, let encoder, let queue else { return }
        queue.async {
            encoder.updateConfig(
                bitrateBps: (cfg.updateMask & VT_ENC_CFG_BITRATE.rawValue) != 0 ? cfg.bitrateBps : nil,
                fpsNum: (cfg.updateMask & VT_ENC_CFG_FPS.rawValue) != 0 ? cfg.fpsNum : nil,
                keyframeIntervalFrames: (cfg.updateMask & VT_ENC_CFG_KEYFRAME_INT.rawValue) != 0 ? cfg.keyframeIntervalFrames : nil
            )
        }
    }

    private func handleCSDData(header: VTHeader, payload: Data, on client: ClientConnection) {
        var decoder: VTDecoderSession?
        var queue: DispatchQueue?
        var isEcho = false
        let updated = client.updateStream(id: header.streamID) { session in
            session.csdData = payload
            decoder = session.decoder
            queue = session.decodeQueue
            isEcho = session.isEcho
        }
        guard updated else {
            _ = sendAck(msgType: VT_MSG_ERROR, streamID: header.streamID, status: VT_STATUS_ERR_STREAM_NOT_FOUND, on: client)
            return
        }
        if !isEcho, let decoder, let queue {
            let streamID = header.streamID
            queue.async { [weak self, weak client] in
                guard let self, let client else { return }
                let status = decoder.configure(csdData: payload)
                if status != VT_STATUS_OK {
                    _ = self.sendAck(msgType: VT_MSG_ERROR, streamID: streamID, status: status, on: client)
                }
            }
        }
    }

    private func handleInputFrame(header: VTHeader, payload: Data, on client: ClientConnection) {
        var echoSession = false
        var decoder: VTDecoderSession?
        var encoder: VTEncoderSession?
        var queue: DispatchQueue?
        let updated = client.updateStream(id: header.streamID) { session in
            session.framesReceived += 1
            echoSession = session.isEcho
            decoder = session.decoder
            encoder = session.encoder
            queue = session.decodeQueue
        }
        guard updated else {
            _ = sendAck(msgType: VT_MSG_ERROR, streamID: header.streamID, status: VT_STATUS_ERR_STREAM_NOT_FOUND, on: client)
            return
        }

        if echoSession {
            let reply = VTPacket(
                msgType: VT_MSG_OUTPUT_FRAME,
                streamID: header.streamID,
                flags: header.flags,
                ptsUs: header.ptsUs,
                payload: payload
            )
            _ = client.send(reply.serialize())
        } else if let decoder, let queue {
            let streamID = header.streamID
            let ptsUs = header.ptsUs
            let flags = header.flags
            queue.async { [weak self, weak client] in
                guard let self, let client else { return }
                let status = decoder.decode(annexBData: payload, ptsUs: ptsUs, flags: flags)
                if status != VT_STATUS_OK {
                    _ = self.sendAck(msgType: VT_MSG_ERROR, streamID: streamID, status: status, on: client)
                }
            }
        } else if let encoder, let queue {
            let streamID = header.streamID
            let ptsUs = header.ptsUs
            let flags = header.flags
            let pixelFormat: VTEncoderInputPixelFormat =
                (flags & VT_FLAG_PIXEL_BGRA.rawValue) != 0 ? .bgra :
                ((flags & VT_FLAG_PIXEL_RGBA.rawValue) != 0 ? .rgba : .nv12)
            queue.async { [weak self, weak client] in
                guard let self, let client else { return }
                let status: VTStatus
                if payload.isEmpty {
                    status = (flags & VT_FLAG_EOS.rawValue) != 0 ? encoder.drain() : VT_STATUS_ERR_INVALID_PARAM
                } else if payload.count >= VTProtocolConstants.outputFrameHeaderSize {
                    status = payload.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return VT_STATUS_ERR_INVALID_PARAM }
                        let width = raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian
                        let height = raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
                        let strideY = raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian
                        let strideUV = raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian
                        let frameBytes = UnsafeRawBufferPointer(
                            start: base.advanced(by: VTProtocolConstants.outputFrameHeaderSize),
                            count: payload.count - VTProtocolConstants.outputFrameHeaderSize
                        )
                        return encoder.encodeFrame(
                            bytes: frameBytes,
                            width: width,
                            height: height,
                            strideY: strideY,
                            strideUV: strideUV,
                            pixelFormat: pixelFormat,
                            ptsUs: ptsUs,
                            flags: flags
                        )
                    }
                } else {
                    status = VT_STATUS_ERR_PROTOCOL
                }
                if status != VT_STATUS_OK {
                    _ = self.sendAck(msgType: VT_MSG_ERROR, streamID: streamID, status: status, on: client)
                }
            }
        } else {
            _ = sendAck(msgType: VT_MSG_ERROR, streamID: header.streamID, status: VT_STATUS_ERR_UNSUPPORTED, on: client)
        }
    }

    private func handleFlush(header: VTHeader, on client: ClientConnection) {
        var decoder: VTDecoderSession?
        var encoder: VTEncoderSession?
        var queue: DispatchQueue?
        let exists = client.updateStream(id: header.streamID) { session in
            decoder = session.decoder
            encoder = session.encoder
            queue = session.decodeQueue
        }
        guard exists else {
            _ = sendAck(msgType: VT_MSG_FLUSH_ACK, streamID: header.streamID, status: VT_STATUS_ERR_STREAM_NOT_FOUND, on: client)
            return
        }
        let streamID = header.streamID
        if let decoder, let queue {
            // Immediately advance flush generation so any already-running decode drops stale outputs,
            // then flush on the stream's serial queue so queued pre-flush frames drain before FLUSH_ACK.
            decoder.flush()
            sharedMemoryPool?.releaseAllSlots(forStreamID: streamID)
            queue.async { [weak self, weak client] in
                guard let self, let client else { return }
                decoder.flush()
                self.sharedMemoryPool?.releaseAllSlots(forStreamID: streamID)
                _ = self.sendAck(msgType: VT_MSG_FLUSH_ACK, streamID: streamID, status: VT_STATUS_OK, on: client)
            }
        } else if let encoder, let queue {
            encoder.flush()
            queue.async { [weak self, weak client] in
                guard let self, let client else { return }
                encoder.flush()
                _ = self.sendAck(msgType: VT_MSG_FLUSH_ACK, streamID: streamID, status: VT_STATUS_OK, on: client)
            }
        } else {
            _ = sendAck(msgType: VT_MSG_FLUSH_ACK, streamID: streamID, status: VT_STATUS_OK, on: client)
        }
    }

    private func handleCloseStream(header: VTHeader, on client: ClientConnection) {
        if let removed = client.removeStream(id: header.streamID) {
            removed.decoder?.invalidate()
            removed.encoder?.invalidate()
            let streamID = header.streamID
            removed.decodeQueue.async { [weak self] in
                self?.sharedMemoryPool?.releaseAllSlots(forStreamID: streamID)
            }
        }
        sharedMemoryPool?.releaseAllSlots(forStreamID: header.streamID)
    }

    private func handleReleaseSlot(payload: Data) {
        guard let req = VTReleaseSlotRequest.deserialize(from: payload) else { return }
        sharedMemoryPool?.releaseSlot(index: req.slotIndex, generation: req.generation)
    }

    private func handleQueryCaps(header: VTHeader, on client: ClientConnection) {
        let level = lock.withLock { performanceLevel }
        let caps = VTCapsResponse(
            codecMask: effectiveCapabilityMask,
            maxWidth: VTProtocolConstants.maxVideoWidth,
            maxHeight: VTProtocolConstants.maxVideoHeight,
            maxFPS: UInt32(level.maxFPS)
        )
        let packet = VTPacket(
            msgType: VT_MSG_CAPS_ACK,
            streamID: header.streamID,
            payload: caps.serialize()
        )
        _ = client.send(packet.serialize())
    }

    private func sendAck(msgType: VTMsgType, streamID: UInt32, status: VTStatus, on client: ClientConnection) -> Bool {
        let packet = VTPacket(
            msgType: msgType,
            streamID: streamID,
            payload: VTOpenAckResponse(status: status).serialize()
        )
        return client.send(packet.serialize())
    }
}

// MARK: - Per-Connection State

private final class ClientConnection: @unchecked Sendable {
    let id: UInt64
    let fd: Int32

    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private var closed = false
    private var streams: [UInt32: VideoToolboxBridge.StreamSession] = [:]

    init(id: UInt64, fd: Int32) {
        self.id = id
        self.fd = fd
    }

    var activeStreamCount: Int {
        stateLock.withLock { streams.count }
    }

    var activeStreamIDs: [UInt32] {
        stateLock.withLock { Array(streams.keys) }
    }

    func hasStream(id: UInt32) -> Bool {
        stateLock.withLock { streams[id] != nil }
    }

    @discardableResult
    func replaceStream(_ session: VideoToolboxBridge.StreamSession) -> VideoToolboxBridge.StreamSession? {
        stateLock.withLock {
            let previous = streams.removeValue(forKey: session.streamID)
            streams[session.streamID] = session
            return previous
        }
    }

    func updateStream(id: UInt32, _ mutate: (inout VideoToolboxBridge.StreamSession) -> Void) -> Bool {
        stateLock.withLock {
            guard var session = streams[id] else { return false }
            mutate(&session)
            streams[id] = session
            return true
        }
    }

    @discardableResult
    func removeStream(id: UInt32) -> VideoToolboxBridge.StreamSession? {
        stateLock.withLock { streams.removeValue(forKey: id) }
    }

    func applyPerformanceLevel(_ level: PerformanceLevel) {
        let decoders: [VTDecoderSession] = stateLock.withLock {
            streams.values.compactMap(\.decoder)
        }
        for decoder in decoders {
            decoder.applyPerformanceLevel(level)
        }
    }

    func send(_ data: Data) -> Bool {
        writeLock.withLock {
            guard !stateLock.withLock({ closed }) else { return false }
            return data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return true }
                var sent = 0
                while sent < raw.count {
                    let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                    if n > 0 {
                        sent += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        return false
                    }
                }
                return true
            }
        }
    }

    @discardableResult
    func close() -> Int {
        let shouldClose: Bool
        let removedSessions: [VideoToolboxBridge.StreamSession]
        stateLock.lock()
        shouldClose = !closed
        closed = true
        removedSessions = Array(streams.values)
        streams.removeAll()
        stateLock.unlock()

        for session in removedSessions {
            session.decoder?.invalidate()
            session.encoder?.invalidate()
        }
        if shouldClose {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        return removedSessions.count
    }
}

// MARK: - Buffered Framed Stream Reader

private struct FramedStreamReader {
    enum Result {
        case packet(VTHeader, Data)
        case invalidPayloadLength(VTHeader)
        case eof
        case readError(Int32)
    }

    let fd: Int32
    private var buffer = Data()
    private var readOffset = 0
    private var scratch = [UInt8](repeating: 0, count: 65_536)

    init(fd: Int32) {
        self.fd = fd
        self.buffer.reserveCapacity(131_072)
    }

    private var available: Int { buffer.count - readOffset }

    mutating func nextPacket() -> Result {
        // 1. Align on the 4-byte little-endian magic header (`VT_PACKET_MAGIC`).
        //    This allows clean recovery if a guest process crashed mid-write over
        //    the persistent virtio-serial channel.
        while true {
            if case .failure(let err) = fill(atLeast: VTProtocolConstants.headerSize) {
                return err
            }

            let aligned = buffer.withUnsafeBytes { raw -> Int? in
                let slice = raw.baseAddress!.advanced(by: readOffset).assumingMemoryBound(to: UInt8.self)
                let magic = VTProtocolConstants.magicBytes
                if slice[0] == magic[0] && slice[1] == magic[1] && slice[2] == magic[2] && slice[3] == magic[3] {
                    return 0
                }
                // Scan forward for the magic sequence.
                let limit = available - 4
                guard limit >= 1 else { return nil }
                for offset in 1...limit {
                    if slice[offset] == magic[0] &&
                        slice[offset + 1] == magic[1] &&
                        slice[offset + 2] == magic[2] &&
                        slice[offset + 3] == magic[3] {
                        return offset
                    }
                }
                return nil
            }

            if let shift = aligned {
                if shift > 0 {
                    consume(shift)
                    continue
                }
                break
            } else {
                // Keep the last 3 bytes in case the magic straddles the buffer boundary.
                consume(max(1, available - 3))
            }
        }

        // 2. Parse the 28-byte header.
        guard let header = buffer.withUnsafeBytes({ raw -> VTHeader? in
            let sub = UnsafeRawBufferPointer(
                start: raw.baseAddress!.advanced(by: readOffset),
                count: VTProtocolConstants.headerSize
            )
            return VTHeader.deserialize(from: sub)
        }) else {
            return .eof
        }
        consume(VTProtocolConstants.headerSize)

        // 3. Validate protocol version and payload size before allocating.
        guard header.version == VTProtocolConstants.version else {
            return nextPacket()
        }
        guard header.payloadLength <= VTProtocolConstants.maxPayloadLength else {
            return .invalidPayloadLength(header)
        }

        let payloadLen = Int(header.payloadLength)
        if payloadLen == 0 {
            return .packet(header, Data())
        }

        // 4. Read exact payload bytes.
        if case .failure(let err) = fill(atLeast: payloadLen) {
            return err
        }

        let payload = buffer.subdata(in: readOffset..<(readOffset + payloadLen))
        consume(payloadLen)
        return .packet(header, payload)
    }

    private enum FillStatus {
        case ok
        case failure(Result)
    }

    private mutating func fill(atLeast needed: Int) -> FillStatus {
        while available < needed {
            compactIfNeeded()
            let n = scratch.withUnsafeMutableBytes { buf in
                Darwin.recv(fd, buf.baseAddress!, buf.count, 0)
            }
            if n > 0 {
                buffer.append(contentsOf: scratch[0..<n])
            } else if n == 0 {
                return .failure(.eof)
            } else if errno == EINTR {
                continue
            } else {
                return .failure(.readError(errno))
            }
        }
        return .ok
    }

    private mutating func consume(_ count: Int) {
        readOffset += count
        if readOffset >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 65_536 && readOffset * 2 >= buffer.count {
            compactIfNeeded()
        }
    }

    private mutating func compactIfNeeded() {
        guard readOffset > 0 else { return }
        if readOffset >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
        } else {
            buffer.removeSubrange(0..<readOffset)
        }
        readOffset = 0
    }
}
