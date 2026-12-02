/*
 * Mac Android Subsystem - AIDL ICameraDeviceSession implementation.
 *
 * Receives capture requests from cameraserver, pulls the latest NV12 frame from
 * MasCameraClient, scales/converts to YCBCR_420_888 / YV12 / BLOB (JPEG), and
 * delivers Shutter + CaptureResult callbacks.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_CAMERA_SESSION_H
#define MAS_CAMERA_SESSION_H

#include "MasCameraClient.h"

#include <CameraMetadata.h>
#include <HandleImporter.h>
#include <aidl/android/hardware/camera/common/Status.h>
#include <aidl/android/hardware/camera/device/BnCameraDeviceSession.h>
#include <aidl/android/hardware/camera/device/BufferCache.h>
#include <aidl/android/hardware/camera/device/CameraMetadata.h>
#include <aidl/android/hardware/camera/device/CameraOfflineSessionInfo.h>
#include <aidl/android/hardware/camera/device/CaptureRequest.h>
#include <aidl/android/hardware/camera/device/HalStream.h>
#include <aidl/android/hardware/camera/device/ICameraDeviceCallback.h>
#include <aidl/android/hardware/camera/device/ICameraOfflineSession.h>
#include <aidl/android/hardware/camera/device/RequestTemplate.h>
#include <aidl/android/hardware/camera/device/Stream.h>
#include <aidl/android/hardware/camera/device/StreamConfiguration.h>
#include <fmq/AidlMessageQueue.h>

#include <atomic>
#include <condition_variable>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <thread>
#include <unordered_map>
#include <vector>

namespace mas::camera {

using ::aidl::android::hardware::camera::common::Status;
using ::aidl::android::hardware::camera::device::BnCameraDeviceSession;
using ::aidl::android::hardware::camera::device::BufferCache;
using ::aidl::android::hardware::camera::device::CameraMetadata;
using ::aidl::android::hardware::camera::device::CameraOfflineSessionInfo;
using ::aidl::android::hardware::camera::device::CaptureRequest;
using ::aidl::android::hardware::camera::device::HalStream;
using ::aidl::android::hardware::camera::device::ICameraDeviceCallback;
using ::aidl::android::hardware::camera::device::ICameraOfflineSession;
using ::aidl::android::hardware::camera::device::RequestTemplate;
using ::aidl::android::hardware::camera::device::Stream;
using ::aidl::android::hardware::camera::device::StreamConfiguration;
using ::aidl::android::hardware::common::fmq::MQDescriptor;
using ::aidl::android::hardware::common::fmq::SynchronizedReadWrite;
using ::aidl::android::hardware::graphics::common::BufferUsage;
using ::aidl::android::hardware::graphics::common::PixelFormat;
using ::android::AidlMessageQueue;
using ::android::hardware::camera::common::V1_0::helper::HandleImporter;
using ::ndk::ScopedAStatus;

inline ScopedAStatus toAidlStatus(Status s) {
    if (s == Status::OK) return ScopedAStatus::ok();
    return ScopedAStatus::fromServiceSpecificError(static_cast<int32_t>(s));
}

class MasCameraSession : public BnCameraDeviceSession {
  public:
    MasCameraSession(std::shared_ptr<MasCameraClient> client,
                     std::shared_ptr<ICameraDeviceCallback> callback,
                     const ::android::hardware::camera::common::V1_0::helper::CameraMetadata& chars);
    ~MasCameraSession() override;

    bool isClosed() const { return mClosed.load(); }

    ScopedAStatus close() override;
    ScopedAStatus configureStreams(const StreamConfiguration& in_requestedConfiguration,
                                   std::vector<HalStream>* _aidl_return) override;
    ScopedAStatus constructDefaultRequestSettings(RequestTemplate in_type,
                                                  CameraMetadata* _aidl_return) override;
    ScopedAStatus flush() override;
    ScopedAStatus getCaptureRequestMetadataQueue(
            MQDescriptor<int8_t, SynchronizedReadWrite>* _aidl_return) override;
    ScopedAStatus getCaptureResultMetadataQueue(
            MQDescriptor<int8_t, SynchronizedReadWrite>* _aidl_return) override;
    ScopedAStatus isReconfigurationRequired(const CameraMetadata& in_oldSessionParams,
                                            const CameraMetadata& in_newSessionParams,
                                            bool* _aidl_return) override;
    ScopedAStatus processCaptureRequest(const std::vector<CaptureRequest>& in_requests,
                                        const std::vector<BufferCache>& in_cachesToRemove,
                                        int32_t* _aidl_return) override;
    ScopedAStatus signalStreamFlush(const std::vector<int32_t>& in_streamIds,
                                    int32_t in_streamConfigCounter) override;
    ScopedAStatus switchToOffline(const std::vector<int32_t>& in_streamsToKeep,
                                  CameraOfflineSessionInfo* out_offlineSessionInfo,
                                  std::shared_ptr<ICameraOfflineSession>* _aidl_return) override;
    ScopedAStatus repeatingRequestEnd(int32_t in_frameNumber,
                                      const std::vector<int32_t>& in_streamIds) override;

  private:
    struct ConfiguredStream {
        int32_t id = -1;
        int32_t width = 0;
        int32_t height = 0;
        PixelFormat format = PixelFormat::YCBCR_420_888;
        BufferUsage usage = static_cast<BufferUsage>(0);
        int32_t bufferSize = 0;
    };

    struct PendingBuffer {
        int32_t streamId = -1;
        int64_t bufferId = 0;
        buffer_handle_t handle = nullptr;
        int acquireFence = -1;
        ConfiguredStream stream;
    };

    struct PendingRequest {
        int32_t frameNumber = 0;
        ::android::hardware::camera::common::V1_0::helper::CameraMetadata settings;
        std::vector<PendingBuffer> buffers;
    };

    using MetadataQueue = AidlMessageQueue<int8_t, SynchronizedReadWrite>;
    using CirculatingBuffers = std::unordered_map<uint64_t, buffer_handle_t>;

    void captureLoop();
    void processPendingRequest(PendingRequest& req, uint64_t& lastFrameSeq);
    void abortPendingRequest(PendingRequest& req);
    bool fillYuvBuffer(const PendingBuffer& pb, const Nv12Frame& src, int* outReleaseFence);
    bool fillRgbaBuffer(const PendingBuffer& pb, const Nv12Frame& src, int* outReleaseFence);
    bool fillJpegBuffer(const PendingBuffer& pb, const Nv12Frame& src,
                        const ::android::hardware::camera::common::V1_0::helper::CameraMetadata& settings,
                        int* outReleaseFence);
    void sendResult(int32_t frameNumber,
                    const ::android::hardware::camera::common::V1_0::helper::CameraMetadata& resultMeta,
                    std::vector<::aidl::android::hardware::camera::device::StreamBuffer> outBufs);
    void freeStreamBuffersLocked(int32_t streamId);
    void freeAllBuffersLocked();

    static HandleImporter sHandleImporter;

    std::shared_ptr<MasCameraClient> mClient;
    std::shared_ptr<ICameraDeviceCallback> mCallback;
    ::android::hardware::camera::common::V1_0::helper::CameraMetadata mChars;
    std::unique_ptr<MetadataQueue> mRequestMetadataQueue;
    std::unique_ptr<MetadataQueue> mResultMetadataQueue;

    std::mutex mInterfaceMutex;
    std::mutex mCallbackMutex;
    std::mutex mBuffersMutex;
    std::map<int32_t, ConfiguredStream> mStreams;
    std::map<int32_t, CirculatingBuffers> mCirculatingBuffers;
    ::android::hardware::camera::common::V1_0::helper::CameraMetadata mLastSettings;
    bool mHasLastSettings = false;

    std::mutex mQueueMutex;
    std::condition_variable mQueueCv;
    std::deque<PendingRequest> mPendingRequests;
    std::atomic<bool> mFlushing{false};
    std::atomic<bool> mStopWorker{false};
    std::atomic<bool> mClosed{false};
    std::thread mWorkerThread;
};

}  // namespace mas::camera

#endif  // MAS_CAMERA_SESSION_H
