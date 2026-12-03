// Mac Android Subsystem - Host-side Display & Window Control Bridge.
//
// Listens on two Unix domain sockets (0600 permissions):
//   1. `display.sock`      - QEMU virtio-serial chardev (`com.mas.display`)
//                            connecting to Android's `vendor.mas.display@1.0-service`
//                            / `mas-windowd`.
//   2. `display-host.sock` - Local IPC socket accepted from `AndroidAppHost`
//                            window processes on macOS.
//
// Each connected `AndroidAppHost` gets a unique `windowID` (1, 2, ...). Packets
// from an `AndroidAppHost` are stamped with its `windowID` and forwarded to
// Android; packets from Android (`WINDOW_OPENED`, `FRAME_READY_SHM`,
// `ORIENTATION_CHANGED`, `CLIPBOARD_CHANGED`, `WINDOW_CLOSED`) are routed back
// to the owning `AndroidAppHost` (with `CLIPBOARD_CHANGED` broadcast when
// `windowID == 0`). When an `AndroidAppHost` disconnects, the bridge automatically
// sends `CLOSE_WINDOW` to Android so its virtual display and UHID devices are
// torn down cleanly.
//
// Licensed under the GNU General Public License v3 or later.

import Darwin
import Foundation
import OSLog

final class MASDisplayBridge: @unchecked Sendable {
    static let shared = MASDisplayBridge()

    enum BridgeError: Error, LocalizedError {
        case socketCreationFailed(Int32)
        case socketPathTooLong(String)
        case bindFailed(String, Int32)
        case listenFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .socketCreationFailed(let e): return "socket() failed: errno \(e)"
            case .socketPathTooLong(let p): return "Unix socket path too long: \(p)"
            case .bindFailed(let p, let e): return "bind(\(p)) failed: errno \(e)"
            case .listenFailed(let e): return "listen() failed: errno \(e)"
            }
        }
    }

    /// QEMU virtio-serial chardev socket path (`com.mas.display`).
    static var guestSocketURL: URL {
        let preferred = SubsystemPaths.support.appendingPathComponent("display.sock")
        if preferred.path.utf8.count < 100 { return preferred }
        return SubsystemPaths.runtime.appendingPathComponent("display.sock")
    }

    /// Local host Unix socket path that `AndroidAppHost` windows connect to.
    static var hostSocketURL: URL {
        let preferred = SubsystemPaths.support.appendingPathComponent("display-host.sock")
        if preferred.path.utf8.count < 100 { return preferred }
        return SubsystemPaths.runtime.appendingPathComponent("display-host.sock")
    }

    private static let logger = Logger(subsystem: "io.github.harkhowalia1.msa", category: "MASDisplayBridge")

    private let lock = NSLock()
    private var running = false
    private var guestListenFD: Int32 = -1
    private var hostListenFD: Int32 = -1
    private var activeGuestSocketPath: String?
    private var activeHostSocketPath: String?

    private var guestConnection: SocketPeer?
    private var guestCapabilities: MASDisplayPong?
    private var nextWindowID: UInt32 = 1
    private var hostClients: [UInt32: SocketPeer] = [:]

    var sharedMemoryPool: MASDisplayShmPool?

    private let guestAcceptQueue = DispatchQueue(label: "msa.display.guest.accept", qos: .userInitiated)
    private let hostAcceptQueue = DispatchQueue(label: "msa.display.host.accept", qos: .userInteractive)

    init() {}

    deinit {
        stop()
    }

    var isRunning: Bool {
        lock.withLock { running }
    }

    var isGuestConnected: Bool {
        lock.withLock { guestConnection != nil }
    }

    func start(
        guestSocketURL: URL = MASDisplayBridge.guestSocketURL,
        hostSocketURL: URL = MASDisplayBridge.hostSocketURL
    ) throws {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        lock.unlock()

        let gFD = try createListeningSocket(at: guestSocketURL)
        let hFD: Int32
        do {
            hFD = try createListeningSocket(at: hostSocketURL)
        } catch {
            Darwin.close(gFD)
            unlink(guestSocketURL.path)
            throw error
        }

        lock.withLock {
            guestListenFD = gFD
            hostListenFD = hFD
            activeGuestSocketPath = guestSocketURL.path
            activeHostSocketPath = hostSocketURL.path
            running = true
        }

        Self.logger.info("Listening on guest=\(guestSocketURL.path, privacy: .public) host=\(hostSocketURL.path, privacy: .public)")

        guestAcceptQueue.async { [weak self] in self?.acceptLoop(listenFD: gFD, isGuest: true) }
        hostAcceptQueue.async { [weak self] in self?.acceptLoop(listenFD: hFD, isGuest: false) }
    }

    func stop() {
        let state: (Int32, Int32, String?, String?, SocketPeer?, [SocketPeer]) = lock.withLock {
            let gFD = guestListenFD
            let hFD = hostListenFD
            let gPath = activeGuestSocketPath
            let hPath = activeHostSocketPath
            let guest = guestConnection
            let clients = Array(hostClients.values)
            guestListenFD = -1
            hostListenFD = -1
            activeGuestSocketPath = nil
            activeHostSocketPath = nil
            guestConnection = nil
            guestCapabilities = nil
            hostClients.removeAll()
            running = false
            return (gFD, hFD, gPath, hPath, guest, clients)
        }

        if state.0 >= 0 { Darwin.shutdown(state.0, SHUT_RDWR); Darwin.close(state.0) }
        if state.1 >= 0 { Darwin.shutdown(state.1, SHUT_RDWR); Darwin.close(state.1) }
        state.4?.close()
        for client in state.5 { client.close() }
        if let gPath = state.2 { unlink(gPath) }
        if let hPath = state.3 { unlink(hPath) }
        Self.logger.info("Stopped MASDisplayBridge")
    }

    // MARK: - Socket Setup & Accept Loop

    private func createListeningSocket(at url: URL) throws -> Int32 {
        let path = url.path
        let parent = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        var addr = sockaddr_un()
        let maxPathBytes = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < maxPathBytes else { throw BridgeError.socketPathTooLong(path) }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BridgeError.socketCreationFailed(errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        unlink(path)
        addr.sun_family = sa_family_t(AF_UNIX)
        path.withCString { cstr in
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: maxPathBytes) { dest in
                    strncpy(dest, cstr, maxPathBytes - 1)
                }
            }
        }

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let e = errno
            Darwin.close(fd)
            throw BridgeError.bindFailed(path, e)
        }
        chmod(path, 0o600)

        guard Darwin.listen(fd, 16) == 0 else {
            let e = errno
            Darwin.close(fd)
            unlink(path)
            throw BridgeError.listenFailed(e)
        }
        return fd
    }

    private func acceptLoop(listenFD: Int32, isGuest: Bool) {
        while isRunning {
            var clientAddr = sockaddr_un()
            var addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &addrLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                if !isRunning || errno == EBADF || errno == EINVAL { break }
                usleep(50_000)
                continue
            }
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            var yes: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

            if isGuest {
                let peer = SocketPeer(fd: clientFD)
                let previous: SocketPeer? = lock.withLock {
                    guard running else { return nil }
                    let old = guestConnection
                    guestConnection = peer
                    guestCapabilities = nil
                    return old
                }
                previous?.close()
                guard isRunning else { peer.close(); break }
                Self.logger.info("Android display daemon connected on com.mas.display")
                // Probe guest capabilities immediately.
                _ = peer.send(MASDisplayPacket(msgType: .ping).serialize())
                DispatchQueue(label: "msa.display.guest.read", qos: .userInteractive).async { [weak self] in
                    self?.serveGuest(peer)
                }
            } else {
                let windowID: UInt32? = lock.withLock {
                    guard running else { return nil }
                    let id = nextWindowID
                    nextWindowID &+= 1
                    if nextWindowID == 0 { nextWindowID = 1 }
                    let peer = SocketPeer(fd: clientFD)
                    hostClients[id] = peer
                    return id
                }
                guard let windowID, let peer = lock.withLock({ hostClients[windowID] }) else {
                    Darwin.close(clientFD)
                    continue
                }
                Self.logger.info("AndroidAppHost connected (windowID=\(windowID))")
                DispatchQueue(label: "msa.display.host.\(windowID)", qos: .userInteractive).async { [weak self] in
                    self?.serveHostClient(peer, windowID: windowID)
                }
            }
        }
    }

    // MARK: - Guest Read Loop (Android -> Mac)

    private func serveGuest(_ peer: SocketPeer) {
        defer {
            let clientsToNotify: [SocketPeer] = lock.withLock {
                if guestConnection === peer {
                    guestConnection = nil
                    guestCapabilities = nil
                    return Array(hostClients.values)
                }
                return []
            }
            peer.close()
            for client in clientsToNotify {
                var reasonPayload = Data(capacity: 4)
                reasonPayload.masAppendLE(UInt32(bitPattern: -1))
                _ = client.send(MASDisplayPacket(msgType: .windowClosed, payload: reasonPayload).serialize())
                client.close()
            }
            Self.logger.info("Android display daemon disconnected")
        }

        while isRunning {
            guard let packet = peer.readPacket() else { break }
            guard let msgType = packet.header.messageType else { continue }

            switch msgType {
            case .pong:
                if let pong = MASDisplayPong(payload: packet.payload) {
                    lock.withLock { guestCapabilities = pong }
                    Self.logger.info("Guest display ready: caps=0x\(String(pong.capabilities, radix: 16)) slots=\(pong.shmSlotCount) max=\(pong.maxWidth)x\(pong.maxHeight)")
                }
                // Forward PONG to any host client probing readiness.
                let clients = lock.withLock { Array(hostClients.values) }
                let raw = packet.serialize()
                for client in clients { _ = client.send(raw) }

            case .clipboardChanged:
                if packet.header.windowID != 0 {
                    if let target = lock.withLock({ hostClients[packet.header.windowID] }) {
                        _ = target.send(packet.serialize())
                    }
                } else {
                    let clients = lock.withLock { Array(hostClients.values) }
                    let raw = packet.serialize()
                    for client in clients { _ = client.send(raw) }
                }

            case .windowOpened, .windowClosed, .frameReadyShm, .frameInline, .orientationChanged:
                let wid = packet.header.windowID
                if let target = lock.withLock({ hostClients[wid] }) {
                    if !target.send(packet.serialize()),
                       msgType == .frameReadyShm,
                       let frame = MASDisplayFrameShm(payload: packet.payload) {
                        // Release SHM slot if host window died mid-frame.
                        let rel = MASDisplayReleaseSlot(slotIndex: frame.slotIndex, generation: frame.generation)
                        _ = peer.send(MASDisplayPacket(msgType: .releaseFrameSlot, windowID: wid, payload: rel.serialize()).serialize())
                    }
                } else if msgType == .frameReadyShm,
                          let frame = MASDisplayFrameShm(payload: packet.payload) {
                    // Window already closed: immediately return the SHM slot to Android.
                    let rel = MASDisplayReleaseSlot(slotIndex: frame.slotIndex, generation: frame.generation)
                    _ = peer.send(MASDisplayPacket(msgType: .releaseFrameSlot, windowID: wid, payload: rel.serialize()).serialize())
                }

            default:
                break
            }
        }
    }

    // MARK: - Host Client Read Loop (AndroidAppHost -> Android)

    private func serveHostClient(_ peer: SocketPeer, windowID: UInt32) {
        var opened = false
        defer {
            let guest: SocketPeer? = lock.withLock {
                hostClients.removeValue(forKey: windowID)
                return guestConnection
            }
            peer.close()
            if opened, let guest {
                _ = guest.send(MASDisplayPacket(msgType: .closeWindow, windowID: windowID).serialize())
            }
            Self.logger.info("AndroidAppHost disconnected (windowID=\(windowID))")
        }

        while isRunning {
            guard let packet = peer.readPacket() else { break }
            guard let msgType = packet.header.messageType else { continue }

            // Local PING answered immediately if guest already reported PONG.
            if msgType == .ping {
                if let caps = lock.withLock({ guestCapabilities }) {
                    _ = peer.send(MASDisplayPacket(msgType: .pong, windowID: windowID, payload: caps.serialize()).serialize())
                    continue
                }
                if let guest = lock.withLock({ guestConnection }) {
                    _ = guest.send(MASDisplayPacket(msgType: .ping, windowID: windowID).serialize())
                } else {
                    // Guest daemon not connected yet -> close cleanly so caller falls back to scrcpy.
                    break
                }
                continue
            }

            guard let guest = lock.withLock({ guestConnection }) else {
                // No guest daemon connected -> inform caller window closed with -ENODEV.
                var errPayload = Data(capacity: 4)
                errPayload.masAppendLE(UInt32(bitPattern: -19))
                _ = peer.send(MASDisplayPacket(msgType: .windowClosed, windowID: windowID, payload: errPayload).serialize())
                break
            }

            if msgType == .openWindow { opened = true }
            if msgType == .closeWindow { opened = false }

            // Stamp authoritative windowID so multiple AndroidAppHost windows can never collide.
            var stamped = packet
            stamped.header.windowID = windowID
            if !guest.send(stamped.serialize()) {
                break
            }
        }
    }
}

// MARK: - Thread-safe framed Unix socket peer

private final class SocketPeer: @unchecked Sendable {
    private let fd: Int32
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var closed = false

    init(fd: Int32) {
        self.fd = fd
    }

    func close() {
        let shouldClose: Bool = stateLock.withLock {
            if closed { return false }
            closed = true
            return true
        }
        if shouldClose {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    func send(_ data: Data) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        if stateLock.withLock({ closed }) { return false }
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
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

    func readPacket() -> MASDisplayPacket? {
        guard let hdrBytes = readExact(MASDisplayConstants.headerSize),
              let header = MASDisplayHeader(wireData: hdrBytes) else {
            return nil
        }
        let payloadLen = Int(header.payloadLength)
        let payload: Data
        if payloadLen > 0 {
            guard let body = readExact(payloadLen) else { return nil }
            payload = body
        } else {
            payload = Data()
        }
        return MASDisplayPacket(header: header, payload: payload)
    }

    private func readExact(_ count: Int) -> Data? {
        var buf = Data(count: count)
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var got = 0
            while got < count {
                let n = Darwin.read(fd, base.advanced(by: got), count - got)
                if n > 0 {
                    got += n
                } else if n == 0 {
                    return false
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        return ok ? buf : nil
    }
}
