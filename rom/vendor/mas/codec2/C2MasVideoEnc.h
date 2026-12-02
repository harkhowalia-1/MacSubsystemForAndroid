/*
 * Mac Android Subsystem - Android Codec2 hardware video encoder component
 * backed by macOS VideoToolbox (VTCompressionSession) over virtio-serial + NVDIMM SHM.
 *
 * Implements c2.mas.avc.encoder (video/avc) and c2.mas.hevc.encoder (video/hevc),
 * supporting both COLOR_FormatSurface (scrcpy, camera, screen record) and
 * ByteBuffer YUV420Flexible inputs.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_C2_MAS_VIDEO_ENC_H
#define MAS_C2_MAS_VIDEO_ENC_H

#include "RawFramePacker.h"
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
#include <vector>

namespace android {

class C2MasVideoEnc : public SimpleC2Component {
public:
    class IntfImpl;

    enum class CodecType {
        kAvc,
        kHevc,
    };

    C2MasVideoEnc(const char* name,
                  c2_node_id_t id,
                  CodecType codec,
                  const std::shared_ptr<IntfImpl>& intfImpl);
    ~C2MasVideoEnc() override;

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
    void handleEncodedBitstream(mas::codec2::VTEncodedOutputPacket&& pkt, uint64_t generation);
    void handleStreamError(VTStatus status, uint64_t generation);
    void closeRemoteStreamLocked();
    uint32_t codecFourCC() const;

    const CodecType mCodec;
    std::shared_ptr<IntfImpl> mIntf;

    std::mutex mStateMutex;
    uint32_t mStreamId = 0;
    bool mStreamOpen = false;
    uint32_t mWidth = 1280;
    uint32_t mHeight = 720;
    uint32_t mLastBitrate = 4000000;
    uint32_t mLastFps = 60;
    uint32_t mLastKeyframeInterval = 120;
    std::shared_ptr<C2BlockPool> mOutputPool;
    std::vector<uint8_t> mPendingCsd;
    std::atomic<uint64_t> mFlushGeneration{1};
    std::atomic<bool> mSignalledError{false};

    mas::codec2::PackedRawFrame mPackScratch;
    mas::codec2::VTWorkTracker mWorkTracker;
};

}  // namespace android

#endif  // MAS_C2_MAS_VIDEO_ENC_H
