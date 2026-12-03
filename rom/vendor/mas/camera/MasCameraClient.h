/*
 * Mac Android Subsystem - Guest virtio-serial client for `/dev/virtio-ports/com.mas.camera`.
 *
 * Maintains a persistent connection to the macOS `CameraBridge`, sends START/STOP
 * commands on demand, and buffers the latest NV12 frame for `MasCameraSession`.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_CAMERA_CLIENT_H
#define MAS_CAMERA_CLIENT_H

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <thread>
#include <vector>

namespace mas::camera {

struct Nv12Frame {
    uint32_t width = 0;
    uint32_t height = 0;
    uint64_t timestampNs = 0;
    uint64_t seq = 0;
    std::vector<uint8_t> y;  // width * height
    std::vector<uint8_t> uv; // width * (height / 2), interleaved UV (NV12)
};

class MasCameraClient {
  public:
    MasCameraClient();
    ~MasCameraClient();

    void start();
    void stop();

    void startStream(uint32_t width, uint32_t height, uint32_t fps);
    void stopStream();

    bool isHostEnabled() const { return mHostEnabled.load(); }

    // Waits up to timeoutMs for a frame with seq > lastSeq.
    // Returns true if a fresh Mac camera frame was copied into `out`;
    // returns false if timed out (caller can reuse latest frame or placeholder).
    bool waitForNextFrame(uint64_t lastSeq, int timeoutMs, Nv12Frame* out);

    // Copies whatever latest frame exists (or fills a dark slate placeholder).
    void copyLatestOrPlaceholder(uint32_t fallbackW, uint32_t fallbackH, Nv12Frame* out);

  private:
    void ioLoop();
    bool readExact(int fd, void* dst, size_t count);
    bool writeAllLocked(int fd, const void* src, size_t count);
    void sendPacket(uint16_t msgType, const void* payload, uint32_t payloadLen);
    void sendStartIfWanted();

    std::atomic<bool> mRunning{false};
    std::atomic<bool> mHostEnabled{false};
    std::thread mIoThread;

    std::mutex mWriteMutex;
    int mFd = -1;
    uint32_t mTxSeq = 1;
    bool mStreamWanted = false;
    uint32_t mReqWidth = 1280;
    uint32_t mReqHeight = 720;
    uint32_t mReqFps = 30;

    std::mutex mFrameMutex;
    std::condition_variable mFrameCv;
    Nv12Frame mLatestFrame;
};

}  // namespace mas::camera

#endif  // MAS_CAMERA_CLIENT_H
