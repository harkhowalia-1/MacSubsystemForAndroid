/*
 * Mac Android Subsystem - Entrypoint for `vendor.mas.camera-service`.
 *
 * Registers `android.hardware.camera.provider.ICameraProvider/internal/0` with
 * ServiceManager so cameraserver exposes the mapped Mac camera to all Android apps.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#define LOG_TAG "MasCameraService"

#include "MasCameraProvider.h"

#include <android/binder_manager.h>
#include <android/binder_process.h>
#include <log/log.h>

#include <cstdlib>
#include <string>

int main() {
    ALOGI("Starting vendor.mas.camera-service (Mac camera bridge)");
    ABinderProcess_setThreadPoolMaxThreadCount(6);

    auto provider = ndk::SharedRefBase::make<mas::camera::MasCameraProvider>();
    const std::string instance =
            std::string(mas::camera::MasCameraProvider::descriptor) + "/internal/0";
    binder_status_t status = AServiceManager_addService(provider->asBinder().get(), instance.c_str());
    if (status != STATUS_OK) {
        ALOGE("Failed to register %s: status=%d", instance.c_str(), status);
        return EXIT_FAILURE;
    }
    ALOGI("Registered %s", instance.c_str());
    ABinderProcess_joinThreadPool();
    return EXIT_FAILURE;
}
