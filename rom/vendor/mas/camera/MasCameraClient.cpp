/*
 * Mac Android Subsystem - Guest virtio-serial client for `/dev/virtio-ports/com.mas.camera`.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#define LOG_TAG "MasCameraClient"

#include "MasCameraClient.h"
#include "mas_camera_protocol.h"

#include <errno.h>
#include <fcntl.h>
#include <log/log.h>
#include <poll.h>
#include <string.h>
#include <unistd.h>

#include <chrono>

namespace mas::camera {

namespace {
constexpr const char* kPortPath = "/dev/virtio-ports/com.mas.camera";
}  // namespace

MasCameraClient::MasCameraClient() = default;

MasCameraClient::~MasCameraClient() {
    stop();
}

void MasCameraClient::start() {
    if (mRunning.exchange(true)) return;
    mIoThread = std::thread(&MasCameraClient::ioLoop, this);
}

void MasCameraClient::stop() {
    if (!mRunning.exchange(false)) return;
    {
        std::lock_guard<std::mutex> lk(mWriteMutex);
        if (mFd >= 0) {
            ::close(mFd);
            mFd = -1;
        }
    }
    mFrameCv.notify_all();
    if (mIoThread.joinable()) {
        mIoThread.join();
    }
}

void MasCameraClient::startStream(uint32_t width, uint32_t height, uint32_t fps) {
    {
        std::lock_guard<std::mutex> lk(mWriteMutex);
        mStreamWanted = true;
        mReqWidth = width > 0 ? width : MAS_CAM_DEFAULT_WIDTH;
        mReqHeight = height > 0 ? height : MAS_CAM_DEFAULT_HEIGHT;
        mReqFps = fps > 0 ? fps : MAS_CAM_DEFAULT_FPS;
    }
    sendStartIfWanted();
}

void MasCameraClient::stopStream() {
    {
        std::lock_guard<std::mutex> lk(mWriteMutex);
        mStreamWanted = false;
    }
    sendPacket(MAS_CAM_MSG_STOP, nullptr, 0);
}

bool MasCameraClient::waitForNextFrame(uint64_t lastSeq, int timeoutMs, Nv12Frame* out) {
    std::unique_lock<std::mutex> lk(mFrameMutex);
    const bool got = mFrameCv.wait_for(lk, std::chrono::milliseconds(timeoutMs), [&]() {
        return !mRunning.load() || mLatestFrame.seq > lastSeq;
    });
    if (got && mLatestFrame.seq > lastSeq && mLatestFrame.width > 0 && mLatestFrame.height > 0) {
        *out = mLatestFrame;
        return true;
    }
    return false;
}

void MasCameraClient::copyLatestOrPlaceholder(uint32_t fallbackW, uint32_t fallbackH, Nv12Frame* out) {
    {
        std::lock_guard<std::mutex> lk(mFrameMutex);
        if (mHostEnabled.load() && mLatestFrame.width > 0 && mLatestFrame.height > 0) {
            *out = mLatestFrame;
            return;
        }
    }
    // Clean dark slate NV12 frame when Mac camera is off or warming up.
    const uint32_t w = fallbackW > 0 ? fallbackW : MAS_CAM_DEFAULT_WIDTH;
    const uint32_t h = fallbackH > 0 ? fallbackH : MAS_CAM_DEFAULT_HEIGHT;
    out->width = w;
    out->height = h;
    out->timestampNs = 0;
    out->seq = 0;
    out->y.assign(static_cast<size_t>(w) * h, 24);
    out->uv.assign(static_cast<size_t>(w) * (h / 2), 128);
}

void MasCameraClient::sendStartIfWanted() {
    mas_cam_start_t req{};
    bool wanted = false;
    {
        std::lock_guard<std::mutex> lk(mWriteMutex);
        wanted = mStreamWanted;
        req.width = mReqWidth;
        req.height = mReqHeight;
        req.fps = mReqFps;
    }
    if (wanted) {
        sendPacket(MAS_CAM_MSG_START, &req, sizeof(req));
    }
}

void MasCameraClient::sendPacket(uint16_t msgType, const void* payload, uint32_t payloadLen) {
    std::lock_guard<std::mutex> lk(mWriteMutex);
    if (mFd < 0) return;
    mas_cam_hdr_t hdr{};
    hdr.magic = MAS_CAM_MAGIC;
    hdr.version = MAS_CAM_VERSION;
    hdr.msg_type = msgType;
    hdr.seq = mTxSeq++;
    hdr.payload_len = payloadLen;
    if (!writeAllLocked(mFd, &hdr, sizeof(hdr))) return;
    if (payloadLen > 0 && payload != nullptr) {
        writeAllLocked(mFd, payload, payloadLen);
    }
}

bool MasCameraClient::writeAllLocked(int fd, const void* src, size_t count) {
    const uint8_t* p = static_cast<const uint8_t*>(src);
    size_t sent = 0;
    while (sent < count && mRunning.load()) {
        ssize_t n = ::write(fd, p + sent, count - sent);
        if (n > 0) {
            sent += static_cast<size_t>(n);
        } else if (n < 0 && (errno == EINTR || errno == EAGAIN)) {
            struct pollfd pfd{.fd = fd, .events = POLLOUT, .revents = 0};
            ::poll(&pfd, 1, 50);
        } else {
            return false;
        }
    }
    return sent == count;
}

bool MasCameraClient::readExact(int fd, void* dst, size_t count) {
    uint8_t* p = static_cast<uint8_t*>(dst);
    size_t got = 0;
    while (got < count && mRunning.load()) {
        struct pollfd pfd{.fd = fd, .events = POLLIN, .revents = 0};
        int pr = ::poll(&pfd, 1, 250);
        if (pr == 0) continue;
        if (pr < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) {
            if (!(pfd.revents & POLLIN)) return false;
        }
        ssize_t n = ::read(fd, p + got, count - got);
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
    return got == count;
}

void MasCameraClient::ioLoop() {
    std::vector<uint8_t> payloadBuf;
    while (mRunning.load()) {
        int fd = ::open(kPortPath, O_RDWR | O_CLOEXEC);
        if (fd < 0) {
            std::this_thread::sleep_for(std::chrono::milliseconds(500));
            continue;
        }
        ALOGI("Connected to %s (fd=%d)", kPortPath, fd);
        {
            std::lock_guard<std::mutex> lk(mWriteMutex);
            mFd = fd;
        }

        // Probe host readiness and re-send START if a session is already active.
        sendPacket(MAS_CAM_MSG_PING, nullptr, 0);
        sendStartIfWanted();

        while (mRunning.load()) {
            mas_cam_hdr_t hdr{};
            if (!readExact(fd, &hdr, sizeof(hdr))) {
                ALOGW("Camera port read EOF/error, reconnecting");
                break;
            }
            if (hdr.magic != MAS_CAM_MAGIC || hdr.version != MAS_CAM_VERSION ||
                hdr.payload_len > MAS_CAM_MAX_PAYLOAD) {
                ALOGE("Invalid camera header magic=0x%x ver=%u len=%u",
                      hdr.magic, hdr.version, hdr.payload_len);
                break;
            }
            payloadBuf.resize(hdr.payload_len);
            if (hdr.payload_len > 0 && !readExact(fd, payloadBuf.data(), hdr.payload_len)) {
                break;
            }

            switch (hdr.msg_type) {
                case MAS_CAM_MSG_PONG:
                case MAS_CAM_MSG_STATUS: {
                    if (hdr.payload_len >= sizeof(mas_cam_info_t)) {
                        mas_cam_info_t info{};
                        memcpy(&info, payloadBuf.data(), sizeof(info));
                        mHostEnabled.store(info.enabled != 0);
                        ALOGI("Host camera status: enabled=%u (%ux%u@%u)",
                              info.enabled, info.width, info.height, info.fps);
                    }
                    break;
                }
                case MAS_CAM_MSG_FRAME: {
                    if (hdr.payload_len < sizeof(mas_cam_frame_t)) break;
                    mas_cam_frame_t fhdr{};
                    memcpy(&fhdr, payloadBuf.data(), sizeof(fhdr));
                    if (fhdr.width == 0 || fhdr.height == 0 ||
                        (fhdr.width & 1u) != 0 || (fhdr.height & 1u) != 0 ||
                        fhdr.y_stride < fhdr.width || fhdr.uv_stride < fhdr.width) {
                        break;
                    }
                    const size_t ySrcBytes = static_cast<size_t>(fhdr.y_stride) * fhdr.height;
                    const size_t uvSrcBytes = static_cast<size_t>(fhdr.uv_stride) * (fhdr.height / 2);
                    if (sizeof(mas_cam_frame_t) + ySrcBytes + uvSrcBytes > hdr.payload_len) break;

                    const uint8_t* ySrc = payloadBuf.data() + sizeof(mas_cam_frame_t);
                    const uint8_t* uvSrc = ySrc + ySrcBytes;

                    {
                        std::lock_guard<std::mutex> lk(mFrameMutex);
                        mLatestFrame.width = fhdr.width;
                        mLatestFrame.height = fhdr.height;
                        mLatestFrame.timestampNs = fhdr.timestamp_ns;
                        mLatestFrame.seq++;
                        mLatestFrame.y.resize(static_cast<size_t>(fhdr.width) * fhdr.height);
                        mLatestFrame.uv.resize(static_cast<size_t>(fhdr.width) * (fhdr.height / 2));

                        if (fhdr.y_stride == fhdr.width) {
                            memcpy(mLatestFrame.y.data(), ySrc, mLatestFrame.y.size());
                        } else {
                            for (uint32_t r = 0; r < fhdr.height; ++r) {
                                memcpy(mLatestFrame.y.data() + static_cast<size_t>(r) * fhdr.width,
                                       ySrc + static_cast<size_t>(r) * fhdr.y_stride, fhdr.width);
                            }
                        }
                        const uint32_t uvH = fhdr.height / 2;
                        if (fhdr.uv_stride == fhdr.width) {
                            memcpy(mLatestFrame.uv.data(), uvSrc, mLatestFrame.uv.size());
                        } else {
                            for (uint32_t r = 0; r < uvH; ++r) {
                                memcpy(mLatestFrame.uv.data() + static_cast<size_t>(r) * fhdr.width,
                                       uvSrc + static_cast<size_t>(r) * fhdr.uv_stride, fhdr.width);
                            }
                        }
                    }
                    mHostEnabled.store(true);
                    mFrameCv.notify_all();
                    break;
                }
                default:
                    break;
            }
        }

        {
            std::lock_guard<std::mutex> lk(mWriteMutex);
            if (mFd == fd) mFd = -1;
        }
        ::close(fd);
        if (mRunning.load()) {
            std::this_thread::sleep_for(std::chrono::milliseconds(300));
        }
    }
}

}  // namespace mas::camera
