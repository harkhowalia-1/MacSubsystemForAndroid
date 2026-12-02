/*
 * Mac Android Subsystem - Multiplexed virtio-serial / Unix socket client.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#include "VTSocketClient.h"

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

namespace mas::codec2 {

namespace {

constexpr uint8_t kMagicBytes[4] = {
    static_cast<uint8_t>(VT_PACKET_MAGIC & 0xFFu),
    static_cast<uint8_t>((VT_PACKET_MAGIC >> 8) & 0xFFu),
    static_cast<uint8_t>((VT_PACKET_MAGIC >> 16) & 0xFFu),
    static_cast<uint8_t>((VT_PACKET_MAGIC >> 24) & 0xFFu),
};

class BufferedReader {
public:
    explicit BufferedReader(int fd) : fd_(fd) {
        buf_.reserve(131072);
    }

    enum class Status {
        kPacket,
        kEof,
        kError,
    };

    Status nextPacket(VTPacketHeader* out_hdr, std::vector<uint8_t>* out_payload) {
        while (true) {
            Status st = fill(VT_PACKET_HEADER_SIZE);
            if (st != Status::kPacket) return st;

            const size_t avail = available();
            const uint8_t* ptr = buf_.data() + read_offset_;

            if (std::memcmp(ptr, kMagicBytes, 4) == 0) {
                break;
            }

            // Scan forward for magic resynchronization.
            bool found = false;
            for (size_t offset = 1; offset + 4 <= avail; ++offset) {
                if (std::memcmp(ptr + offset, kMagicBytes, 4) == 0) {
                    consume(offset);
                    found = true;
                    break;
                }
            }
            if (!found) {
                consume(avail > 3 ? avail - 3 : 1);
            }
        }

        std::memcpy(out_hdr, buf_.data() + read_offset_, VT_PACKET_HEADER_SIZE);
        consume(VT_PACKET_HEADER_SIZE);

        if (out_hdr->version != VT_PROTOCOL_VERSION) {
            return nextPacket(out_hdr, out_payload);
        }
        if (out_hdr->payload_len > VT_MAX_PAYLOAD_LEN) {
            return Status::kError;
        }

        out_payload->resize(out_hdr->payload_len);
        if (out_hdr->payload_len > 0) {
            Status st = fill(out_hdr->payload_len);
            if (st != Status::kPacket) return st;
            std::memcpy(out_payload->data(), buf_.data() + read_offset_, out_hdr->payload_len);
            consume(out_hdr->payload_len);
        }
        return Status::kPacket;
    }

private:
    size_t available() const { return buf_.size() - read_offset_; }

    Status fill(size_t needed) {
        uint8_t scratch[65536];
        while (available() < needed) {
            compactIfNeeded();
            ssize_t n = ::read(fd_, scratch, sizeof(scratch));
            if (n > 0) {
                buf_.insert(buf_.end(), scratch, scratch + n);
            } else if (n == 0) {
                return Status::kEof;
            } else if (errno == EINTR) {
                continue;
            } else {
                return Status::kError;
            }
        }
        return Status::kPacket;
    }

    void consume(size_t count) {
        read_offset_ += count;
        if (read_offset_ >= buf_.size()) {
            buf_.clear();
            read_offset_ = 0;
        } else if (read_offset_ >= 65536 && read_offset_ * 2 >= buf_.size()) {
            compactIfNeeded();
        }
    }

    void compactIfNeeded() {
        if (read_offset_ == 0) return;
        if (read_offset_ >= buf_.size()) {
            buf_.clear();
        } else {
            buf_.erase(buf_.begin(), buf_.begin() + static_cast<std::ptrdiff_t>(read_offset_));
        }
        read_offset_ = 0;
    }

    int fd_;
    std::vector<uint8_t> buf_;
    size_t read_offset_ = 0;
};

}  // namespace

void VTSocketClient::completeAck(const std::shared_ptr<PendingAck>& pending, VTStatus status) {
    if (!pending) return;
    {
        std::lock_guard<std::mutex> lock(pending->mutex);
        if (pending->completed) return;
        pending->status = status;
        pending->completed = true;
    }
    pending->cv.notify_all();
}

VTSocketClient& VTSocketClient::shared() {
    static VTSocketClient instance(VT_VIRTIO_PORT_PATH, false);
    return instance;
}

VTSocketClient::VTSocketClient(std::string endpoint_path, bool is_unix_socket, std::string shm_path)
    : endpoint_path_(std::move(endpoint_path)),
      is_unix_socket_(is_unix_socket),
      shm_path_(std::move(shm_path)) {}

VTSocketClient::~VTSocketClient() {
    disconnect();
}

bool VTSocketClient::isConnected() const {
    std::lock_guard<std::mutex> lock(state_mutex_);
    return fd_ >= 0;
}

bool VTSocketClient::isSharedMemoryMapped() const {
    std::lock_guard<std::mutex> lock(state_mutex_);
    return shm_mapper_.isMapped();
}

bool VTSocketClient::hasEncodeSharedMemory() const {
    std::lock_guard<std::mutex> lock(state_mutex_);
    return shm_mapper_.hasEncodeRing();
}

size_t VTSocketClient::activeStreamCount() const {
    std::lock_guard<std::mutex> lock(state_mutex_);
    return streams_.size();
}

std::string VTSocketClient::discoverVirtioPortPath(const std::string& preferred) {
    struct stat st{};
    if (!preferred.empty() && ::stat(preferred.c_str(), &st) == 0) {
        return preferred;
    }

    const char* sys_dir = "/sys/class/virtio-ports";
    DIR* dir = ::opendir(sys_dir);
    if (!dir) return {};

    std::string found;
    while (struct dirent* ent = ::readdir(dir)) {
        if (std::strncmp(ent->d_name, "vport", 5) != 0) continue;
        std::string name_path = std::string(sys_dir) + "/" + ent->d_name + "/name";
        FILE* f = std::fopen(name_path.c_str(), "r");
        if (!f) continue;
        char buf[128]{};
        if (std::fgets(buf, sizeof(buf), f)) {
            size_t len = std::strlen(buf);
            while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r')) {
                buf[--len] = '\0';
            }
            if (std::strcmp(buf, VT_VIRTIO_PORT_NAME) == 0) {
                found = std::string("/dev/") + ent->d_name;
                std::fclose(f);
                break;
            }
        }
        std::fclose(f);
    }
    ::closedir(dir);
    return found;
}

int VTSocketClient::openTransportFd() {
    if (is_unix_socket_) {
        int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return -1;
        (void)::fcntl(fd, F_SETFD, FD_CLOEXEC);
#ifdef SO_NOSIGPIPE
        int yes = 1;
        ::setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif
        sockaddr_un addr{};
        addr.sun_family = AF_UNIX;
        if (endpoint_path_.size() >= sizeof(addr.sun_path)) {
            ::close(fd);
            return -1;
        }
        std::strncpy(addr.sun_path, endpoint_path_.c_str(), sizeof(addr.sun_path) - 1);
        if (::connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) {
            ::close(fd);
            return -1;
        }
        return fd;
    }

    std::string path = discoverVirtioPortPath(endpoint_path_);
    if (path.empty()) return -1;
    int fd = ::open(path.c_str(), O_RDWR | O_CLOEXEC);
    return fd;
}

VTStatus VTSocketClient::ensureConnected() {
    std::thread old_reader;
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (fd_ >= 0) return VT_STATUS_OK;
        if (reader_thread_.joinable() && reader_thread_.get_id() != std::this_thread::get_id()) {
            old_reader = std::move(reader_thread_);
        }
    }
    if (old_reader.joinable()) {
        old_reader.join();
    }

    int new_fd = openTransportFd();
    if (new_fd < 0) {
        return VT_STATUS_ERR_INTERNAL;
    }

    std::lock_guard<std::mutex> lock(state_mutex_);
    if (fd_ >= 0) {
        ::close(new_fd);
        return VT_STATUS_OK;
    }
    fd_ = new_fd;
    if (!shm_mapper_.isMapped()) {
        // Best-effort Stage 5 ivshmem-plain BAR2 / backing file mapping.
        (void)shm_mapper_.map(shm_path_);
    }
    const uint64_t gen = ++connection_gen_;
    reader_thread_ = std::thread(&VTSocketClient::readerThreadMain, this, new_fd, gen);
    return VT_STATUS_OK;
}

void VTSocketClient::disconnect() {
    int fd_to_close = -1;
    uint64_t gen = 0;
    std::thread reader_to_join;
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        fd_to_close = fd_;
        fd_ = -1;
        gen = ++connection_gen_;
        if (reader_thread_.joinable() && reader_thread_.get_id() != std::this_thread::get_id()) {
            reader_to_join = std::move(reader_thread_);
        }
    }

    if (fd_to_close >= 0) {
        if (is_unix_socket_) {
            ::shutdown(fd_to_close, SHUT_RDWR);
        }
        ::close(fd_to_close);
    }

    handleTransportDisconnect(gen, VT_STATUS_ERR_INTERNAL);

    if (reader_to_join.joinable()) {
        reader_to_join.join();
    }
}

bool VTSocketClient::writeExact(int fd, const void* buf, size_t len) {
    const uint8_t* ptr = static_cast<const uint8_t*>(buf);
    size_t written = 0;
    while (written < len) {
#ifdef MSG_NOSIGNAL
        ssize_t n = ::write(fd, ptr + written, len - written);
#else
        ssize_t n = ::write(fd, ptr + written, len - written);
#endif
        if (n > 0) {
            written += static_cast<size_t>(n);
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return false;
        }
    }
    return true;
}

VTStatus VTSocketClient::sendPacket(uint16_t msg_type,
                                    uint32_t stream_id,
                                    uint32_t flags,
                                    int64_t pts_us,
                                    const uint8_t* payload,
                                    size_t payload_len) {
    if (payload_len > VT_MAX_PAYLOAD_LEN) {
        return VT_STATUS_ERR_INVALID_PARAM;
    }

    int fd = -1;
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        fd = fd_;
    }
    if (fd < 0) {
        return VT_STATUS_ERR_INTERNAL;
    }

    VTPacketHeader hdr{};
    hdr.magic = VT_PACKET_MAGIC;
    hdr.version = VT_PROTOCOL_VERSION;
    hdr.msg_type = msg_type;
    hdr.stream_id = stream_id;
    hdr.flags = flags;
    hdr.pts_us = pts_us;
    hdr.payload_len = static_cast<uint32_t>(payload_len);

    std::lock_guard<std::mutex> wlock(write_mutex_);
    if (!writeExact(fd, &hdr, sizeof(hdr))) {
        return VT_STATUS_ERR_INTERNAL;
    }
    if (payload_len > 0 && !writeExact(fd, payload, payload_len)) {
        return VT_STATUS_ERR_INTERNAL;
    }
    return VT_STATUS_OK;
}

VTStatus VTSocketClient::queryCapabilities(VTCapsAckPayload* out_caps, int timeout_ms) {
    if (!out_caps) return VT_STATUS_ERR_INVALID_PARAM;

    VTStatus conn_st = ensureConnected();
    if (conn_st != VT_STATUS_OK) {
        return conn_st;
    }

    auto pending = std::make_shared<PendingCaps>();
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        pending_caps_ = pending;
    }

    VTStatus send_st = sendPacket(VT_MSG_QUERY_CAPS, 0, VT_FLAG_NONE, 0, nullptr, 0);
    if (send_st != VT_STATUS_OK) {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (pending_caps_ == pending) pending_caps_.reset();
        return send_st;
    }

    VTStatus status = VT_STATUS_ERR_INTERNAL;
    {
        std::unique_lock<std::mutex> ulock(pending->mutex);
        const bool ok = pending->cv.wait_for(
            ulock,
            std::chrono::milliseconds(timeout_ms),
            [&] { return pending->completed; });
        if (ok) {
            status = pending->status;
            if (status == VT_STATUS_OK) {
                *out_caps = pending->caps;
            }
        }
    }

    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (pending_caps_ == pending) pending_caps_.reset();
    }
    return status;
}

VTStatus VTSocketClient::openStream(uint32_t codec_fourcc,
                                    uint32_t width,
                                    uint32_t height,
                                    VTStreamCallbacks callbacks,
                                    uint32_t* out_stream_id,
                                    int timeout_ms) {
    if (!out_stream_id) return VT_STATUS_ERR_INVALID_PARAM;
    if (width > VT_MAX_VIDEO_WIDTH || height > VT_MAX_VIDEO_HEIGHT) {
        return VT_STATUS_ERR_INVALID_PARAM;
    }

    VTStatus conn_st = ensureConnected();
    if (conn_st != VT_STATUS_OK) {
        return conn_st;
    }

    uint32_t stream_id = next_stream_id_.fetch_add(1, std::memory_order_relaxed);
    if (stream_id == 0) {
        stream_id = next_stream_id_.fetch_add(1, std::memory_order_relaxed);
    }

    auto pending = std::make_shared<PendingAck>();
    auto entry = std::make_shared<StreamEntry>();
    entry->stream_id = stream_id;
    entry->callbacks = std::move(callbacks);
    entry->pending_open = pending;

    bool shm_ready = false;
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (!shm_mapper_.isMapped()) {
            (void)shm_mapper_.map(shm_path_);
        }
        shm_ready = shm_mapper_.isMapped();
        streams_[stream_id] = entry;
    }

    VTOpenStreamPayload req{};
    req.codec_fourcc = codec_fourcc;
    req.width = width;
    req.height = height;

    uint32_t open_flags = VT_FLAG_DROPPED;
    if (shm_ready) {
        open_flags |= VT_FLAG_SHM_READY;
    }
    VTStatus send_st = sendPacket(VT_MSG_OPEN_STREAM,
                                  stream_id,
                                  open_flags,
                                  0,
                                  reinterpret_cast<const uint8_t*>(&req),
                                  sizeof(req));
    if (send_st != VT_STATUS_OK) {
        std::lock_guard<std::mutex> lock(state_mutex_);
        streams_.erase(stream_id);
        return send_st;
    }

    VTStatus ack_status = VT_STATUS_ERR_INTERNAL;
    {
        std::unique_lock<std::mutex> ulock(pending->mutex);
        const bool ok = pending->cv.wait_for(
            ulock,
            std::chrono::milliseconds(timeout_ms),
            [&] { return pending->completed; });
        if (ok) {
            ack_status = pending->status;
        }
    }

    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (auto it = streams_.find(stream_id); it != streams_.end()) {
            it->second->pending_open.reset();
            if (ack_status != VT_STATUS_OK) {
                streams_.erase(it);
            }
        }
    }

    if (ack_status == VT_STATUS_OK) {
        *out_stream_id = stream_id;
    }
    return ack_status;
}

VTStatus VTSocketClient::sendCSD(uint32_t stream_id, const uint8_t* data, size_t size) {
    if (!data || size == 0) return VT_STATUS_ERR_INVALID_PARAM;
    return sendPacket(VT_MSG_CSD_DATA, stream_id, VT_FLAG_CSD, 0, data, size);
}

VTStatus VTSocketClient::sendInputFrame(uint32_t stream_id,
                                        const uint8_t* data,
                                        size_t size,
                                        int64_t pts_us,
                                        uint32_t flags) {
    if (size > 0 && !data) return VT_STATUS_ERR_INVALID_PARAM;
    return sendPacket(VT_MSG_INPUT_FRAME, stream_id, flags, pts_us, data, size);
}

VTStatus VTSocketClient::flushStream(uint32_t stream_id, int timeout_ms) {
    auto pending = std::make_shared<PendingAck>();
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        auto it = streams_.find(stream_id);
        if (it == streams_.end()) {
            return VT_STATUS_ERR_STREAM_NOT_FOUND;
        }
        it->second->pending_flush = pending;
    }

    VTStatus send_st = sendPacket(VT_MSG_FLUSH, stream_id, VT_FLAG_NONE, 0, nullptr, 0);
    if (send_st != VT_STATUS_OK) {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (auto it = streams_.find(stream_id); it != streams_.end()) {
            it->second->pending_flush.reset();
        }
        return send_st;
    }

    VTStatus ack_status = VT_STATUS_ERR_INTERNAL;
    {
        std::unique_lock<std::mutex> ulock(pending->mutex);
        const bool ok = pending->cv.wait_for(
            ulock,
            std::chrono::milliseconds(timeout_ms),
            [&] { return pending->completed; });
        if (ok) {
            ack_status = pending->status;
        }
    }

    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (auto it = streams_.find(stream_id); it != streams_.end()) {
            it->second->pending_flush.reset();
        }
    }
    return ack_status;
}

void VTSocketClient::closeStream(uint32_t stream_id) {
    std::shared_ptr<StreamEntry> removed;
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        auto it = streams_.find(stream_id);
        if (it != streams_.end()) {
            removed = std::move(it->second);
            streams_.erase(it);
        }
    }
    if (removed) {
        completeAck(removed->pending_open, VT_STATUS_ERR_INTERNAL);
        completeAck(removed->pending_flush, VT_STATUS_ERR_INTERNAL);
        (void)sendPacket(VT_MSG_CLOSE_STREAM, stream_id, VT_FLAG_NONE, 0, nullptr, 0);
    }
}

bool VTSocketClient::acquireEncodeSlot(uint32_t* out_slot_index, uint32_t* out_generation, int timeout_ms) {
    uint32_t start = 0;
    uint32_t count = 0;
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (!shm_mapper_.hasEncodeRing()) return false;
        start = shm_mapper_.encodeSlotStart();
        count = shm_mapper_.encodeSlotCount();
    }
    if (count == 0) return false;

    std::unique_lock<std::mutex> lock(enc_slot_mutex_);
    if (enc_slot_in_use_.size() != count) {
        enc_slot_in_use_.assign(count, false);
        enc_slot_generation_.assign(count, 0);
        enc_slot_cursor_ = 0;
    }

    auto tryAcquire = [&]() -> bool {
        for (uint32_t offset = 0; offset < count; ++offset) {
            uint32_t local_idx = (enc_slot_cursor_ + offset) % count;
            if (!enc_slot_in_use_[local_idx]) {
                enc_slot_in_use_[local_idx] = true;
                uint32_t gen = ++enc_slot_generation_[local_idx];
                if (gen == 0) gen = ++enc_slot_generation_[local_idx];
                enc_slot_cursor_ = (local_idx + 1u) % count;
                *out_slot_index = start + local_idx;
                *out_generation = gen;
                return true;
            }
        }
        return false;
    };

    if (tryAcquire()) return true;
    return enc_slot_cv_.wait_for(lock, std::chrono::milliseconds(timeout_ms), tryAcquire);
}

void VTSocketClient::releaseEncodeSlot(uint32_t slot_index, uint32_t generation) {
    uint32_t start = 0;
    uint32_t count = 0;
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        start = shm_mapper_.encodeSlotStart();
        count = shm_mapper_.encodeSlotCount();
    }
    if (count == 0 || slot_index < start || slot_index >= start + count) return;
    const uint32_t local_idx = slot_index - start;

    std::lock_guard<std::mutex> lock(enc_slot_mutex_);
    if (local_idx < enc_slot_in_use_.size() && enc_slot_in_use_[local_idx] &&
        (generation == 0 || enc_slot_generation_[local_idx] == generation)) {
        enc_slot_in_use_[local_idx] = false;
        enc_slot_cv_.notify_all();
    }
}

void VTSocketClient::resetEncodeSlots() {
    std::lock_guard<std::mutex> lock(enc_slot_mutex_);
    std::fill(enc_slot_in_use_.begin(), enc_slot_in_use_.end(), false);
    enc_slot_cv_.notify_all();
}

VTStatus VTSocketClient::openEncoderStream(uint32_t codec_fourcc,
                                           uint32_t width,
                                           uint32_t height,
                                           uint32_t bitrate_bps,
                                           uint32_t fps_num,
                                           uint32_t keyframe_interval_frames,
                                           uint32_t profile_flags,
                                           VTStreamCallbacks callbacks,
                                           uint32_t* out_stream_id,
                                           int timeout_ms) {
    if (!out_stream_id) return VT_STATUS_ERR_INVALID_PARAM;
    if (width < 16 || height < 16 || width > VT_MAX_VIDEO_WIDTH || height > VT_MAX_VIDEO_HEIGHT) {
        return VT_STATUS_ERR_INVALID_PARAM;
    }

    VTStatus conn_st = ensureConnected();
    if (conn_st != VT_STATUS_OK) {
        return conn_st;
    }

    uint32_t stream_id = next_stream_id_.fetch_add(1, std::memory_order_relaxed);
    if (stream_id == 0) {
        stream_id = next_stream_id_.fetch_add(1, std::memory_order_relaxed);
    }

    auto pending = std::make_shared<PendingAck>();
    auto entry = std::make_shared<StreamEntry>();
    entry->stream_id = stream_id;
    entry->callbacks = std::move(callbacks);
    entry->pending_open = pending;

    bool shm_ready = false;
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (!shm_mapper_.isMapped()) {
            (void)shm_mapper_.map(shm_path_);
        }
        shm_ready = shm_mapper_.hasEncodeRing();
        streams_[stream_id] = entry;
    }

    VTOpenEncoderPayload req{};
    req.codec_fourcc = codec_fourcc;
    req.width = width;
    req.height = height;
    req.bitrate_bps = bitrate_bps;
    req.fps_num = fps_num;
    req.keyframe_interval_frames = keyframe_interval_frames;
    req.profile_flags = profile_flags;

    VTStatus send_st = sendPacket(VT_MSG_OPEN_ENCODER,
                                  stream_id,
                                  shm_ready ? VT_FLAG_SHM_READY : VT_FLAG_NONE,
                                  0,
                                  reinterpret_cast<const uint8_t*>(&req),
                                  sizeof(req));
    if (send_st != VT_STATUS_OK) {
        std::lock_guard<std::mutex> lock(state_mutex_);
        streams_.erase(stream_id);
        return send_st;
    }

    VTStatus ack_status = VT_STATUS_ERR_INTERNAL;
    {
        std::unique_lock<std::mutex> ulock(pending->mutex);
        const bool ok = pending->cv.wait_for(
            ulock,
            std::chrono::milliseconds(timeout_ms),
            [&] { return pending->completed; });
        if (ok) {
            ack_status = pending->status;
        }
    }

    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        auto it = streams_.find(stream_id);
        if (it != streams_.end()) {
            it->second->pending_open.reset();
            if (ack_status != VT_STATUS_OK) {
                streams_.erase(it);
            }
        }
    }

    if (ack_status == VT_STATUS_OK) {
        *out_stream_id = stream_id;
    }
    return ack_status;
}

VTStatus VTSocketClient::sendRawInputFrame(uint32_t stream_id,
                                           const uint8_t* data,
                                           size_t size,
                                           uint32_t width,
                                           uint32_t height,
                                           uint32_t stride_y,
                                           uint32_t stride_uv,
                                           int64_t pts_us,
                                           uint32_t flags) {
    if (!data || size == 0) {
        if ((flags & VT_FLAG_EOS) != 0) {
            return sendPacket(VT_MSG_INPUT_FRAME, stream_id, flags, pts_us, nullptr, 0);
        }
        return VT_STATUS_ERR_INVALID_PARAM;
    }

    // Fast path: write raw frame into guest->host NVDIMM/mmap encode SHM ring.
    uint32_t slot_index = 0;
    uint32_t generation = 0;
    if (acquireEncodeSlot(&slot_index, &generation)) {
        uint32_t byte_offset = 0;
        if (shm_mapper_.writeSlot(slot_index, data, size, &byte_offset)) {
            VTOutputFrameShmDescriptor desc{};
            desc.slot_index = slot_index;
            desc.generation = generation;
            desc.byte_offset = byte_offset;
            desc.byte_length = static_cast<uint32_t>(size);
            desc.width = width;
            desc.height = height;
            desc.stride_y = stride_y;
            desc.stride_uv = stride_uv;
            VTStatus st = sendPacket(VT_MSG_INPUT_FRAME_SHM,
                                     stream_id,
                                     flags,
                                     pts_us,
                                     reinterpret_cast<const uint8_t*>(&desc),
                                     sizeof(desc));
            if (st != VT_STATUS_OK) {
                releaseEncodeSlot(slot_index, generation);
            }
            return st;
        }
        releaseEncodeSlot(slot_index, generation);
    }

    // Inline fallback: 16-byte VTOutputFrameHeader + raw pixel bytes.
    if (sizeof(VTOutputFrameHeader) + size > VT_MAX_PAYLOAD_LEN) {
        return VT_STATUS_ERR_NO_MEMORY;
    }
    std::vector<uint8_t> wire(sizeof(VTOutputFrameHeader) + size);
    VTOutputFrameHeader fhdr{};
    fhdr.width = width;
    fhdr.height = height;
    fhdr.stride_y = stride_y;
    fhdr.stride_uv = stride_uv;
    std::memcpy(wire.data(), &fhdr, sizeof(fhdr));
    std::memcpy(wire.data() + sizeof(fhdr), data, size);
    return sendPacket(VT_MSG_INPUT_FRAME, stream_id, flags, pts_us, wire.data(), wire.size());
}

VTStatus VTSocketClient::updateEncoderConfig(uint32_t stream_id,
                                             uint32_t update_mask,
                                             uint32_t bitrate_bps,
                                             uint32_t fps_num,
                                             uint32_t keyframe_interval_frames) {
    VTEncodeConfigPayload cfg{};
    cfg.update_mask = update_mask;
    cfg.bitrate_bps = bitrate_bps;
    cfg.fps_num = fps_num;
    cfg.keyframe_interval_frames = keyframe_interval_frames;
    return sendPacket(VT_MSG_ENCODE_CONFIG,
                      stream_id,
                      VT_FLAG_NONE,
                      0,
                      reinterpret_cast<const uint8_t*>(&cfg),
                      sizeof(cfg));
}

void VTSocketClient::readerThreadMain(int fd, uint64_t connection_gen) {
    BufferedReader reader(fd);
    VTPacketHeader hdr{};
    std::vector<uint8_t> payload;

    while (true) {
        BufferedReader::Status st = reader.nextPacket(&hdr, &payload);
        if (st != BufferedReader::Status::kPacket) {
            break;
        }
        dispatchPacket(hdr, std::move(payload));
        payload.clear();
    }

    handleTransportDisconnect(connection_gen, VT_STATUS_ERR_INTERNAL);
}

void VTSocketClient::dispatchPacket(const VTPacketHeader& hdr, std::vector<uint8_t>&& payload) {
    if (hdr.msg_type == VT_MSG_CAPS_ACK) {
        std::shared_ptr<PendingCaps> pending;
        {
            std::lock_guard<std::mutex> lock(state_mutex_);
            pending = pending_caps_;
        }
        if (pending) {
            std::lock_guard<std::mutex> lk(pending->mutex);
            if (!pending->completed) {
                if (payload.size() == sizeof(VTCapsAckPayload)) {
                    std::memcpy(&pending->caps, payload.data(), sizeof(VTCapsAckPayload));
                    pending->status = VT_STATUS_OK;
                } else {
                    pending->status = VT_STATUS_ERR_PROTOCOL;
                }
                pending->completed = true;
            }
            pending->cv.notify_all();
        }
        return;
    }

    if (hdr.msg_type == VT_MSG_RELEASE_INPUT_SLOT) {
        if (payload.size() == sizeof(VTReleaseSlotPayload)) {
            VTReleaseSlotPayload rel{};
            std::memcpy(&rel, payload.data(), sizeof(rel));
            releaseEncodeSlot(rel.slot_index, rel.generation);
        }
        return;
    }

    std::shared_ptr<StreamEntry> entry;
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        auto it = streams_.find(hdr.stream_id);
        if (it != streams_.end()) {
            entry = it->second;
        }
    }
    if (!entry) return;

    switch (hdr.msg_type) {
        case VT_MSG_OPEN_ACK: {
            VTStatus status = VT_STATUS_ERR_PROTOCOL;
            if (payload.size() == sizeof(VTOpenAckPayload)) {
                VTOpenAckPayload ack{};
                std::memcpy(&ack, payload.data(), sizeof(ack));
                status = static_cast<VTStatus>(ack.status);
            }
            completeAck(entry->pending_open, status);
            break;
        }
        case VT_MSG_FLUSH_ACK: {
            VTStatus status = VT_STATUS_ERR_PROTOCOL;
            if (payload.size() == sizeof(VTOpenAckPayload)) {
                VTOpenAckPayload ack{};
                std::memcpy(&ack, payload.data(), sizeof(ack));
                status = static_cast<VTStatus>(ack.status);
            }
            completeAck(entry->pending_flush, status);
            break;
        }
        case VT_MSG_OUTPUT_FRAME: {
            if ((hdr.flags & VT_FLAG_DROPPED) != 0) {
                VTDecodedOutputFrame frame;
                frame.stream_id = hdr.stream_id;
                frame.pts_us = hdr.pts_us;
                frame.flags = hdr.flags;
                frame.dropped = true;
                if (entry->callbacks.on_output_frame) {
                    entry->callbacks.on_output_frame(std::move(frame));
                }
                break;
            }
            if (payload.size() < sizeof(VTOutputFrameHeader)) {
                if (entry->callbacks.on_error) {
                    entry->callbacks.on_error(VT_STATUS_ERR_PROTOCOL);
                }
                return;
            }
            VTOutputFrameHeader fhdr{};
            std::memcpy(&fhdr, payload.data(), sizeof(fhdr));
            if (fhdr.width == 0 || fhdr.height == 0 ||
                fhdr.width > VT_MAX_VIDEO_WIDTH || fhdr.height > VT_MAX_VIDEO_HEIGHT ||
                fhdr.stride_y < fhdr.width || fhdr.stride_uv < fhdr.width) {
                if (entry->callbacks.on_error) {
                    entry->callbacks.on_error(VT_STATUS_ERR_PROTOCOL);
                }
                return;
            }
            const size_t y_bytes = static_cast<size_t>(fhdr.stride_y) * fhdr.height;
            const size_t uv_height = (static_cast<size_t>(fhdr.height) + 1u) / 2u;
            const size_t uv_bytes = static_cast<size_t>(fhdr.stride_uv) * uv_height;
            const size_t expected_nv12 = y_bytes + uv_bytes;
            if (payload.size() - sizeof(VTOutputFrameHeader) < expected_nv12) {
                if (entry->callbacks.on_error) {
                    entry->callbacks.on_error(VT_STATUS_ERR_PROTOCOL);
                }
                return;
            }

            VTDecodedOutputFrame frame;
            frame.stream_id = hdr.stream_id;
            frame.pts_us = hdr.pts_us;
            frame.flags = hdr.flags;
            frame.width = fhdr.width;
            frame.height = fhdr.height;
            frame.stride_y = fhdr.stride_y;
            frame.stride_uv = fhdr.stride_uv;
            frame.nv12_data.assign(payload.begin() + sizeof(VTOutputFrameHeader),
                                   payload.begin() + sizeof(VTOutputFrameHeader) + expected_nv12);

            if (entry->callbacks.on_output_frame) {
                entry->callbacks.on_output_frame(std::move(frame));
            }
            break;
        }
        case VT_MSG_OUTPUT_FRAME_SHM: {
            if (payload.size() != sizeof(VTOutputFrameShmDescriptor)) {
                if (entry->callbacks.on_error) {
                    entry->callbacks.on_error(VT_STATUS_ERR_PROTOCOL);
                }
                return;
            }
            VTOutputFrameShmDescriptor desc{};
            std::memcpy(&desc, payload.data(), sizeof(desc));

            auto releaseSlot = [&]() {
                VTReleaseSlotPayload rel{};
                rel.slot_index = desc.slot_index;
                rel.generation = desc.generation;
                (void)sendPacket(VT_MSG_RELEASE_SLOT,
                                 hdr.stream_id,
                                 VT_FLAG_NONE,
                                 0,
                                 reinterpret_cast<const uint8_t*>(&rel),
                                 sizeof(rel));
            };

            const uint8_t* shm_ptr = shm_mapper_.readSlot(desc.byte_offset, desc.byte_length);
            if (!shm_ptr ||
                desc.width == 0 || desc.height == 0 ||
                desc.width > VT_MAX_VIDEO_WIDTH || desc.height > VT_MAX_VIDEO_HEIGHT ||
                desc.stride_y < desc.width || desc.stride_uv < desc.width) {
                releaseSlot();
                if (entry->callbacks.on_error) {
                    entry->callbacks.on_error(VT_STATUS_ERR_PROTOCOL);
                }
                return;
            }

            VTDecodedOutputFrame frame;
            frame.stream_id = hdr.stream_id;
            frame.pts_us = hdr.pts_us;
            frame.flags = hdr.flags;
            frame.width = desc.width;
            frame.height = desc.height;
            frame.stride_y = desc.stride_y;
            frame.stride_uv = desc.stride_uv;
            frame.shm_data = shm_ptr;
            frame.shm_size = desc.byte_length;
            frame.shm_slot_index = desc.slot_index;
            frame.shm_generation = desc.generation;
            frame.is_shm = true;

            if (entry->callbacks.on_output_frame) {
                entry->callbacks.on_output_frame(std::move(frame));
            }
            releaseSlot();
            break;
        }
        case VT_MSG_OUTPUT_BITSTREAM: {
            VTEncodedOutputPacket pkt;
            pkt.stream_id = hdr.stream_id;
            pkt.pts_us = hdr.pts_us;
            pkt.flags = hdr.flags;
            pkt.data = std::move(payload);
            if (entry->callbacks.on_encoded_bitstream) {
                entry->callbacks.on_encoded_bitstream(std::move(pkt));
            }
            break;
        }
        case VT_MSG_ERROR: {
            VTStatus status = VT_STATUS_ERR_DECODE;
            if (payload.size() == sizeof(VTOpenAckPayload)) {
                VTOpenAckPayload err{};
                std::memcpy(&err, payload.data(), sizeof(err));
                status = static_cast<VTStatus>(err.status);
            }
            completeAck(entry->pending_open, status);
            completeAck(entry->pending_flush, status);
            if (entry->callbacks.on_error) {
                entry->callbacks.on_error(status);
            }
            break;
        }
        default:
            break;
    }
}

void VTSocketClient::handleTransportDisconnect(uint64_t connection_gen, VTStatus reason) {
    int fd_to_close = -1;
    std::vector<std::shared_ptr<StreamEntry>> active;
    std::shared_ptr<PendingCaps> caps_waiter;
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        if (connection_gen == connection_gen_ && fd_ >= 0) {
            fd_to_close = fd_;
            fd_ = -1;
        }
        caps_waiter = std::move(pending_caps_);
        active.reserve(streams_.size());
        for (auto& kv : streams_) {
            active.push_back(kv.second);
        }
    }
    if (fd_to_close >= 0) {
        ::close(fd_to_close);
    }
    resetEncodeSlots();
    if (caps_waiter) {
        std::lock_guard<std::mutex> lk(caps_waiter->mutex);
        if (!caps_waiter->completed) {
            caps_waiter->status = reason;
            caps_waiter->completed = true;
        }
        caps_waiter->cv.notify_all();
    }
    for (const auto& entry : active) {
        completeAck(entry->pending_open, reason);
        completeAck(entry->pending_flush, reason);
        if (entry->callbacks.on_error) {
            entry->callbacks.on_error(reason);
        }
    }
}

}  // namespace mas::codec2
