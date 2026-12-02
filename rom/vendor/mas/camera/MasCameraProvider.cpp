/*
 * Mac Android Subsystem - AIDL ICameraProvider implementation.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#define LOG_TAG "MasCameraProvider"

#include "MasCameraProvider.h"

#include <aidl/android/hardware/camera/common/CameraDeviceStatus.h>
#include <log/log.h>

namespace mas::camera {

using ::aidl::android::hardware::camera::common::CameraDeviceStatus;

MasCameraProvider::MasCameraProvider() : mClient(std::make_shared<MasCameraClient>()) {
    mClient->start();
    mDevice = ndk::SharedRefBase::make<MasCameraDevice>(kCameraDeviceName, mClient);
    ALOGI("MasCameraProvider initialized (camera: %s)", kCameraDeviceName);
}

MasCameraProvider::~MasCameraProvider() {
    if (mClient) {
        mClient->stop();
    }
}

ScopedAStatus MasCameraProvider::setCallback(
        const std::shared_ptr<ICameraProviderCallback>& in_callback) {
    std::lock_guard<std::mutex> lk(mLock);
    mCallback = in_callback;
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraProvider::getVendorTags(std::vector<VendorTagSection>* _aidl_return) {
    if (_aidl_return == nullptr) return toAidlStatus(Status::ILLEGAL_ARGUMENT);
    _aidl_return->clear();
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraProvider::getCameraIdList(std::vector<std::string>* _aidl_return) {
    if (_aidl_return == nullptr) return toAidlStatus(Status::ILLEGAL_ARGUMENT);
    *_aidl_return = {kCameraDeviceName};
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraProvider::getCameraDeviceInterface(
        const std::string& in_cameraDeviceName,
        std::shared_ptr<ICameraDevice>* _aidl_return) {
    if (_aidl_return == nullptr) return toAidlStatus(Status::ILLEGAL_ARGUMENT);
    if (in_cameraDeviceName != kCameraDeviceName) {
        ALOGW("Unknown camera device requested: %s", in_cameraDeviceName.c_str());
        return toAidlStatus(Status::ILLEGAL_ARGUMENT);
    }
    *_aidl_return = mDevice;
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraProvider::notifyDeviceStateChange(int64_t) {
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraProvider::getConcurrentCameraIds(
        std::vector<ConcurrentCameraIdCombination>* _aidl_return) {
    if (_aidl_return == nullptr) return toAidlStatus(Status::ILLEGAL_ARGUMENT);
    _aidl_return->clear();
    return toAidlStatus(Status::OK);
}

ScopedAStatus MasCameraProvider::isConcurrentStreamCombinationSupported(
        const std::vector<CameraIdAndStreamCombination>&,
        bool* _aidl_return) {
    if (_aidl_return == nullptr) return toAidlStatus(Status::ILLEGAL_ARGUMENT);
    *_aidl_return = false;
    return toAidlStatus(Status::OK);
}

}  // namespace mas::camera
