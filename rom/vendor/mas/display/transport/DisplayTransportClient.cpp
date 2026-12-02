/*
 * Mac Android Subsystem - Framed POSIX client for `com.mas.display` + NVDIMM SHM.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#include "DisplayTransportClient.h"

#include <chrono>
#include <cstring>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <termios.h>
#include <unistd.h>

namespace mas {
namespace display {

DisplayTransportClient::~DisplayTransportClient() {
    stop();
}

bool DisplayTransportClient::start(const std::string& port_path,
                                   const std::string& explicit_shm_path,
                                   HostPacketHandler on_packet,
                                   DisconnectHandler on_disconnect) {
    stop();
    port_path_ = port_path;
    shm_path_ = explicit_shm_path;
    on_packet_ = std::move(on_packet);
    on_disconnect_ = std::move(on_disconnect);

    (void)shm_.open(shm_path_);
    running_.store(true, std::memory_order_release);
    reader_thread_ = std::thread(&DisplayTransportClient::readerLoop, this);
    return true;
}

void DisplayTransportClient::stop() {
    running_.store(false, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(write_mutex_);
        if (fd_ >= 0) {
            ::shutdown(fd_, SHUT_RDWR);
            ::close(fd_);
            fd_ = -1;
        }
    }
    connected_.store(false, std::memory_order_release);
    shm_.close();
    if (reader_thread_.joinable()) {
        reader_thread_.join();
    }
}

bool DisplayTransportClient::openTransport(const std::string& path) {
    struct stat st{};
    if (::stat(path.c_str(), &st) == 0 && S_ISSOCK(st.st_mode)) {
        int sock = ::socket(AF_UNIX, SOCK_STREAM, 0);
        if (sock < 0) return false;
        ::fcntl(sock, F_SETFD, FD_CLOEXEC);
        struct sockaddr_un addr{};
        addr.sun_family = AF_UNIX;
        if (path.size() >= sizeof(addr.sun_path)) {
            ::close(sock);
            return false;
        }
        std::memcpy(addr.sun_path, path.c_str(), path.size() + 1);
        if (::connect(sock, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) != 0) {
            ::close(sock);
            return false;
        }
        std::lock_guard<std::mutex> lock(write_mutex_);
        fd_ = sock;
        return true;
    }

    int fd = ::open(path.c_str(), O_RDWR | O_NOCTTY | O_CLOEXEC);
    if (fd < 0) return false;
    struct termios tio{};
    if (::tcgetattr(fd, &tio) == 0) {
        ::cfmakeraw(&tio);
        ::tcsetattr(fd, TCSANOW, &tio);
    }
    std::lock_guard<std::mutex> lock(write_mutex_);
    fd_ = fd;
    return true;
}

bool DisplayTransportClient::writeAllLocked(const uint8_t* data, size_t len) {
    if (fd_ < 0) return false;
    size_t sent = 0;
    while (sent < len) {
        const ssize_t n = ::write(fd_, data + sent, len - sent);
        if (n > 0) {
            sent += static_cast<size_t>(n);
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return false;
        }
    }
    return true;
}

bool DisplayTransportClient::sendPacket(const uint8_t* data, size_t len) {
    if (!data || len < sizeof(MASDisplayPacketHeader)) return false;
    std::lock_guard<std::mutex> lock(write_mutex_);
    return writeAllLocked(data, len);
}

bool DisplayTransportClient::submitFrame(uint32_t window_id,
                                         const void* pixels,
                                         size_t pixels_capacity,
                                         uint32_t width,
                                         uint32_t height,
                                         uint32_t stride_bytes,
                                         uint32_t pixel_format,
                                         int64_t pts_us) {
    if (!connected_.load(std::memory_order_acquire) || !pixels || width == 0 || height == 0) {
        return false;
    }
    const size_t byte_count = static_cast<size_t>(stride_bytes) * static_cast<size_t>(height);
    if (byte_count == 0) return false;

    if (shm_.isOpen() && byte_count <= shm_.slotSize()) {
        uint32_t slot = 0;
        uint32_t gen = 0;
        if (shm_.acquireSlot(&slot, &gen, /*timeout_ms=*/120)) {
            if (shm_.writeSlot(slot, pixels, byte_count, pixels_capacity)) {
                MASDisplayPacketHeader hdr{};
                hdr.magic = MAS_DISP_PACKET_MAGIC;
                hdr.version = MAS_DISP_PROTOCOL_VERSION;
                hdr.msg_type = MAS_DISP_MSG_FRAME_READY_SHM;
                hdr.window_id = window_id;
                hdr.flags = 0;
                hdr.payload_len = sizeof(MASDisplayFrameShmPayload);
                hdr.seq = tx_seq_.fetch_add(1, std::memory_order_relaxed);

                MASDisplayFrameShmPayload body{};
                body.slot_index = slot;
                body.generation = gen;
                body.width = width;
                body.height = height;
                body.stride_bytes = stride_bytes;
                body.pixel_format = pixel_format;
                body.pts_us = pts_us;
                body.dirty_x = 0;
                body.dirty_y = 0;
                body.dirty_w = width;
                body.dirty_h = height;

                uint8_t packet[sizeof(hdr) + sizeof(body)];
                std::memcpy(packet, &hdr, sizeof(hdr));
                std::memcpy(packet + sizeof(hdr), &body, sizeof(body));
                std::lock_guard<std::mutex> lock(write_mutex_);
                if (writeAllLocked(packet, sizeof(packet))) {
                    return true;
                }
            }
            shm_.releaseSlot(slot, gen);
            return false;
        }
        // All 7 slots still in flight: drop this frame cleanly (latest-frame wins).
        return true;
    }

    // Inline fallback when SHM is unavailable.
    if (byte_count + sizeof(MASDisplayFrameInlineHeader) > MAS_DISP_MAX_PAYLOAD_LEN) {
        return false;
    }
    MASDisplayPacketHeader hdr{};
    hdr.magic = MAS_DISP_PACKET_MAGIC;
    hdr.version = MAS_DISP_PROTOCOL_VERSION;
    hdr.msg_type = MAS_DISP_MSG_FRAME_INLINE;
    hdr.window_id = window_id;
    hdr.flags = 0;
    hdr.payload_len = static_cast<uint32_t>(sizeof(MASDisplayFrameInlineHeader) + byte_count);
    hdr.seq = tx_seq_.fetch_add(1, std::memory_order_relaxed);

    MASDisplayFrameInlineHeader ihdr{};
    ihdr.width = width;
    ihdr.height = height;
    ihdr.stride_bytes = stride_bytes;
    ihdr.pixel_format = pixel_format;
    ihdr.pts_us = pts_us;

    std::lock_guard<std::mutex> lock(write_mutex_);
    if (!writeAllLocked(reinterpret_cast<const uint8_t*>(&hdr), sizeof(hdr))) return false;
    if (!writeAllLocked(reinterpret_cast<const uint8_t*>(&ihdr), sizeof(ihdr))) return false;
    return writeAllLocked(static_cast<const uint8_t*>(pixels), byte_count);
}

void DisplayTransportClient::sendPong(uint32_t window_id, uint32_t seq) {
    MASDisplayPacketHeader hdr{};
    hdr.magic = MAS_DISP_PACKET_MAGIC;
    hdr.version = MAS_DISP_PROTOCOL_VERSION;
    hdr.msg_type = MAS_DISP_MSG_PONG;
    hdr.window_id = window_id;
    hdr.flags = 0;
    hdr.payload_len = sizeof(MASDisplayPongPayload);
    hdr.seq = seq;

    MASDisplayPongPayload pong{};
    pong.capabilities = MAS_DISP_CAP_UHID | MAS_DISP_CAP_CLIPBOARD | MAS_DISP_CAP_ORIENTATION;
    if (shm_.isOpen()) {
        pong.capabilities |= MAS_DISP_CAP_SHM;
        pong.shm_slot_count = shm_.slotCount();
    }
    pong.max_width = MAS_DISP_MAX_WIDTH;
    pong.max_height = MAS_DISP_MAX_HEIGHT;

    uint8_t packet[sizeof(hdr) + sizeof(pong)];
    std::memcpy(packet, &hdr, sizeof(hdr));
    std::memcpy(packet + sizeof(hdr), &pong, sizeof(pong));
    std::lock_guard<std::mutex> lock(write_mutex_);
    (void)writeAllLocked(packet, sizeof(packet));
}

bool DisplayTransportClient::readExact(int fd, uint8_t* dst, size_t len) {
    size_t got = 0;
    while (got < len && running_.load(std::memory_order_acquire)) {
        struct pollfd pfd{};
        pfd.fd = fd;
        pfd.events = POLLIN;
        const int pr = ::poll(&pfd, 1, 250);
        if (pr == 0) continue;
        if (pr < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if ((pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) && !(pfd.revents & POLLIN)) {
            return false;
        }
        const ssize_t n = ::read(fd, dst + got, len - got);
        if (n > 0) {
            got += static_cast<size_t>(n);
        } else if (n == 0) {
            return false;
        } else if (errno == EINTR || errno == EAGAIN) {
            continue;
        } else {
            return false;
        }
    }
    return got == len;
}

void DisplayTransportClient::readerLoop() {
    while (running_.load(std::memory_order_acquire)) {
        if (!openTransport(port_path_)) {
            std::this_thread::sleep_for(std::chrono::milliseconds(300));
            continue;
        }
        if (!shm_.isOpen()) {
            (void)shm_.open(shm_path_);
        }
        shm_.releaseAllSlots();
        connected_.store(true, std::memory_order_release);

        // Announce readiness immediately so host knows mas-windowd transport is live.
        sendPong(0, tx_seq_.fetch_add(1, std::memory_order_relaxed));

        int cur_fd = -1;
        {
            std::lock_guard<std::mutex> lock(write_mutex_);
            cur_fd = fd_;
        }

        while (running_.load(std::memory_order_acquire)) {
            MASDisplayPacketHeader hdr{};
            if (!readExact(cur_fd, reinterpret_cast<uint8_t*>(&hdr), sizeof(hdr))) {
                break;
            }
            if (hdr.magic != MAS_DISP_PACKET_MAGIC ||
                hdr.version != MAS_DISP_PROTOCOL_VERSION ||
                hdr.payload_len > MAS_DISP_MAX_PAYLOAD_LEN) {
                break;
            }
            std::vector<uint8_t> packet(sizeof(hdr) + hdr.payload_len);
            std::memcpy(packet.data(), &hdr, sizeof(hdr));
            if (hdr.payload_len > 0) {
                if (!readExact(cur_fd, packet.data() + sizeof(hdr), hdr.payload_len)) {
                    break;
                }
            }

            if (hdr.msg_type == MAS_DISP_MSG_PING) {
                sendPong(hdr.window_id, hdr.seq);
                continue;
            }
            if (hdr.msg_type == MAS_DISP_MSG_RELEASE_FRAME_SLOT) {
                if (hdr.payload_len >= sizeof(MASDisplayReleaseSlotPayload)) {
                    MASDisplayReleaseSlotPayload rel{};
                    std::memcpy(&rel, packet.data() + sizeof(hdr), sizeof(rel));
                    shm_.releaseSlot(rel.slot_index, rel.generation);
                }
                continue;
            }
            if (on_packet_) {
                on_packet_(std::move(packet));
            }
        }

        connected_.store(false, std::memory_order_release);
        shm_.releaseAllSlots();
        {
            std::lock_guard<std::mutex> lock(write_mutex_);
            if (fd_ >= 0) {
                ::close(fd_);
                fd_ = -1;
            }
        }
        if (on_disconnect_) {
            on_disconnect_();
        }
        if (running_.load(std::memory_order_acquire)) {
            std::this_thread::sleep_for(std::chrono::milliseconds(300));
        }
    }
}

}  // namespace display
}  // namespace mas
