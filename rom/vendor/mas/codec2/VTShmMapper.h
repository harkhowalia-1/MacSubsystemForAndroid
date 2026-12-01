/*
 * Mac Android Subsystem - Guest zero-copy shared-memory mapper (Stage 5).
 *
 * Maps or directly reads decoded NV12 frames from one of:
 *   1. An explicit POSIX backing file path (macOS host integration & benchmarks, mmap),
 *   2. QEMU's `ivshmem-plain` PCI BAR 2 (`/sys/bus/pci/devices/<bdf>/resource2`,
 *      vendor 0x1af4 / device 0x1110, mmap), or
 *   3. QEMU's `nvdimm` Device-Tree `OF_PMEM` block device (`/dev/block/pmem0`,
 *      opened with O_RDONLY | O_DIRECT for ~2.9 GB/s direct physical RAM reads
 *      bypassing kernel page cache, zero virtio-serial payload interrupts).
 *
 * Validates the 64-byte VTShmRegionHeader at offset 0 and provides bounds-checked
 * read-only pointers to slot data.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_VT_SHM_MAPPER_H
#define MAS_VT_SHM_MAPPER_H

#include "vt_protocol.h"

#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <mutex>
#include <string>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

namespace mas::codec2 {

class VTShmMapper {
public:
    VTShmMapper() = default;
    ~VTShmMapper() { unmap(); }

    VTShmMapper(const VTShmMapper&) = delete;
    VTShmMapper& operator=(const VTShmMapper&) = delete;

    /// Maps an explicit POSIX file (if non-empty), QEMU `ivshmem-plain` PCI BAR 2,
    /// Linux Device DAX (`/dev/dax0.0..3.0` zero-copy `MAP_SHARED` mmap), or falls
    /// back to NVDIMM `/dev/block/pmem0..3` `O_DIRECT`.
    bool map(const std::string& explicit_path = {}) {
        unmap();
        if (!explicit_path.empty()) {
            return mapMmapFile(explicit_path);
        }
        std::string ivshmem = discoverIvshmemBar2();
        if (!ivshmem.empty() && mapMmapFile(ivshmem)) {
            return true;
        }
        for (int idx = 0; idx < 4; ++idx) {
            if (openDax(idx)) {
                return true;
            }
        }
#ifdef O_DIRECT
        for (int idx = 0; idx < 4; ++idx) {
            std::string dev_path = "/dev/block/pmem" + std::to_string(idx);
            if (openPmemDirect(dev_path.c_str())) {
                return true;
            }
        }
#endif
        return false;
    }

    void unmap() {
        if (base_) {
            ::munmap(const_cast<uint8_t*>(base_), mapped_size_);
            base_ = nullptr;
            mapped_size_ = 0;
            base_offset_ = 0;
        }
        if (pmem_fd_ >= 0) {
            ::close(pmem_fd_);
            pmem_fd_ = -1;
        }
        if (pmem_scratch_) {
            std::free(pmem_scratch_);
            pmem_scratch_ = nullptr;
            pmem_scratch_cap_ = 0;
        }
        if (write_scratch_) {
            std::free(write_scratch_);
            write_scratch_ = nullptr;
            write_scratch_cap_ = 0;
        }
        writable_ = false;
        header_ = {};
    }

    bool isMapped() const { return base_ != nullptr || pmem_fd_ >= 0; }
    bool isWritable() const { return writable_; }
    bool isPmemDirect() const { return pmem_fd_ >= 0; }
    bool isDaxMmap() const { return base_ != nullptr && base_offset_ > 0; }
    size_t baseOffset() const { return base_offset_; }
    const VTShmRegionHeader& header() const { return header_; }
    uint32_t encodeSlotStart() const { return header_.encode_slot_start; }
    uint32_t encodeSlotCount() const { return header_.encode_slot_count; }
    bool hasEncodeRing() const {
        return writable_ &&
               header_.encode_slot_count > 0 &&
               header_.encode_slot_start + header_.encode_slot_count <= header_.slot_count;
    }

    /// Returns a direct read-only pointer into the mmap'd shared memory slot
    /// (DAX / ivshmem / POSIX file mode).
    const uint8_t* slotPointer(uint32_t byte_offset, uint32_t byte_length) const {
        if (!base_ || byte_length == 0) return nullptr;
        if (byte_offset < header_.data_offset || byte_offset < base_offset_) return nullptr;
        if (static_cast<uint64_t>(byte_offset) + byte_length > header_.region_size) {
            return nullptr;
        }
        const size_t rel_off = static_cast<size_t>(byte_offset) - base_offset_;
        if (rel_off + byte_length > mapped_size_) return nullptr;
        std::atomic_thread_fence(std::memory_order_acquire);
        return base_ + rel_off;
    }

    /// Reads/returns a bounds-checked read-only pointer to slot payload data.
    /// In DAX/ivshmem mmap mode this is zero-copy; in NVDIMM `/dev/block/pmem*`
    /// O_DIRECT fallback mode it performs a page-aligned `pread()` into a reusable
    /// 4096-aligned scratch buffer.
    const uint8_t* readSlot(uint32_t byte_offset, uint32_t byte_length) {
        if (byte_length == 0) return nullptr;
        if (byte_offset < header_.data_offset) return nullptr;
        if (static_cast<uint64_t>(byte_offset) + byte_length > header_.region_size) {
            return nullptr;
        }
        if (base_) {
            if (byte_offset < base_offset_) return nullptr;
            const size_t rel_off = static_cast<size_t>(byte_offset) - base_offset_;
            if (rel_off + byte_length > mapped_size_) return nullptr;
            std::atomic_thread_fence(std::memory_order_acquire);
            return base_ + rel_off;
        }
        if (pmem_fd_ < 0) return nullptr;

        constexpr size_t kAlign = 4096u;
        if ((byte_offset % kAlign) != 0) return nullptr;
        const size_t aligned_len = (static_cast<size_t>(byte_length) + (kAlign - 1u)) & ~(kAlign - 1u);
        if (static_cast<uint64_t>(byte_offset) + aligned_len > header_.region_size) {
            return nullptr;
        }

        if (pmem_scratch_cap_ < aligned_len) {
            void* mem = nullptr;
            if (::posix_memalign(&mem, kAlign, aligned_len) != 0 || !mem) {
                return nullptr;
            }
            std::free(pmem_scratch_);
            pmem_scratch_ = static_cast<uint8_t*>(mem);
            pmem_scratch_cap_ = aligned_len;
        }

        size_t total = 0;
        while (total < aligned_len) {
            ssize_t n = ::pread(pmem_fd_,
                                pmem_scratch_ + total,
                                aligned_len - total,
                                static_cast<off_t>(byte_offset + total));
            if (n <= 0) {
                return nullptr;
            }
            total += static_cast<size_t>(n);
        }
        return pmem_scratch_;
    }

    /// Writes raw encode input bytes into a guest->host encode SHM slot.
    /// In mmap mode this is a direct memcpy into shared RAM; in NVDIMM
    /// `/dev/block/pmem0` O_DIRECT mode it performs a page-aligned `pwrite()`
    /// straight into host-shared physical RAM (~2.9 GB/s).
    bool writeSlot(uint32_t slot_index, const uint8_t* data, size_t byte_length, uint32_t* out_offset) {
        if (!hasEncodeRing() || !data || byte_length == 0 || byte_length > header_.slot_size) {
            return false;
        }
        if (slot_index < header_.encode_slot_start ||
            slot_index >= header_.encode_slot_start + header_.encode_slot_count) {
            return false;
        }
        const uint64_t off64 =
            static_cast<uint64_t>(header_.data_offset) +
            static_cast<uint64_t>(slot_index) * header_.slot_size;
        if (off64 + byte_length > header_.region_size) {
            return false;
        }
        const uint32_t byte_offset = static_cast<uint32_t>(off64);

        if (base_) {
            if (byte_offset < base_offset_) return false;
            const size_t rel_off = static_cast<size_t>(byte_offset) - base_offset_;
            if (rel_off + byte_length > mapped_size_) return false;
            std::memcpy(const_cast<uint8_t*>(base_) + rel_off, data, byte_length);
            std::atomic_thread_fence(std::memory_order_release);
            if (out_offset) *out_offset = byte_offset;
            return true;
        }
        if (pmem_fd_ < 0) return false;

        constexpr size_t kAlign = 4096u;
        if ((byte_offset % kAlign) != 0) return false;
        const size_t aligned_len = (byte_length + (kAlign - 1u)) & ~(kAlign - 1u);
        if (off64 + aligned_len > header_.region_size) return false;

        std::lock_guard<std::mutex> lock(write_mutex_);
        if (write_scratch_cap_ < aligned_len) {
            void* mem = nullptr;
            if (::posix_memalign(&mem, kAlign, aligned_len) != 0 || !mem) {
                return false;
            }
            std::free(write_scratch_);
            write_scratch_ = static_cast<uint8_t*>(mem);
            write_scratch_cap_ = aligned_len;
        }
        std::memcpy(write_scratch_, data, byte_length);
        if (aligned_len > byte_length) {
            std::memset(write_scratch_ + byte_length, 0, aligned_len - byte_length);
        }

        size_t total = 0;
        while (total < aligned_len) {
            ssize_t n = ::pwrite(pmem_fd_,
                                 write_scratch_ + total,
                                 aligned_len - total,
                                 static_cast<off_t>(byte_offset + total));
            if (n <= 0) {
                return false;
            }
            total += static_cast<size_t>(n);
        }
        if (out_offset) *out_offset = byte_offset;
        return true;
    }

private:
    static bool validateHeader(const VTShmRegionHeader& hdr, size_t max_region_size) {
        if (hdr.magic != VT_SHM_MAGIC || hdr.version != VT_SHM_VERSION) return false;
        if (hdr.region_size > max_region_size) return false;
        if (hdr.data_offset < VT_SHM_REGION_HEADER_SIZE || hdr.data_offset > hdr.region_size) {
            return false;
        }
        if (hdr.slot_count == 0 || hdr.slot_size == 0) return false;
        if (static_cast<uint64_t>(hdr.data_offset) +
                static_cast<uint64_t>(hdr.slot_count) * hdr.slot_size > hdr.region_size) {
            return false;
        }
        return true;
    }

    bool mapMmapFile(const std::string& target) {
        bool rw = true;
        int fd = ::open(target.c_str(), O_RDWR | O_CLOEXEC);
        if (fd < 0) {
            rw = false;
            fd = ::open(target.c_str(), O_RDONLY | O_CLOEXEC);
        }
        if (fd < 0) return false;

        struct stat st{};
        if (::fstat(fd, &st) != 0 || st.st_size < static_cast<off_t>(VT_SHM_HEADER_SIZE)) {
            ::close(fd);
            return false;
        }

        const size_t map_size = static_cast<size_t>(st.st_size);
        void* ptr = ::mmap(nullptr, map_size, rw ? (PROT_READ | PROT_WRITE) : PROT_READ, MAP_SHARED, fd, 0);
        if ((ptr == MAP_FAILED || !ptr) && rw) {
            rw = false;
            ptr = ::mmap(nullptr, map_size, PROT_READ, MAP_SHARED, fd, 0);
        }
        ::close(fd);
        if (ptr == MAP_FAILED || !ptr) {
            return false;
        }

        VTShmRegionHeader hdr{};
        std::memcpy(&hdr, ptr, sizeof(hdr));
        size_t base_off = 0;
        if (hdr.magic == VT_SHM_MAGIC && hdr.version == VT_SHM_VERSION && hdr.region_size > map_size) {
            base_off = static_cast<size_t>(hdr.region_size) - map_size;
        }
        if (!validateHeader(hdr, map_size + base_off) || hdr.data_offset < base_off) {
            ::munmap(ptr, map_size);
            return false;
        }

        base_ = static_cast<const uint8_t*>(ptr);
        mapped_size_ = map_size;
        base_offset_ = base_off;
        writable_ = rw;
        header_ = hdr;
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
            if (ok && sz >= VT_SHM_REGION_HEADER_SIZE) {
                return static_cast<size_t>(sz);
            }
        }
        return 0;
    }

    bool openDax(int idx) {
        const size_t dax_size = readDaxDeviceSize(idx);
        if (dax_size < VT_SHM_REGION_HEADER_SIZE) return false;

        const std::string dev_path = "/dev/dax" + std::to_string(idx) + ".0";
        bool rw = true;
        int fd = ::open(dev_path.c_str(), O_RDWR | O_CLOEXEC);
        if (fd < 0) {
            rw = false;
            fd = ::open(dev_path.c_str(), O_RDONLY | O_CLOEXEC);
        }
        if (fd < 0) return false;

        void* ptr = ::mmap(nullptr, dax_size, rw ? (PROT_READ | PROT_WRITE) : PROT_READ, MAP_SHARED, fd, 0);
        if ((ptr == MAP_FAILED || !ptr) && rw) {
            rw = false;
            ptr = ::mmap(nullptr, dax_size, PROT_READ, MAP_SHARED, fd, 0);
        }
        ::close(fd);
        if (ptr == MAP_FAILED || !ptr) return false;

        VTShmRegionHeader hdr{};
        std::memcpy(&hdr, ptr, sizeof(hdr));
        if (hdr.magic != VT_SHM_MAGIC || hdr.version != VT_SHM_VERSION || hdr.region_size < dax_size) {
            ::munmap(ptr, dax_size);
            return false;
        }
        const size_t base_off = static_cast<size_t>(hdr.region_size) - dax_size;
        if (hdr.data_offset < base_off || !validateHeader(hdr, static_cast<size_t>(hdr.region_size))) {
            ::munmap(ptr, dax_size);
            return false;
        }

        base_ = static_cast<const uint8_t*>(ptr);
        mapped_size_ = dax_size;
        base_offset_ = base_off;
        writable_ = rw;
        header_ = hdr;
        return true;
    }

#ifdef O_DIRECT
    bool openPmemDirect(const char* dev_path) {
        bool rw = true;
        int fd = ::open(dev_path, O_RDWR | O_DIRECT | O_CLOEXEC);
        if (fd < 0) {
            rw = false;
            fd = ::open(dev_path, O_RDONLY | O_DIRECT | O_CLOEXEC);
        }
        if (fd < 0) return false;

        void* hdr_page = nullptr;
        if (::posix_memalign(&hdr_page, 4096u, 4096u) != 0 || !hdr_page) {
            ::close(fd);
            return false;
        }

        ssize_t n = ::pread(fd, hdr_page, 4096u, 0);
        if (n < static_cast<ssize_t>(sizeof(VTShmRegionHeader))) {
            std::free(hdr_page);
            ::close(fd);
            return false;
        }

        VTShmRegionHeader hdr{};
        std::memcpy(&hdr, hdr_page, sizeof(hdr));
        std::free(hdr_page);

        // Determine pmem device byte capacity via lseek(SEEK_END).
        off_t dev_size = ::lseek(fd, 0, SEEK_END);
        if (dev_size < static_cast<off_t>(VT_SHM_HEADER_SIZE) ||
            !validateHeader(hdr, static_cast<size_t>(dev_size))) {
            ::close(fd);
            return false;
        }

        pmem_fd_ = fd;
        writable_ = rw;
        header_ = hdr;
        return true;
    }
#endif

    static bool readHexId(const std::string& path, uint32_t* out_val) {
        FILE* f = std::fopen(path.c_str(), "r");
        if (!f) return false;
        unsigned int val = 0;
        const bool ok = (std::fscanf(f, "%x", &val) == 1);
        std::fclose(f);
        if (ok) *out_val = val;
        return ok;
    }

    static std::string discoverIvshmemBar2() {
        const char* pci_dir = "/sys/bus/pci/devices";
        DIR* dir = ::opendir(pci_dir);
        if (!dir) return {};

        std::string found;
        while (struct dirent* ent = ::readdir(dir)) {
            if (ent->d_name[0] == '.') continue;
            std::string dev_dir = std::string(pci_dir) + "/" + ent->d_name;
            uint32_t vendor = 0, device = 0;
            if (readHexId(dev_dir + "/vendor", &vendor) &&
                readHexId(dev_dir + "/device", &device) &&
                vendor == 0x1af4u && device == 0x1110u) {
                std::string bar2 = dev_dir + "/resource2";
                struct stat st{};
                if (::stat(bar2.c_str(), &st) == 0 && st.st_size >= static_cast<off_t>(VT_SHM_HEADER_SIZE)) {
                    found = bar2;
                    break;
                }
            }
        }
        ::closedir(dir);
        return found;
    }

    const uint8_t* base_ = nullptr;
    size_t mapped_size_ = 0;
    size_t base_offset_ = 0;
    int pmem_fd_ = -1;
    bool writable_ = false;
    uint8_t* pmem_scratch_ = nullptr;
    size_t pmem_scratch_cap_ = 0;
    std::mutex write_mutex_;
    uint8_t* write_scratch_ = nullptr;
    size_t write_scratch_cap_ = 0;
    VTShmRegionHeader header_{};
};

}  // namespace mas::codec2

#endif  // MAS_VT_SHM_MAPPER_H
