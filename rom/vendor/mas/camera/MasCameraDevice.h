/*
 * Mac Android Subsystem - AIDL ICameraDevice implementation for the single
 * mapped Mac camera (`device@1.1/internal/0`).
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_CAMERA_DEVICE_H
#define MAS_CAMERA_DEVICE_H

#include "MasCameraClient.h"
#include "MasCameraSession.h"

#include <CameraMetadata.h>
#include <aidl/android/hardware/camera/common/CameraResourceCost.h>
#include <aidl/android/hardware/camera/device/BnCameraDevice.h>
#include <aidl/android/hardware/camera/device/CameraMetadata.h>
#include <aidl/android/hardware/camera/device/ICameraDeviceCallback.h>
#include <aidl/android/hardware/camera/device/ICameraDeviceSession.h>
#include <aidl/android/hardware/camera/device/ICameraInjectionSession.h>
#include <aidl/android/hardware/camera/device/StreamConfiguration.h>

#include <memory>
#include <mutex>
#include <string>

namespace mas::camera {

using ::aidl::android::hardware::camera::common::CameraResourceCost;
using ::aidl::android::hardware::camera::device::BnCameraDevice;
using ::aidl::android::hardware::camera::device::ICameraDeviceSession;
using ::aidl::android::hardware::camera::device::ICameraInjectionSession;

class MasCameraDevice : public BnCameraDevice {
  public:
    MasCameraDevice(std::string cameraId, std::shared_ptr<MasCameraClient> client);
    ~MasCameraDevice() override = default;

    ScopedAStatus getCameraCharacteristics(CameraMetadata* _aidl_return) override;
    ScopedAStatus getPhysicalCameraCharacteristics(const std::string& in_physicalCameraId,
                                                   CameraMetadata* _aidl_return) override;
    ScopedAStatus getResourceCost(CameraResourceCost* _aidl_return) override;
    ScopedAStatus isStreamCombinationSupported(const StreamConfiguration& in_streams,
                                               bool* _aidl_return) override;
    ScopedAStatus open(const std::shared_ptr<ICameraDeviceCallback>& in_callback,
                       std::shared_ptr<ICameraDeviceSession>* _aidl_return) override;
    ScopedAStatus openInjectionSession(
            const std::shared_ptr<ICameraDeviceCallback>& in_callback,
            std::shared_ptr<ICameraInjectionSession>* _aidl_return) override;
    ScopedAStatus setTorchMode(bool in_on) override;
    ScopedAStatus turnOnTorchWithStrengthLevel(int32_t in_torchStrength) override;
    ScopedAStatus getTorchStrengthLevel(int32_t* _aidl_return) override;

  private:
    void buildCharacteristics();

    std::string mCameraId;
    std::shared_ptr<MasCameraClient> mClient;
    ::android::hardware::camera::common::V1_0::helper::CameraMetadata mChars;
    std::mutex mLock;
    std::weak_ptr<MasCameraSession> mActiveSession;
};

}  // namespace mas::camera

#endif  // MAS_CAMERA_DEVICE_H
