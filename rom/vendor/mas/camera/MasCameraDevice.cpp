/*
 * Mac Android Subsystem - AIDL ICameraDevice implementation.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#define LOG_TAG "MasCameraDevice"

#include "MasCameraDevice.h"

#include <aidl/android/hardware/camera/device/StreamType.h>
#include <log/log.h>
#include <system/camera_metadata.h>
#include <system/graphics.h>

#include <vector>

namespace mas::camera {

using ::aidl::android::hardware::camera::device::StreamType;

namespace {
struct SupportedSize {
    int32_t width;
    int32_t height;
};

constexpr SupportedSize kSupportedSizes[] = {
        {1280, 720},
        {640, 480},
        {320, 240},
};

constexpr int64_t kMinFrameDurationNs = 33333333LL; // 30 fps
constexpr int32_t kMaxJpegSize = 3 * 1024 * 1024;
}  // namespace

MasCameraDevice::MasCameraDevice(std::string cameraId, std::shared_ptr<MasCameraClient> client)
    : mCameraId(std::move(cameraId)), mClient(std::move(client)) {
    buildCharacteristics();
}

void MasCameraDevice::buildCharacteristics() {
    auto& md = mChars;

    const uint8_t hwLevel = ANDROID_INFO_SUPPORTED_HARDWARE_LEVEL_LIMITED;
    md.update(ANDROID_INFO_SUPPORTED_HARDWARE_LEVEL, &hwLevel, 1);

    const uint8_t capabilities[] = {
            ANDROID_REQUEST_AVAILABLE_CAPABILITIES_BACKWARD_COMPATIBLE,
    };
    md.update(ANDROID_REQUEST_AVAILABLE_CAPABILITIES, capabilities, 1);

    // Color correction
    const uint8_t aberrationModes[] = {ANDROID_COLOR_CORRECTION_ABERRATION_MODE_OFF};
    md.update(ANDROID_COLOR_CORRECTION_AVAILABLE_ABERRATION_MODES, aberrationModes, 1);

    // Control (AE / AF / AWB)
    const uint8_t antibanding[] = {ANDROID_CONTROL_AE_ANTIBANDING_MODE_AUTO};
    md.update(ANDROID_CONTROL_AE_AVAILABLE_ANTIBANDING_MODES, antibanding, 1);
    const uint8_t aeModes[] = {ANDROID_CONTROL_AE_MODE_ON};
    md.update(ANDROID_CONTROL_AE_AVAILABLE_MODES, aeModes, 1);
    const int32_t fpsRanges[] = {15, 30, 30, 30};
    md.update(ANDROID_CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES, fpsRanges, 4);
    const int32_t aeCompRange[] = {0, 0};
    md.update(ANDROID_CONTROL_AE_COMPENSATION_RANGE, aeCompRange, 2);
    const camera_metadata_rational_t aeCompStep[] = {{0, 1}};
    md.update(ANDROID_CONTROL_AE_COMPENSATION_STEP, aeCompStep, 1);
    const uint8_t aeLockAvail = ANDROID_CONTROL_AE_LOCK_AVAILABLE_FALSE;
    md.update(ANDROID_CONTROL_AE_LOCK_AVAILABLE, &aeLockAvail, 1);

    const uint8_t afModes[] = {ANDROID_CONTROL_AF_MODE_OFF};
    md.update(ANDROID_CONTROL_AF_AVAILABLE_MODES, afModes, 1);
    const uint8_t effectModes[] = {ANDROID_CONTROL_EFFECT_MODE_OFF};
    md.update(ANDROID_CONTROL_AVAILABLE_EFFECTS, effectModes, 1);
    const uint8_t ctrlModes[] = {ANDROID_CONTROL_MODE_OFF, ANDROID_CONTROL_MODE_AUTO};
    md.update(ANDROID_CONTROL_AVAILABLE_MODES, ctrlModes, 2);
    const uint8_t sceneModes[] = {ANDROID_CONTROL_SCENE_MODE_DISABLED};
    md.update(ANDROID_CONTROL_AVAILABLE_SCENE_MODES, sceneModes, 1);
    const uint8_t videoStabModes[] = {ANDROID_CONTROL_VIDEO_STABILIZATION_MODE_OFF};
    md.update(ANDROID_CONTROL_AVAILABLE_VIDEO_STABILIZATION_MODES, videoStabModes, 1);
    const uint8_t awbModes[] = {ANDROID_CONTROL_AWB_MODE_AUTO};
    md.update(ANDROID_CONTROL_AWB_AVAILABLE_MODES, awbModes, 1);
    const uint8_t awbLockAvail = ANDROID_CONTROL_AWB_LOCK_AVAILABLE_FALSE;
    md.update(ANDROID_CONTROL_AWB_LOCK_AVAILABLE, &awbLockAvail, 1);
    const int32_t maxRegions[] = {0, 0, 0};
    md.update(ANDROID_CONTROL_MAX_REGIONS, maxRegions, 3);

    // Edge / Flash / Noise reduction / Shading
    const uint8_t edgeModes[] = {ANDROID_EDGE_MODE_OFF};
    md.update(ANDROID_EDGE_AVAILABLE_EDGE_MODES, edgeModes, 1);
    const uint8_t flashAvail = ANDROID_FLASH_INFO_AVAILABLE_FALSE;
    md.update(ANDROID_FLASH_INFO_AVAILABLE, &flashAvail, 1);
    const uint8_t nrModes[] = {ANDROID_NOISE_REDUCTION_MODE_OFF};
    md.update(ANDROID_NOISE_REDUCTION_AVAILABLE_NOISE_REDUCTION_MODES, nrModes, 1);
    const uint8_t shadingModes[] = {ANDROID_SHADING_MODE_OFF};
    md.update(ANDROID_SHADING_AVAILABLE_MODES, shadingModes, 1);

    // JPEG
    const int32_t thumbSizes[] = {0, 0, 320, 240};
    md.update(ANDROID_JPEG_AVAILABLE_THUMBNAIL_SIZES, thumbSizes, 4);
    md.update(ANDROID_JPEG_MAX_SIZE, &kMaxJpegSize, 1);

    // Lens (BACK facing ensures both legacy Camera.open() and Camera2/CameraX/Aperture work)
    const uint8_t facing = ANDROID_LENS_FACING_BACK;
    md.update(ANDROID_LENS_FACING, &facing, 1);
    const float apertures[] = {2.0f};
    md.update(ANDROID_LENS_INFO_AVAILABLE_APERTURES, apertures, 1);
    const float focalLengths[] = {3.5f};
    md.update(ANDROID_LENS_INFO_AVAILABLE_FOCAL_LENGTHS, focalLengths, 1);
    const uint8_t oisModes[] = {ANDROID_LENS_OPTICAL_STABILIZATION_MODE_OFF};
    md.update(ANDROID_LENS_INFO_AVAILABLE_OPTICAL_STABILIZATION, oisModes, 1);
    const float minFocus = 0.0f;
    md.update(ANDROID_LENS_INFO_MINIMUM_FOCUS_DISTANCE, &minFocus, 1);
    const float hyperfocal = 0.0f;
    md.update(ANDROID_LENS_INFO_HYPERFOCAL_DISTANCE, &hyperfocal, 1);
    const uint8_t focusCal = ANDROID_LENS_INFO_FOCUS_DISTANCE_CALIBRATION_UNCALIBRATED;
    md.update(ANDROID_LENS_INFO_FOCUS_DISTANCE_CALIBRATION, &focusCal, 1);

    // Request limits
    const int32_t maxOutputStreams[] = {0 /* RAW */, 2 /* Processed */, 1 /* Stall */};
    md.update(ANDROID_REQUEST_MAX_NUM_OUTPUT_STREAMS, maxOutputStreams, 3);
    const int32_t maxInputStreams = 0;
    md.update(ANDROID_REQUEST_MAX_NUM_INPUT_STREAMS, &maxInputStreams, 1);
    const int32_t partialResultCount = 1;
    md.update(ANDROID_REQUEST_PARTIAL_RESULT_COUNT, &partialResultCount, 1);
    const uint8_t pipelineMaxDepth = 4;
    md.update(ANDROID_REQUEST_PIPELINE_MAX_DEPTH, &pipelineMaxDepth, 1);

    // Scaler stream configurations, min frame durations, and stall durations
    const int32_t formats[] = {
            HAL_PIXEL_FORMAT_IMPLEMENTATION_DEFINED,
            HAL_PIXEL_FORMAT_RGBA_8888,
            HAL_PIXEL_FORMAT_YCbCr_420_888,
            HAL_PIXEL_FORMAT_BLOB,
    };
    std::vector<int32_t> streamConfigs;
    std::vector<int64_t> minDurations;
    std::vector<int64_t> stallDurations;
    for (int32_t fmt : formats) {
        for (const auto& sz : kSupportedSizes) {
            streamConfigs.push_back(fmt);
            streamConfigs.push_back(sz.width);
            streamConfigs.push_back(sz.height);
            streamConfigs.push_back(ANDROID_SCALER_AVAILABLE_STREAM_CONFIGURATIONS_OUTPUT);

            minDurations.push_back(fmt);
            minDurations.push_back(sz.width);
            minDurations.push_back(sz.height);
            minDurations.push_back(kMinFrameDurationNs);

            stallDurations.push_back(fmt);
            stallDurations.push_back(sz.width);
            stallDurations.push_back(sz.height);
            stallDurations.push_back(fmt == HAL_PIXEL_FORMAT_BLOB ? 50000000LL : 0LL);
        }
    }
    md.update(ANDROID_SCALER_AVAILABLE_STREAM_CONFIGURATIONS, streamConfigs.data(), streamConfigs.size());
    md.update(ANDROID_SCALER_AVAILABLE_MIN_FRAME_DURATIONS, minDurations.data(), minDurations.size());
    md.update(ANDROID_SCALER_AVAILABLE_STALL_DURATIONS, stallDurations.data(), stallDurations.size());

    const float maxZoom = 1.0f;
    md.update(ANDROID_SCALER_AVAILABLE_MAX_DIGITAL_ZOOM, &maxZoom, 1);
    const uint8_t cropType = ANDROID_SCALER_CROPPING_TYPE_CENTER_ONLY;
    md.update(ANDROID_SCALER_CROPPING_TYPE, &cropType, 1);

    // Sensor (upright landscape from macOS AVFoundation -> 0 degree sensor orientation)
    const int32_t activeArray[] = {0, 0, 1280, 720};
    md.update(ANDROID_SENSOR_INFO_ACTIVE_ARRAY_SIZE, activeArray, 4);
    const int32_t pixelArray[] = {1280, 720};
    md.update(ANDROID_SENSOR_INFO_PIXEL_ARRAY_SIZE, pixelArray, 2);
    const float physicalSize[] = {4.8f, 2.7f};
    md.update(ANDROID_SENSOR_INFO_PHYSICAL_SIZE, physicalSize, 2);
    const int32_t orientation = 0;
    md.update(ANDROID_SENSOR_ORIENTATION, &orientation, 1);
    const uint8_t tsSource = ANDROID_SENSOR_INFO_TIMESTAMP_SOURCE_UNKNOWN;
    md.update(ANDROID_SENSOR_INFO_TIMESTAMP_SOURCE, &tsSource, 1);
    const int32_t testPatterns[] = {ANDROID_SENSOR_TEST_PATTERN_MODE_OFF};
    md.update(ANDROID_SENSOR_AVAILABLE_TEST_PATTERN_MODES, testPatterns, 1);
    const int64_t maxFrameDuration = 100000000LL;
    md.update(ANDROID_SENSOR_INFO_MAX_FRAME_DURATION, &maxFrameDuration, 1);

    // Statistics & Sync
    const uint8_t faceModes[] = {ANDROID_STATISTICS_FACE_DETECT_MODE_OFF};
    md.update(ANDROID_STATISTICS_INFO_AVAILABLE_FACE_DETECT_MODES, faceModes, 1);
    const int32_t maxFaceCount = 0;
    md.update(ANDROID_STATISTICS_INFO_MAX_FACE_COUNT, &maxFaceCount, 1);
    const uint8_t hotpixelModes[] = {ANDROID_STATISTICS_HOT_PIXEL_MAP_MODE_OFF};
    md.update(ANDROID_STATISTICS_INFO_AVAILABLE_HOT_PIXEL_MAP_MODES, hotpixelModes, 1);
    const uint8_t lensShadingModes[] = {ANDROID_STATISTICS_LENS_SHADING_MAP_MODE_OFF};
    md.update(ANDROID_STATISTICS_INFO_AVAILABLE_LENS_SHADING_MAP_MODES, lensShadingModes, 1);
    const int32_t maxLatency = ANDROID_SYNC_MAX_LATENCY_UNKNOWN;
    md.update(ANDROID_SYNC_MAX_LATENCY, &maxLatency, 1);

    const int32_t requestKeys[] = {
            ANDROID_COLOR_CORRECTION_ABERRATION_MODE,
            ANDROID_CONTROL_AE_ANTIBANDING_MODE,
            ANDROID_CONTROL_AE_EXPOSURE_COMPENSATION,
            ANDROID_CONTROL_AE_LOCK,
            ANDROID_CONTROL_AE_MODE,
            ANDROID_CONTROL_AE_PRECAPTURE_TRIGGER,
            ANDROID_CONTROL_AE_TARGET_FPS_RANGE,
            ANDROID_CONTROL_AF_MODE,
            ANDROID_CONTROL_AF_TRIGGER,
            ANDROID_CONTROL_AWB_LOCK,
            ANDROID_CONTROL_AWB_MODE,
            ANDROID_CONTROL_CAPTURE_INTENT,
            ANDROID_CONTROL_EFFECT_MODE,
            ANDROID_CONTROL_MODE,
            ANDROID_CONTROL_SCENE_MODE,
            ANDROID_CONTROL_VIDEO_STABILIZATION_MODE,
            ANDROID_FLASH_MODE,
            ANDROID_JPEG_ORIENTATION,
            ANDROID_JPEG_QUALITY,
            ANDROID_JPEG_THUMBNAIL_QUALITY,
            ANDROID_JPEG_THUMBNAIL_SIZE,
            ANDROID_LENS_OPTICAL_STABILIZATION_MODE,
            ANDROID_NOISE_REDUCTION_MODE,
            ANDROID_SCALER_CROP_REGION,
            ANDROID_STATISTICS_FACE_DETECT_MODE,
            ANDROID_STATISTICS_HOT_PIXEL_MAP_MODE,
    };
    md.update(ANDROID_REQUEST_AVAILABLE_REQUEST_KEYS, requestKeys,
              sizeof(requestKeys) / sizeof(requestKeys[0]));

    const int32_t resultKeys[] = {
            ANDROID_COLOR_CORRECTION_ABERRATION_MODE,
            ANDROID_CONTROL_AE_ANTIBANDING_MODE,
            ANDROID_CONTROL_AE_EXPOSURE_COMPENSATION,
            ANDROID_CONTROL_AE_LOCK,
            ANDROID_CONTROL_AE_MODE,
            ANDROID_CONTROL_AE_PRECAPTURE_TRIGGER,
            ANDROID_CONTROL_AE_STATE,
            ANDROID_CONTROL_AE_TARGET_FPS_RANGE,
            ANDROID_CONTROL_AF_MODE,
            ANDROID_CONTROL_AF_STATE,
            ANDROID_CONTROL_AF_TRIGGER,
            ANDROID_CONTROL_AWB_LOCK,
            ANDROID_CONTROL_AWB_MODE,
            ANDROID_CONTROL_AWB_STATE,
            ANDROID_CONTROL_CAPTURE_INTENT,
            ANDROID_CONTROL_EFFECT_MODE,
            ANDROID_CONTROL_MODE,
            ANDROID_CONTROL_SCENE_MODE,
            ANDROID_CONTROL_VIDEO_STABILIZATION_MODE,
            ANDROID_FLASH_MODE,
            ANDROID_FLASH_STATE,
            ANDROID_JPEG_ORIENTATION,
            ANDROID_JPEG_QUALITY,
            ANDROID_JPEG_THUMBNAIL_QUALITY,
            ANDROID_JPEG_THUMBNAIL_SIZE,
            ANDROID_LENS_OPTICAL_STABILIZATION_MODE,
            ANDROID_NOISE_REDUCTION_MODE,
            ANDROID_REQUEST_PIPELINE_DEPTH,
            ANDROID_SCALER_CROP_REGION,
            ANDROID_SENSOR_TIMESTAMP,
            ANDROID_STATISTICS_FACE_DETECT_MODE,
            ANDROID_STATISTICS_HOT_PIXEL_MAP_MODE,
            ANDROID_STATISTICS_SCENE_FLICKER,
    };
    md.update(ANDROID_REQUEST_AVAILABLE_RESULT_KEYS, resultKeys,
              sizeof(resultKeys) / sizeof(resultKeys[0]));

    const int32_t charKeys[] = {
            ANDROID_COLOR_CORRECTION_AVAILABLE_ABERRATION_MODES,
            ANDROID_CONTROL_AE_AVAILABLE_ANTIBANDING_MODES,
            ANDROID_CONTROL_AE_AVAILABLE_MODES,
            ANDROID_CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES,
            ANDROID_CONTROL_AE_COMPENSATION_RANGE,
            ANDROID_CONTROL_AE_COMPENSATION_STEP,
            ANDROID_CONTROL_AE_LOCK_AVAILABLE,
            ANDROID_CONTROL_AF_AVAILABLE_MODES,
            ANDROID_CONTROL_AVAILABLE_EFFECTS,
            ANDROID_CONTROL_AVAILABLE_MODES,
            ANDROID_CONTROL_AVAILABLE_SCENE_MODES,
            ANDROID_CONTROL_AVAILABLE_VIDEO_STABILIZATION_MODES,
            ANDROID_CONTROL_AWB_AVAILABLE_MODES,
            ANDROID_CONTROL_AWB_LOCK_AVAILABLE,
            ANDROID_CONTROL_MAX_REGIONS,
            ANDROID_EDGE_AVAILABLE_EDGE_MODES,
            ANDROID_FLASH_INFO_AVAILABLE,
            ANDROID_INFO_SUPPORTED_HARDWARE_LEVEL,
            ANDROID_JPEG_AVAILABLE_THUMBNAIL_SIZES,
            ANDROID_JPEG_MAX_SIZE,
            ANDROID_LENS_FACING,
            ANDROID_LENS_INFO_AVAILABLE_APERTURES,
            ANDROID_LENS_INFO_AVAILABLE_FOCAL_LENGTHS,
            ANDROID_LENS_INFO_AVAILABLE_OPTICAL_STABILIZATION,
            ANDROID_LENS_INFO_FOCUS_DISTANCE_CALIBRATION,
            ANDROID_LENS_INFO_HYPERFOCAL_DISTANCE,
            ANDROID_LENS_INFO_MINIMUM_FOCUS_DISTANCE,
            ANDROID_NOISE_REDUCTION_AVAILABLE_NOISE_REDUCTION_MODES,
            ANDROID_REQUEST_AVAILABLE_CAPABILITIES,
            ANDROID_REQUEST_MAX_NUM_INPUT_STREAMS,
            ANDROID_REQUEST_MAX_NUM_OUTPUT_STREAMS,
            ANDROID_REQUEST_PARTIAL_RESULT_COUNT,
            ANDROID_REQUEST_PIPELINE_MAX_DEPTH,
            ANDROID_SCALER_AVAILABLE_MAX_DIGITAL_ZOOM,
            ANDROID_SCALER_AVAILABLE_MIN_FRAME_DURATIONS,
            ANDROID_SCALER_AVAILABLE_STALL_DURATIONS,
            ANDROID_SCALER_AVAILABLE_STREAM_CONFIGURATIONS,
            ANDROID_SCALER_CROPPING_TYPE,
            ANDROID_SENSOR_AVAILABLE_TEST_PATTERN_MODES,
            ANDROID_SENSOR_INFO_ACTIVE_ARRAY_SIZE,
            ANDROID_SENSOR_INFO_MAX_FRAME_DURATION,
            ANDROID_SENSOR_INFO_PHYSICAL_SIZE,
            ANDROID_SENSOR_INFO_PIXEL_ARRAY_SIZE,
            ANDROID_SENSOR_INFO_TIMESTAMP_SOURCE,
            ANDROID_SENSOR_ORIENTATION,
            ANDROID_SHADING_AVAILABLE_MODES,
            ANDROID_STATISTICS_INFO_AVAILABLE_FACE_DETECT_MODES,
            ANDROID_STATISTICS_INFO_AVAILABLE_HOT_PIXEL_MAP_MODES,
            ANDROID_STATISTICS_INFO_AVAILABLE_LENS_SHADING_MAP_MODES,
            ANDROID_STATISTICS_INFO_MAX_FACE_COUNT,
            ANDROID_SYNC_MAX_LATENCY,
    };
    md.update(ANDROID_REQUEST_AVAILABLE_CHARACTERISTICS_KEYS, charKeys,
              sizeof(charKeys) / sizeof(charKeys[0]));
}

ScopedAStatus MasCameraDevice::getCameraCharacteristics(CameraMetadata* _aidl_return) {
    if (_aidl_return == nullptr) return toAidlStatus(Status::ILLEGAL_ARGUMENT);
    const camera_metadata_t* raw = mChars.getAndLock();
    const size_t bytes = get_camera_metadata_size(raw);
    _aidl_return->metadata.assign(reinterpret_cast<const uint8_t*>(raw),
                                  reinterpret_cast<const uint8_t*>(raw) + bytes);
    mChars.unlock(raw);
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraDevice::getPhysicalCameraCharacteristics(const std::string&,
                                                                CameraMetadata*) {
    return toAidlStatus(Status::ILLEGAL_ARGUMENT);
}

ScopedAStatus MasCameraDevice::getResourceCost(CameraResourceCost* _aidl_return) {
    if (_aidl_return == nullptr) return toAidlStatus(Status::ILLEGAL_ARGUMENT);
    _aidl_return->resourceCost = 100;
    _aidl_return->conflictingDevices.clear();
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraDevice::isStreamCombinationSupported(const StreamConfiguration& in_streams,
                                                            bool* _aidl_return) {
    if (_aidl_return == nullptr) return toAidlStatus(Status::ILLEGAL_ARGUMENT);
    int processed = 0, stall = 0;
    for (const auto& s : in_streams.streams) {
        if (s.streamType != StreamType::OUTPUT) {
            *_aidl_return = false;
            return toAidlStatus(Status::OK);
        }
        bool sizeOk = false;
        for (const auto& sz : kSupportedSizes) {
            if (s.width == sz.width && s.height == sz.height) {
                sizeOk = true;
                break;
            }
        }
        if (!sizeOk) {
            *_aidl_return = false;
            return toAidlStatus(Status::OK);
        }
        if (s.format == PixelFormat::BLOB) {
            stall++;
        } else if (s.format == PixelFormat::YCBCR_420_888 ||
                   s.format == PixelFormat::YV12 ||
                   s.format == PixelFormat::RGBA_8888 ||
                   s.format == PixelFormat::IMPLEMENTATION_DEFINED) {
            processed++;
        } else {
            *_aidl_return = false;
            return toAidlStatus(Status::OK);
        }
    }
    *_aidl_return = (processed <= 2 && stall <= 1);
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraDevice::open(const std::shared_ptr<ICameraDeviceCallback>& in_callback,
                                    std::shared_ptr<ICameraDeviceSession>* _aidl_return) {
    if (in_callback == nullptr || _aidl_return == nullptr) {
        return toAidlStatus(Status::ILLEGAL_ARGUMENT);
    }
    std::lock_guard<std::mutex> lk(mLock);
    auto existing = mActiveSession.lock();
    if (existing != nullptr && !existing->isClosed()) {
        ALOGW("Camera %s is already open", mCameraId.c_str());
        return toAidlStatus(Status::CAMERA_IN_USE);
    }
    auto session = ndk::SharedRefBase::make<MasCameraSession>(mClient, in_callback, mChars);
    mActiveSession = session;
    *_aidl_return = session;
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraDevice::openInjectionSession(
        const std::shared_ptr<ICameraDeviceCallback>&,
        std::shared_ptr<ICameraInjectionSession>*) {
    return toAidlStatus(Status::OPERATION_NOT_SUPPORTED);
}

ScopedAStatus MasCameraDevice::setTorchMode(bool) {
    return toAidlStatus(Status::OPERATION_NOT_SUPPORTED);
}

ScopedAStatus MasCameraDevice::turnOnTorchWithStrengthLevel(int32_t) {
    return toAidlStatus(Status::OPERATION_NOT_SUPPORTED);
}

ScopedAStatus MasCameraDevice::getTorchStrengthLevel(int32_t*) {
    return toAidlStatus(Status::OPERATION_NOT_SUPPORTED);
}

}  // namespace mas::camera
