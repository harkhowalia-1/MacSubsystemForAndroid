// Mac Android Subsystem - Zero-copy shared-memory ring buffer pool for
// VideoToolbox decoded NV12 output frames (Stage 5, QEMU ivshmem-plain).
//
// Maps a 0600-permission POSIX file via `mmap(..., MAP_SHARED)` so QEMU's
// `memory-backend-file` + `ivshmem-plain` exposes the same physical pages to
// the Android guest PCI BAR 2. VTDecoderSession writes CVPixelBuffer Y/UV
// planes directly into an acquired slot and sends only a 32-byte
// VTOutputFrameShmDescriptor over vt.sock.
//
// Licensed under the GNU General Public License v3 or later.

import Foundation
import os.log

final class VTSharedMemoryPool: @unchecked Sendable {
    enum PoolError: LocalizedError {
        case invalidGeometry
        case openFailed(String, Int32)
        case truncateFailed(Int32)
        case mmapFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .invalidGeometry: return "Shared memory pool geometry exceeds region size"
            case .openFailed(let path, let err): return "Failed to open shm file \(path) (errno \(err))"
            case .truncateFailed(let err): return "Failed to size shm file (errno \(err))"
            case .mmapFailed(let err): return "Failed to mmap shm region (errno \(err))"
            }
        }
    }

    struct AcquiredSlot {
        let slotIndex: UInt32
        let generation: UInt32
        let byteOffset: UInt32
        let capacity: Int
        let pointer: UnsafeMutableRawPointer
    }

    struct Stats: Sendable, Equatable {
        let activeSlots: Int
        let peakSlots: Int
        let totalAllocations: UInt64
        let exhaustionCount: UInt64
    }

    static let defaultRegionSize = Int(VT_SHM_REGION_SIZE)       // 256 MiB (power-of-2 BAR2)
    static let defaultSlotCount = Int(VT_SHM_DEFAULT_SLOTS)      // 16 total slots (12 decode + 4 encode)
    static let defaultEncodeSlotCount = Int(VT_SHM_DEFAULT_ENC_SLOTS) // 4 guest->host encode input slots
    static let defaultSlotSize = Int(VT_SHM_DEFAULT_SLOT_SIZE)   // 15 MiB per slot (fits 4K NV12)

    static var fileURL: URL {
        SubsystemPaths.support.appendingPathComponent("vt_shm.bin")
    }

    let fileURL: URL
    let regionSize: Int
    let dataOffset: Int
    let slotCount: Int
    let decodeSlotCount: Int
    let encodeSlotStart: Int
    let encodeSlotCount: Int
    let slotSize: Int

    private static let logger = Logger(subsystem: "io.github.harkhowalia1.msa", category: "VTSharedMemoryPool")

    private let condition = NSCondition()
    private var fd: Int32 = -1
    private var baseAddress: UnsafeMutableRawPointer?
    private var closed = false

    private var slotInUse: [Bool]
    private var slotGeneration: [UInt32]
    private var slotOwnerStream: [UInt32]
    private var slotAcquiredAtNs: [UInt64]
    private var nextCursor = 0

    private var activeSlots = 0
    private var peakSlots = 0
    private var totalAllocations: UInt64 = 0
    private var exhaustionCount: UInt64 = 0

    init(
        fileURL: URL = VTSharedMemoryPool.fileURL,
        regionSize: Int = VTSharedMemoryPool.defaultRegionSize,
        slotCount: Int = VTSharedMemoryPool.defaultSlotCount,
        slotSize: Int = VTSharedMemoryPool.defaultSlotSize,
        encodeSlotCount: Int? = nil
    ) throws {
        let daxDataOffset = Int(VT_SHM_DAX_DATA_OFFSET)
        let headerOffset = (daxDataOffset + slotCount * slotSize <= regionSize)
            ? daxDataOffset
            : Int(VT_SHM_HEADER_SIZE)
        let encCount = encodeSlotCount ?? (slotCount >= 8 ? VTSharedMemoryPool.defaultEncodeSlotCount : 0)
        guard slotCount > 0, slotSize > 0, encCount >= 0, encCount < slotCount,
              headerOffset + slotCount * slotSize <= regionSize else {
            throw PoolError.invalidGeometry
        }

        self.fileURL = fileURL
        self.regionSize = regionSize
        self.dataOffset = headerOffset
        self.slotCount = slotCount
        self.decodeSlotCount = slotCount - encCount
        self.encodeSlotStart = slotCount - encCount
        self.encodeSlotCount = encCount
        self.slotSize = slotSize
        self.slotInUse = [Bool](repeating: false, count: decodeSlotCount)
        self.slotGeneration = [UInt32](repeating: 0, count: decodeSlotCount)
        self.slotOwnerStream = [UInt32](repeating: 0, count: decodeSlotCount)
        self.slotAcquiredAtNs = [UInt64](repeating: 0, count: decodeSlotCount)

        let parent = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let opened = Darwin.open(fileURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard opened >= 0 else {
            throw PoolError.openFailed(fileURL.path, errno)
        }
        chmod(fileURL.path, 0o600)

        guard ftruncate(opened, off_t(regionSize)) == 0 else {
            let err = errno
            Darwin.close(opened)
            throw PoolError.truncateFailed(err)
        }

        let mapped = mmap(nil, regionSize, PROT_READ | PROT_WRITE, MAP_SHARED, opened, 0)
        guard mapped != MAP_FAILED, let base = mapped else {
            let err = errno
            Darwin.close(opened)
            throw PoolError.mmapFailed(err)
        }

        self.fd = opened
        self.baseAddress = base
        writeHeader(to: base)
        Self.logger.info("Mapped shared memory ring at \(fileURL.path, privacy: .public) (\(regionSize / 1_048_576) MiB, \(slotCount) slots)")
    }

    deinit {
        close(unlinkFile: false)
    }

    var stats: Stats {
        condition.lock()
        defer { condition.unlock() }
        return Stats(
            activeSlots: activeSlots,
            peakSlots: peakSlots,
            totalAllocations: totalAllocations,
            exhaustionCount: exhaustionCount
        )
    }

    /// Acquires a free shared-memory slot for `streamID`, waiting up to `waitTimeout`
    /// if all slots are temporarily held by the guest. Returns `nil` if the frame
    /// exceeds `slotSize` or the pool is exhausted (triggering inline fallback).
    func acquireSlot(
        forStreamID streamID: UInt32,
        requiredBytes: Int,
        waitTimeout: TimeInterval = 0.250
    ) -> AcquiredSlot? {
        guard requiredBytes > 0, requiredBytes <= slotSize else {
            return nil
        }

        condition.lock()
        defer { condition.unlock() }

        let deadline = Date().addingTimeInterval(waitTimeout)
        while !closed, let base = baseAddress {
            for offset in 0..<decodeSlotCount {
                let idx = (nextCursor + offset) % decodeSlotCount
                if !slotInUse[idx] {
                    slotInUse[idx] = true
                    slotGeneration[idx] &+= 1
                    if slotGeneration[idx] == 0 { slotGeneration[idx] = 1 }
                    slotOwnerStream[idx] = streamID
                    slotAcquiredAtNs[idx] = DispatchTime.now().uptimeNanoseconds
                    nextCursor = (idx + 1) % decodeSlotCount

                    activeSlots += 1
                    if activeSlots > peakSlots { peakSlots = activeSlots }
                    totalAllocations += 1

                    let byteOffset = dataOffset + idx * slotSize
                    return AcquiredSlot(
                        slotIndex: UInt32(idx),
                        generation: slotGeneration[idx],
                        byteOffset: UInt32(byteOffset),
                        capacity: slotSize,
                        pointer: base.advanced(by: byteOffset)
                    )
                }
            }

            if Date() >= deadline {
                exhaustionCount += 1
                return nil
            }
            condition.wait(until: deadline)
        }
        return nil
    }

    /// Returns a bounds-checked read-only view of a guest-written encode input slot.
    func withEncodeSlotBytes<R>(
        slotIndex: UInt32,
        byteOffset: UInt32,
        byteLength: UInt32,
        _ body: (UnsafeRawBufferPointer) -> R
    ) -> R? {
        let idx = Int(slotIndex)
        let off = Int(byteOffset)
        let len = Int(byteLength)
        guard encodeSlotCount > 0,
              idx >= encodeSlotStart, idx < slotCount,
              len > 0, len <= slotSize else {
            return nil
        }
        let expectedOffset = dataOffset + idx * slotSize
        guard off == expectedOffset, off + len <= regionSize else {
            return nil
        }
        condition.lock()
        guard !closed, let base = baseAddress else {
            condition.unlock()
            return nil
        }
        let ptr = UnsafeRawBufferPointer(start: base.advanced(by: off), count: len)
        condition.unlock()
        return body(ptr)
    }

    /// Returns the host uptime timestamp (nanoseconds) when `slotIndex` was acquired
    /// (for accurate host-to-guest transfer latency measurement).
    func acquiredTimestampNs(forSlot index: UInt32) -> UInt64 {
        let idx = Int(index)
        guard idx >= 0, idx < decodeSlotCount else { return 0 }
        condition.lock()
        defer { condition.unlock() }
        return slotAcquiredAtNs[idx]
    }

    /// Releases a previously acquired slot after the guest finishes reading it.
    func releaseSlot(index: UInt32, generation: UInt32) {
        let idx = Int(index)
        guard idx >= 0, idx < decodeSlotCount else { return }

        condition.lock()
        if slotInUse[idx] && (generation == 0 || slotGeneration[idx] == generation) {
            slotInUse[idx] = false
            slotOwnerStream[idx] = 0
            activeSlots = max(0, activeSlots - 1)
            condition.broadcast()
        }
        condition.unlock()
    }

    /// Releases all slots owned by `streamID` (called on flush, close, or disconnect).
    func releaseAllSlots(forStreamID streamID: UInt32) {
        condition.lock()
        var releasedAny = false
        for idx in 0..<decodeSlotCount where slotInUse[idx] && slotOwnerStream[idx] == streamID {
            slotInUse[idx] = false
            slotOwnerStream[idx] = 0
            activeSlots = max(0, activeSlots - 1)
            releasedAny = true
        }
        if releasedAny {
            condition.broadcast()
        }
        condition.unlock()
    }

    /// Releases every slot in the pool (called when a client connection closes).
    func releaseAllSlots() {
        condition.lock()
        for idx in 0..<decodeSlotCount {
            slotInUse[idx] = false
            slotOwnerStream[idx] = 0
        }
        activeSlots = 0
        condition.broadcast()
        condition.unlock()
    }

    func close(unlinkFile: Bool = false) {
        condition.lock()
        guard !closed else {
            condition.unlock()
            return
        }
        closed = true
        let mapped = baseAddress
        let opened = fd
        baseAddress = nil
        fd = -1
        activeSlots = 0
        condition.broadcast()
        condition.unlock()

        if let mapped {
            munmap(mapped, regionSize)
        }
        if opened >= 0 {
            Darwin.close(opened)
        }
        if unlinkFile {
            unlink(fileURL.path)
        }
    }

    private func writeHeader(to base: UnsafeMutableRawPointer) {
        let clearBytes = dataOffset >= 8192 ? 8192 : Int(VT_SHM_HEADER_SIZE)
        memset(base, 0, clearBytes)
        var header = VTShmRegionHeader()
        header.magic = VT_SHM_MAGIC.littleEndian
        header.version = VT_SHM_VERSION.littleEndian
        header.region_size = UInt32(regionSize).littleEndian
        header.data_offset = UInt32(dataOffset).littleEndian
        header.slot_count = UInt32(slotCount).littleEndian
        header.slot_size = UInt32(slotSize).littleEndian
        header.encode_slot_start = UInt32(encodeSlotStart).littleEndian
        header.encode_slot_count = UInt32(encodeSlotCount).littleEndian
        Swift.withUnsafeBytes(of: &header) { raw in
            base.copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            // Mirror header at 2 MiB so Linux devdax (/dev/dax*, align=2M, dataoff=2M)
            // sees VTShmRegionHeader directly at mmap offset 0 while nd_pfn_sb sits
            // harmlessly at 4 KiB..8 KiB.
            let daxOff = Int(VT_SHM_DAX_HEADER_OFFSET)
            if dataOffset >= daxOff + raw.count && daxOff + raw.count <= regionSize {
                base.advanced(by: daxOff).copyMemory(from: raw.baseAddress!, byteCount: raw.count)
            }
        }
    }
}
