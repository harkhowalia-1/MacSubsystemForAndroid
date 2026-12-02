/*
 * Mac Android Subsystem - Guest NVDIMM / POSIX SHM writer for raw RGBA_8888
 * display frames (`display_shm.bin` <-> `/dev/block/pmem*`).
 *
 * Automatically discovers the NVDIMM block device carrying `MAS_DISP_SHM_MAGIC`
 * (`'MASD'`), manages the 7-slot (36 MiB/slot) ring with release wakeups, and
 * writes page-aligned source buffers directly via `O_DIRECT pwrite()` (or
 * `memcpy()` when mapped via mmap in host tests / future DAX mode).
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_DISPLAY_SHM_WRITER_H
#define MAS_DISPLAY_SHM_WRITER_H

#include "mas_display_protocol.h"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <mutex>
#include <string>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace mas {
namespace display {

class DisplayShmWriter {
public:
    static constexpr size_t kAlign = 4096;

    DisplayShmWriter() = default;
    ~DisplayShmWriter() { close(); }

    DisplayShmWriter(const DisplayShmWriter&) = delete;
    DisplayShmWriter& operator=(const DisplayShmWriter&) = delete;

    /// Maps an explicit POSIX file (for macOS tests), Linux Device DAX (`/dev/dax0.0..3.0`
    /// zero-copy `MAP_SHARED` mmap), or falls back to `/dev/block/pmem0..3` `O_DIRECT`.
    bool open(const std::string& explicit_path = {}) {
        close();
        if (!explicit_path.empty()) {
            return openMmapFile(explicit_path);
        }
        for (int idx = 0; idx < 4; ++idx) {
            if (openDax(idx)) {
                return true;
            }
        }
#ifdef O_DIRECT
        for (int idx = 0; idx < 4; ++idx) {
            if (openPmemDirect("/dev/block/pmem" + std::to_string(idx))) {
                return true;
            }
        }
#endif
        return false;
    }

    void close() {
        std::lock_guard<std::mutex> lock(ring_mutex_);
        if (base_) {
            ::munmap(base_, mapped_size_);
            base_ = nullptr;
            mapped_size_ = 0;
            base_offset_ = 0;
        }
        if (pmem_fd_ >= 0) {
            ::close(pmem_fd_);
            pmem_fd_ = -1;
        }
        if (scratch_) {
            std::free(scratch_);
            scratch_ = nullptr;
            scratch_cap_ = 0;
        }
        header_ = {};
        slot_in_use_.clear();
        slot_gen_.clear();
        next_slot_ = 0;
        ring_cv_.notify_all();
    }

    bool isOpen() const { return base_ != nullptr || pmem_fd_ >= 0; }
    bool isMmap() const { return base_ != nullptr; }
    bool isDaxMmap() const { return base_ != nullptr && base_offset_ > 0; }
    size_t baseOffset() const { return base_offset_; }
    uint32_t slotCount() const { return header_.slot_count; }
    uint32_t slotSize() const { return header_.slot_size; }

    /// Acquires a free SHM slot (waiting up to `timeout_ms` if all 7 slots are in flight).
    bool acquireSlot(uint32_t* out_slot, uint32_t* out_gen, int timeout_ms = 200) {
        std::unique_lock<std::mutex> lock(ring_mutex_);
        if (slot_in_use_.empty()) return false;
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
        while (true) {
            const size_t n = slot_in_use_.size();
            for (size_t i = 0; i < n; ++i) {
                const size_t idx = (next_slot_ + i) % n;
                if (!slot_in_use_[idx]) {
                    slot_in_use_[idx] = true;
                    slot_gen_[idx] += 1;
                    next_slot_ = (idx + 1) % n;
                    *out_slot = static_cast<uint32_t>(idx);
                    *out_gen = slot_gen_[idx];
                    return true;
                }
            }
            if (ring_cv_.wait_until(lock, deadline) == std::cv_status::timeout) {
                return false;
            }
            if (slot_in_use_.empty()) return false;
        }
    }

    void releaseSlot(uint32_t slot_index, uint32_t generation) {
        std::lock_guard<std::mutex> lock(ring_mutex_);
        if (slot_index < slot_in_use_.size() &&
            slot_in_use_[slot_index] &&
            (generation == 0 || slot_gen_[slot_index] == generation)) {
            slot_in_use_[slot_index] = false;
            ring_cv_.notify_one();
        }
    }

    /// Resets all slot reservations (e.g., after host reconnect).
    void releaseAllSlots() {
        std::lock_guard<std::mutex> lock(ring_mutex_);
        std::fill(slot_in_use_.begin(), slot_in_use_.end(), false);
        ring_cv_.notify_all();
    }

    /// Writes `byte_count` bytes from `src` into `slot_index`.
    /// When `src` is 4096-byte aligned and `src_capacity` >= 4096-rounded `byte_count`
    /// (as with registered memfd buffers), performs a direct zero-copy `O_DIRECT pwrite()`.
    bool writeSlot(uint32_t slot_index,
                   const void* src,
                   size_t byte_count,
                   size_t src_capacity = 0) {
        if (!src || byte_count == 0 || slot_index >= header_.slot_count) return false;
        if (byte_count > header_.slot_size) return false;

        const size_t dst_offset =
            static_cast<size_t>(header_.slot_offset) +
            static_cast<size_t>(slot_index) * static_cast<size_t>(header_.slot_size);
        if (dst_offset + byte_count > header_.region_size) return false;

        if (base_) {
            if (dst_offset < base_offset_) return false;
            const size_t rel_off = dst_offset - base_offset_;
            if (rel_off + byte_count > mapped_size_) return false;
            std::memcpy(base_ + rel_off, src, byte_count);
            std::atomic_thread_fence(std::memory_order_release);
            return true;
        }

        if (pmem_fd_ < 0) return false;

        const size_t aligned_len = (byte_count + kAlign - 1) & ~(kAlign - 1);
        if (dst_offset + aligned_len > header_.region_size) return false;

        const uintptr_t src_addr = reinterpret_cast<uintptr_t>(src);
        const bool direct_src_ok =
            ((src_addr & (kAlign - 1)) == 0) &&
            (src_capacity >= aligned_len);

        const uint8_t* write_ptr = nullptr;
        std::unique_lock<std::mutex> write_lock(write_mutex_, std::defer_lock);

        if (direct_src_ok) {
            write_ptr = static_cast<const uint8_t*>(src);
        } else {
            write_lock.lock();
            if (aligned_len > scratch_cap_) {
                if (scratch_) {
                    std::free(scratch_);
                    scratch_ = nullptr;
                    scratch_cap_ = 0;
                }
                void* mem = nullptr;
                if (::posix_memalign(&mem, kAlign, aligned_len) != 0 || !mem) {
                    return false;
                }
                scratch_ = static_cast<uint8_t*>(mem);
                scratch_cap_ = aligned_len;
            }
            std::memcpy(scratch_, src, byte_count);
            if (aligned_len > byte_count) {
                std::memset(scratch_ + byte_count, 0, aligned_len - byte_count);
            }
            write_ptr = scratch_;
        }

        size_t written = 0;
        while (written < aligned_len) {
            const ssize_t n = ::pwrite(
                pmem_fd_,
                write_ptr + written,
                aligned_len - written,
                static_cast<off_t>(dst_offset + written));
            if (n <= 0) {
                if (n < 0 && errno == EINTR) continue;
                return false;
            }
            written += static_cast<size_t>(n);
        }
        return true;
    }

private:
    bool validateHeader(const MASDisplayShmHeader& hdr, size_t backing_size) {
        if (hdr.magic != MAS_DISP_SHM_MAGIC || hdr.version != MAS_DISP_SHM_VERSION) return false;
        if (hdr.slot_count == 0 || hdr.slot_size == 0) return false;
        if (hdr.region_size > backing_size) return false;
        const uint64_t end = static_cast<uint64_t>(hdr.slot_offset) +
                             static_cast<uint64_t>(hdr.slot_count) * hdr.slot_size;
        if (end > hdr.region_size) return false;
        return true;
    }

    void initRingLocked(const MASDisplayShmHeader& hdr) {
        header_ = hdr;
        slot_in_use_.assign(hdr.slot_count, false);
        slot_gen_.assign(hdr.slot_count, 0u);
        next_slot_ = 0;
    }

    bool openMmapFile(const std::string& path) {
        int fd = ::open(path.c_str(), O_RDWR | O_CLOEXEC);
        if (fd < 0) return false;
        struct stat st{};
        if (::fstat(fd, &st) != 0 || st.st_size < static_cast<off_t>(sizeof(MASDisplayShmHeader))) {
            ::close(fd);
            return false;
        }
        const size_t map_len = static_cast<size_t>(st.st_size);
        void* ptr = ::mmap(nullptr, map_len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        ::close(fd);
        if (ptr == MAP_FAILED || !ptr) return false;

        MASDisplayShmHeader hdr{};
        std::memcpy(&hdr, ptr, sizeof(hdr));
        size_t base_off = 0;
        if (hdr.magic == MAS_DISP_SHM_MAGIC && hdr.version == MAS_DISP_SHM_VERSION &&
            hdr.region_size > map_len) {
            base_off = static_cast<size_t>(hdr.region_size) - map_len;
        }
        if (!validateHeader(hdr, map_len + base_off) || hdr.slot_offset < base_off) {
            ::munmap(ptr, map_len);
            return false;
        }

        std::lock_guard<std::mutex> lock(ring_mutex_);
        base_ = static_cast<uint8_t*>(ptr);
        mapped_size_ = map_len;
        base_offset_ = base_off;
        initRingLocked(hdr);
        return true;
    }

    static size_t readDaxDeviceSize(int idx) {
        const std::string candidates[2] = {
            "/sys/bus/dax/devices/dax" + std::to_string(idx) + ".0/size",
            "/sys/class/dax/dax" + std::to_string(idx) + ".0/size",
        };
        for (const auto& path : candidates) {
            FILE* f = std::fopen(path.c_str(), "r");
            if (!f) continue;
            unsigned long long sz = 0;
            const bool ok = (std::fscanf(f, "%llu", &sz) == 1);
            std::fclose(f);
            if (ok && sz >= sizeof(MASDisplayShmHeader)) {
                return static_cast<size_t>(sz);
            }
        }
        return 0;
    }

    bool openDax(int idx) {
        const size_t dax_size = readDaxDeviceSize(idx);
        if (dax_size < sizeof(MASDisplayShmHeader)) return false;

        const std::string dev_path = "/dev/dax" + std::to_string(idx) + ".0";
        int fd = ::open(dev_path.c_str(), O_RDWR | O_CLOEXEC);
        if (fd < 0) return false;

        void* ptr = ::mmap(nullptr, dax_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        ::close(fd);
        if (ptr == MAP_FAILED || !ptr) return false;

        MASDisplayShmHeader hdr{};
        std::memcpy(&hdr, ptr, sizeof(hdr));
        if (hdr.magic != MAS_DISP_SHM_MAGIC || hdr.version != MAS_DISP_SHM_VERSION ||
            hdr.region_size < dax_size) {
            ::munmap(ptr, dax_size);
            return false;
        }
        const size_t base_off = static_cast<size_t>(hdr.region_size) - dax_size;
        if (hdr.slot_offset < base_off || !validateHeader(hdr, static_cast<size_t>(hdr.region_size))) {
            ::munmap(ptr, dax_size);
            return false;
        }

        std::lock_guard<std::mutex> lock(ring_mutex_);
        base_ = static_cast<uint8_t*>(ptr);
        mapped_size_ = dax_size;
        base_offset_ = base_off;
        initRingLocked(hdr);
        return true;
    }

#ifdef O_DIRECT
    bool openPmemDirect(const std::string& path) {
        int fd = ::open(path.c_str(), O_RDWR | O_DIRECT | O_CLOEXEC);
        if (fd < 0) return false;

        void* hdr_buf = nullptr;
        if (::posix_memalign(&hdr_buf, kAlign, kAlign) != 0 || !hdr_buf) {
            ::close(fd);
            return false;
        }
        const ssize_t n = ::pread(fd, hdr_buf, kAlign, 0);
        MASDisplayShmHeader hdr{};
        if (n >= static_cast<ssize_t>(sizeof(hdr))) {
            std::memcpy(&hdr, hdr_buf, sizeof(hdr));
        }
        std::free(hdr_buf);

        if (n < static_cast<ssize_t>(sizeof(hdr)) ||
            !validateHeader(hdr, static_cast<size_t>(hdr.region_size))) {
            ::close(fd);
            return false;
        }

        std::lock_guard<std::mutex> lock(ring_mutex_);
        pmem_fd_ = fd;
        initRingLocked(hdr);
        return true;
    }
#endif

    uint8_t* base_ = nullptr;
    size_t mapped_size_ = 0;
    size_t base_offset_ = 0;
    int pmem_fd_ = -1;
    MASDisplayShmHeader header_{};

    std::mutex ring_mutex_;
    std::condition_variable ring_cv_;
    std::vector<bool> slot_in_use_;
    std::vector<uint32_t> slot_gen_;
    size_t next_slot_ = 0;

    std::mutex write_mutex_;
    uint8_t* scratch_ = nullptr;
    size_t scratch_cap_ = 0;
};

}  // namespace display
}  // namespace mas

#endif  // MAS_DISPLAY_SHM_WRITER_H
