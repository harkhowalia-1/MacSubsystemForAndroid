// Mac Android Subsystem - macOS AVFoundation camera bridge for Android.
//
// Listens on `camera.sock` (attached to QEMU's `com.mas.camera` virtio-serial
// port). Captures NV12 frames from the user's selected Mac camera (built-in
// FaceTime HD, external USB webcam, Continuity Camera, or virtual camera) ONLY
// while an Android app has the camera open and the user has enabled camera
// access in Settings -> System -> Integration.
//
// Licensed under the GNU General Public License v3 or later.

import AVFoundation
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import os

struct CameraDeviceInfo: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let isExternal: Bool
}

@MainActor
final class CameraDeviceCatalog: ObservableObject {
    static let shared = CameraDeviceCatalog()

    @Published private(set) var devices: [CameraDeviceInfo] = []
    @Published private(set) var authorizationStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)

    private var observers: [NSObjectProtocol] = []

    private init() {
        refresh()
        let center = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.refresh()
                    CameraBridge.shared.handleDeviceTopologyChanged()
                }
            })
        }
    }

    func refresh() {
        authorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: Self.discoveryDeviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        devices = session.devices.map { dev in
            CameraDeviceInfo(
                id: dev.uniqueID,
                name: dev.localizedName,
                isExternal: dev.deviceType == .external
            )
        }
    }

    func requestAccessIfNeeded(completion: (@MainActor (Bool) -> Void)? = nil) {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        authorizationStatus = status
        switch status {
        case .authorized:
            refresh()
            completion?(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in
                    self.refresh()
                    completion?(granted)
                }
            }
        default:
            completion?(false)
        }
    }

    nonisolated static var discoveryDeviceTypes: [AVCaptureDevice.DeviceType] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        if #available(macOS 14.0, *) {
            types.append(.continuityCamera)
        }
        if #available(macOS 15.0, *) {
            types.append(.deskViewCamera)
        }
        return types
    }

    nonisolated static func resolveDevice(preferredID: String) -> AVCaptureDevice? {
        if !preferredID.isEmpty, let exact = AVCaptureDevice(uniqueID: preferredID) {
            return exact
        }
        if let def = AVCaptureDevice.default(for: .video) {
            return def
        }
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: discoveryDeviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        return session.devices.first
    }
}

final class CameraBridge: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    static let shared = CameraBridge()
    static let virtioPortName = "com.mas.camera"

    static var guestSocketURL: URL {
        let preferred = SubsystemPaths.support.appendingPathComponent("camera.sock")
        if preferred.path.utf8.count < 100 { return preferred }
        return SubsystemPaths.runtime.appendingPathComponent("camera.sock")
    }

    private static let logger = Logger(subsystem: "io.github.harkhowalia1.msa", category: "CameraBridge")

    private let lock = NSLock()
    private let captureQueue = DispatchQueue(label: "mas.camera.capture", qos: .userInteractive)
    private let txQueue = DispatchQueue(label: "mas.camera.tx", qos: .userInteractive)

    private var running = false
    private var listenFD: Int32 = -1
    private var clientFD: Int32 = -1
    private var acceptThread: Thread?

    private var cameraEnabled = false
    private var preferredDeviceID = ""
    private var guestStreaming = false
    private var requestedWidth: UInt32 = MAS_CAM_DEFAULT_WIDTH
    private var requestedHeight: UInt32 = MAS_CAM_DEFAULT_HEIGHT
    private var txSeq: UInt32 = 1

    // Single-slot latest-frame coalescing so stale frames never pile up in the socket.
    private var pendingFramePacket: Data?
    private var frameDrainScheduled = false

    // Accessed strictly on captureQueue.
    private var captureSession: AVCaptureSession?
    private var activeDeviceID: String?

    private override init() {
        super.init()
    }

    // MARK: - Lifecycle

    func start(socketURL: URL = CameraBridge.guestSocketURL) throws {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        lock.unlock()

        let fd = try bindUnixSocket(at: socketURL)
        lock.lock()
        listenFD = fd
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
        thread.name = "mas.camera.accept"
        thread.qualityOfService = .userInteractive
        acceptThread = thread
        thread.start()

        Self.logger.info("Started CameraBridge on \(socketURL.path, privacy: .public)")
    }

    func stop() {
        let (lfd, cfd): (Int32, Int32) = lock.withLock {
            running = false
            guestStreaming = false
            pendingFramePacket = nil
            let l = listenFD
            let c = clientFD
            listenFD = -1
            clientFD = -1
            return (l, c)
        }
        if cfd >= 0 {
            Darwin.shutdown(cfd, SHUT_RDWR)
            Darwin.close(cfd)
        }
        if lfd >= 0 {
            Darwin.shutdown(lfd, SHUT_RDWR)
            Darwin.close(lfd)
        }
        stopCaptureAsync()
        try? FileManager.default.removeItem(at: Self.guestSocketURL)
        Self.logger.info("Stopped CameraBridge")
    }

    func updateConfiguration(enabled: Bool, deviceID: String) {
        let shouldStream: Bool = lock.withLock {
            cameraEnabled = enabled
            preferredDeviceID = deviceID
            return enabled && guestStreaming
        }
        sendStatusPacket()
        if shouldStream {
            ensureCaptureRunning(preferredID: deviceID)
        } else {
            stopCaptureAsync()
        }
    }

    func handleDeviceTopologyChanged() {
        let (enabled, streaming, deviceID): (Bool, Bool, String) = lock.withLock {
            (cameraEnabled, guestStreaming, preferredDeviceID)
        }
        sendStatusPacket()
        if enabled && streaming {
            ensureCaptureRunning(preferredID: deviceID)
        }
    }

    // MARK: - Socket Accept & Read Loop

    private func acceptLoop(listenFD: Int32) {
        while lock.withLock({ running }) {
            var addr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let cfd = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &len)
                }
            }
            if cfd < 0 {
                if errno == EINTR { continue }
                if !lock.withLock({ running }) { break }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }

            _ = fcntl(cfd, F_SETFD, FD_CLOEXEC)
            var yes: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            var sndBuf: Int32 = 4 * 1024 * 1024
            setsockopt(cfd, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))

            let oldClient: Int32 = lock.withLock {
                let prev = clientFD
                clientFD = cfd
                guestStreaming = false
                pendingFramePacket = nil
                return prev
            }
            if oldClient >= 0 {
                Darwin.shutdown(oldClient, SHUT_RDWR)
                Darwin.close(oldClient)
            }

            Self.logger.info("Guest camera HAL connected to CameraBridge")
            sendStatusPacket()
            readLoop(fd: cfd)

            let closedCurrent: Bool = lock.withLock {
                if clientFD == cfd {
                    clientFD = -1
                    guestStreaming = false
                    pendingFramePacket = nil
                    return true
                }
                return false
            }
            Darwin.shutdown(cfd, SHUT_RDWR)
            Darwin.close(cfd)
            if closedCurrent {
                stopCaptureAsync()
            }
            Self.logger.info("Guest camera HAL disconnected from CameraBridge")
        }
    }

    private func readLoop(fd: Int32) {
        let hdrSize = MemoryLayout<mas_cam_hdr_t>.size
        while lock.withLock({ running }) {
            guard let hdrData = readExact(fd: fd, count: hdrSize) else { return }
            let hdr: mas_cam_hdr_t = hdrData.withUnsafeBytes { $0.loadUnaligned(as: mas_cam_hdr_t.self) }
            guard hdr.magic == MAS_CAM_MAGIC, hdr.version == MAS_CAM_VERSION else {
                Self.logger.error("Invalid camera packet magic=0x\(String(hdr.magic, radix: 16), privacy: .public)")
                return
            }
            let payloadLen = Int(hdr.payload_len)
            guard payloadLen <= Int(MAS_CAM_MAX_PAYLOAD) else { return }
            let payload: Data
            if payloadLen > 0 {
                guard let body = readExact(fd: fd, count: payloadLen) else { return }
                payload = body
            } else {
                payload = Data()
            }
            handleGuestPacket(type: hdr.msg_type, seq: hdr.seq, payload: payload)
        }
    }

    private func handleGuestPacket(type: UInt16, seq: UInt32, payload: Data) {
        switch UInt32(type) {
        case MAS_CAM_MSG_PING.rawValue:
            sendControlPacket(type: UInt16(MAS_CAM_MSG_PONG.rawValue), seq: seq, payload: currentInfoPayload())

        case MAS_CAM_MSG_START.rawValue:
            var w = MAS_CAM_DEFAULT_WIDTH
            var h = MAS_CAM_DEFAULT_HEIGHT
            if payload.count >= MemoryLayout<mas_cam_start_t>.size {
                let req: mas_cam_start_t = payload.withUnsafeBytes { $0.loadUnaligned(as: mas_cam_start_t.self) }
                if req.width > 0 { w = req.width }
                if req.height > 0 { h = req.height }
            }
            let (enabled, deviceID): (Bool, String) = lock.withLock {
                guestStreaming = true
                requestedWidth = w
                requestedHeight = h
                return (cameraEnabled, preferredDeviceID)
            }
            Self.logger.info("Guest requested camera START (\(w)x\(h), enabled=\(enabled))")
            if enabled {
                ensureCaptureRunning(preferredID: deviceID)
            }

        case MAS_CAM_MSG_STOP.rawValue:
            lock.withLock {
                guestStreaming = false
                pendingFramePacket = nil
            }
            Self.logger.info("Guest requested camera STOP")
            stopCaptureAsync()

        default:
            break
        }
    }

    // MARK: - AVFoundation Capture

    private func ensureCaptureRunning(preferredID: String) {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor in CameraDeviceCatalog.shared.refresh() }
                guard let self, granted else { return }
                let (enabled, streaming, devID) = self.lock.withLock {
                    (self.cameraEnabled, self.guestStreaming, self.preferredDeviceID)
                }
                if enabled && streaming {
                    self.ensureCaptureRunning(preferredID: devID)
                }
            }
            return
        }
        guard status == .authorized else {
            Self.logger.warning("macOS camera permission not authorized (status=\(status.rawValue))")
            return
        }

        captureQueue.async { [weak self] in
            self?.startOrSwitchCaptureLocked(preferredID: preferredID)
        }
    }

    private func startOrSwitchCaptureLocked(preferredID: String) {
        guard let device = CameraDeviceCatalog.resolveDevice(preferredID: preferredID) else {
            Self.logger.warning("No Mac camera available for capture")
            stopCaptureOnQueue()
            return
        }

        if let session = captureSession, session.isRunning, activeDeviceID == device.uniqueID {
            return
        }

        // Tear down any previous session cleanly before switching devices.
        stopCaptureOnQueue()

        do {
            let input = try AVCaptureDeviceInput(device: device)
            let session = AVCaptureSession()
            session.beginConfiguration()
            if session.canSetSessionPreset(.hd1280x720) {
                session.sessionPreset = .hd1280x720
            } else if session.canSetSessionPreset(.vga640x480) {
                session.sessionPreset = .vga640x480
            }
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                Self.logger.error("Cannot add camera input for \(device.localizedName, privacy: .public)")
                return
            }
            session.addInput(input)

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            ]
            output.setSampleBufferDelegate(self, queue: captureQueue)
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                Self.logger.error("Cannot add AVCaptureVideoDataOutput")
                return
            }
            session.addOutput(output)
            session.commitConfiguration()

            session.startRunning()
            captureSession = session
            activeDeviceID = device.uniqueID
            Self.logger.info("Started AVFoundation capture from '\(device.localizedName, privacy: .public)'")
        } catch {
            Self.logger.error("Failed to open camera '\(device.localizedName, privacy: .public)': \(error.localizedDescription, privacy: .public)")
        }
    }

    private func stopCaptureAsync() {
        captureQueue.async { [weak self] in
            self?.stopCaptureOnQueue()
        }
    }

    private func stopCaptureOnQueue() {
        if let session = captureSession {
            if session.isRunning { session.stopRunning() }
            captureSession = nil
            activeDeviceID = nil
            Self.logger.info("Stopped AVFoundation camera capture")
        }
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let shouldSend = lock.withLock { cameraEnabled && guestStreaming && clientFD >= 0 }
        guard shouldSend, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else { return }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0, (width & 1) == 0, (height & 1) == 0 else { return }

        let srcYStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let srcUVStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let uvHeight = height / 2
        let yBytes = width * height
        let uvBytes = width * uvHeight
        let hdrSize = MemoryLayout<mas_cam_hdr_t>.size
        let frameHdrSize = MemoryLayout<mas_cam_frame_t>.size
        let payloadLen = frameHdrSize + yBytes + uvBytes
        guard payloadLen <= Int(MAS_CAM_MAX_PAYLOAD) else { return }

        let seq: UInt32 = lock.withLock {
            let s = txSeq
            txSeq &+= 1
            return s
        }

        let tsNs = DispatchTime.now().uptimeNanoseconds
        var packet = Data(count: hdrSize + payloadLen)
        packet.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var hdr = mas_cam_hdr_t(
                magic: MAS_CAM_MAGIC,
                version: UInt16(MAS_CAM_VERSION),
                msg_type: UInt16(MAS_CAM_MSG_FRAME.rawValue),
                seq: seq,
                payload_len: UInt32(payloadLen)
            )
            memcpy(base, &hdr, hdrSize)

            var frameHdr = mas_cam_frame_t(
                width: UInt32(width),
                height: UInt32(height),
                y_stride: UInt32(width),
                uv_stride: UInt32(width),
                timestamp_ns: tsNs
            )
            memcpy(base.advanced(by: hdrSize), &frameHdr, frameHdrSize)

            let dstY = base.advanced(by: hdrSize + frameHdrSize)
            if srcYStride == width {
                memcpy(dstY, yBase, yBytes)
            } else {
                for row in 0..<height {
                    memcpy(dstY.advanced(by: row * width), yBase.advanced(by: row * srcYStride), width)
                }
            }

            let dstUV = dstY.advanced(by: yBytes)
            if srcUVStride == width {
                memcpy(dstUV, uvBase, uvBytes)
            } else {
                for row in 0..<uvHeight {
                    memcpy(dstUV.advanced(by: row * width), uvBase.advanced(by: row * srcUVStride), width)
                }
            }
        }

        enqueueFramePacket(packet)
    }

    // MARK: - Packet TX

    private func currentInfoPayload() -> Data {
        let (enabled, preferredID) = lock.withLock { (cameraEnabled, preferredDeviceID) }
        let available = enabled && CameraDeviceCatalog.resolveDevice(preferredID: preferredID) != nil
        var info = mas_cam_info_t(
            enabled: available ? 1 : 0,
            width: MAS_CAM_DEFAULT_WIDTH,
            height: MAS_CAM_DEFAULT_HEIGHT,
            fps: MAS_CAM_DEFAULT_FPS
        )
        return withUnsafeBytes(of: &info) { Data($0) }
    }

    private func sendStatusPacket() {
        let seq: UInt32 = lock.withLock {
            let s = txSeq
            txSeq &+= 1
            return s
        }
        sendControlPacket(type: UInt16(MAS_CAM_MSG_STATUS.rawValue), seq: seq, payload: currentInfoPayload())
    }

    private func sendControlPacket(type: UInt16, seq: UInt32, payload: Data) {
        let hdrSize = MemoryLayout<mas_cam_hdr_t>.size
        var packet = Data(count: hdrSize + payload.count)
        packet.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var hdr = mas_cam_hdr_t(
                magic: MAS_CAM_MAGIC,
                version: UInt16(MAS_CAM_VERSION),
                msg_type: type,
                seq: seq,
                payload_len: UInt32(payload.count)
            )
            memcpy(base, &hdr, hdrSize)
            if !payload.isEmpty {
                payload.withUnsafeBytes { pRaw in
                    if let pBase = pRaw.baseAddress {
                        memcpy(base.advanced(by: hdrSize), pBase, payload.count)
                    }
                }
            }
        }
        txQueue.async { [weak self] in
            guard let self else { return }
            let fd = self.lock.withLock { self.clientFD }
            guard fd >= 0 else { return }
            _ = self.writeAll(fd: fd, data: packet)
        }
    }

    private func enqueueFramePacket(_ packet: Data) {
        let shouldSchedule: Bool = lock.withLock {
            pendingFramePacket = packet
            if frameDrainScheduled { return false }
            frameDrainScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        txQueue.async { [weak self] in
            self?.drainFrames()
        }
    }

    private func drainFrames() {
        while true {
            let (fd, next): (Int32, Data?) = lock.withLock {
                let pkt = pendingFramePacket
                pendingFramePacket = nil
                if pkt == nil { frameDrainScheduled = false }
                return (clientFD, pkt)
            }
            guard let pkt = next else { return }
            guard fd >= 0 else { continue }
            if !writeAll(fd: fd, data: pkt) {
                lock.withLock {
                    pendingFramePacket = nil
                    frameDrainScheduled = false
                }
                return
            }
        }
    }

    // MARK: - Unix Socket Helpers

    private func bindUnixSocket(at url: URL) throws -> Int32 {
        let path = url.path
        var addr = sockaddr_un()
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < maxLen else {
            throw NSError(domain: "CameraBridge", code: Int(ENAMETOOLONG),
                          userInfo: [NSLocalizedDescriptionKey: "Camera socket path too long"])
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        unlink(path)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        addr.sun_family = sa_family_t(AF_UNIX)
        path.withCString { cstr in
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                    strncpy(dst, cstr, maxLen - 1)
                }
            }
        }

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let e = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(e))
        }
        guard Darwin.listen(fd, 4) == 0 else {
            let e = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(e))
        }
        return fd
    }

    private func readExact(fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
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
        return ok ? data : nil
    }

    private func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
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
}
