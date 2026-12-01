/*
 * Mac Android Subsystem - AIDL Codec2 HAL service entrypoint
 * (vendor.mas.media.c2@1.0-service).
 *
 * Publishes android.hardware.media.c2.IComponentStore/mas so Android's
 * MediaCodecService discovers c2.mas.avc.decoder and c2.mas.hevc.decoder.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#define LOG_TAG "vendor.mas.media.c2-service"

#include <android-base/logging.h>
#include <android/binder_manager.h>
#include <android/binder_process.h>
#include <codec2/aidl/ComponentStore.h>
#include <log/log.h>

#include <memory>
#include <string>

namespace android {
std::shared_ptr<C2ComponentStore> CreateMasComponentStore();
}  // namespace android

int main(int /*argc*/, char** /*argv*/) {
    ALOGI("Starting vendor.mas.media.c2@1.0-service (VideoToolbox hardware decoders & encoders)...");

    ABinderProcess_setThreadPoolMaxThreadCount(16);
    ABinderProcess_startThreadPool();

    std::shared_ptr<C2ComponentStore> localStore = android::CreateMasComponentStore();
    if (!localStore) {
        ALOGE("Failed to create C2MasComponentStore");
        return 1;
    }

    using ::aidl::android::hardware::media::c2::IComponentStore;
    using ::aidl::android::hardware::media::c2::utils::ComponentStore;

    std::shared_ptr<IComponentStore> aidlStore =
        ndk::SharedRefBase::make<ComponentStore>(localStore);
    const std::string instance = std::string(IComponentStore::descriptor) + "/mas";

    binder_status_t status =
        AServiceManager_addService(aidlStore->asBinder().get(), instance.c_str());
    if (status != STATUS_OK) {
        ALOGE("Failed to register AIDL service %s (status=%d)", instance.c_str(), status);
        return 1;
    }

    ALOGI("Registered %s successfully", instance.c_str());
    ABinderProcess_joinThreadPool();
    return 0;
}
