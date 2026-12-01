/*
 * Mac Android Subsystem - Framed POSIX client for the `com.mas.display`
 * virtio-serial port (or Unix socket in host tests) + NVDIMM SHM frame writer.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_DISPLAY_TRANSPORT_CLIENT_H
#define MAS_DISPLAY_TRANSPORT_CLIENT_H

#include "DisplayShmWriter.h"
#include "mas_display_protocol.h"

#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace mas {
namespace display {

class DisplayTransportClient {
public:
    using HostPacketHandler = std::function<void(std::vector<uint8_t>&&)>;
    using DisconnectHandler = std::function<void()>;

    DisplayTransportClient() = default;
    ~DisplayTransportClient();

    DisplayTransportClient(const DisplayTransportClient&) = delete;
    DisplayTransportClient& operator=(const DisplayTransportClient&) = delete;

    /// Connects to `port_path` (virtio-serial char device or Unix socket) and opens
    /// NVDIMM SHM (or `explicit_shm_path` in tests). Starts the background reader thread.
    bool start(const std::string& port_path,
               const std::string& explicit_shm_path,
               HostPacketHandler on_packet,
               DisconnectHandler on_disconnect);

    void stop();

    bool isConnected() const { return connected_.load(std::memory_order_acquire); }
    bool hasShm() const { return shm_.isOpen(); }
    const char* shmModeName() const {
        if (!shm_.isOpen()) return "off";
        if (shm_.isDaxMmap()) return "dax-mmap";
        if (shm_.isMmap()) return "mmap";
        return "pmem-direct";
    }

    /// Sends a pre-framed `MASDisplayPacket` over the transport.
    bool sendPacket(const uint8_t* data, size_t len);

    /// Writes `stride_bytes * height` raw pixels from `pixels` into the next free
    /// NVDIMM SHM slot (or falls back to `MAS_DISP_MSG_FRAME_INLINE`) and sends
    /// `MAS_DISP_MSG_FRAME_READY_SHM` to the macOS host.
    bool submitFrame(uint32_t window_id,
                     const void* pixels,
                     size_t pixels_capacity,
                     uint32_t width,
                     uint32_t height,
                     uint32_t stride_bytes,
                     uint32_t pixel_format,
                     int64_t pts_us);

private:
    bool openTransport(const std::string& path);
    bool writeAllLocked(const uint8_t* data, size_t len);
    bool readExact(int fd, uint8_t* dst, size_t len);
    void readerLoop();
    void sendPong(uint32_t window_id, uint32_t seq);

    std::string port_path_;
    std::string shm_path_;
    HostPacketHandler on_packet_;
    DisconnectHandler on_disconnect_;

    DisplayShmWriter shm_;
    std::atomic<bool> running_{false};
    std::atomic<bool> connected_{false};
    std::atomic<uint32_t> tx_seq_{1};

    std::mutex write_mutex_;
    int fd_ = -1;
    std::thread reader_thread_;
};

}  // namespace display
}  // namespace mas

#endif  // MAS_DISPLAY_TRANSPORT_CLIENT_H
