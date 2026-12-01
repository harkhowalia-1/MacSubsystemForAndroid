/*
 * Mac Android Subsystem - Multiplexed virtio-serial / Unix socket client for
 * the Android Codec2 HAL service (vendor.mas.media.c2@1.0-service).
 *
 * Linux virtio-serial ports only allow a single concurrent opener; VTSocketClient
 * multiplexes all active C2MasVideoDec decoder instances in the HAL process over
 * one persistent file descriptor using VTPacketHeader::stream_id.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_VT_SOCKET_CLIENT_H
#define MAS_VT_SOCKET_CLIENT_H

#include "VTShmMapper.h"
#include "vt_protocol.h"

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

namespace mas::codec2 {

struct VTDecodedOutputFrame {
    uint32_t stream_id = 0;
    int64_t pts_us = 0;
    uint32_t flags = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t stride_y = 0;
    uint32_t stride_uv = 0;
    /// Inline NV12 bytes (populated when using virtio-serial inline transport).
    std::vector<uint8_t> nv12_data;
    /// Direct zero-copy pointer into ivshmem BAR2 / mmap slot (populated when `is_shm == true`).
    /// Valid for the duration of the `on_output_frame` callback.
    const uint8_t* shm_data = nullptr;
    size_t shm_size = 0;
    uint32_t shm_slot_index = 0;
    uint32_t shm_generation = 0;
    bool is_shm = false;
    /// True when the host VideoToolbox decoder dropped this frame without
    /// producing pixel data (e.g., open-GOP leading RASL frame after seek).
    bool dropped = false;

    const uint8_t* dataPtr() const { return is_shm ? shm_data : nv12_data.data(); }
    size_t dataSize() const { return is_shm ? shm_size : nv12_data.size(); }
};

struct VTEncodedOutputPacket {
    uint32_t stream_id = 0;
    int64_t pts_us = 0;
    uint32_t flags = 0;
    std::vector<uint8_t> data;
};

struct VTStreamCallbacks {
    std::function<void(VTDecodedOutputFrame&&)> on_output_frame;
    std::function<void(VTEncodedOutputPacket&&)> on_encoded_bitstream;
    std::function<void(VTStatus)> on_error;
};

class VTSocketClient {
public:
    /// Shared singleton used by the Codec2 HAL service process.
    static VTSocketClient& shared();

    /// Constructs a client targeting either a virtio-serial character device
    /// (default: auto-discover /dev/virtio-ports/com.mas.videotoolbox) or a
    /// Unix domain socket (`is_unix_socket = true`, for macOS host testing).
    /// Optionally attaches a Stage 5 shared-memory backing path (empty = auto-discover ivshmem BAR2).
    explicit VTSocketClient(std::string endpoint_path = VT_VIRTIO_PORT_PATH,
                            bool is_unix_socket = false,
                            std::string shm_path = {});
    ~VTSocketClient();

    VTSocketClient(const VTSocketClient&) = delete;
    VTSocketClient& operator=(const VTSocketClient&) = delete;

    /// Queries host VideoToolbox hardware decode capabilities (VTCapabilityFlags
    /// bitmask and active MAS performance-mode FPS budget) via VT_MSG_QUERY_CAPS.
    VTStatus queryCapabilities(VTCapsAckPayload* out_caps, int timeout_ms = 2000);

    /// Opens a decoder stream on the macOS host and waits synchronously for
    /// VT_MSG_OPEN_ACK (bounded by `timeout_ms`). On success returns VT_STATUS_OK
    /// and writes the allocated stream_id to `*out_stream_id`.
    VTStatus openStream(uint32_t codec_fourcc,
                        uint32_t width,
                        uint32_t height,
                        VTStreamCallbacks callbacks,
                        uint32_t* out_stream_id,
                        int timeout_ms = 3000);

    /// Sends Codec-Specific Data (Annex-B SPS/PPS/VPS) for an active stream.
    VTStatus sendCSD(uint32_t stream_id, const uint8_t* data, size_t size);

    /// Sends one compressed input frame (Annex-B access unit) for decoding.
    VTStatus sendInputFrame(uint32_t stream_id,
                            const uint8_t* data,
                            size_t size,
                            int64_t pts_us,
                            uint32_t flags);

    /// Flushes pending reorder frames on seek and waits for VT_MSG_FLUSH_ACK.
    VTStatus flushStream(uint32_t stream_id, int timeout_ms = 2000);

    /// Closes an active stream on the host and unregisters its callbacks.
    void closeStream(uint32_t stream_id);

    /// Opens an H.264/HEVC hardware encoder stream on the macOS host and waits
    /// synchronously for VT_MSG_OPEN_ACK.
    VTStatus openEncoderStream(uint32_t codec_fourcc,
                               uint32_t width,
                               uint32_t height,
                               uint32_t bitrate_bps,
                               uint32_t fps_num,
                               uint32_t keyframe_interval_frames,
                               uint32_t profile_flags,
                               VTStreamCallbacks callbacks,
                               uint32_t* out_stream_id,
                               int timeout_ms = 3000);

    /// Sends one raw NV12/BGRA/RGBA input frame for hardware encoding (uses
    /// NVDIMM encode SHM ring when available, falling back to inline packets).
    /// Pass `data == nullptr, size == 0` with `VT_FLAG_EOS` to drain.
    VTStatus sendRawInputFrame(uint32_t stream_id,
                               const uint8_t* data,
                               size_t size,
                               uint32_t width,
                               uint32_t height,
                               uint32_t stride_y,
                               uint32_t stride_uv,
                               int64_t pts_us,
                               uint32_t flags);

    /// Dynamically updates target bitrate, framerate, or keyframe interval.
    VTStatus updateEncoderConfig(uint32_t stream_id,
                                 uint32_t update_mask,
                                 uint32_t bitrate_bps,
                                 uint32_t fps_num,
                                 uint32_t keyframe_interval_frames);

    /// Disconnects the underlying transport and stops the background reader thread.
    void disconnect();

    bool isConnected() const;
    bool isSharedMemoryMapped() const;
    bool hasEncodeSharedMemory() const;
    size_t activeStreamCount() const;

private:
    struct PendingAck {
        std::mutex mutex;
        std::condition_variable cv;
        bool completed = false;
        VTStatus status = VT_STATUS_ERR_INTERNAL;
    };

    struct PendingCaps {
        std::mutex mutex;
        std::condition_variable cv;
        bool completed = false;
        VTStatus status = VT_STATUS_ERR_INTERNAL;
        VTCapsAckPayload caps{};
    };

    struct StreamEntry {
        uint32_t stream_id = 0;
        VTStreamCallbacks callbacks;
        std::shared_ptr<PendingAck> pending_open;
        std::shared_ptr<PendingAck> pending_flush;
    };

    VTStatus ensureConnected();
    int openTransportFd();
    static std::string discoverVirtioPortPath(const std::string& preferred);

    VTStatus sendPacket(uint16_t msg_type,
                        uint32_t stream_id,
                        uint32_t flags,
                        int64_t pts_us,
                        const uint8_t* payload,
                        size_t payload_len);
    static bool writeExact(int fd, const void* buf, size_t len);

    void readerThreadMain(int fd, uint64_t connection_gen);
    void dispatchPacket(const VTPacketHeader& hdr, std::vector<uint8_t>&& payload);
    void handleTransportDisconnect(uint64_t connection_gen, VTStatus reason);
    static void completeAck(const std::shared_ptr<PendingAck>& pending, VTStatus status);

    bool acquireEncodeSlot(uint32_t* out_slot_index, uint32_t* out_generation, int timeout_ms = 100);
    void releaseEncodeSlot(uint32_t slot_index, uint32_t generation);
    void resetEncodeSlots();

    const std::string endpoint_path_;
    const bool is_unix_socket_;
    const std::string shm_path_;

    mutable std::mutex state_mutex_;
    std::mutex write_mutex_;
    int fd_ = -1;
    uint64_t connection_gen_ = 0;
    std::atomic<uint32_t> next_stream_id_{1};
    std::unordered_map<uint32_t, std::shared_ptr<StreamEntry>> streams_;
    std::shared_ptr<PendingCaps> pending_caps_;
    VTShmMapper shm_mapper_;
    std::mutex enc_slot_mutex_;
    std::condition_variable enc_slot_cv_;
    std::vector<bool> enc_slot_in_use_;
    std::vector<uint32_t> enc_slot_generation_;
    uint32_t enc_slot_cursor_ = 0;
    std::thread reader_thread_;
};

}  // namespace mas::codec2

#endif  // MAS_VT_SOCKET_CLIENT_H
