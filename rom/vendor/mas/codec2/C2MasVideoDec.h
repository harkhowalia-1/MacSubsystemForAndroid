/*
 * Mac Android Subsystem - Android Codec2 hardware video decoder component
 * backed by macOS VideoToolbox over virtio-serial.
 *
 * Implements c2.mas.avc.decoder (video/avc) and c2.mas.hevc.decoder (video/hevc).
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_C2_MAS_VIDEO_DEC_H
#define MAS_C2_MAS_VIDEO_DEC_H

#include "VTSocketClient.h"
#include "VTWorkTracker.h"

#include <C2ComponentFactory.h>
#include <SimpleC2Component.h>
#include <SimpleC2Interface.h>
#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>

namespace android {

class C2MasVideoDec : public SimpleC2Component {
public:
    class IntfImpl;

    enum class CodecType {
        kAvc,
        kHevc,
        kVp9,
        kAv1,
    };

    C2MasVideoDec(const char* name,
                  c2_node_id_t id,
                  CodecType codec,
                  const std::shared_ptr<IntfImpl>& intfImpl);
    ~C2MasVideoDec() override;

    static c2_status_t createComponent(const char* name,
                                       c2_node_id_t id,
                                       CodecType codec,
                                       const std::shared_ptr<C2ReflectorHelper>& reflector,
                                       std::shared_ptr<C2Component>* const component,
                                       C2ComponentFactory::ComponentDeleter deleter);

    static c2_status_t createInterface(const char* name,
                                       c2_node_id_t id,
                                       CodecType codec,
                                       const std::shared_ptr<C2ReflectorHelper>& reflector,
                                       std::shared_ptr<C2ComponentInterface>* const interface,
                                       C2ComponentFactory::InterfaceDeleter deleter);

    // SimpleC2Component overrides
    c2_status_t onInit() override;
    c2_status_t onStop() override;
    void onReset() override;
    void onRelease() override;
    c2_status_t onFlush_sm() override;

    void process(const std::unique_ptr<C2Work>& work,
                 const std::shared_ptr<C2BlockPool>& pool) override;
    c2_status_t drain(uint32_t drainMode,
                      const std::shared_ptr<C2BlockPool>& pool) override;

private:
    void handleDecodedFrame(mas::codec2::VTDecodedOutputFrame&& frame, uint64_t generation);
    void handleStreamError(VTStatus status, uint64_t generation);
    void closeRemoteStreamLocked();
    uint32_t codecFourCC() const;

    const CodecType mCodec;
    std::shared_ptr<IntfImpl> mIntf;

    std::mutex mStateMutex;
    uint32_t mStreamId = 0;
    bool mStreamOpen = false;
    uint32_t mWidth = 1920;
    uint32_t mHeight = 1080;
    std::shared_ptr<C2BlockPool> mOutputPool;
    std::atomic<uint64_t> mFlushGeneration{1};
    std::atomic<bool> mSignalledError{false};

    mas::codec2::VTWorkTracker mWorkTracker;
};

}  // namespace android

#endif  // MAS_C2_MAS_VIDEO_DEC_H
