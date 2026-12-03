// Mac Android Subsystem - Shared-memory backing pool for raw RGBA_8888 display
// streaming (`display_shm.bin` <-> QEMU NVDIMM <-> Android /dev/block/pmem*).
//
// `Subsystem` initializes and formats the file read-write before launching QEMU;
// each `AndroidAppHost` process opens the exact same file read-only via mmap so
// Metal can render directly from the shared memory with zero inter-process copies.
//
// Licensed under the GNU General Public License v3 or later.

import Darwin
import Foundation

final class MASDisplayShmPool: @unchecked Sendable {
    enum PoolError: Error, LocalizedError {
        case openFailed(String, Int32)
        case truncateFailed(Int32)
        case mmapFailed(Int32)
        case invalidHeader(String)

        var errorDescription: String? {
            switch self {
            case .openFailed(let p, let e): return "Failed to open display SHM \(p): errno \(e)"
            case .truncateFailed(let e): return "Failed to size display SHM file: errno \(e)"
            case .mmapFailed(let e): return "Failed to mmap display SHM: errno \(e)"
            case .invalidHeader(let msg): return "Invalid display SHM header: \(msg)"
            }
        }
    }

    static var fileURL: URL {
        SubsystemPaths.support.appendingPathComponent("display_shm.bin")
    }

    let url: URL
    let readOnly: Bool
    let regionSize: Int
    let slotOffset: Int
    let slotSize: Int
    let slotCount: Int

    private let lock = NSLock()
    private var fd: Int32 = -1
    private var basePtr: UnsafeMutableRawPointer?

    /// Creates and formats `display_shm.bin` for QEMU (`Subsystem` host side).
    init(
        url: URL = MASDisplayShmPool.fileURL,
        regionSize: Int = MASDisplayConstants.shmRegionSize,
        slotOffset: Int = MASDisplayConstants.shmSlotOffset,
        slotSize: Int = MASDisplayConstants.shmSlotSize,
        slotCount: Int = MASDisplayConstants.shmSlotCount
    ) throws {
        self.url = url
        self.readOnly = false
        self.regionSize = regionSize
        self.slotOffset = slotOffset
        self.slotSize = slotSize
        self.slotCount = slotCount

        let parent = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let rawFD = Darwin.open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard rawFD >= 0 else { throw PoolError.openFailed(url.path, errno) }
        chmod(url.path, 0o600)

        if ftruncate(rawFD, off_t(regionSize)) != 0 {
            let e = errno
            Darwin.close(rawFD)
            throw PoolError.truncateFailed(e)
        }

        let ptr = mmap(nil, regionSize, PROT_READ | PROT_WRITE, MAP_SHARED, rawFD, 0)
        guard ptr != MAP_FAILED, let mapped = ptr else {
            let e = errno
            Darwin.close(rawFD)
            throw PoolError.mmapFailed(e)
        }

        self.fd = rawFD
        self.basePtr = mapped
        writeHeader(to: mapped)
    }

    /// Opens an existing formatted `display_shm.bin` read-only (`AndroidAppHost`).
    init(readOnlyURL url: URL) throws {
        self.url = url
        self.readOnly = true

        let rawFD = open(url.path, O_RDONLY)
        guard rawFD >= 0 else { throw PoolError.openFailed(url.path, errno) }
        _ = fcntl(rawFD, F_SETFD, FD_CLOEXEC)

        var st = stat()
        guard fstat(rawFD, &st) == 0, st.st_size >= Int64(MASDisplayConstants.shmHeaderSize) else {
            let e = errno
            Darwin.close(rawFD)
            throw PoolError.openFailed(url.path, e)
        }
        let fileLen = Int(st.st_size)

        let ptr = mmap(nil, fileLen, PROT_READ, MAP_SHARED, rawFD, 0)
        guard ptr != MAP_FAILED, let mapped = ptr else {
            let e = errno
            Darwin.close(rawFD)
            throw PoolError.mmapFailed(e)
        }

        let hdrData = Data(bytes: mapped, count: MASDisplayConstants.shmHeaderSize)
        let magic = hdrData.masLE32(0)
        let version = hdrData.masLE32(4)
        let rSize = Int(hdrData.masLE32(8))
        let sOffset = Int(hdrData.masLE32(12))
        let sSize = Int(hdrData.masLE32(16))
        let sCount = Int(hdrData.masLE32(20))

        guard magic == MASDisplayConstants.shmMagic,
              version == MASDisplayConstants.shmVersion,
              rSize > 0, rSize <= fileLen,
              sCount > 0, sSize > 0,
              sOffset + sCount * sSize <= rSize else {
            munmap(mapped, fileLen)
            Darwin.close(rawFD)
            throw PoolError.invalidHeader(String(format: "magic=0x%08x v=%u count=%d size=%d", magic, version, sCount, sSize))
        }

        self.fd = rawFD
        self.basePtr = mapped
        self.regionSize = rSize
        self.slotOffset = sOffset
        self.slotSize = sSize
        self.slotCount = sCount
    }

    deinit {
        close(unlinkFile: false)
    }

    /// Raw pointer to the mapped region base (page-aligned, suitable for Metal `makeBuffer(bytesNoCopy:)`).
    var mappedBasePointer: UnsafeMutableRawPointer? {
        lock.withLock { basePtr }
    }

    /// Byte offset of slot `index` from `mappedBasePointer`, or `nil` if out of bounds.
    func byteOffset(forSlot index: Int) -> Int? {
        guard index >= 0 && index < slotCount else { return nil }
        return slotOffset + index * slotSize
    }

    /// Bounds-checked read access to a slot's raw bytes.
    func withSlotBytes<T>(index: Int, byteCount: Int, _ body: (UnsafeRawBufferPointer) -> T) -> T? {
        guard let offset = byteOffset(forSlot: index),
              byteCount >= 0, byteCount <= slotSize else { return nil }
        return lock.withLock {
            guard let base = basePtr else { return nil }
            let buf = UnsafeRawBufferPointer(start: base.advanced(by: offset), count: byteCount)
            return body(buf)
        }
    }

    func close(unlinkFile: Bool) {
        lock.withLock {
            if let ptr = basePtr {
                munmap(ptr, regionSize)
                basePtr = nil
            }
            if fd >= 0 {
                Darwin.close(fd)
                fd = -1
            }
        }
        if unlinkFile && !readOnly {
            unlink(url.path)
        }
    }

    private func writeHeader(to ptr: UnsafeMutableRawPointer) {
        let clearBytes = slotOffset >= 8192 ? 8192 : MASDisplayConstants.shmHeaderSize
        memset(ptr, 0, clearBytes)
        var hdr = Data(capacity: MASDisplayConstants.shmHeaderSize)
        hdr.masAppendLE(MASDisplayConstants.shmMagic)
        hdr.masAppendLE(MASDisplayConstants.shmVersion)
        hdr.masAppendLE(UInt32(regionSize))
        hdr.masAppendLE(UInt32(slotOffset))
        hdr.masAppendLE(UInt32(slotSize))
        hdr.masAppendLE(UInt32(slotCount))
        hdr.masAppendLE(UInt32(1)) // flags: active
        while hdr.count < MASDisplayConstants.shmHeaderSize {
            hdr.append(0)
        }
        hdr.withUnsafeBytes { raw in
            memcpy(ptr, raw.baseAddress!, MASDisplayConstants.shmHeaderSize)
            // Mirror header at 2 MiB so Linux devdax (/dev/dax*, align=2M, dataoff=2M)
            // sees MASDisplayShmHeader directly at mmap offset 0 while nd_pfn_sb sits
            // harmlessly in the 4 KiB..8 KiB padding region.
            let daxOff = MASDisplayConstants.shmDaxHeaderOffset
            if slotOffset >= daxOff + MASDisplayConstants.shmHeaderSize &&
                daxOff + MASDisplayConstants.shmHeaderSize <= regionSize {
                memcpy(ptr.advanced(by: daxOff), raw.baseAddress!, MASDisplayConstants.shmHeaderSize)
            }
        }
    }
}
