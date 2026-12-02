// Mac Android Subsystem - AndroidAppHost client for the native raw-SHM display
// bridge (`MASDisplayBridge` <-> `vendor.mas.display@1.0-service` <-> `mas-windowd`).
//
// Connects to the host's local `display-host.sock`, mmaps `display_shm.bin`
// read-only directly inside `AndroidAppHost` (zero pixel copy between Subsystem
// and AndroidAppHost), and exchanges compact framing messages for display
// lifecycle, input injection, clipboard, orientation, and UHID gamepads.
//
// Licensed under the GNU General Public License v3 or later.

import Darwin
import Foundation

final class MASDisplaySession: AndroidWindowSession, @unchecked Sendable {
    struct Configuration: Sendable {
        var package: String
        var width: Int
        var height: Int
        var dpi: Int
        var maxFPS: Int = 60
        var showSoftKeyboard: Bool = false
    }

    enum Failure: LocalizedError {
        case unavailable(String)
        case openRejected(Int32)

        var errorDescription: String? {
            switch self {
            case .unavailable(let reason): return "MAS display bridge unavailable: \(reason)"
            case .openRejected(let code): return "Android display open failed (status \(code))."
            }
        }
    }

    static var defaultHostSocketURL: URL {
        let preferred = SubsystemPaths.support.appendingPathComponent("display-host.sock")
        if preferred.path.utf8.count < 100 { return preferred }
        return SubsystemPaths.runtime.appendingPathComponent("display-host.sock")
    }

    // Callbacks (called on background reader thread).
    var onVideoSize: ((Int, Int) -> Void)?
    var onShmFrame: ((MASDisplayFrameShm, MASDisplayShmPool) -> Void)?
    var onInlineFrame: ((_ width: Int, _ height: Int, _ stride: Int, _ format: MASDisplayPixelFormat, _ data: Data) -> Void)?
    var onClipboard: ((String) -> Void)?
    /// true = landscape, false = portrait, nil = unspecified.
    var onOrientation: ((Bool?) -> Void)?
    var onClose: ((Error?) -> Void)?

    let shmPool: MASDisplayShmPool?

    private let configuration: Configuration
    private let socketURL: URL
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "mas.display.client.write", qos: .userInteractive)
    private var fd: Int32 = -1
    private var closed = false
    private var seq: UInt32 = 1
    private var clipboardSeq: UInt64 = 1
    private var dpi: Int
    private(set) var frameSize: (width: Int, height: Int)

    init(
        configuration: Configuration,
        socketURL: URL = MASDisplaySession.defaultHostSocketURL,
        shmURL: URL = MASDisplayShmPool.fileURL
    ) {
        self.configuration = configuration
        self.socketURL = socketURL
        self.dpi = configuration.dpi
        self.frameSize = (configuration.width, configuration.height)
        self.shmPool = try? MASDisplayShmPool(readOnlyURL: shmURL)
    }

    deinit {
        stop()
    }

    /// Connects to `MASDisplayBridge`, verifies `mas-windowd` is ready via PING/PONG,
    /// opens the Android virtual display, and launches the target app.
    func start(probeTimeoutSeconds: TimeInterval = 0.6) throws {
        let sock = try connectUnixSocket(at: socketURL, timeoutSeconds: probeTimeoutSeconds)
        lock.withLock {
            fd = sock
            closed = false
        }

        // 1. Fast readiness probe so older ROMs fall back to scrcpy immediately.
        guard writeRawSync(fd: sock, data: MASDisplayPacket(msgType: .ping, seq: nextSeq()).serialize()) else {
            stop()
            throw Failure.unavailable("failed to send PING")
        }
        guard let pongPacket = readPacketSync(fd: sock, timeoutSeconds: probeTimeoutSeconds),
              pongPacket.header.messageType == .pong else {
            stop()
            throw Failure.unavailable("mas-windowd did not reply to PING")
        }

        // 2. Open virtual display and launch package.
        var openFlags: UInt32 = 0
        if configuration.showSoftKeyboard { openFlags |= MASDisplayConstants.openFlagShowSoftKeyboard }
        let openReq = MASDisplayOpenWindow(
            width: UInt32(max(configuration.width, 64)),
            height: UInt32(max(configuration.height, 64)),
            dpi: UInt32(max(configuration.dpi, 120)),
            maxFPS: UInt32(max(configuration.maxFPS, 15)),
            openFlags: openFlags,
            packageName: configuration.package
        )
        guard writeRawSync(fd: sock, data: MASDisplayPacket(msgType: .openWindow, seq: nextSeq(), payload: openReq.serialize()).serialize()) else {
            stop()
            throw Failure.unavailable("failed to send OPEN_WINDOW")
        }

        // Wait for WINDOW_OPENED (up to 5s).
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            let remaining = max(0.05, deadline.timeIntervalSinceNow)
            guard let pkt = readPacketSync(fd: sock, timeoutSeconds: remaining) else {
                stop()
                throw Failure.unavailable("timed out waiting for WINDOW_OPENED")
            }
            switch pkt.header.messageType {
            case .windowOpened:
                guard let opened = MASDisplayWindowOpened(payload: pkt.payload) else {
                    stop()
                    throw Failure.unavailable("malformed WINDOW_OPENED")
                }
                guard opened.status == 0 else {
                    stop()
                    throw Failure.openRejected(opened.status)
                }
                let w = Int(opened.width)
                let h = Int(opened.height)
                lock.withLock { frameSize = (w, h) }
                onVideoSize?(w, h)
                startReaderThread(fd: sock)
                return
            case .windowClosed:
                stop()
                throw Failure.unavailable("window closed before opening")
            default:
                continue
            }
        }
        stop()
        throw Failure.unavailable("timed out waiting for WINDOW_OPENED")
    }

    func stop() {
        let sock: Int32 = lock.withLock {
            if closed { return -1 }
            closed = true
            let s = fd
            fd = -1
            return s
        }
        if sock >= 0 {
            _ = writeRawSync(fd: sock, data: MASDisplayPacket(msgType: .closeWindow, seq: nextSeq()).serialize())
            Darwin.shutdown(sock, SHUT_RDWR)
            Darwin.close(sock)
        }
    }

    func releaseFrameSlot(index: UInt32, generation: UInt32) {
        let payload = MASDisplayReleaseSlot(slotIndex: index, generation: generation).serialize()
        sendPacket(MASDisplayPacket(msgType: .releaseFrameSlot, seq: nextSeq(), payload: payload))
    }

    // MARK: - AndroidWindowSession

    func injectKey(_ action: AndroidKeyAction, keycode: Int32, repeat count: Int32, metaState: Int32) {
        let payload = MASDisplayKey(action: action.rawValue, keycode: keycode, repeatCount: count, metaState: metaState).serialize()
        sendPacket(MASDisplayPacket(msgType: .injectKey, seq: nextSeq(), payload: payload))
    }

    func injectText(_ text: String) {
        var remaining = Substring(text)
        while !remaining.isEmpty {
            var piece = remaining.prefix(100)
            while piece.utf8.count > 300 { piece = piece.dropLast() }
            remaining = remaining.dropFirst(piece.count)
            sendPacket(MASDisplayPacket(msgType: .injectText, seq: nextSeq(), payload: Data(String(piece).utf8)))
        }
    }

    func injectTouch(_ action: AndroidTouchAction, x: Int, y: Int, pointer: UInt64,
                     pressure: Float, actionButton: UInt32, buttons: UInt32) {
        let size = lock.withLock { frameSize }
        guard size.width > 0, size.height > 0 else { return }
        let pU16: UInt16 = pressure >= 1 ? 0xffff : UInt16(max(0, pressure) * 65535)
        let payload = MASDisplayTouch(
            action: action.rawValue,
            pressureU16: pU16,
            pointerID: pointer,
            x: Int32(clamping: x),
            y: Int32(clamping: y),
            width: UInt16(clamping: size.width),
            height: UInt16(clamping: size.height),
            actionButton: actionButton,
            buttons: buttons
        ).serialize()
        sendPacket(MASDisplayPacket(msgType: .injectTouch, seq: nextSeq(), payload: payload))
    }

    func injectScroll(x: Int, y: Int, hScroll: Float, vScroll: Float, buttons: UInt32) {
        let size = lock.withLock { frameSize }
        guard size.width > 0, size.height > 0 else { return }
        func fixed(_ value: Float) -> Int16 {
            let clamped = max(-1, min(1, value / 16))
            return clamped >= 1 ? Int16.max : Int16(clamped * 32768)
        }
        let payload = MASDisplayScroll(
            x: Int32(clamping: x),
            y: Int32(clamping: y),
            width: UInt16(clamping: size.width),
            height: UInt16(clamping: size.height),
            hScrollI16: fixed(hScroll),
            vScrollI16: fixed(vScroll),
            buttons: buttons
        ).serialize()
        sendPacket(MASDisplayPacket(msgType: .injectScroll, seq: nextSeq(), payload: payload))
    }

    func backOrScreenOn(_ action: AndroidKeyAction) {
        var payload = Data(capacity: 4)
        payload.append(action.rawValue)
        payload.append(contentsOf: [0, 0, 0])
        sendPacket(MASDisplayPacket(msgType: .backOrScreenOn, seq: nextSeq(), payload: payload))
    }

    func requestCopy(cut: Bool) {
        var payload = Data(capacity: 4)
        payload.append(cut ? 1 : 0)
        payload.append(contentsOf: [0, 0, 0])
        sendPacket(MASDisplayPacket(msgType: .requestCopy, seq: nextSeq(), payload: payload))
    }

    func setClipboard(_ text: String, paste: Bool) {
        let seqNum: UInt64 = lock.withLock {
            let s = clipboardSeq
            clipboardSeq &+= 1
            return s
        }
        let bytes = Data(text.utf8)
        var payload = Data(capacity: 12 + bytes.count)
        payload.masAppendLE(seqNum)
        payload.append(paste ? 1 : 0)
        payload.append(contentsOf: [0, 0, 0])
        payload.append(bytes)
        sendPacket(MASDisplayPacket(msgType: .setClipboard, seq: nextSeq(), payload: payload))
    }

    func startApp(_ name: String) {
        sendPacket(MASDisplayPacket(msgType: .startApp, seq: nextSeq(), payload: Data(name.utf8)))
    }

    func resetVideo() {
        // Raw SHM frames are self-contained keyframes; nothing to reset.
    }

    func uhidCreate(id: UInt16, vendorID: UInt16, productID: UInt16, name: String, reportDescriptor: Data) {
        let nameBytes = Data(name.utf8.prefix(127))
        var payload = Data(capacity: 12 + nameBytes.count + reportDescriptor.count)
        payload.masAppendLE(id)
        payload.masAppendLE(vendorID)
        payload.masAppendLE(productID)
        payload.masAppendLE(UInt16(nameBytes.count))
        payload.masAppendLE(UInt16(reportDescriptor.count))
        payload.masAppendLE(UInt16(0))
        payload.append(nameBytes)
        payload.append(reportDescriptor)
        sendPacket(MASDisplayPacket(msgType: .uhidCreate, seq: nextSeq(), payload: payload))
    }

    func uhidInput(id: UInt16, report: Data) {
        var payload = Data(capacity: 4 + report.count)
        payload.masAppendLE(id)
        payload.masAppendLE(UInt16(report.count))
        payload.append(report)
        sendPacket(MASDisplayPacket(msgType: .uhidInput, seq: nextSeq(), payload: payload))
    }

    func uhidDestroy(id: UInt16) {
        var payload = Data(capacity: 4)
        payload.masAppendLE(id)
        payload.masAppendLE(UInt16(0))
        sendPacket(MASDisplayPacket(msgType: .uhidDestroy, seq: nextSeq(), payload: payload))
    }

    func resizeDisplay(width: Int, height: Int) {
        let clampedW = max(64, min(width, Int(MASDisplayConstants.maxWidth)))
        let clampedH = max(64, min(height, Int(MASDisplayConstants.maxHeight)))
        let payload = MASDisplayResize(width: UInt32(clampedW), height: UInt32(clampedH), dpi: UInt32(dpi)).serialize()
        sendPacket(MASDisplayPacket(msgType: .resizeWindow, seq: nextSeq(), payload: payload))
    }

    // MARK: - Reader & Socket Helpers

    private func startReaderThread(fd sock: Int32) {
        let thread = Thread { [weak self] in
            while let self {
                guard let pkt = self.readPacketSync(fd: sock, timeoutSeconds: nil) else { break }
                guard let msgType = pkt.header.messageType else { continue }
                switch msgType {
                case .frameReadyShm:
                    guard let frame = MASDisplayFrameShm(payload: pkt.payload) else { continue }
                    let w = Int(frame.width)
                    let h = Int(frame.height)
                    let sizeChanged: Bool = self.lock.withLock {
                        if self.frameSize != (w, h) {
                            self.frameSize = (w, h)
                            return true
                        }
                        return false
                    }
                    if sizeChanged { self.onVideoSize?(w, h) }
                    if let pool = self.shmPool {
                        self.onShmFrame?(frame, pool)
                    } else {
                        self.releaseFrameSlot(index: frame.slotIndex, generation: frame.generation)
                    }

                case .frameInline:
                    guard pkt.payload.count >= 24 else { continue }
                    let w = Int(pkt.payload.masLE32(0))
                    let h = Int(pkt.payload.masLE32(4))
                    let stride = Int(pkt.payload.masLE32(8))
                    let fmt = MASDisplayPixelFormat(rawValue: pkt.payload.masLE32(12)) ?? .rgba8888
                    let pixelStart = pkt.payload.index(pkt.payload.startIndex, offsetBy: 24)
                    let pixels = pkt.payload[pixelStart...]
                    let sizeChanged: Bool = self.lock.withLock {
                        if self.frameSize != (w, h) {
                            self.frameSize = (w, h)
                            return true
                        }
                        return false
                    }
                    if sizeChanged { self.onVideoSize?(w, h) }
                    self.onInlineFrame?(w, h, stride, fmt, Data(pixels))

                case .clipboardChanged:
                    let text = String(decoding: pkt.payload, as: UTF8.self)
                    self.onClipboard?(text)

                case .orientationChanged:
                    if pkt.payload.count >= 4,
                       let orient = MASDisplayOrientation(rawValue: pkt.payload.masLE32(0)) {
                        switch orient {
                        case .landscape: self.onOrientation?(true)
                        case .portrait: self.onOrientation?(false)
                        case .unspecified: self.onOrientation?(nil)
                        }
                    }

                case .windowClosed:
                    self.finish(nil)
                    return

                default:
                    break
                }
            }
            self?.finish(nil)
        }
        thread.name = "mas.display.reader"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func finish(_ error: Error?) {
        let wasClosed: Bool = lock.withLock {
            let prev = closed
            closed = true
            if fd >= 0 {
                Darwin.shutdown(fd, SHUT_RDWR)
                Darwin.close(fd)
                fd = -1
            }
            return prev
        }
        if !wasClosed {
            onClose?(error)
        }
    }

    private func nextSeq() -> UInt32 {
        lock.withLock {
            let s = seq
            seq &+= 1
            return s
        }
    }

    private func sendPacket(_ packet: MASDisplayPacket) {
        let bytes = packet.serialize()
        writeQueue.async { [weak self] in
            guard let self else { return }
            let sock = self.lock.withLock { self.closed ? -1 : self.fd }
            guard sock >= 0 else { return }
            if !self.writeRawSync(fd: sock, data: bytes) {
                self.finish(nil)
            }
        }
    }

    private func connectUnixSocket(at url: URL, timeoutSeconds: TimeInterval) throws -> Int32 {
        let path = url.path
        var addr = sockaddr_un()
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < maxLen else {
            throw Failure.unavailable("socket path too long")
        }
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { throw Failure.unavailable("socket() errno \(errno)") }
        _ = fcntl(sock, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        addr.sun_family = sa_family_t(AF_UNIX)
        path.withCString { cstr in
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dest in
                    strncpy(dest, cstr, maxLen - 1)
                }
            }
        }

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            let e = errno
            Darwin.close(sock)
            throw Failure.unavailable("connect(\(path)) errno \(e)")
        }
        _ = timeoutSeconds
        return sock
    }

    private func writeRawSync(fd sock: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(sock, base.advanced(by: sent), raw.count - sent)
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

    private func readPacketSync(fd sock: Int32, timeoutSeconds: TimeInterval?) -> MASDisplayPacket? {
        guard let hdrBytes = readExactSync(fd: sock, count: MASDisplayConstants.headerSize, timeoutSeconds: timeoutSeconds),
              let header = MASDisplayHeader(wireData: hdrBytes) else {
            return nil
        }
        let len = Int(header.payloadLength)
        if len == 0 { return MASDisplayPacket(header: header, payload: Data()) }
        guard let body = readExactSync(fd: sock, count: len, timeoutSeconds: timeoutSeconds) else {
            return nil
        }
        return MASDisplayPacket(header: header, payload: body)
    }

    private func readExactSync(fd sock: Int32, count: Int, timeoutSeconds: TimeInterval?) -> Data? {
        var buf = Data(count: count)
        let deadline = timeoutSeconds.map { Date().addingTimeInterval($0) }
        let ok = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var got = 0
            while got < count {
                if let deadline {
                    let remMs = Int32(max(1, Int((deadline.timeIntervalSinceNow * 1000.0).rounded())))
                    if deadline.timeIntervalSinceNow <= 0 { return false }
                    var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
                    let pr = Darwin.poll(&pfd, 1, remMs)
                    if pr == 0 { return false }
                    if pr < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                }
                let n = Darwin.read(sock, base.advanced(by: got), count - got)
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
