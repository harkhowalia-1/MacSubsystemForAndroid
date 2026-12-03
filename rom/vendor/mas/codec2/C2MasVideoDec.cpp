/*
 * Mac Android Subsystem - Android Codec2 hardware video decoder component
 * backed by macOS VideoToolbox over virtio-serial.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#define LOG_TAG "C2MasVideoDec"

#include "C2MasVideoDec.h"
#include "NV12PlaneCopy.h"

#include <C2Buffer.h>
#include <C2Config.h>
#include <C2PlatformSupport.h>
#include <hardware/gralloc.h>
#include <log/log.h>
#include <media/stagefright/foundation/MediaDefs.h>

#include <algorithm>
#include <utility>
#include <vector>

namespace android {

namespace {

constexpr uint32_t kDefaultWidth = 1920;
constexpr uint32_t kDefaultHeight = 1080;
constexpr uint32_t kMinWidth = 64;
constexpr uint32_t kMinHeight = 64;
constexpr uint32_t kMaxWidth = 4096;
constexpr uint32_t kMaxHeight = 2160;
constexpr uint32_t kDefaultReorderDelay = 4;

const char* mimeForCodec(C2MasVideoDec::CodecType codec) {
    switch (codec) {
        case C2MasVideoDec::CodecType::kAvc:
            return MEDIA_MIMETYPE_VIDEO_AVC;
        case C2MasVideoDec::CodecType::kHevc:
            return MEDIA_MIMETYPE_VIDEO_HEVC;
        case C2MasVideoDec::CodecType::kVp9:
            return MEDIA_MIMETYPE_VIDEO_VP9;
        case C2MasVideoDec::CodecType::kAv1:
            return MEDIA_MIMETYPE_VIDEO_AV1;
    }
}

}  // namespace

class C2MasVideoDec::IntfImpl : public SimpleInterface<void>::BaseParams {
public:
    IntfImpl(const std::shared_ptr<C2ReflectorHelper>& helper,
             const char* name,
             C2MasVideoDec::CodecType codec)
        : SimpleInterface<void>::BaseParams(
              helper,
              name,
              C2Component::KIND_DECODER,
              C2Component::DOMAIN_VIDEO,
              mimeForCodec(codec)) {
        noPrivateBuffers();
        noInputReferences();
        noOutputReferences();
        noInputLatency();
        noTimeStretch();

        addParameter(
            DefineParam(mActualOutputDelay, C2_PARAMKEY_OUTPUT_DELAY)
                .withDefault(new C2PortActualDelayTuning::output(kDefaultReorderDelay))
                .withFields({C2F(mActualOutputDelay, value).inRange(0, 16)})
                .withSetter(Setter<decltype(*mActualOutputDelay)>::StrictValueWithNoDeps)
                .build());

        addParameter(
            DefineParam(mAttrib, C2_PARAMKEY_COMPONENT_ATTRIBUTES)
                .withConstValue(new C2ComponentAttributesSetting(C2Component::ATTRIB_IS_TEMPORAL))
                .build());

        addParameter(
            DefineParam(mSize, C2_PARAMKEY_PICTURE_SIZE)
                .withDefault(new C2StreamPictureSizeInfo::output(0u, kDefaultWidth, kDefaultHeight))
                .withFields({
                    C2F(mSize, width).inRange(kMinWidth, kMaxWidth, 2),
                    C2F(mSize, height).inRange(kMinHeight, kMaxHeight, 2),
                })
                .withSetter(SizeSetter)
                .build());

        addParameter(
            DefineParam(mMaxSize, C2_PARAMKEY_MAX_PICTURE_SIZE)
                .withDefault(new C2StreamMaxPictureSizeTuning::output(0u, kDefaultWidth, kDefaultHeight))
                .withFields({
                    C2F(mMaxSize, width).inRange(kMinWidth, kMaxWidth, 2),
                    C2F(mMaxSize, height).inRange(kMinHeight, kMaxHeight, 2),
                })
                .withSetter(MaxPictureSizeSetter, mSize)
                .build());

        if (codec == C2MasVideoDec::CodecType::kAvc) {
            addParameter(
                DefineParam(mProfileLevel, C2_PARAMKEY_PROFILE_LEVEL)
                    .withDefault(new C2StreamProfileLevelInfo::input(
                        0u, C2Config::PROFILE_AVC_CONSTRAINED_BASELINE, C2Config::LEVEL_AVC_5_2))
                    .withFields({
                        C2F(mProfileLevel, profile).oneOf({
                            C2Config::PROFILE_AVC_CONSTRAINED_BASELINE,
                            C2Config::PROFILE_AVC_BASELINE,
                            C2Config::PROFILE_AVC_MAIN,
                            C2Config::PROFILE_AVC_CONSTRAINED_HIGH,
                            C2Config::PROFILE_AVC_PROGRESSIVE_HIGH,
                            C2Config::PROFILE_AVC_HIGH,
                        }),
                        C2F(mProfileLevel, level).oneOf({
                            C2Config::LEVEL_AVC_1,   C2Config::LEVEL_AVC_1B,  C2Config::LEVEL_AVC_1_1,
                            C2Config::LEVEL_AVC_1_2, C2Config::LEVEL_AVC_1_3, C2Config::LEVEL_AVC_2,
                            C2Config::LEVEL_AVC_2_1, C2Config::LEVEL_AVC_2_2, C2Config::LEVEL_AVC_3,
                            C2Config::LEVEL_AVC_3_1, C2Config::LEVEL_AVC_3_2, C2Config::LEVEL_AVC_4,
                            C2Config::LEVEL_AVC_4_1, C2Config::LEVEL_AVC_4_2, C2Config::LEVEL_AVC_5,
                            C2Config::LEVEL_AVC_5_1, C2Config::LEVEL_AVC_5_2,
                        }),
                    })
                    .withSetter(ProfileLevelSetter, mSize)
                    .build());
        } else if (codec == C2MasVideoDec::CodecType::kHevc) {
            addParameter(
                DefineParam(mProfileLevel, C2_PARAMKEY_PROFILE_LEVEL)
                    .withDefault(new C2StreamProfileLevelInfo::input(
                        0u, C2Config::PROFILE_HEVC_MAIN, C2Config::LEVEL_HEVC_MAIN_5_1))
                    .withFields({
                        C2F(mProfileLevel, profile).oneOf({
                            C2Config::PROFILE_HEVC_MAIN,
                            C2Config::PROFILE_HEVC_MAIN_STILL,
                            C2Config::PROFILE_HEVC_MAIN_10,
                        }),
                        C2F(mProfileLevel, level).oneOf({
                            C2Config::LEVEL_HEVC_MAIN_1,   C2Config::LEVEL_HEVC_MAIN_2,
                            C2Config::LEVEL_HEVC_MAIN_2_1, C2Config::LEVEL_HEVC_MAIN_3,
                            C2Config::LEVEL_HEVC_MAIN_3_1, C2Config::LEVEL_HEVC_MAIN_4,
                            C2Config::LEVEL_HEVC_MAIN_4_1, C2Config::LEVEL_HEVC_MAIN_5,
                            C2Config::LEVEL_HEVC_MAIN_5_1, C2Config::LEVEL_HEVC_MAIN_5_2,
                            C2Config::LEVEL_HEVC_HIGH_4,   C2Config::LEVEL_HEVC_HIGH_4_1,
                            C2Config::LEVEL_HEVC_HIGH_5,   C2Config::LEVEL_HEVC_HIGH_5_1,
                            C2Config::LEVEL_HEVC_HIGH_5_2,
                        }),
                    })
                    .withSetter(ProfileLevelSetter, mSize)
                    .build());
        } else if (codec == C2MasVideoDec::CodecType::kVp9) {
            addParameter(
                DefineParam(mProfileLevel, C2_PARAMKEY_PROFILE_LEVEL)
                    .withDefault(new C2StreamProfileLevelInfo::input(
                        0u, C2Config::PROFILE_VP9_0, C2Config::LEVEL_VP9_5))
                    .withFields({
                        C2F(mProfileLevel, profile).oneOf({
                            C2Config::PROFILE_VP9_0,
                            C2Config::PROFILE_VP9_2,
                        }),
                        C2F(mProfileLevel, level).oneOf({
                            C2Config::LEVEL_VP9_1,   C2Config::LEVEL_VP9_1_1,
                            C2Config::LEVEL_VP9_2,   C2Config::LEVEL_VP9_2_1,
                            C2Config::LEVEL_VP9_3,   C2Config::LEVEL_VP9_3_1,
                            C2Config::LEVEL_VP9_4,   C2Config::LEVEL_VP9_4_1,
                            C2Config::LEVEL_VP9_5,   C2Config::LEVEL_VP9_5_1,
                        }),
                    })
                    .withSetter(ProfileLevelSetter, mSize)
                    .build());
        } else {
            addParameter(
                DefineParam(mProfileLevel, C2_PARAMKEY_PROFILE_LEVEL)
                    .withDefault(new C2StreamProfileLevelInfo::input(
                        0u, C2Config::PROFILE_AV1_0, C2Config::LEVEL_AV1_5_1))
                    .withFields({
                        C2F(mProfileLevel, profile).oneOf({
                            C2Config::PROFILE_AV1_0,
                        }),
                        C2F(mProfileLevel, level).oneOf({
                            C2Config::LEVEL_AV1_2,   C2Config::LEVEL_AV1_2_1,
                            C2Config::LEVEL_AV1_3,   C2Config::LEVEL_AV1_3_1,
                            C2Config::LEVEL_AV1_4,   C2Config::LEVEL_AV1_4_1,
                            C2Config::LEVEL_AV1_5,   C2Config::LEVEL_AV1_5_1,
                            C2Config::LEVEL_AV1_5_2,
                        }),
                    })
                    .withSetter(ProfileLevelSetter, mSize)
                    .build());
        }

        addParameter(
            DefineParam(mMaxInputSize, C2_PARAMKEY_INPUT_MAX_BUFFER_SIZE)
                .withDefault(new C2StreamMaxBufferSizeInfo::input(0u, kDefaultWidth * kDefaultHeight))
                .withFields({C2F(mMaxInputSize, value).any()})
                .calculatedAs(MaxInputSizeSetter, mMaxSize)
                .build());

        addParameter(
            DefineParam(mColorAspects, C2_PARAMKEY_COLOR_ASPECTS)
                .withDefault(new C2StreamColorAspectsInfo::input(
                    0u, C2Color::RANGE_UNSPECIFIED, C2Color::PRIMARIES_UNSPECIFIED,
                    C2Color::TRANSFER_UNSPECIFIED, C2Color::MATRIX_UNSPECIFIED))
                .withFields({
                    C2F(mColorAspects, range).inRange(C2Color::RANGE_UNSPECIFIED, C2Color::RANGE_OTHER),
                    C2F(mColorAspects, primaries).inRange(C2Color::PRIMARIES_UNSPECIFIED, C2Color::PRIMARIES_OTHER),
                    C2F(mColorAspects, transfer).inRange(C2Color::TRANSFER_UNSPECIFIED, C2Color::TRANSFER_OTHER),
                    C2F(mColorAspects, matrix).inRange(C2Color::MATRIX_UNSPECIFIED, C2Color::MATRIX_OTHER),
                })
                .withSetter(ColorAspectsSetter)
                .build());

        addParameter(
            DefineParam(mPixelFormat, C2_PARAMKEY_PIXEL_FORMAT)
                .withDefault(new C2StreamPixelFormatInfo::output(0u, HAL_PIXEL_FORMAT_YCBCR_420_888))
                .withFields({C2F(mPixelFormat, value).oneOf({
                    HAL_PIXEL_FORMAT_YCBCR_420_888,
                    HAL_PIXEL_FORMAT_YCRCB_420_SP,
                    HAL_PIXEL_FORMAT_YV12,
                })})
                .withSetter(Setter<decltype(*mPixelFormat)>::StrictValueWithNoDeps)
                .build());

        addParameter(
            DefineParam(mCropRect, C2_PARAMKEY_CROP_RECT)
                .withDefault(new C2StreamCropRectInfo::output(0u, C2Rect(kDefaultWidth, kDefaultHeight)))
                .withFields({
                    C2F(mCropRect, width).inRange(kMinWidth, kMaxWidth),
                    C2F(mCropRect, height).inRange(kMinHeight, kMaxHeight),
                    C2F(mCropRect, left).inRange(0, kMaxWidth),
                    C2F(mCropRect, top).inRange(0, kMaxHeight),
                })
                .withSetter(CropRectSetter)
                .build());

        C2Allocator::id_t inputAllocators[] = {C2PlatformAllocatorStore::BLOB};
        C2Allocator::id_t outputAllocators[] = {C2PlatformAllocatorStore::GRALLOC};
        C2BlockPool::local_id_t outputPoolIds[] = {C2BlockPool::BASIC_GRAPHIC};

        addParameter(
            DefineParam(mInputAllocators, C2_PARAMKEY_INPUT_ALLOCATORS)
                .withDefault(C2PortAllocatorsTuning::input::AllocShared(inputAllocators))
                .withFields({C2F(mInputAllocators, m.values[0]).any(),
                             C2F(mInputAllocators, m.values).inRange(0, 1)})
                .withSetter(Setter<C2PortAllocatorsTuning::input>::NonStrictValuesWithNoDeps)
                .build());

        addParameter(
            DefineParam(mOutputAllocators, C2_PARAMKEY_OUTPUT_ALLOCATORS)
                .withDefault(C2PortAllocatorsTuning::output::AllocShared(outputAllocators))
                .withFields({C2F(mOutputAllocators, m.values[0]).any(),
                             C2F(mOutputAllocators, m.values).inRange(0, 1)})
                .withSetter(Setter<C2PortAllocatorsTuning::output>::NonStrictValuesWithNoDeps)
                .build());

        addParameter(
            DefineParam(mOutputPoolIds, C2_PARAMKEY_OUTPUT_BLOCK_POOLS)
                .withDefault(C2PortBlockPoolsTuning::output::AllocShared(outputPoolIds))
                .withFields({C2F(mOutputPoolIds, m.values[0]).any(),
                             C2F(mOutputPoolIds, m.values).inRange(0, 1)})
                .withSetter(Setter<C2PortBlockPoolsTuning::output>::NonStrictValuesWithNoDeps)
                .build());
    }

    uint32_t width() const { return mSize->width; }
    uint32_t height() const { return mSize->height; }

    static C2R SizeSetter(bool mayBlock, const C2P<C2StreamPictureSizeInfo::output>& oldMe,
                          C2P<C2StreamPictureSizeInfo::output>& me) {
        (void)mayBlock;
        (void)oldMe;
        C2R res = C2R::Ok();
        if (!me.F(me.v.width).supportsAtAll(me.v.width)) {
            res = res.plus(C2SettingResultBuilder::BadValue(me.F(me.v.width)));
        }
        if (!me.F(me.v.height).supportsAtAll(me.v.height)) {
            res = res.plus(C2SettingResultBuilder::BadValue(me.F(me.v.height)));
        }
        return res;
    }

    static C2R MaxPictureSizeSetter(bool mayBlock,
                                    C2P<C2StreamMaxPictureSizeTuning::output>& me,
                                    const C2P<C2StreamPictureSizeInfo::output>& size) {
        (void)mayBlock;
        me.set().width = std::clamp(std::max(me.v.width, size.v.width), kMinWidth, kMaxWidth);
        me.set().height = std::clamp(std::max(me.v.height, size.v.height), kMinHeight, kMaxHeight);
        return C2R::Ok();
    }

    static C2R MaxInputSizeSetter(bool mayBlock,
                                  C2P<C2StreamMaxBufferSizeInfo::input>& me,
                                  const C2P<C2StreamMaxPictureSizeTuning::output>& maxSize) {
        (void)mayBlock;
        // Allocate generous input buffer capacity for high-bitrate 4K keyframes.
        me.set().value = std::max<uint32_t>(512u * 1024u, maxSize.v.width * maxSize.v.height);
        return C2R::Ok();
    }

    static C2R ProfileLevelSetter(bool mayBlock,
                                  C2P<C2StreamProfileLevelInfo::input>& me,
                                  const C2P<C2StreamPictureSizeInfo::output>& size) {
        (void)mayBlock;
        (void)size;
        (void)me;
        return C2R::Ok();
    }

    static C2R ColorAspectsSetter(bool mayBlock, C2P<C2StreamColorAspectsInfo::input>& me) {
        (void)mayBlock;
        if (me.v.range > C2Color::RANGE_OTHER) me.set().range = C2Color::RANGE_OTHER;
        if (me.v.primaries > C2Color::PRIMARIES_OTHER) me.set().primaries = C2Color::PRIMARIES_OTHER;
        if (me.v.transfer > C2Color::TRANSFER_OTHER) me.set().transfer = C2Color::TRANSFER_OTHER;
        if (me.v.matrix > C2Color::MATRIX_OTHER) me.set().matrix = C2Color::MATRIX_OTHER;
        return C2R::Ok();
    }

    static C2R CropRectSetter(bool mayBlock, C2P<C2StreamCropRectInfo::output>& me) {
        (void)mayBlock;
        (void)me;
        return C2R::Ok();
    }

private:
    std::shared_ptr<C2StreamPictureSizeInfo::output> mSize;
    std::shared_ptr<C2StreamMaxPictureSizeTuning::output> mMaxSize;
    std::shared_ptr<C2StreamProfileLevelInfo::input> mProfileLevel;
    std::shared_ptr<C2StreamMaxBufferSizeInfo::input> mMaxInputSize;
    std::shared_ptr<C2StreamColorAspectsInfo::input> mColorAspects;
    std::shared_ptr<C2StreamPixelFormatInfo::output> mPixelFormat;
    std::shared_ptr<C2StreamCropRectInfo::output> mCropRect;
    std::shared_ptr<C2PortAllocatorsTuning::input> mInputAllocators;
    std::shared_ptr<C2PortAllocatorsTuning::output> mOutputAllocators;
    std::shared_ptr<C2PortBlockPoolsTuning::output> mOutputPoolIds;
};

C2MasVideoDec::C2MasVideoDec(const char* name,
                             c2_node_id_t id,
                             CodecType codec,
                             const std::shared_ptr<IntfImpl>& intfImpl)
    : SimpleC2Component(std::make_shared<SimpleInterface<IntfImpl>>(name, id, intfImpl)),
      mCodec(codec),
      mIntf(intfImpl) {}

C2MasVideoDec::~C2MasVideoDec() {
    onRelease();
}

c2_status_t C2MasVideoDec::createComponent(const char* name,
                                           c2_node_id_t id,
                                           CodecType codec,
                                           const std::shared_ptr<C2ReflectorHelper>& reflector,
                                           std::shared_ptr<C2Component>* const component,
                                           C2ComponentFactory::ComponentDeleter deleter) {
    auto intf = std::make_shared<IntfImpl>(reflector, name, codec);
    *component = std::shared_ptr<C2Component>(new C2MasVideoDec(name, id, codec, intf), deleter);
    return C2_OK;
}

c2_status_t C2MasVideoDec::createInterface(const char* name,
                                           c2_node_id_t id,
                                           CodecType codec,
                                           const std::shared_ptr<C2ReflectorHelper>& reflector,
                                           std::shared_ptr<C2ComponentInterface>* const interface,
                                           C2ComponentFactory::InterfaceDeleter deleter) {
    auto intf = std::make_shared<IntfImpl>(reflector, name, codec);
    *interface = std::shared_ptr<C2ComponentInterface>(
        new SimpleInterface<IntfImpl>(name, id, intf), deleter);
    return C2_OK;
}

uint32_t C2MasVideoDec::codecFourCC() const {
    switch (mCodec) {
        case CodecType::kAvc:  return VT_CODEC_AVC1;
        case CodecType::kHevc: return VT_CODEC_HVC1;
        case CodecType::kVp9:  return VT_CODEC_VP09;
        case CodecType::kAv1:  return VT_CODEC_AV01;
    }
}

c2_status_t C2MasVideoDec::onInit() {
    std::lock_guard<std::mutex> lock(mStateMutex);
    if (mStreamOpen) {
        return C2_OK;
    }

    mSignalledError.store(false, std::memory_order_release);
    mWidth = mIntf->width();
    mHeight = mIntf->height();
    const uint64_t gen = mFlushGeneration.load(std::memory_order_acquire);

    mas::codec2::VTStreamCallbacks callbacks;
    callbacks.on_output_frame = [this, gen](mas::codec2::VTDecodedOutputFrame&& frame) {
        handleDecodedFrame(std::move(frame), gen);
    };
    callbacks.on_error = [this, gen](VTStatus status) {
        handleStreamError(status, gen);
    };

    uint32_t stream_id = 0;
    VTStatus st = mas::codec2::VTSocketClient::shared().openStream(
        codecFourCC(), mWidth, mHeight, std::move(callbacks), &stream_id);
    if (st != VT_STATUS_OK) {
        // Returning C2_CORRUPTED / C2_NO_INIT allows Android MediaCodec to fall back
        // cleanly to c2.android.* software decoders (AT-3.4).
        ALOGW("VideoToolbox host unavailable or rejected codec 0x%08x (status=%d); triggering fallback",
              codecFourCC(), static_cast<int>(st));
        return C2_CORRUPTED;
    }

    mStreamId = stream_id;
    mStreamOpen = true;
    ALOGI("Opened VideoToolbox stream #%u (codec=0x%08x, %ux%u, shm=%s)",
          mStreamId, codecFourCC(), mWidth, mHeight,
          mas::codec2::VTSocketClient::shared().isSharedMemoryMapped() ? "on" : "off");
    return C2_OK;
}

c2_status_t C2MasVideoDec::onStop() {
    onFlush_sm();
    std::lock_guard<std::mutex> lock(mStateMutex);
    closeRemoteStreamLocked();
    mOutputPool.reset();
    return C2_OK;
}

void C2MasVideoDec::onReset() {
    (void)onStop();
}

void C2MasVideoDec::onRelease() {
    std::lock_guard<std::mutex> lock(mStateMutex);
    mFlushGeneration.fetch_add(1, std::memory_order_acq_rel);
    closeRemoteStreamLocked();
    mWorkTracker.clearAll();
    mOutputPool.reset();
}

void C2MasVideoDec::closeRemoteStreamLocked() {
    if (mStreamOpen) {
        const uint32_t id = mStreamId;
        mStreamOpen = false;
        mStreamId = 0;
        mas::codec2::VTSocketClient::shared().closeStream(id);
    }
}

c2_status_t C2MasVideoDec::onFlush_sm() {
    // Advance flush generation first so any in-flight host output frames are
    // dropped immediately without blocking on C2BlockPool (prevents seek deadlocks).
    mFlushGeneration.fetch_add(1, std::memory_order_acq_rel);
    mWorkTracker.clearAll();

    uint32_t stream_id = 0;
    bool is_open = false;
    {
        std::lock_guard<std::mutex> lock(mStateMutex);
        stream_id = mStreamId;
        is_open = mStreamOpen;
    }
    if (is_open) {
        VTStatus st = mas::codec2::VTSocketClient::shared().flushStream(stream_id);
        if (st != VT_STATUS_OK) {
            ALOGW("flushStream(#%u) returned %d", stream_id, static_cast<int>(st));
        }
    }
    mSignalledError.store(false, std::memory_order_release);
    return C2_OK;
}

void C2MasVideoDec::process(const std::unique_ptr<C2Work>& work,
                            const std::shared_ptr<C2BlockPool>& pool) {
    work->result = C2_OK;
    work->workletsProcessed = 0u;
    work->worklets.front()->output.flags = work->input.flags;

    if (mSignalledError.load(std::memory_order_acquire)) {
        work->result = C2_BAD_VALUE;
        work->workletsProcessed = 1u;
        return;
    }

    uint32_t stream_id = 0;
    {
        std::lock_guard<std::mutex> lock(mStateMutex);
        if (!mStreamOpen) {
            work->result = C2_CORRUPTED;
            work->workletsProcessed = 1u;
            return;
        }
        mOutputPool = pool;
        stream_id = mStreamId;
    }

    const bool is_csd = (work->input.flags & C2FrameData::FLAG_CODEC_CONFIG) != 0;
    const bool is_eos = (work->input.flags & C2FrameData::FLAG_END_OF_STREAM) != 0;
    const int64_t pts_us = static_cast<int64_t>(work->input.ordinal.timestamp.peeku());
    const uint64_t frame_index = work->input.ordinal.frameIndex.peeku();

    // Map input linear buffer if present.
    const uint8_t* input_data = nullptr;
    size_t input_size = 0;
    std::unique_ptr<C2ReadView> read_view;
    if (!work->input.buffers.empty() && work->input.buffers[0]) {
        const auto& blocks = work->input.buffers[0]->data().linearBlocks();
        if (!blocks.empty()) {
            read_view = std::make_unique<C2ReadView>(blocks.front().map().get());
            if (read_view->error() != C2_OK) {
                work->result = read_view->error();
                work->workletsProcessed = 1u;
                return;
            }
            input_data = read_view->data();
            input_size = read_view->capacity();
        }
    }

    // 1. Codec-Specific Data (SPS/PPS/VPS): forward and complete work item immediately.
    if (is_csd) {
        if (input_size > 0) {
            VTStatus st = mas::codec2::VTSocketClient::shared().sendCSD(
                stream_id, input_data, input_size);
            if (st != VT_STATUS_OK) {
                ALOGE("sendCSD(#%u) failed with status %d", stream_id, static_cast<int>(st));
                work->result = C2_CORRUPTED;
            }
        }
        work->worklets.front()->output.ordinal = work->input.ordinal;
        work->workletsProcessed = 1u;
        return;
    }

    // 2. Empty EOS buffer: trigger host B-frame drain and wait for in-flight frames
    //    to complete before signaling EOS downstream.
    if (input_size == 0) {
        if (is_eos) {
            (void)mas::codec2::VTSocketClient::shared().sendInputFrame(
                stream_id, nullptr, 0, pts_us, VT_FLAG_EOS);
            (void)mWorkTracker.waitUntilEmpty(std::chrono::milliseconds(1000));
            work->worklets.front()->output.flags = C2FrameData::FLAG_END_OF_STREAM;
        }
        work->worklets.front()->output.ordinal = work->input.ordinal;
        work->workletsProcessed = 1u;
        return;
    }

    // 3. Compressed video frame: enqueue work index and submit to macOS VideoToolbox.
    uint32_t vt_flags = VT_FLAG_NONE;
    if (is_eos) vt_flags |= VT_FLAG_EOS;

    mWorkTracker.enqueue(frame_index, pts_us, is_eos);
    VTStatus st = mas::codec2::VTSocketClient::shared().sendInputFrame(
        stream_id, input_data, input_size, pts_us, vt_flags);
    if (st != VT_STATUS_OK) {
        ALOGE("sendInputFrame(#%u) failed with status %d", stream_id, static_cast<int>(st));
        mSignalledError.store(true, std::memory_order_release);
        work->result = C2_CORRUPTED;
        work->workletsProcessed = 1u;
        return;
    }

    // Async completion: handleDecodedFrame() will call finish(frame_index, ...) when
    // the NV12 frame returns from macOS VideoToolbox.
    work->workletsProcessed = 0u;
}

c2_status_t C2MasVideoDec::drain(uint32_t drainMode,
                                 const std::shared_ptr<C2BlockPool>& pool) {
    (void)pool;
    if (drainMode == NO_DRAIN) return C2_OK;
    uint32_t stream_id = 0;
    bool is_open = false;
    {
        std::lock_guard<std::mutex> lock(mStateMutex);
        stream_id = mStreamId;
        is_open = mStreamOpen;
    }
    if (is_open) {
        (void)mas::codec2::VTSocketClient::shared().sendInputFrame(
            stream_id, nullptr, 0, 0, VT_FLAG_EOS);
    }
    return C2_OK;
}

void C2MasVideoDec::handleDecodedFrame(mas::codec2::VTDecodedOutputFrame&& frame,
                                       uint64_t init_generation) {
    (void)init_generation;
    const uint64_t current_gen = mFlushGeneration.load(std::memory_order_acquire);

    // Non-fatal dropped frame (e.g., open-GOP HEVC RASL leading frame after
    // seek/flush): complete the matching C2Work with FLAG_DROP_FRAME and no
    // output buffer so CCodec immediately reclaims its input pipeline slot.
    if (frame.dropped) {
        {
            std::lock_guard<std::mutex> lock(mStateMutex);
            if (!mStreamOpen) {
                return;
            }
        }
        if (mFlushGeneration.load(std::memory_order_acquire) != current_gen) {
            return;
        }
        auto pending = mWorkTracker.takeForPts(frame.pts_us);
        if (!pending.has_value()) {
            return;
        }
        const int64_t out_pts = frame.pts_us;
        const bool out_eos = pending->is_eos;
        finish(pending->frame_index,
               [out_pts, out_eos](const std::unique_ptr<C2Work>& work) {
                   auto& worklet = work->worklets.front();
                   worklet->output.flags = static_cast<C2FrameData::flags_t>(
                       C2FrameData::FLAG_DROP_FRAME |
                       (out_eos ? C2FrameData::FLAG_END_OF_STREAM : 0));
                   worklet->output.ordinal = work->input.ordinal;
                   worklet->output.ordinal.timestamp = static_cast<uint64_t>(out_pts);
                   worklet->output.buffers.clear();
                   work->workletsProcessed = 1u;
                   work->result = C2_OK;
               });
        return;
    }

    std::shared_ptr<C2BlockPool> pool;
    bool resolution_changed = false;
    {
        std::lock_guard<std::mutex> lock(mStateMutex);
        if (!mStreamOpen || !mOutputPool) {
            return;
        }
        pool = mOutputPool;
        if (frame.width != mWidth || frame.height != mHeight) {
            mWidth = frame.width;
            mHeight = frame.height;
            resolution_changed = true;
        }
    }

    // Update Codec2 picture size / crop parameters on dynamic resolution change.
    if (resolution_changed) {
        C2StreamPictureSizeInfo::output size_param(0u, frame.width, frame.height);
        C2StreamCropRectInfo::output crop_param(0u, C2Rect(frame.width, frame.height));
        std::vector<std::unique_ptr<C2SettingResult>> failures;
        (void)mIntf->config({&size_param, &crop_param}, C2_MAY_BLOCK, &failures);
        ALOGI("Dynamic resolution update on stream #%u -> %ux%u",
              frame.stream_id, frame.width, frame.height);
    }

    // Abort early if a flush occurred while acquiring state.
    if (mFlushGeneration.load(std::memory_order_acquire) != current_gen) {
        return;
    }

    auto pending = mWorkTracker.takeForPts(frame.pts_us);
    if (!pending.has_value()) {
        return;
    }

    // Allocate an Android Gralloc C2GraphicBlock and copy the NV12 planes.
    std::shared_ptr<C2GraphicBlock> block;
    C2MemoryUsage usage = {C2MemoryUsage::CPU_READ, C2MemoryUsage::CPU_WRITE};
    c2_status_t err = pool->fetchGraphicBlock(
        frame.width, frame.height, HAL_PIXEL_FORMAT_YCBCR_420_888, usage, &block);
    if (err != C2_OK || !block) {
        ALOGE("fetchGraphicBlock(%ux%u) failed: %d", frame.width, frame.height, err);
        return;
    }

    if (mFlushGeneration.load(std::memory_order_acquire) != current_gen) {
        return;
    }

    C2GraphicView wview = block->map().get();
    if (wview.error() != C2_OK) {
        ALOGE("C2GraphicView map failed: %d", wview.error());
        return;
    }

    const C2PlanarLayout layout = wview.layout();
    mas::codec2::YCbCr420Destination dst{};
    dst.y = wview.data()[C2PlanarLayout::PLANE_Y];
    dst.u = wview.data()[C2PlanarLayout::PLANE_U];
    dst.v = wview.data()[C2PlanarLayout::PLANE_V];
    dst.y_row_inc = layout.planes[C2PlanarLayout::PLANE_Y].rowInc;
    dst.u_row_inc = layout.planes[C2PlanarLayout::PLANE_U].rowInc;
    dst.v_row_inc = layout.planes[C2PlanarLayout::PLANE_V].rowInc;
    dst.y_col_inc = layout.planes[C2PlanarLayout::PLANE_Y].colInc;
    dst.u_col_inc = layout.planes[C2PlanarLayout::PLANE_U].colInc;
    dst.v_col_inc = layout.planes[C2PlanarLayout::PLANE_V].colInc;

    if (!mas::codec2::copyNV12ToYCbCr420(frame.dataPtr(),
                                         frame.dataSize(),
                                         frame.width,
                                         frame.height,
                                         frame.stride_y,
                                         frame.stride_uv,
                                         dst)) {
        ALOGE("NV12 plane copy failed for %ux%u (strides %u/%u)",
              frame.width, frame.height, frame.stride_y, frame.stride_uv);
        return;
    }

    std::shared_ptr<C2Buffer> out_buffer =
        createGraphicBuffer(std::move(block), C2Rect(frame.width, frame.height));

    const int64_t out_pts = frame.pts_us;
    const uint32_t out_w = frame.width;
    const uint32_t out_h = frame.height;
    const bool out_eos = pending->is_eos;

    finish(pending->frame_index,
           [out_buffer = std::move(out_buffer), out_pts, out_w, out_h, out_eos, resolution_changed](
               const std::unique_ptr<C2Work>& work) {
               auto& worklet = work->worklets.front();
               worklet->output.flags = out_eos ? C2FrameData::FLAG_END_OF_STREAM
                                               : static_cast<C2FrameData::flags_t>(0);
               worklet->output.ordinal = work->input.ordinal;
               worklet->output.ordinal.timestamp = static_cast<uint64_t>(out_pts);
               worklet->output.buffers.clear();
               worklet->output.buffers.push_back(out_buffer);
               if (resolution_changed) {
                   worklet->output.configUpdate.push_back(
                       C2Param::Copy(C2StreamPictureSizeInfo::output(0u, out_w, out_h)));
                   worklet->output.configUpdate.push_back(
                       C2Param::Copy(C2StreamCropRectInfo::output(0u, C2Rect(out_w, out_h))));
               }
               work->workletsProcessed = 1u;
               work->result = C2_OK;
           });
}

void C2MasVideoDec::handleStreamError(VTStatus status, uint64_t init_generation) {
    (void)init_generation;
    ALOGE("Async VideoToolbox stream error: %d", static_cast<int>(status));
    mSignalledError.store(true, std::memory_order_release);
}

}  // namespace android
