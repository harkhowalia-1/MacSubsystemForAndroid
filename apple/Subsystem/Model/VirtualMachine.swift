// Mac Android Subsystem - runs Android in QEMU with Apple's Hypervisor framework.
//
// Android (LineageOS's virtio_arm64only target, made for QEMU and UTM) runs as a
// headless arm64 VM at near-native speed. Nobody looks at its main display: each
// Android app gets its own virtual display streamed into its own Mac window. The
// only way in is ADB, forwarded to 127.0.0.1:58526.
//
// The command line follows LineageOS's UTM/QEMU instructions and
// jqssun/android-lineage-qemu's QEMU_OPTS:
//   virt machine + HVF, UEFI (edk2 pflash code + per-VM vars), virtio-blk disks,
//   virtio-net (user mode, adb forwarded), virtio-gpu, intel-hda through Core Audio.
//
// Licensed under the GNU General Public License v3 or later.

import Foundation

final class VirtualMachine: @unchecked Sendable {
    struct Configuration {
        var image: AndroidImage
        var disks: [URL]
        var efiVariables: URL
        var memoryMB: Int
        var cpuCount: Int
        var adbPort: UInt16
        var showDisplay: Bool
        var microphone: Bool
        var hardwareGPU: Bool = true
    }

    enum Failure: LocalizedError {
        case qemuMissing
        case firmwareMissing
        case portInUse(UInt16)
        case launch(String)

        var errorDescription: String? {
            switch self {
            case .qemuMissing: return "QEMU is missing from this copy of \(AppConfig.displayName). Reinstall it (or, for development, run `brew install qemu`)."
            case .firmwareMissing: return "The UEFI firmware (edk2-aarch64-code.fd) is missing."
            case .portInUse(let port): return "Port \(port) on this Mac is already in use, so Android's ADB can't be reached. Quit the program using it (often another Android emulator) and try again."
            case .launch(let detail): return "Android couldn't start: \(detail)"
            }
        }
    }

    let configuration: Configuration
    private let process = Process()
    private var logHandle: FileHandle?
    var onExit: ((Int32) -> Void)?
    var isRunning: Bool { process.isRunning }
    var processIdentifier: pid_t { process.processIdentifier }

    init(configuration: Configuration) {
        self.configuration = configuration
    }

    // MARK: Binaries

    /// QEMU bundled in Contents/Helpers, or Homebrew's for development builds.
    static var qemuSystem: URL? { helper("qemu-system-aarch64") }
    /// QEMU option values escape commas by doubling them.
    static func smbios(_ value: String) -> String { value.replacingOccurrences(of: ",", with: ",,") }

    static var qemuImg: URL? { helper("qemu-img") }

    /// The bundled QEMU is built with SDL audio, which can record; Homebrew's (used by
    /// development builds) isn't, and would refuse to start with `-audiodev sdl`.
    static let hasSDLAudio: Bool = {
        guard let qemu = qemuSystem else { return false }
        let process = Process()
        process.executableURL = qemu
        process.arguments = ["-audiodev", "help"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return false }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return output.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == "sdl" }
    }()

    /// True when this QEMU binary includes `ivshmem-plain` for zero-copy Stage 5
    /// shared-memory frame transfers (gracefully skipped when absent, e.g., stock macOS QEMU).
    static let hasIvshmemPlain: Bool = {
        deviceHelpOutput.contains("\"ivshmem-plain\"")
    }()

    /// True when this QEMU binary includes `nvdimm` (present in stock Homebrew QEMU),
    /// allowing zero-copy 256 MiB host-guest shared memory via `/dev/block/pmem0` (`OF_PMEM`).
    static let hasNvdimm: Bool = {
        deviceHelpOutput.contains("\"nvdimm\"")
    }()

    /// True when either `ivshmem-plain` or `nvdimm` shared-memory transport is available.
    static var hasSharedMemory: Bool { hasIvshmemPlain || hasNvdimm }

    /// True when this QEMU binary includes `virtio-gpu-gl-pci` (virglrenderer + ANGLE Metal).
    static let hasVirtioGpuGL: Bool = {
        deviceHelpOutput.contains("\"virtio-gpu-gl-pci\"")
    }()

    /// True when `virtio-gpu-gl-pci` supports Venus Vulkan pass-through (`venus=true,blob=true`).
    static let hasVenus: Bool = {
        guard hasVirtioGpuGL, let qemu = qemuSystem else { return false }
        let process = Process()
        process.executableURL = qemu
        process.arguments = ["-device", "virtio-gpu-gl-pci,help"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        guard (try? process.run()) != nil else { return false }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return output.contains("venus=")
    }()

    /// Vulkan ICD manifest for Venus (bundled KosmicKrisp Vulkan-on-Metal, or Homebrew MoltenVK).
    static var vulkanICDURL: URL? {
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("qemu/vulkan/icd.d/libkosmickrisp_icd.json"),
            URL(fileURLWithPath: "/opt/homebrew/etc/vulkan/icd.d/MoltenVK_icd.json"),
            URL(fileURLWithPath: "/usr/local/etc/vulkan/icd.d/MoltenVK_icd.json"),
        ].compactMap { $0 }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// True when hardware 3D GPU acceleration via virtio-gpu-gl is supported by this QEMU build.
    static var hasHardwareGPU: Bool { hasVirtioGpuGL }

    static func usesHardwareGPU(for c: Configuration) -> Bool {
        c.hardwareGPU && hasVirtioGpuGL
    }

    static func usesVenus(for c: Configuration) -> Bool {
        usesHardwareGPU(for: c) && hasVenus && vulkanICDURL != nil
    }

    private static let deviceHelpOutput: String = {
        guard let qemu = qemuSystem else { return "" }
        let process = Process()
        process.executableURL = qemu
        process.arguments = ["-device", "help"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return "" }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return output
    }()

    private static func helper(_ name: String) -> URL? {
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(name)"),
            URL(fileURLWithPath: "/opt/homebrew/bin/\(name)"),
            URL(fileURLWithPath: "/usr/local/bin/\(name)"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static var firmware: URL? {
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("qemu/edk2-aarch64-code.fd"),
            URL(fileURLWithPath: "/opt/homebrew/share/qemu/edk2-aarch64-code.fd"),
            URL(fileURLWithPath: "/usr/local/share/qemu/edk2-aarch64-code.fd"),
        ].compactMap { $0 }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static var logURL: URL { SubsystemPaths.vm.appendingPathComponent("qemu.log") }
    static var consoleURL: URL { SubsystemPaths.vm.appendingPathComponent("console.log") }
    static var pidURL: URL { SubsystemPaths.vm.appendingPathComponent("qemu.pid") }

    // MARK: Launch

    func launch() throws {
        guard let qemu = Self.qemuSystem else { throw Failure.qemuMissing }
        guard let firmware = Self.firmware else { throw Failure.firmwareMissing }
        Self.killStaleInstance()
        guard Self.isPortFree(configuration.adbPort) else { throw Failure.portInUse(configuration.adbPort) }

        try? FileManager.default.removeItem(at: QMPClient.socketURL)
        FileManager.default.createFile(atPath: Self.logURL.path, contents: nil)
        let log = try FileHandle(forWritingTo: Self.logURL)
        logHandle = log
        let arguments = Self.arguments(for: configuration, firmware: firmware)
        var env = ProcessInfo.processInfo.environment
        if Self.usesHardwareGPU(for: configuration) {
            if let icd = Self.vulkanICDURL {
                env["VK_DRIVER_FILES"] = icd.path
                env["VK_ICD_FILENAMES"] = icd.path
            }
            if !configuration.showDisplay {
                env["MAS_QEMU_HEADLESS_COCOA"] = "1"
            } else {
                env.removeValue(forKey: "MAS_QEMU_HEADLESS_COCOA")
            }
            let frameworksDir = qemu.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Frameworks/qemu").path
            if FileManager.default.fileExists(atPath: frameworksDir) {
                let existing = env["DYLD_FALLBACK_LIBRARY_PATH"]
                env["DYLD_FALLBACK_LIBRARY_PATH"] = existing.map { "\(frameworksDir):\($0)" } ?? frameworksDir
            }
        }
        let gpuSummary = Self.usesVenus(for: configuration)
            ? "virtio-gpu-gl Venus (ICD: \(Self.vulkanICDURL?.path ?? "none"), headless=\(!configuration.showDisplay))"
            : (Self.usesHardwareGPU(for: configuration) ? "virtio-gpu-gl virgl" : "virtio-gpu 2D")
        log.write(Data(("# GPU: \(gpuSummary)\nqemu-system-aarch64 " + arguments.joined(separator: " ") + "\n\n").utf8))

        process.executableURL = qemu
        process.arguments = arguments
        process.environment = env
        process.currentDirectoryURL = SubsystemPaths.vm
        process.standardOutput = log
        process.standardError = log
        process.qualityOfService = .userInteractive
        process.terminationHandler = { [weak self] process in
            try? self?.logHandle?.close()
            try? FileManager.default.removeItem(at: Self.pidURL)
            self?.onExit?(process.terminationStatus)
        }
        do {
            try process.run()
        } catch {
            throw Failure.launch(error.localizedDescription)
        }
    }

    /// Ask QEMU to quit (SIGTERM flushes the disks); escalate if it hangs.
    func terminate(after grace: TimeInterval = 8) {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) { [weak self] in
            if self?.process.isRunning == true { kill(pid, SIGKILL) }
        }
    }

    // MARK: Command line

    static func arguments(for c: Configuration, firmware: URL) -> [String] {
        // QEMU's Core Audio backend can't record (max_voices_in = 0); SDL can, and plays too.
        let recording = c.microphone && hasSDLAudio
        let shmFileExists = FileManager.default.fileExists(atPath: VTSharedMemoryPool.fileURL.path)
        let dispShmExists = FileManager.default.fileExists(atPath: MASDisplayShmPool.fileURL.path)
        let useIvshmem = hasIvshmemPlain && shmFileExists
        let useNvdimm = !useIvshmem && hasNvdimm && (shmFileExists || dispShmExists)
        // LineageOS 24's arm64 kernel enables CONFIG_OF_PMEM (Device Tree) rather than
        // CONFIG_ACPI_NFIT, so booting QEMU virt with `nvdimm=on,acpi=off` exposes the
        // VideoToolbox and Display shared memory pools as `/dev/block/pmem0` / `pmem1`.
        let machineArg = useNvdimm ? "virt,nvdimm=on,acpi=off" : "virt"
        let memoryArg = useNvdimm
            ? "\(c.memoryMB)M,slots=3,maxmem=\(c.memoryMB + 768)M"
            : "\(c.memoryMB)"
        var args: [String] = [
            "-name", AppConfig.displayName,
            "-machine", machineArg,
            // What Android reports as the manufacturer and model (instead of "QEMU Virtual Machine").
            "-smbios", "type=1,manufacturer=\(Self.smbios(AppConfig.displayName)),product=\(Self.smbios(AppConfig.deviceName)),family=\(Self.smbios(AppConfig.shortName)),version=\(Self.smbios(AppConfig.version))",
            "-smbios", "type=2,manufacturer=\(Self.smbios(AppConfig.displayName)),product=\(Self.smbios(AppConfig.deviceName))",
            "-accel", "hvf",
            "-cpu", "host",
            "-smp", "\(c.cpuCount)",
            "-m", memoryArg,
            "-nodefaults",
            "-L", firmware.deletingLastPathComponent().path,
            "-pidfile", pidURL.path,
            "-drive", "if=pflash,format=raw,unit=0,readonly=on,file.locking=off,file.filename=\(firmware.path)",
            "-drive", "if=pflash,format=raw,unit=1,file.filename=\(c.efiVariables.path)",
        ]
        for (index, disk) in c.disks.enumerated() {
            args += [
                "-drive", "file=\(disk.path),if=none,id=vd\(index),format=qcow2,discard=unmap,detect-zeroes=unmap",
                "-device", "virtio-blk-pci,drive=vd\(index),bootindex=\(index)",
            ]
        }
        args += [
            "-netdev", "user,id=net0,hostfwd=tcp:127.0.0.1:\(c.adbPort)-:5555",
            // romfile= : UEFI has its own virtio-net driver, so no option ROM is needed.
            "-device", "virtio-net-pci,netdev=net0,romfile=",
            "-device", "virtio-rng-pci",
            // Lets the performance modes hand unused memory back to macOS while Android runs.
            "-device", "virtio-balloon-pci,deflate-on-oom=on",
            "-qmp", "unix:\(QMPClient.socketURL.path),server=on,wait=off",
            // Virtio-serial channels for VideoToolbox MediaCodec and raw SHM display streaming.
            "-device", "virtio-serial-pci,id=virtio-serial0",
            "-chardev", "socket,id=vt_chardev,path=\(Self.smbios(VideoToolboxBridge.socketURL.path)),server=off,reconnect-ms=500",
            "-device", "virtserialport,bus=virtio-serial0.0,chardev=vt_chardev,name=\(VTProtocolConstants.virtioPortName)",
            "-chardev", "socket,id=disp_chardev,path=\(Self.smbios(MASDisplayBridge.guestSocketURL.path)),server=off,reconnect-ms=500",
            "-device", "virtserialport,bus=virtio-serial0.0,chardev=disp_chardev,name=\(MASDisplayConstants.virtioPortName)",
            "-chardev", "socket,id=cam_chardev,path=\(Self.smbios(CameraBridge.guestSocketURL.path)),server=off,reconnect-ms=500",
            "-device", "virtserialport,bus=virtio-serial0.0,chardev=cam_chardev,name=\(CameraBridge.virtioPortName)",
            "-serial", "file:\(consoleURL.path)",
        ]
        if useIvshmem {
            args += [
                "-object", "memory-backend-file,id=vt_shm,share=on,mem-path=\(Self.smbios(VTSharedMemoryPool.fileURL.path)),size=\(VTSharedMemoryPool.defaultRegionSize)",
                "-device", "ivshmem-plain,memdev=vt_shm",
            ]
        } else if useNvdimm {
            if shmFileExists {
                args += [
                    "-object", "memory-backend-file,id=vt_shm,share=on,mem-path=\(Self.smbios(VTSharedMemoryPool.fileURL.path)),size=\(VTSharedMemoryPool.defaultRegionSize)",
                    "-device", "nvdimm,id=nvdimm0,memdev=vt_shm",
                ]
            }
            if dispShmExists {
                args += [
                    "-object", "memory-backend-file,id=disp_shm,share=on,mem-path=\(Self.smbios(MASDisplayShmPool.fileURL.path)),size=\(MASDisplayConstants.shmRegionSize)",
                    "-device", "nvdimm,id=nvdimm1,memdev=disp_shm",
                ]
            }
        }
        args += [
            "-audiodev", recording ? "sdl,id=audio0" : "coreaudio,id=audio0",
            "-device", "intel-hda",
            "-device", recording ? "hda-duplex,audiodev=audio0" : "hda-output,audiodev=audio0",
        ]
        if usesHardwareGPU(for: c) {
            if usesVenus(for: c) {
                // Hardware 3D GPU via virtio-gpu Venus (Vulkan -> Apple Silicon Metal via KosmicKrisp + ANGLE).
                // Pinned at PCI slot 0x0c to match vendor SELinux sysfs_gpu genfs_contexts under acpi=off.
                args += ["-device", "virtio-gpu-gl-pci,addr=0x0c,xres=1080,yres=1920,blob=true,venus=true,hostmem=2048M"]
            } else {
                args += ["-device", "virtio-gpu-gl-pci,addr=0x0c,xres=1080,yres=1920"]
            }
            if c.showDisplay {
                args += [
                    "-display", "cocoa,gl=es,show-cursor=on",
                    "-device", "qemu-xhci,id=usb-bus",
                    "-device", "usb-tablet,bus=usb-bus.0",
                    "-device", "usb-kbd,bus=usb-bus.0",
                ]
            } else {
                // Headless Cocoa EGL Metal context (MAS_QEMU_HEADLESS_COCOA=1 suppresses Dock icon & window).
                args += ["-display", "cocoa,gl=es"]
            }
        } else {
            // The main display only hosts Android's own launcher; app windows use virtual displays.
            args += ["-device", "virtio-gpu-pci,addr=0x0c,xres=1080,yres=1920"]
            if c.showDisplay {
                args += [
                    "-display", "cocoa,show-cursor=on",
                    "-device", "qemu-xhci,id=usb-bus",
                    "-device", "usb-tablet,bus=usb-bus.0",
                    "-device", "usb-kbd,bus=usb-bus.0",
                ]
            } else {
                args += ["-display", "none"]
            }
        }
        return args
    }

    // MARK: Helpers

    /// A QEMU left behind by a crash would hold the disks and the ADB port.
    static func killStaleInstance() {
        guard let text = try? String(contentsOf: pidURL, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return }
        if kill(pid, 0) == 0 {
            kill(pid, SIGTERM)
            for _ in 0..<40 where kill(pid, 0) == 0 { usleep(100_000) }
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
        try? FileManager.default.removeItem(at: pidURL)
    }

    static func isPortFree(_ port: UInt16) -> Bool {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { return false }
        defer { Darwin.close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    /// Reasonable defaults for this Mac: the performance cores and a quarter of the memory.
    static var defaultCPUCount: Int {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &value, &size, nil, 0) == 0, value > 0 {
            return Int(min(value, 8))
        }
        return min(ProcessInfo.processInfo.activeProcessorCount, 4)
    }

    static var defaultMemoryMB: Int {
        let total = Int(ProcessInfo.processInfo.physicalMemory / 1_048_576)
        return max(2048, min(6144, total / 4 / 512 * 512))
    }
}
