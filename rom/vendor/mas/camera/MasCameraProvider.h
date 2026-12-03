/*
 * Mac Android Subsystem - AIDL ICameraProvider implementation exposing one
 * Android camera backed by the selected macOS camera.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_CAMERA_PROVIDER_H
#define MAS_CAMERA_PROVIDER_H

#include "MasCameraClient.h"
#include "MasCameraDevice.h"

#include <aidl/android/hardware/camera/common/VendorTagSection.h>
#include <aidl/android/hardware/camera/device/ICameraDevice.h>
#include <aidl/android/hardware/camera/provider/BnCameraProvider.h>
#include <aidl/android/hardware/camera/provider/CameraIdAndStreamCombination.h>
#include <aidl/android/hardware/camera/provider/ConcurrentCameraIdCombination.h>
#include <aidl/android/hardware/camera/provider/ICameraProviderCallback.h>

#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace mas::camera {

using ::aidl::android::hardware::camera::common::VendorTagSection;
using ::aidl::android::hardware::camera::device::ICameraDevice;
using ::aidl::android::hardware::camera::provider::BnCameraProvider;
using ::aidl::android::hardware::camera::provider::CameraIdAndStreamCombination;
using ::aidl::android::hardware::camera::provider::ConcurrentCameraIdCombination;
using ::aidl::android::hardware::camera::provider::ICameraProviderCallback;

class MasCameraProvider : public BnCameraProvider {
  public:
    static constexpr const char* kCameraDeviceName = "device@1.1/internal/0";

    MasCameraProvider();
    ~MasCameraProvider() override;

    ScopedAStatus setCallback(
            const std::shared_ptr<ICameraProviderCallback>& in_callback) override;
    ScopedAStatus getVendorTags(std::vector<VendorTagSection>* _aidl_return) override;
    ScopedAStatus getCameraIdList(std::vector<std::string>* _aidl_return) override;
    ScopedAStatus getCameraDeviceInterface(
            const std::string& in_cameraDeviceName,
            std::shared_ptr<ICameraDevice>* _aidl_return) override;
    ScopedAStatus notifyDeviceStateChange(int64_t in_deviceState) override;
    ScopedAStatus getConcurrentCameraIds(
            std::vector<ConcurrentCameraIdCombination>* _aidl_return) override;
    ScopedAStatus isConcurrentStreamCombinationSupported(
            const std::vector<CameraIdAndStreamCombination>& in_configs,
            bool* _aidl_return) override;

  private:
    std::shared_ptr<MasCameraClient> mClient;
    std::mutex mLock;
    std::shared_ptr<ICameraProviderCallback> mCallback;
    std::shared_ptr<MasCameraDevice> mDevice;
};

}  // namespace mas::camera

#endif  // MAS_CAMERA_PROVIDER_H
