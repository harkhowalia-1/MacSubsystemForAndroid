/*
 * Mac Android Subsystem - AIDL ICameraDeviceSession implementation.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#define LOG_TAG "MasCameraSession"

#include "MasCameraSession.h"

#include <aidl/android/hardware/camera/device/BufferStatus.h>
#include <aidl/android/hardware/camera/device/CameraBlob.h>
#include <aidl/android/hardware/camera/device/CameraBlobId.h>
#include <aidl/android/hardware/camera/device/CaptureResult.h>
#include <aidl/android/hardware/camera/device/ErrorCode.h>
#include <aidl/android/hardware/camera/device/ErrorMsg.h>
#include <aidl/android/hardware/camera/device/NotifyMsg.h>
#include <aidl/android/hardware/camera/device/ShutterMsg.h>
#include <aidl/android/hardware/camera/device/StreamBuffer.h>
#include <aidl/android/hardware/camera/device/StreamType.h>
#include <aidlcommonsupport/NativeHandle.h>
#include <cutils/native_handle.h>
#include <jpeglib.h>
#include <libyuv.h>
#include <log/log.h>
#include <sync/sync.h>
#include <system/camera_metadata.h>
#include <ui/GraphicBufferMapper.h>
#include <utils/Timers.h>

#include <algorithm>
#include <cstring>

namespace mas::camera {

using ::aidl::android::hardware::camera::device::BufferStatus;
using ::aidl::android::hardware::camera::device::CameraBlob;
using ::aidl::android::hardware::camera::device::CameraBlobId;
using ::aidl::android::hardware::camera::device::CaptureResult;
using ::aidl::android::hardware::camera::device::ErrorCode;
using ::aidl::android::hardware::camera::device::ErrorMsg;
using ::aidl::android::hardware::camera::device::NotifyMsg;
using ::aidl::android::hardware::camera::device::ShutterMsg;
using ::aidl::android::hardware::camera::device::StreamBuffer;
using ::aidl::android::hardware::camera::device::StreamType;
using ::aidl::android::hardware::common::NativeHandle;

namespace {
constexpr size_t kMetadataQueueSize = 1024 * 1024;
constexpr int32_t kMaxBuffersPerStream = 4;
constexpr int32_t kMaxJpegBufferSize = 3 * 1024 * 1024;

NativeHandle makeReleaseFenceHandle(int fd) {
    if (fd < 0) return NativeHandle();
    NATIVE_HANDLE_DECLARE_STORAGE(storage, 1, 0);
    native_handle_t* h = native_handle_init(storage, 1, 0);
    h->data[0] = fd;
    NativeHandle aidl = android::dupToAidl(h);
    ::close(fd);
    return aidl;
}

bool encodeRgbToJpeg(const uint8_t* rgb, int width, int height, int quality,
                     uint8_t* dst, size_t maxBytes, size_t* outSize) {
    jpeg_compress_struct cinfo{};
    jpeg_error_mgr jerr{};
    cinfo.err = jpeg_std_error(&jerr);
    jpeg_create_compress(&cinfo);

    unsigned char* memBuf = nullptr;
    unsigned long memSize = 0;
    jpeg_mem_dest(&cinfo, &memBuf, &memSize);

    cinfo.image_width = static_cast<JDIMENSION>(width);
    cinfo.image_height = static_cast<JDIMENSION>(height);
    cinfo.input_components = 3;
    cinfo.in_color_space = JCS_RGB;

    jpeg_set_defaults(&cinfo);
    jpeg_set_quality(&cinfo, std::clamp(quality, 1, 100), TRUE);
    jpeg_start_compress(&cinfo, TRUE);

    const int rowStride = width * 3;
    while (cinfo.next_scanline < cinfo.image_height) {
        JSAMPROW rowPtr = const_cast<JSAMPROW>(rgb + static_cast<size_t>(cinfo.next_scanline) * rowStride);
        jpeg_write_scanlines(&cinfo, &rowPtr, 1);
    }

    jpeg_finish_compress(&cinfo);
    jpeg_destroy_compress(&cinfo);

    bool ok = false;
    if (memBuf != nullptr && memSize > 0 && memSize <= maxBytes) {
        memcpy(dst, memBuf, memSize);
        *outSize = static_cast<size_t>(memSize);
        ok = true;
    }
    if (memBuf != nullptr) {
        free(memBuf);
    }
    return ok;
}

}  // namespace

HandleImporter MasCameraSession::sHandleImporter;

MasCameraSession::MasCameraSession(
        std::shared_ptr<MasCameraClient> client,
        std::shared_ptr<ICameraDeviceCallback> callback,
        const ::android::hardware::camera::common::V1_0::helper::CameraMetadata& chars)
    : mClient(std::move(client)), mCallback(std::move(callback)), mChars(chars) {
    mRequestMetadataQueue = std::make_unique<MetadataQueue>(kMetadataQueueSize, false);
    mResultMetadataQueue = std::make_unique<MetadataQueue>(kMetadataQueueSize, false);
    mWorkerThread = std::thread(&MasCameraSession::captureLoop, this);
    ALOGI("Opened MasCameraSession");
}

MasCameraSession::~MasCameraSession() {
    close();
}

ScopedAStatus MasCameraSession::close() {
    std::lock_guard<std::mutex> il(mInterfaceMutex);
    if (mClosed.exchange(true)) {
        return toAidlStatus(Status::OK);
    }
    ALOGI("Closing MasCameraSession");
    mStopWorker.store(true);
    mQueueCv.notify_all();
    if (mWorkerThread.joinable()) {
        mWorkerThread.join();
    }
    {
        std::lock_guard<std::mutex> ql(mQueueMutex);
        while (!mPendingRequests.empty()) {
            PendingRequest req = std::move(mPendingRequests.front());
            mPendingRequests.pop_front();
            for (auto& pb : req.buffers) {
                if (pb.acquireFence >= 0) {
                    sHandleImporter.closeFence(pb.acquireFence);
                }
            }
        }
    }
    {
        std::lock_guard<std::mutex> bl(mBuffersMutex);
        freeAllBuffersLocked();
        mStreams.clear();
    }
    if (mClient) {
        mClient->stopStream();
    }
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraSession::configureStreams(const StreamConfiguration& cfg,
                                                 std::vector<HalStream>* _aidl_return) {
    std::lock_guard<std::mutex> il(mInterfaceMutex);
    if (mClosed.load() || _aidl_return == nullptr) {
        return toAidlStatus(Status::INTERNAL_ERROR);
    }

    // Drain any in-flight requests before reconfiguring.
    {
        std::unique_lock<std::mutex> ql(mQueueMutex);
        mQueueCv.wait(ql, [&]() { return mPendingRequests.empty() || mStopWorker.load(); });
    }

    std::lock_guard<std::mutex> bl(mBuffersMutex);
    std::unordered_map<int32_t, bool> keptIds;
    for (const auto& s : cfg.streams) {
        if (s.streamType != StreamType::OUTPUT) {
            ALOGE("Only OUTPUT streams are supported");
            return toAidlStatus(Status::ILLEGAL_ARGUMENT);
        }
        keptIds[s.id] = true;
    }
    for (auto it = mStreams.begin(); it != mStreams.end();) {
        if (keptIds.count(it->first) == 0) {
            freeStreamBuffersLocked(it->first);
            it = mStreams.erase(it);
        } else {
            ++it;
        }
    }

    _aidl_return->clear();
    _aidl_return->resize(cfg.streams.size());
    uint32_t maxW = 640, maxH = 480;

    for (size_t i = 0; i < cfg.streams.size(); ++i) {
        const Stream& s = cfg.streams[i];
        HalStream& hs = (*_aidl_return)[i];
        hs.id = s.id;
        hs.overrideDataSpace = s.dataSpace;
        hs.maxBuffers = kMaxBuffersPerStream;
        hs.consumerUsage = static_cast<BufferUsage>(0);
        hs.producerUsage = static_cast<BufferUsage>(
                static_cast<int64_t>(s.usage) |
                static_cast<int64_t>(BufferUsage::CPU_WRITE_OFTEN) |
                static_cast<int64_t>(BufferUsage::CAMERA_OUTPUT));
        hs.supportOffline = false;

        PixelFormat outFmt = s.format;
        switch (s.format) {
            case PixelFormat::BLOB:
            case PixelFormat::YCBCR_420_888:
            case PixelFormat::YV12:
            case PixelFormat::RGBA_8888:
                outFmt = s.format;
                break;
            case PixelFormat::IMPLEMENTATION_DEFINED: {
                const bool forEncoder =
                        (static_cast<int64_t>(s.usage) &
                         static_cast<int64_t>(BufferUsage::VIDEO_ENCODER)) != 0;
                // Virtio-gpu + ANGLE Metal virgl emulates NV12 as a 1.5x-height R8 texture,
                // so preview surfaces render cleanly when overridden to RGBA_8888.
                outFmt = forEncoder ? PixelFormat::YCBCR_420_888 : PixelFormat::RGBA_8888;
                break;
            }
            default:
                ALOGE("Unsupported stream format 0x%x", static_cast<int32_t>(s.format));
                return toAidlStatus(Status::ILLEGAL_ARGUMENT);
        }
        hs.overrideFormat = outFmt;

        ConfiguredStream cs{};
        cs.id = s.id;
        cs.width = s.width;
        cs.height = s.height;
        cs.format = outFmt;
        cs.usage = hs.producerUsage;
        cs.bufferSize = s.bufferSize > 0 ? s.bufferSize : kMaxJpegBufferSize;
        mStreams[s.id] = cs;

        if (static_cast<uint32_t>(s.width) > maxW) maxW = static_cast<uint32_t>(s.width);
        if (static_cast<uint32_t>(s.height) > maxH) maxH = static_cast<uint32_t>(s.height);
        ALOGI("Configured stream id=%d %dx%d fmt=0x%x (req=0x%x)",
              s.id, s.width, s.height, static_cast<int32_t>(outFmt), static_cast<int32_t>(s.format));
    }

    mHasLastSettings = false;
    if (mClient && !cfg.streams.empty()) {
        mClient->startStream(std::max(maxW, 1280u), std::max(maxH, 720u), 30);
    }
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraSession::constructDefaultRequestSettings(RequestTemplate in_type,
                                                                CameraMetadata* _aidl_return) {
    if (_aidl_return == nullptr) return toAidlStatus(Status::ILLEGAL_ARGUMENT);

    ::android::hardware::camera::common::V1_0::helper::CameraMetadata md(32, 256);

    const uint8_t colorAberration = ANDROID_COLOR_CORRECTION_ABERRATION_MODE_OFF;
    md.update(ANDROID_COLOR_CORRECTION_ABERRATION_MODE, &colorAberration, 1);

    const uint8_t aeAntibanding = ANDROID_CONTROL_AE_ANTIBANDING_MODE_AUTO;
    md.update(ANDROID_CONTROL_AE_ANTIBANDING_MODE, &aeAntibanding, 1);
    const int32_t aeComp = 0;
    md.update(ANDROID_CONTROL_AE_EXPOSURE_COMPENSATION, &aeComp, 1);
    const uint8_t aeLock = ANDROID_CONTROL_AE_LOCK_OFF;
    md.update(ANDROID_CONTROL_AE_LOCK, &aeLock, 1);
    const uint8_t aeMode = ANDROID_CONTROL_AE_MODE_ON;
    md.update(ANDROID_CONTROL_AE_MODE, &aeMode, 1);
    const uint8_t aePrecapture = ANDROID_CONTROL_AE_PRECAPTURE_TRIGGER_IDLE;
    md.update(ANDROID_CONTROL_AE_PRECAPTURE_TRIGGER, &aePrecapture, 1);
    const int32_t fpsRange[] = {15, 30};
    md.update(ANDROID_CONTROL_AE_TARGET_FPS_RANGE, fpsRange, 2);

    const uint8_t afMode = ANDROID_CONTROL_AF_MODE_OFF;
    md.update(ANDROID_CONTROL_AF_MODE, &afMode, 1);
    const uint8_t afTrigger = ANDROID_CONTROL_AF_TRIGGER_IDLE;
    md.update(ANDROID_CONTROL_AF_TRIGGER, &afTrigger, 1);

    const uint8_t awbLock = ANDROID_CONTROL_AWB_LOCK_OFF;
    md.update(ANDROID_CONTROL_AWB_LOCK, &awbLock, 1);
    const uint8_t awbMode = ANDROID_CONTROL_AWB_MODE_AUTO;
    md.update(ANDROID_CONTROL_AWB_MODE, &awbMode, 1);

    uint8_t intent = ANDROID_CONTROL_CAPTURE_INTENT_PREVIEW;
    switch (in_type) {
        case RequestTemplate::PREVIEW:
            intent = ANDROID_CONTROL_CAPTURE_INTENT_PREVIEW;
            break;
        case RequestTemplate::STILL_CAPTURE:
            intent = ANDROID_CONTROL_CAPTURE_INTENT_STILL_CAPTURE;
            break;
        case RequestTemplate::VIDEO_RECORD:
            intent = ANDROID_CONTROL_CAPTURE_INTENT_VIDEO_RECORD;
            break;
        case RequestTemplate::VIDEO_SNAPSHOT:
            intent = ANDROID_CONTROL_CAPTURE_INTENT_VIDEO_SNAPSHOT;
            break;
        case RequestTemplate::ZERO_SHUTTER_LAG:
            intent = ANDROID_CONTROL_CAPTURE_INTENT_ZERO_SHUTTER_LAG;
            break;
        case RequestTemplate::MANUAL:
            intent = ANDROID_CONTROL_CAPTURE_INTENT_MANUAL;
            break;
        default:
            return toAidlStatus(Status::ILLEGAL_ARGUMENT);
    }
    md.update(ANDROID_CONTROL_CAPTURE_INTENT, &intent, 1);

    const uint8_t effectMode = ANDROID_CONTROL_EFFECT_MODE_OFF;
    md.update(ANDROID_CONTROL_EFFECT_MODE, &effectMode, 1);
    const uint8_t controlMode = ANDROID_CONTROL_MODE_AUTO;
    md.update(ANDROID_CONTROL_MODE, &controlMode, 1);
    const uint8_t sceneMode = ANDROID_CONTROL_SCENE_MODE_DISABLED;
    md.update(ANDROID_CONTROL_SCENE_MODE, &sceneMode, 1);
    const uint8_t stabMode = ANDROID_CONTROL_VIDEO_STABILIZATION_MODE_OFF;
    md.update(ANDROID_CONTROL_VIDEO_STABILIZATION_MODE, &stabMode, 1);

    const uint8_t flashMode = ANDROID_FLASH_MODE_OFF;
    md.update(ANDROID_FLASH_MODE, &flashMode, 1);
    const int32_t jpegOrient = 0;
    md.update(ANDROID_JPEG_ORIENTATION, &jpegOrient, 1);
    const uint8_t jpegQuality = 90;
    md.update(ANDROID_JPEG_QUALITY, &jpegQuality, 1);
    const uint8_t thumbQuality = 85;
    md.update(ANDROID_JPEG_THUMBNAIL_QUALITY, &thumbQuality, 1);
    const int32_t thumbSize[] = {0, 0};
    md.update(ANDROID_JPEG_THUMBNAIL_SIZE, thumbSize, 2);

    const uint8_t oisMode = ANDROID_LENS_OPTICAL_STABILIZATION_MODE_OFF;
    md.update(ANDROID_LENS_OPTICAL_STABILIZATION_MODE, &oisMode, 1);
    const uint8_t nrMode = ANDROID_NOISE_REDUCTION_MODE_OFF;
    md.update(ANDROID_NOISE_REDUCTION_MODE, &nrMode, 1);
    const int32_t cropRegion[] = {0, 0, 1280, 720};
    md.update(ANDROID_SCALER_CROP_REGION, cropRegion, 4);
    const uint8_t faceMode = ANDROID_STATISTICS_FACE_DETECT_MODE_OFF;
    md.update(ANDROID_STATISTICS_FACE_DETECT_MODE, &faceMode, 1);
    const uint8_t hotpixelMode = ANDROID_STATISTICS_HOT_PIXEL_MAP_MODE_OFF;
    md.update(ANDROID_STATISTICS_HOT_PIXEL_MAP_MODE, &hotpixelMode, 1);

    const camera_metadata_t* raw = md.getAndLock();
    const size_t bytes = get_camera_metadata_size(raw);
    _aidl_return->metadata.assign(reinterpret_cast<const uint8_t*>(raw),
                                  reinterpret_cast<const uint8_t*>(raw) + bytes);
    md.unlock(raw);
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraSession::flush() {
    std::lock_guard<std::mutex> il(mInterfaceMutex);
    mFlushing.store(true);
    mQueueCv.notify_all();
    {
        std::unique_lock<std::mutex> ql(mQueueMutex);
        mQueueCv.wait(ql, [&]() { return mPendingRequests.empty() || mStopWorker.load(); });
    }
    mFlushing.store(false);
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraSession::getCaptureRequestMetadataQueue(
        MQDescriptor<int8_t, SynchronizedReadWrite>* _aidl_return) {
    *_aidl_return = mRequestMetadataQueue->dupeDesc();
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraSession::getCaptureResultMetadataQueue(
        MQDescriptor<int8_t, SynchronizedReadWrite>* _aidl_return) {
    *_aidl_return = mResultMetadataQueue->dupeDesc();
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraSession::isReconfigurationRequired(const CameraMetadata&,
                                                          const CameraMetadata&,
                                                          bool* _aidl_return) {
    *_aidl_return = false;
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraSession::processCaptureRequest(
        const std::vector<CaptureRequest>& in_requests,
        const std::vector<BufferCache>& in_cachesToRemove,
        int32_t* _aidl_return) {
    std::lock_guard<std::mutex> il(mInterfaceMutex);
    if (_aidl_return == nullptr) return toAidlStatus(Status::ILLEGAL_ARGUMENT);
    *_aidl_return = 0;
    if (mClosed.load()) return toAidlStatus(Status::INTERNAL_ERROR);

    {
        std::lock_guard<std::mutex> bl(mBuffersMutex);
        for (const auto& cache : in_cachesToRemove) {
            auto sit = mCirculatingBuffers.find(cache.streamId);
            if (sit == mCirculatingBuffers.end()) continue;
            auto bit = sit->second.find(static_cast<uint64_t>(cache.bufferId));
            if (bit != sit->second.end()) {
                sHandleImporter.freeBuffer(bit->second);
                sit->second.erase(bit);
            }
        }
    }

    for (const auto& req : in_requests) {
        ::android::hardware::camera::common::V1_0::helper::CameraMetadata settings;
        if (req.fmqSettingsSize > 0) {
            std::vector<uint8_t> rawBuf(static_cast<size_t>(req.fmqSettingsSize));
            if (!mRequestMetadataQueue->read(reinterpret_cast<int8_t*>(rawBuf.data()),
                                             rawBuf.size())) {
                ALOGE("Failed to read request settings from FMQ");
                return toAidlStatus(Status::INTERNAL_ERROR);
            }
            size_t rawSz = rawBuf.size();
            const camera_metadata_t* cm = reinterpret_cast<const camera_metadata_t*>(rawBuf.data());
            if (validate_camera_metadata_structure(cm, &rawSz) != 0) {
                return toAidlStatus(Status::ILLEGAL_ARGUMENT);
            }
            settings = cm;
            mLastSettings = settings;
            mHasLastSettings = true;
        } else if (!req.settings.metadata.empty()) {
            size_t sz = req.settings.metadata.size();
            const camera_metadata_t* cm =
                    reinterpret_cast<const camera_metadata_t*>(req.settings.metadata.data());
            if (validate_camera_metadata_structure(cm, &sz) != 0) {
                return toAidlStatus(Status::ILLEGAL_ARGUMENT);
            }
            settings = cm;
            mLastSettings = settings;
            mHasLastSettings = true;
        } else if (mHasLastSettings) {
            settings = mLastSettings;
        }

        PendingRequest pending{};
        pending.frameNumber = req.frameNumber;
        pending.settings = std::move(settings);

        {
            std::lock_guard<std::mutex> bl(mBuffersMutex);
            for (const auto& sb : req.outputBuffers) {
                auto stIt = mStreams.find(sb.streamId);
                if (stIt == mStreams.end()) {
                    ALOGE("Unknown stream id %d in capture request", sb.streamId);
                    return toAidlStatus(Status::ILLEGAL_ARGUMENT);
                }
                const uint64_t bufId = static_cast<uint64_t>(sb.bufferId);
                CirculatingBuffers& cbs = mCirculatingBuffers[sb.streamId];
                auto cbIt = cbs.find(bufId);
                buffer_handle_t imported = nullptr;
                if (cbIt != cbs.end()) {
                    imported = cbIt->second;
                } else {
                    native_handle_t* rawHandle = android::makeFromAidl(sb.buffer);
                    if (rawHandle == nullptr || (rawHandle->numFds == 0 && rawHandle->numInts == 0)) {
                        if (rawHandle) native_handle_delete(rawHandle);
                        ALOGE("Null buffer handle for stream %d bufId %llu",
                              sb.streamId, static_cast<unsigned long long>(bufId));
                        return toAidlStatus(Status::ILLEGAL_ARGUMENT);
                    }
                    buffer_handle_t h = rawHandle;
                    sHandleImporter.importBuffer(h);
                    native_handle_delete(rawHandle);
                    if (h == nullptr) {
                        ALOGE("importBuffer failed for stream %d", sb.streamId);
                        return toAidlStatus(Status::INTERNAL_ERROR);
                    }
                    cbs[bufId] = h;
                    imported = h;
                }

                int acquireFd = -1;
                if (!sb.acquireFence.fds.empty()) {
                    native_handle_t* fenceHandle = android::makeFromAidl(sb.acquireFence);
                    if (fenceHandle != nullptr) {
                        sHandleImporter.importFence(fenceHandle, acquireFd);
                        native_handle_delete(fenceHandle);
                    }
                }

                PendingBuffer pb{};
                pb.streamId = sb.streamId;
                pb.bufferId = sb.bufferId;
                pb.handle = imported;
                pb.acquireFence = acquireFd;
                pb.stream = stIt->second;
                pending.buffers.push_back(pb);
            }
        }

        {
            std::lock_guard<std::mutex> ql(mQueueMutex);
            mPendingRequests.push_back(std::move(pending));
        }
        mQueueCv.notify_one();
        (*_aidl_return)++;
    }

    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraSession::signalStreamFlush(const std::vector<int32_t>&, int32_t) {
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraSession::switchToOffline(const std::vector<int32_t>&,
                                                CameraOfflineSessionInfo*,
                                                std::shared_ptr<ICameraOfflineSession>*) {
    return toAidlStatus(Status::OPERATION_NOT_SUPPORTED);
}

ScopedAStatus MasCameraSession::repeatingRequestEnd(int32_t, const std::vector<int32_t>&) {
    return toAidlStatus(Status::OK);
}

// MARK: - Capture Worker Thread

void MasCameraSession::captureLoop() {
    uint64_t lastFrameSeq = 0;
    while (!mStopWorker.load()) {
        PendingRequest req;
        {
            std::unique_lock<std::mutex> ql(mQueueMutex);
            mQueueCv.wait(ql, [&]() { return !mPendingRequests.empty() || mStopWorker.load(); });
            if (mStopWorker.load()) break;
            req = std::move(mPendingRequests.front());
            mPendingRequests.pop_front();
        }

        if (mFlushing.load()) {
            abortPendingRequest(req);
        } else {
            processPendingRequest(req, lastFrameSeq);
        }

        mQueueCv.notify_all();
    }
}

void MasCameraSession::abortPendingRequest(PendingRequest& req) {
    if (mCallback) {
        NotifyMsg err{};
        err.set<NotifyMsg::Tag::error>(ErrorMsg{
                .frameNumber = req.frameNumber,
                .errorStreamId = -1,
                .errorCode = ErrorCode::ERROR_REQUEST,
        });
        std::lock_guard<std::mutex> cl(mCallbackMutex);
        mCallback->notify({err});
    }

    std::vector<StreamBuffer> outBufs;
    outBufs.reserve(req.buffers.size());
    for (auto& pb : req.buffers) {
        StreamBuffer sb{};
        sb.streamId = pb.streamId;
        sb.bufferId = pb.bufferId;
        sb.status = BufferStatus::ERROR;
        sb.releaseFence = makeReleaseFenceHandle(pb.acquireFence);
        pb.acquireFence = -1;
        outBufs.push_back(std::move(sb));
    }

    ::android::hardware::camera::common::V1_0::helper::CameraMetadata emptyMd;
    sendResult(req.frameNumber, emptyMd, std::move(outBufs));
}

void MasCameraSession::processPendingRequest(PendingRequest& req, uint64_t& lastFrameSeq) {
    Nv12Frame frame;
    if (mClient && mClient->waitForNextFrame(lastFrameSeq, 66, &frame)) {
        lastFrameSeq = frame.seq;
    } else if (mClient) {
        mClient->copyLatestOrPlaceholder(1280, 720, &frame);
    } else {
        frame.width = 1280;
        frame.height = 720;
        frame.y.assign(1280u * 720u, 24);
        frame.uv.assign(1280u * 360u, 128);
    }

    const int64_t shutterTs = systemTime(SYSTEM_TIME_MONOTONIC);
    if (mCallback) {
        NotifyMsg shutter{};
        shutter.set<NotifyMsg::Tag::shutter>(ShutterMsg{
                .frameNumber = req.frameNumber,
                .timestamp = shutterTs,
        });
        std::lock_guard<std::mutex> cl(mCallbackMutex);
        mCallback->notify({shutter});
    }

    std::vector<StreamBuffer> outBufs;
    outBufs.reserve(req.buffers.size());

    for (auto& pb : req.buffers) {
        if (pb.acquireFence >= 0) {
            int rc = sync_wait(pb.acquireFence, 1000);
            if (rc != 0) {
                ALOGW("acquireFence timeout on frame %d stream %d", req.frameNumber, pb.streamId);
            }
            sHandleImporter.closeFence(pb.acquireFence);
            pb.acquireFence = -1;
        }

        int releaseFence = -1;
        bool ok = false;
        if (pb.stream.format == PixelFormat::BLOB) {
            ok = fillJpegBuffer(pb, frame, req.settings, &releaseFence);
        } else if (pb.stream.format == PixelFormat::RGBA_8888) {
            ok = fillRgbaBuffer(pb, frame, &releaseFence);
        } else {
            ok = fillYuvBuffer(pb, frame, &releaseFence);
        }

        StreamBuffer sb{};
        sb.streamId = pb.streamId;
        sb.bufferId = pb.bufferId;
        sb.status = ok ? BufferStatus::OK : BufferStatus::ERROR;
        sb.releaseFence = makeReleaseFenceHandle(releaseFence);
        outBufs.push_back(std::move(sb));
    }

    ::android::hardware::camera::common::V1_0::helper::CameraMetadata resultMd = req.settings;
    resultMd.update(ANDROID_SENSOR_TIMESTAMP, &shutterTs, 1);
    const uint8_t aeState = ANDROID_CONTROL_AE_STATE_CONVERGED;
    resultMd.update(ANDROID_CONTROL_AE_STATE, &aeState, 1);
    const uint8_t afState = ANDROID_CONTROL_AF_STATE_INACTIVE;
    resultMd.update(ANDROID_CONTROL_AF_STATE, &afState, 1);
    const uint8_t awbState = ANDROID_CONTROL_AWB_STATE_CONVERGED;
    resultMd.update(ANDROID_CONTROL_AWB_STATE, &awbState, 1);
    const uint8_t flashState = ANDROID_FLASH_STATE_UNAVAILABLE;
    resultMd.update(ANDROID_FLASH_STATE, &flashState, 1);
    const uint8_t pipelineDepth = 1;
    resultMd.update(ANDROID_REQUEST_PIPELINE_DEPTH, &pipelineDepth, 1);
    const uint8_t sceneFlicker = ANDROID_STATISTICS_SCENE_FLICKER_NONE;
    resultMd.update(ANDROID_STATISTICS_SCENE_FLICKER, &sceneFlicker, 1);

    sendResult(req.frameNumber, resultMd, std::move(outBufs));
}

namespace {
// Center-crops `src` NV12 to match `dstW:dstH` aspect ratio (preventing stretching when
// e.g. 1280x720 16:9 Mac camera feeds a 640x480 4:3 Android preview) and scales to dstW x dstH.
void cropAndScaleNv12(const Nv12Frame& src, int dstW, int dstH,
                      std::vector<uint8_t>& outY, std::vector<uint8_t>& outUV) {
    const int srcW = static_cast<int>(src.width);
    const int srcH = static_cast<int>(src.height);
    int cropW = srcW;
    int cropH = srcH;
    // Compare srcW/srcH vs dstW/dstH using cross-multiplication.
    if (static_cast<int64_t>(srcW) * dstH > static_cast<int64_t>(dstW) * srcH) {
        cropW = static_cast<int>((static_cast<int64_t>(srcH) * dstW) / dstH) & ~1;
    } else if (static_cast<int64_t>(srcW) * dstH < static_cast<int64_t>(dstW) * srcH) {
        cropH = static_cast<int>((static_cast<int64_t>(srcW) * dstH) / dstW) & ~1;
    }
    cropW = std::max(2, std::min(srcW, cropW));
    cropH = std::max(2, std::min(srcH, cropH));
    const int cropX = ((srcW - cropW) / 2) & ~1;
    const int cropY = ((srcH - cropH) / 2) & ~1;

    const uint8_t* yPtr = src.y.data() + static_cast<size_t>(cropY) * srcW + cropX;
    const uint8_t* uvPtr = src.uv.data() + static_cast<size_t>(cropY / 2) * srcW + cropX;

    outY.resize(static_cast<size_t>(dstW) * dstH);
    outUV.resize(static_cast<size_t>(dstW) * (dstH / 2));
    libyuv::NV12Scale(yPtr, srcW, uvPtr, srcW, cropW, cropH,
                      outY.data(), dstW, outUV.data(), dstW,
                      dstW, dstH, libyuv::kFilterBilinear);
}
}  // namespace

bool MasCameraSession::fillRgbaBuffer(const PendingBuffer& pb, const Nv12Frame& src,
                                      int* outReleaseFence) {
    const int dstW = pb.stream.width;
    const int dstH = pb.stream.height;
    if (dstW <= 0 || dstH <= 0 || src.width == 0 || src.height == 0) return false;

    buffer_handle_t handle = pb.handle;
    uint32_t pixelStride = static_cast<uint32_t>(dstW);
    if (android::GraphicBufferMapper::get().getStride(handle, &pixelStride) != android::OK ||
        pixelStride < static_cast<uint32_t>(dstW)) {
        pixelStride = static_cast<uint32_t>(dstW);
    }

    android::Rect rect{0, 0, dstW, dstH};
    void* ptr = sHandleImporter.lock(handle, static_cast<uint64_t>(pb.stream.usage), rect);
    if (ptr == nullptr) {
        ALOGE("lock failed for RGBA_8888 stream %d (%dx%d)", pb.streamId, dstW, dstH);
        return false;
    }

    std::vector<uint8_t> scaledY;
    std::vector<uint8_t> scaledUV;
    const uint8_t* nv12Y = src.y.data();
    const uint8_t* nv12UV = src.uv.data();
    int nv12Stride = static_cast<int>(src.width);
    if (static_cast<int>(src.width) != dstW || static_cast<int>(src.height) != dstH) {
        cropAndScaleNv12(src, dstW, dstH, scaledY, scaledUV);
        nv12Y = scaledY.data();
        nv12UV = scaledUV.data();
        nv12Stride = dstW;
    }

    // In little-endian memory, Android RGBA_8888 ([R,G,B,A]) corresponds to libyuv ABGR.
    libyuv::NV12ToABGR(nv12Y, nv12Stride, nv12UV, nv12Stride,
                       static_cast<uint8_t*>(ptr), static_cast<int>(pixelStride) * 4,
                       dstW, dstH);

    *outReleaseFence = sHandleImporter.unlock(handle);
    return true;
}

bool MasCameraSession::fillYuvBuffer(const PendingBuffer& pb, const Nv12Frame& src,
                                     int* outReleaseFence) {
    const int dstW = pb.stream.width;
    const int dstH = pb.stream.height;
    if (dstW <= 0 || dstH <= 0 || src.width == 0 || src.height == 0) return false;

    android::Rect rect{0, 0, dstW, dstH};
    buffer_handle_t handle = pb.handle;
    android_ycbcr ycbcr = sHandleImporter.lockYCbCr(
            handle, static_cast<uint64_t>(pb.stream.usage), rect);
    if (ycbcr.y == nullptr || ycbcr.cb == nullptr || ycbcr.cr == nullptr) {
        ALOGE("lockYCbCr failed for stream %d (%dx%d)", pb.streamId, dstW, dstH);
        return false;
    }

    // Center-crop and scale NV12 if stream size differs from capture size.
    std::vector<uint8_t> scaledY;
    std::vector<uint8_t> scaledUV;
    const uint8_t* nv12Y = src.y.data();
    const uint8_t* nv12UV = src.uv.data();
    int nv12YStride = static_cast<int>(src.width);
    int nv12UVStride = static_cast<int>(src.width);

    if (static_cast<int>(src.width) != dstW || static_cast<int>(src.height) != dstH) {
        cropAndScaleNv12(src, dstW, dstH, scaledY, scaledUV);
        nv12Y = scaledY.data();
        nv12UV = scaledUV.data();
        nv12YStride = dstW;
        nv12UVStride = dstW;
    }

    uint8_t* dstY = static_cast<uint8_t*>(ycbcr.y);
    uint8_t* dstCb = static_cast<uint8_t*>(ycbcr.cb);
    uint8_t* dstCr = static_cast<uint8_t*>(ycbcr.cr);
    const int yStride = static_cast<int>(ycbcr.ystride);
    const int cStride = static_cast<int>(ycbcr.cstride);
    const int chromaStep = static_cast<int>(ycbcr.chroma_step);

    if (chromaStep == 1) {
        // Planar I420 or YV12: libyuv writes U into dstCb and V into dstCr regardless of plane order.
        libyuv::NV12ToI420(nv12Y, nv12YStride, nv12UV, nv12UVStride,
                           dstY, yStride, dstCb, cStride, dstCr, cStride,
                           dstW, dstH);
    } else if (chromaStep == 2) {
        // Copy Y plane.
        for (int r = 0; r < dstH; ++r) {
            memcpy(dstY + static_cast<size_t>(r) * yStride,
                   nv12Y + static_cast<size_t>(r) * nv12YStride,
                   static_cast<size_t>(dstW));
        }
        const int uvH = dstH / 2;
        if (dstCb < dstCr) {
            // Semi-planar NV12 (UV interleaved).
            for (int r = 0; r < uvH; ++r) {
                memcpy(dstCb + static_cast<size_t>(r) * cStride,
                       nv12UV + static_cast<size_t>(r) * nv12UVStride,
                       static_cast<size_t>(dstW));
            }
        } else {
            // Semi-planar NV21 (VU interleaved): swap U/V pairs.
            for (int r = 0; r < uvH; ++r) {
                const uint8_t* s = nv12UV + static_cast<size_t>(r) * nv12UVStride;
                uint8_t* d = dstCr + static_cast<size_t>(r) * cStride;
                for (int x = 0; x + 1 < dstW; x += 2) {
                    d[x] = s[x + 1];
                    d[x + 1] = s[x];
                }
            }
        }
    } else {
        ALOGE("Unexpected chroma_step=%d", chromaStep);
        *outReleaseFence = sHandleImporter.unlock(handle);
        return false;
    }

    *outReleaseFence = sHandleImporter.unlock(handle);
    return true;
}

bool MasCameraSession::fillJpegBuffer(
        const PendingBuffer& pb,
        const Nv12Frame& src,
        const ::android::hardware::camera::common::V1_0::helper::CameraMetadata& settings,
        int* outReleaseFence) {
    const int dstW = pb.stream.width;
    const int dstH = pb.stream.height;
    const size_t maxBufSize = static_cast<size_t>(
            pb.stream.bufferSize > 0 ? pb.stream.bufferSize : kMaxJpegBufferSize);
    if (maxBufSize <= sizeof(CameraBlob)) return false;

    int quality = 90;
    auto entry = settings.find(ANDROID_JPEG_QUALITY);
    if (entry.count > 0) {
        quality = entry.data.u8[0];
    }

    // Scale NV12 -> target size -> RGB24 (libyuv RAW = [R, G, B]).
    std::vector<uint8_t> scaledY;
    std::vector<uint8_t> scaledUV;
    const uint8_t* nv12Y = src.y.data();
    const uint8_t* nv12UV = src.uv.data();
    int nv12Stride = static_cast<int>(src.width);

    if (static_cast<int>(src.width) != dstW || static_cast<int>(src.height) != dstH) {
        cropAndScaleNv12(src, dstW, dstH, scaledY, scaledUV);
        nv12Y = scaledY.data();
        nv12UV = scaledUV.data();
        nv12Stride = dstW;
    }

    // Convert NV12 -> I420 -> RAW (R,G,B byte order for libjpeg JCS_RGB).
    std::vector<uint8_t> i420Y(static_cast<size_t>(dstW) * dstH);
    std::vector<uint8_t> i420U(static_cast<size_t>(dstW / 2) * (dstH / 2));
    std::vector<uint8_t> i420V(static_cast<size_t>(dstW / 2) * (dstH / 2));
    libyuv::NV12ToI420(nv12Y, nv12Stride, nv12UV, nv12Stride,
                       i420Y.data(), dstW, i420U.data(), dstW / 2, i420V.data(), dstW / 2,
                       dstW, dstH);

    std::vector<uint8_t> rgb(static_cast<size_t>(dstW) * dstH * 3);
    // Note: in libyuv, I420ToRAW outputs B,G,R; I420ToRGB24 outputs B,G,R on LE?
    // Wait: libyuv::I420ToRAW outputs R,G,B in memory! Let's use I420ToRAW.
    libyuv::I420ToRAW(i420Y.data(), dstW, i420U.data(), dstW / 2, i420V.data(), dstW / 2,
                      rgb.data(), dstW * 3, dstW, dstH);

    buffer_handle_t handle = pb.handle;
    void* ptr = sHandleImporter.lock(handle, static_cast<uint64_t>(pb.stream.usage), maxBufSize);
    if (ptr == nullptr) {
        ALOGE("lock failed for JPEG buffer (size=%zu)", maxBufSize);
        return false;
    }

    size_t jpegSize = 0;
    const size_t maxJpegBytes = maxBufSize - sizeof(CameraBlob);
    bool ok = encodeRgbToJpeg(rgb.data(), dstW, dstH, quality,
                              static_cast<uint8_t*>(ptr), maxJpegBytes, &jpegSize);
    if (ok) {
        CameraBlob blob{};
        blob.blobId = CameraBlobId::JPEG;
        blob.blobSizeBytes = static_cast<int32_t>(jpegSize);
        memcpy(static_cast<uint8_t*>(ptr) + maxBufSize - sizeof(CameraBlob), &blob, sizeof(blob));
    }

    *outReleaseFence = sHandleImporter.unlock(handle);
    return ok;
}

void MasCameraSession::sendResult(
        int32_t frameNumber,
        const ::android::hardware::camera::common::V1_0::helper::CameraMetadata& resultMeta,
        std::vector<StreamBuffer> outBufs) {
    if (!mCallback) return;

    CaptureResult res{};
    res.frameNumber = frameNumber;
    res.outputBuffers = std::move(outBufs);
    res.inputBuffer.streamId = -1;
    res.partialResult = resultMeta.isEmpty() ? 0 : 1;

    if (!resultMeta.isEmpty()) {
        const camera_metadata_t* raw = resultMeta.getAndLock();
        const size_t bytes = get_camera_metadata_size(raw);
        if (mResultMetadataQueue->availableToWrite() >= bytes &&
            mResultMetadataQueue->write(reinterpret_cast<const int8_t*>(raw), bytes)) {
            res.fmqResultSize = static_cast<int64_t>(bytes);
        } else {
            res.fmqResultSize = 0;
            res.result.metadata.assign(reinterpret_cast<const uint8_t*>(raw),
                                       reinterpret_cast<const uint8_t*>(raw) + bytes);
        }
        resultMeta.unlock(raw);
    }

    std::vector<CaptureResult> results;
    results.push_back(std::move(res));
    std::lock_guard<std::mutex> cl(mCallbackMutex);
    auto st = mCallback->processCaptureResult(results);
    if (!st.isOk()) {
        ALOGW("processCaptureResult failed for frame %d: %s", frameNumber, st.getDescription().c_str());
    }
}

void MasCameraSession::freeStreamBuffersLocked(int32_t streamId) {
    auto it = mCirculatingBuffers.find(streamId);
    if (it == mCirculatingBuffers.end()) return;
    for (auto& pair : it->second) {
        sHandleImporter.freeBuffer(pair.second);
    }
    mCirculatingBuffers.erase(it);
}

void MasCameraSession::freeAllBuffersLocked() {
    for (auto& streamPair : mCirculatingBuffers) {
        for (auto& bufPair : streamPair.second) {
            sHandleImporter.freeBuffer(bufPair.second);
        }
    }
    mCirculatingBuffers.clear();
}

}  // namespace mas::camera
