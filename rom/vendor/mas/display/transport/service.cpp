/*
 * Mac Android Subsystem - Vendor AIDL HAL service (`vendor.mas.display@1.0-service`).
 *
 * Bridges `mas-windowd` (system_ext / shell) over Stable VINTF AIDL to QEMU's
 * virtio-serial port (`/dev/virtio-ports/com.mas.display`) and NVDIMM shared
 * memory (`/dev/block/pmem*`).
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#define LOG_TAG "vendor.mas.display-service"

#include "DisplayTransportClient.h"

#include <aidl/vendor/mas/display/BnMasDisplayTransport.h>
#include <aidl/vendor/mas/display/IMasDisplayCallback.h>
#include <android/binder_manager.h>
#include <android/binder_process.h>
#include <log/log.h>

#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <sys/mman.h>
#include <unistd.h>
#include <utility>
#include <vector>

namespace {

constexpr char kDisplayVirtioPort[] = "/dev/virtio-ports/com.mas.display";

struct MappedMemfd {
    void* base = nullptr;
    size_t capacity = 0;

    MappedMemfd() = default;
    MappedMemfd(void* b, size_t c) : base(b), capacity(c) {}
    ~MappedMemfd() {
        if (base && capacity > 0) {
            ::munmap(base, capacity);
        }
    }
    MappedMemfd(const MappedMemfd&) = delete;
    MappedMemfd& operator=(const MappedMemfd&) = delete;
    MappedMemfd(MappedMemfd&& other) noexcept : base(other.base), capacity(other.capacity) {
        other.base = nullptr;
        other.capacity = 0;
    }
    MappedMemfd& operator=(MappedMemfd&& other) noexcept {
        if (this != &other) {
            if (base && capacity > 0) ::munmap(base, capacity);
            base = other.base;
            capacity = other.capacity;
            other.base = nullptr;
            other.capacity = 0;
        }
        return *this;
    }
};

using ::aidl::vendor::mas::display::BnMasDisplayTransport;
using ::aidl::vendor::mas::display::IMasDisplayCallback;

class MasDisplayTransportService : public BnMasDisplayTransport {
public:
    MasDisplayTransportService() {
        transport_.start(
            kDisplayVirtioPort,
            /*explicit_shm_path=*/"",
            [this](std::vector<uint8_t>&& packet) { onHostPacket(std::move(packet)); },
            [this]() { onHostDisconnected(); });
    }

    ~MasDisplayTransportService() override {
        transport_.stop();
    }

    ndk::ScopedAStatus registerCallback(
        const std::shared_ptr<IMasDisplayCallback>& callback) override {
        std::lock_guard<std::mutex> lock(cb_mutex_);
        callback_ = callback;
        ALOGI("mas-windowd registered callback (shm=%s, host_connected=%s)",
              transport_.hasShm() ? "on" : "off",
              transport_.isConnected() ? "yes" : "no");
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus registerFrameBuffer(
        int32_t windowId,
        int32_t bufIndex,
        const ndk::ScopedFileDescriptor& memfd,
        int32_t capacityBytes) override {
        if (memfd.get() < 0 || capacityBytes <= 0 || bufIndex < 0 || bufIndex >= 8) {
            return ndk::ScopedAStatus::fromExceptionCode(EX_ILLEGAL_ARGUMENT);
        }
        const size_t cap = static_cast<size_t>(capacityBytes);
        void* mapped = ::mmap(nullptr, cap, PROT_READ, MAP_SHARED, memfd.get(), 0);
        if (mapped == MAP_FAILED || !mapped) {
            ALOGE("mmap(memfd, %zu) failed: errno=%d", cap, errno);
            return ndk::ScopedAStatus::fromServiceSpecificError(errno);
        }
        std::lock_guard<std::mutex> lock(buf_mutex_);
        buffers_[{windowId, bufIndex}] = std::make_shared<MappedMemfd>(mapped, cap);
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus unregisterFrameBuffers(int32_t windowId) override {
        std::lock_guard<std::mutex> lock(buf_mutex_);
        for (auto it = buffers_.begin(); it != buffers_.end();) {
            if (it->first.first == windowId) {
                it = buffers_.erase(it);
            } else {
                ++it;
            }
        }
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus submitFrame(int32_t windowId,
                                   int32_t bufIndex,
                                   int32_t width,
                                   int32_t height,
                                   int32_t strideBytes,
                                   int32_t pixelFormat,
                                   int64_t ptsUs) override {
        std::shared_ptr<MappedMemfd> buf;
        {
            std::lock_guard<std::mutex> lock(buf_mutex_);
            auto it = buffers_.find({windowId, bufIndex});
            if (it != buffers_.end()) buf = it->second;
        }
        if (!buf || !buf->base || width <= 0 || height <= 0 || strideBytes < width * 4) {
            return ndk::ScopedAStatus::fromExceptionCode(EX_ILLEGAL_ARGUMENT);
        }
        const size_t need = static_cast<size_t>(strideBytes) * static_cast<size_t>(height);
        if (need > buf->capacity) {
            return ndk::ScopedAStatus::fromExceptionCode(EX_ILLEGAL_ARGUMENT);
        }
        (void)transport_.submitFrame(
            static_cast<uint32_t>(windowId),
            buf->base,
            buf->capacity,
            static_cast<uint32_t>(width),
            static_cast<uint32_t>(height),
            static_cast<uint32_t>(strideBytes),
            static_cast<uint32_t>(pixelFormat),
            ptsUs);
        return ndk::ScopedAStatus::ok();
    }

    ndk::ScopedAStatus sendPacket(const std::vector<uint8_t>& packet) override {
        if (packet.size() < sizeof(MASDisplayPacketHeader)) {
            return ndk::ScopedAStatus::fromExceptionCode(EX_ILLEGAL_ARGUMENT);
        }
        (void)transport_.sendPacket(packet.data(), packet.size());
        return ndk::ScopedAStatus::ok();
    }

private:
    void onHostPacket(std::vector<uint8_t>&& packet) {
        std::shared_ptr<IMasDisplayCallback> cb;
        {
            std::lock_guard<std::mutex> lock(cb_mutex_);
            cb = callback_;
        }
        if (cb) {
            auto st = cb->onHostPacket(packet);
            if (!st.isOk()) {
                ALOGW("onHostPacket binder callback failed: %s", st.getDescription().c_str());
            }
        }
    }

    void onHostDisconnected() {
        std::shared_ptr<IMasDisplayCallback> cb;
        {
            std::lock_guard<std::mutex> lock(cb_mutex_);
            cb = callback_;
        }
        if (cb) {
            (void)cb->onHostDisconnected();
        }
    }

    mas::display::DisplayTransportClient transport_;
    std::mutex cb_mutex_;
    std::shared_ptr<IMasDisplayCallback> callback_;
    std::mutex buf_mutex_;
    std::map<std::pair<int32_t, int32_t>, std::shared_ptr<MappedMemfd>> buffers_;
};

}  // namespace

int main(int /*argc*/, char** /*argv*/) {
    ALOGI("Starting vendor.mas.display@1.0-service (raw SHM display transport)...");

    ABinderProcess_setThreadPoolMaxThreadCount(8);
    ABinderProcess_startThreadPool();

    auto service = ndk::SharedRefBase::make<MasDisplayTransportService>();
    const std::string instance =
        std::string(MasDisplayTransportService::descriptor) + "/default";
    binder_status_t status =
        AServiceManager_addService(service->asBinder().get(), instance.c_str());
    if (status != STATUS_OK) {
        ALOGE("Failed to register %s (status=%d)", instance.c_str(), status);
        return 1;
    }

    ALOGI("Registered %s successfully", instance.c_str());
    ABinderProcess_joinThreadPool();
    return 0;
}
