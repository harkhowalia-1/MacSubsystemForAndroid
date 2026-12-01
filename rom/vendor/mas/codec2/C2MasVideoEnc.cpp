/*
 * Mac Android Subsystem - Android Codec2 hardware video encoder component
 * backed by macOS VideoToolbox (VTCompressionSession) over virtio-serial + NVDIMM SHM.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#define LOG_TAG "C2MasVideoEnc"

#include "C2MasVideoEnc.h"

#include <C2Buffer.h>
#include <C2Config.h>
#include <C2PlatformSupport.h>
#include <hardware/gralloc.h>
#include <log/log.h>
#include <media/stagefright/foundation/MediaDefs.h>
#include <system/graphics.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <utility>
#include <vector>

namespace android {

namespace {

constexpr uint32_t kDefaultEncWidth = 1280;
constexpr uint32_t kDefaultEncHeight = 720;
constexpr uint32_t kMinEncWidth = 64;
constexpr uint32_t kMinEncHeight = 64;
constexpr uint32_t kMaxEncWidth = 4096;
constexpr uint32_t kMaxEncHeight = 2160;
constexpr uint32_t kDefaultBitrateBps = 4000000;
constexpr uint32_t kMinBitrateBps = 100000;
constexpr uint32_t kMaxBitrateBps = 120000000;
constexpr float kDefaultFrameRate = 60.0f;
constexpr int64_t kDefaultSyncFramePeriodUs = 2000000;  // 2s

const char* mimeForEncoderCodec(C2MasVideoEnc::CodecType codec) {
    switch (codec) {
        case C2MasVideoEnc::CodecType::kAvc:
            return MEDIA_MIMETYPE_VIDEO_AVC;
        case C2MasVideoEnc::CodecType::kHevc:
            return MEDIA_MIMETYPE_VIDEO_HEVC;
    }
}

uint32_t computeKeyframeIntervalFrames(int64_t period_us, uint32_t fps) {
    const uint32_t safe_fps = std::max<uint32_t>(1u, fps);
    if (period_us == 0) return 1u;
    if (period_us < 0) return safe_fps * 60u;
    const double frames = (static_cast<double>(period_us) / 1000000.0) * static_cast<double>(safe_fps);
    return static_cast<uint32_t>(std::max(1.0, std::min(frames, 6000.0)));
}

}  // namespace

class C2MasVideoEnc::IntfImpl : public SimpleInterface<void>::BaseParams {
public:
    IntfImpl(const std::shared_ptr<C2ReflectorHelper>& helper,
             const char* name,
             C2MasVideoEnc::CodecType codec)
        : SimpleInterface<void>::BaseParams(
              helper,
              name,
              C2Component::KIND_ENCODER,
              C2Component::DOMAIN_VIDEO,
              mimeForEncoderCodec(codec)) {
        noPrivateBuffers();
        noInputReferences();
        noOutputReferences();
        noTimeStretch();

        addParameter(
            DefineParam(mActualInputDelay, C2_PARAMKEY_INPUT_DELAY)
                .withConstValue(new C2PortActualDelayTuning::input(0))
                .build());

        addParameter(
            DefineParam(mActualOutputDelay, C2_PARAMKEY_OUTPUT_DELAY)
                .withConstValue(new C2PortActualDelayTuning::output(0))
                .build());

        addParameter(
            DefineParam(mAttrib, C2_PARAMKEY_COMPONENT_ATTRIBUTES)
                .withConstValue(new C2ComponentAttributesSetting(C2Component::ATTRIB_IS_TEMPORAL))
                .build());

        addParameter(
            DefineParam(mUsage, C2_PARAMKEY_INPUT_STREAM_USAGE)
                .withConstValue(new C2StreamUsageTuning::input(
                    0u, static_cast<uint64_t>(C2MemoryUsage::CPU_READ)))
                .build());

        addParameter(
            DefineParam(mSize, C2_PARAMKEY_PICTURE_SIZE)
                .withDefault(new C2StreamPictureSizeInfo::input(0u, kDefaultEncWidth, kDefaultEncHeight))
                .withFields({
                    C2F(mSize, width).inRange(kMinEncWidth, kMaxEncWidth, 2),
                    C2F(mSize, height).inRange(kMinEncHeight, kMaxEncHeight, 2),
                })
                .withSetter(SizeSetter)
                .build());

        addParameter(
            DefineParam(mFrameRate, C2_PARAMKEY_FRAME_RATE)
                .withDefault(new C2StreamFrameRateInfo::output(0u, kDefaultFrameRate))
                .withFields({C2F(mFrameRate, value).greaterThan(0.0f)})
                .withSetter(Setter<decltype(*mFrameRate)>::StrictValueWithNoDeps)
                .build());

        addParameter(
            DefineParam(mBitrate, C2_PARAMKEY_BITRATE)
                .withDefault(new C2StreamBitrateInfo::output(0u, kDefaultBitrateBps))
                .withFields({C2F(mBitrate, value).inRange(kMinBitrateBps, kMaxBitrateBps)})
                .withSetter(BitrateSetter)
                .build());

        addParameter(
            DefineParam(mBitrateMode, C2_PARAMKEY_BITRATE_MODE)
                .withDefault(new C2StreamBitrateModeTuning::output(0u, C2Config::BITRATE_VARIABLE))
                .withFields({C2F(mBitrateMode, value).oneOf({
                    C2Config::BITRATE_CONST,
                    C2Config::BITRATE_VARIABLE,
                })})
                .withSetter(Setter<decltype(*mBitrateMode)>::StrictValueWithNoDeps)
                .build());

        addParameter(
            DefineParam(mSyncFramePeriod, C2_PARAMKEY_SYNC_FRAME_INTERVAL)
                .withDefault(new C2StreamSyncFrameIntervalTuning::output(0u, kDefaultSyncFramePeriodUs))
                .withFields({C2F(mSyncFramePeriod, value).any()})
                .withSetter(Setter<decltype(*mSyncFramePeriod)>::StrictValueWithNoDeps)
                .build());

        addParameter(
            DefineParam(mRequestSync, C2_PARAMKEY_REQUEST_SYNC_FRAME)
                .withDefault(new C2StreamRequestSyncFrameTuning::output(0u, C2_FALSE))
                .withFields({C2F(mRequestSync, value).oneOf({C2_FALSE, C2_TRUE})})
                .withSetter(Setter<decltype(*mRequestSync)>::NonStrictValueWithNoDeps)
                .build());

        addParameter(
            DefineParam(mIntraRefresh, C2_PARAMKEY_INTRA_REFRESH)
                .withDefault(new C2StreamIntraRefreshTuning::output(0u, C2Config::INTRA_REFRESH_DISABLED, 0.f))
                .withFields({
                    C2F(mIntraRefresh, mode).oneOf({C2Config::INTRA_REFRESH_DISABLED}),
                    C2F(mIntraRefresh, period).any(),
                })
                .withSetter(IntraRefreshSetter)
                .build());

        addParameter(
            DefineParam(mPixelFormat, C2_PARAMKEY_PIXEL_FORMAT)
                .withDefault(new C2StreamPixelFormatInfo::input(0u, HAL_PIXEL_FORMAT_YCBCR_420_888))
                .withFields({C2F(mPixelFormat, value).oneOf({
                    HAL_PIXEL_FORMAT_YCBCR_420_888,
                    HAL_PIXEL_FORMAT_IMPLEMENTATION_DEFINED,
                    HAL_PIXEL_FORMAT_RGBA_8888,
                    HAL_PIXEL_FORMAT_RGBX_8888,
                    HAL_PIXEL_FORMAT_YCRCB_420_SP,
                    HAL_PIXEL_FORMAT_YV12,
                })})
                .withSetter(Setter<decltype(*mPixelFormat)>::StrictValueWithNoDeps)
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
            DefineParam(mDataSpace, C2_PARAMKEY_DATA_SPACE)
                .withDefault(new C2StreamDataSpaceInfo::input(0u, HAL_DATASPACE_UNKNOWN))
                .withFields({C2F(mDataSpace, value).any()})
                .withSetter(Setter<decltype(*mDataSpace)>::NonStrictValueWithNoDeps)
                .build());

        if (codec == C2MasVideoEnc::CodecType::kAvc) {
            addParameter(
                DefineParam(mProfileLevel, C2_PARAMKEY_PROFILE_LEVEL)
                    .withDefault(new C2StreamProfileLevelInfo::output(
                        0u, C2Config::PROFILE_AVC_HIGH, C2Config::LEVEL_AVC_5_2))
                    .withFields({
                        C2F(mProfileLevel, profile).oneOf({
                            C2Config::PROFILE_AVC_CONSTRAINED_BASELINE,
                            C2Config::PROFILE_AVC_BASELINE,
                            C2Config::PROFILE_AVC_MAIN,
                            C2Config::PROFILE_AVC_CONSTRAINED_HIGH,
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
        } else {
            addParameter(
                DefineParam(mProfileLevel, C2_PARAMKEY_PROFILE_LEVEL)
                    .withDefault(new C2StreamProfileLevelInfo::output(
                        0u, C2Config::PROFILE_HEVC_MAIN, C2Config::LEVEL_HEVC_MAIN_5_2))
                    .withFields({
                        C2F(mProfileLevel, profile).oneOf({
                            C2Config::PROFILE_HEVC_MAIN,
                            C2Config::PROFILE_HEVC_MAIN_STILL,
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
        }

        C2Allocator::id_t inputAllocators[] = {C2PlatformAllocatorStore::GRALLOC};
        C2Allocator::id_t outputAllocators[] = {C2PlatformAllocatorStore::BLOB};
        C2BlockPool::local_id_t outputPoolIds[] = {C2BlockPool::BASIC_LINEAR};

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
    uint32_t bitrateBps() const { return mBitrate->value; }
    uint32_t fpsNum() const {
        return static_cast<uint32_t>(std::max(1.0f, std::min(std::round(mFrameRate->value), 240.0f)));
    }
    int64_t syncFramePeriodUs() const { return mSyncFramePeriod->value; }
    bool isCbr() const { return mBitrateMode->value == C2Config::BITRATE_CONST; }
    C2Config::profile_t profile() const { return mProfileLevel->profile; }

    bool consumeSyncFrameRequest() {
        if (mRequestSync->value == C2_TRUE) {
            mRequestSync->value = C2_FALSE;
            return true;
        }
        return false;
    }

    static C2R SizeSetter(bool mayBlock, const C2P<C2StreamPictureSizeInfo::input>& oldMe,
                          C2P<C2StreamPictureSizeInfo::input>& me) {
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

    static C2R BitrateSetter(bool mayBlock, C2P<C2StreamBitrateInfo::output>& me) {
        (void)mayBlock;
        if (me.v.value < kMinBitrateBps) me.set().value = kMinBitrateBps;
        if (me.v.value > kMaxBitrateBps) me.set().value = kMaxBitrateBps;
        return C2R::Ok();
    }

    static C2R IntraRefreshSetter(bool mayBlock, C2P<C2StreamIntraRefreshTuning::output>& me) {
        (void)mayBlock;
        me.set().mode = C2Config::INTRA_REFRESH_DISABLED;
        me.set().period = 0.0f;
        return C2R::Ok();
    }

    static C2R ProfileLevelSetter(bool mayBlock,
                                  C2P<C2StreamProfileLevelInfo::output>& me,
                                  const C2P<C2StreamPictureSizeInfo::input>& size) {
        (void)mayBlock;
        (void)me;
        (void)size;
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

private:
    std::shared_ptr<C2PortActualDelayTuning::input> mActualInputDelay;
    std::shared_ptr<C2PortActualDelayTuning::output> mActualOutputDelay;
    std::shared_ptr<C2ComponentAttributesSetting> mAttrib;
    std::shared_ptr<C2StreamUsageTuning::input> mUsage;
    std::shared_ptr<C2StreamPictureSizeInfo::input> mSize;
    std::shared_ptr<C2StreamFrameRateInfo::output> mFrameRate;
    std::shared_ptr<C2StreamBitrateInfo::output> mBitrate;
    std::shared_ptr<C2StreamBitrateModeTuning::output> mBitrateMode;
    std::shared_ptr<C2StreamSyncFrameIntervalTuning::output> mSyncFramePeriod;
    std::shared_ptr<C2StreamRequestSyncFrameTuning::output> mRequestSync;
    std::shared_ptr<C2StreamIntraRefreshTuning::output> mIntraRefresh;
    std::shared_ptr<C2StreamPixelFormatInfo::input> mPixelFormat;
    std::shared_ptr<C2StreamColorAspectsInfo::input> mColorAspects;
    std::shared_ptr<C2StreamDataSpaceInfo::input> mDataSpace;
    std::shared_ptr<C2StreamProfileLevelInfo::output> mProfileLevel;
    std::shared_ptr<C2PortAllocatorsTuning::input> mInputAllocators;
    std::shared_ptr<C2PortAllocatorsTuning::output> mOutputAllocators;
    std::shared_ptr<C2PortBlockPoolsTuning::output> mOutputPoolIds;
};

c2_status_t C2MasVideoEnc::createComponent(const char* name,
                                           c2_node_id_t id,
                                           CodecType codec,
                                           const std::shared_ptr<C2ReflectorHelper>& reflector,
                                           std::shared_ptr<C2Component>* const component,
                                           C2ComponentFactory::ComponentDeleter deleter) {
    auto intf = std::make_shared<IntfImpl>(reflector, name, codec);
    *component = std::shared_ptr<C2Component>(
        new C2MasVideoEnc(name, id, codec, intf), deleter);
    return C2_OK;
}

c2_status_t C2MasVideoEnc::createInterface(const char* name,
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

C2MasVideoEnc::C2MasVideoEnc(const char* name,
                             c2_node_id_t id,
                             CodecType codec,
                             const std::shared_ptr<IntfImpl>& intfImpl)
    : SimpleC2Component(std::make_shared<SimpleInterface<IntfImpl>>(name, id, intfImpl)),
      mCodec(codec),
      mIntf(intfImpl) {}

C2MasVideoEnc::~C2MasVideoEnc() {
    onRelease();
}

uint32_t C2MasVideoEnc::codecFourCC() const {
    switch (mCodec) {
        case CodecType::kAvc:
            return VT_CODEC_AVC1;
        case CodecType::kHevc:
            return VT_CODEC_HVC1;
    }
}

c2_status_t C2MasVideoEnc::onInit() {
    uint32_t w = kDefaultEncWidth;
    uint32_t h = kDefaultEncHeight;
    uint32_t bitrate = kDefaultBitrateBps;
    uint32_t fps = 60;
    uint32_t kf_interval = 120;
    uint32_t profile_flags = 0;

    {
        auto lock = mIntf->lock();
        w = mIntf->width();
        h = mIntf->height();
        bitrate = mIntf->bitrateBps();
        fps = mIntf->fpsNum();
        kf_interval = computeKeyframeIntervalFrames(mIntf->syncFramePeriodUs(), fps);
        if (mIntf->isCbr()) profile_flags |= 1u;
        if (mCodec == CodecType::kAvc) {
            const auto prof = mIntf->profile();
            if (prof == C2Config::PROFILE_AVC_BASELINE ||
                prof == C2Config::PROFILE_AVC_CONSTRAINED_BASELINE) {
                profile_flags |= (1u << 1);
            } else if (prof == C2Config::PROFILE_AVC_MAIN) {
                profile_flags |= (2u << 1);
            }
        }
    }

    const uint64_t generation = mFlushGeneration.fetch_add(1, std::memory_order_acq_rel) + 1;
    mSignalledError.store(false, std::memory_order_release);

    mas::codec2::VTStreamCallbacks cbs;
    cbs.on_encoded_bitstream = [this, generation](mas::codec2::VTEncodedOutputPacket&& pkt) {
        handleEncodedBitstream(std::move(pkt), generation);
    };
    cbs.on_error = [this, generation](VTStatus st) {
        handleStreamError(st, generation);
    };

    uint32_t stream_id = 0;
    VTStatus st = mas::codec2::VTSocketClient::shared().openEncoderStream(
        codecFourCC(), w, h, bitrate, fps, kf_interval, profile_flags,
        std::move(cbs), &stream_id);
    if (st != VT_STATUS_OK) {
        ALOGW("VideoToolbox host encoder unavailable or rejected codec 0x%08x (%ux%u, status=%d); triggering fallback",
              codecFourCC(), w, h, static_cast<int>(st));
        return C2_CORRUPTED;
    }

    {
        std::lock_guard<std::mutex> lock(mStateMutex);
        mStreamId = stream_id;
        mStreamOpen = true;
        mWidth = w;
        mHeight = h;
        mLastBitrate = bitrate;
        mLastFps = fps;
        mLastKeyframeInterval = kf_interval;
        mPendingCsd.clear();
    }

    ALOGI("Opened VideoToolbox encoder stream #%u (codec=0x%08x, %ux%u, %u bps @ %u fps, enc_shm=%s)",
          stream_id, codecFourCC(), w, h, bitrate, fps,
          mas::codec2::VTSocketClient::shared().hasEncodeSharedMemory() ? "on" : "off");
    return C2_OK;
}

void C2MasVideoEnc::closeRemoteStreamLocked() {
    if (mStreamOpen) {
        const uint32_t sid = mStreamId;
        mStreamOpen = false;
        mStreamId = 0;
        mOutputPool.reset();
        mPendingCsd.clear();
        mas::codec2::VTSocketClient::shared().closeStream(sid);
    }
}

c2_status_t C2MasVideoEnc::onStop() {
    mFlushGeneration.fetch_add(1, std::memory_order_acq_rel);
    (void)mWorkTracker.clearAll();
    std::lock_guard<std::mutex> lock(mStateMutex);
    closeRemoteStreamLocked();
    return C2_OK;
}

void C2MasVideoEnc::onReset() {
    (void)onStop();
}

void C2MasVideoEnc::onRelease() {
    (void)onStop();
}

c2_status_t C2MasVideoEnc::onFlush_sm() {
    mFlushGeneration.fetch_add(1, std::memory_order_acq_rel);
    (void)mWorkTracker.clearAll();

    uint32_t stream_id = 0;
    bool is_open = false;
    {
        std::lock_guard<std::mutex> lock(mStateMutex);
        stream_id = mStreamId;
        is_open = mStreamOpen;
        mPendingCsd.clear();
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

void C2MasVideoEnc::process(const std::unique_ptr<C2Work>& work,
                            const std::shared_ptr<C2BlockPool>& pool) {
    work->result = C2_OK;
    work->workletsProcessed = 0u;
    work->worklets.front()->output.flags = static_cast<C2FrameData::flags_t>(0);
    work->worklets.front()->output.buffers.clear();
    work->worklets.front()->output.ordinal = work->input.ordinal;

    if (mSignalledError.load(std::memory_order_acquire)) {
        work->result = C2_CORRUPTED;
        work->workletsProcessed = 1u;
        return;
    }

    uint32_t stream_id = 0;
    uint32_t enc_w = 0;
    uint32_t enc_h = 0;
    uint32_t prev_bitrate = 0;
    uint32_t prev_fps = 0;
    uint32_t prev_kf = 0;
    bool is_open = false;
    {
        std::lock_guard<std::mutex> lock(mStateMutex);
        stream_id = mStreamId;
        enc_w = mWidth;
        enc_h = mHeight;
        prev_bitrate = mLastBitrate;
        prev_fps = mLastFps;
        prev_kf = mLastKeyframeInterval;
        is_open = mStreamOpen;
        mOutputPool = pool;
    }
    if (!is_open) {
        work->result = C2_CORRUPTED;
        work->workletsProcessed = 1u;
        return;
    }

    // Check dynamic encoder config updates and on-demand sync frame requests.
    bool force_keyframe = false;
    uint32_t cfg_mask = 0;
    uint32_t new_bitrate = prev_bitrate;
    uint32_t new_fps = prev_fps;
    uint32_t new_kf = prev_kf;
    {
        auto lock = mIntf->lock();
        force_keyframe = mIntf->consumeSyncFrameRequest();
        new_bitrate = mIntf->bitrateBps();
        new_fps = mIntf->fpsNum();
        new_kf = computeKeyframeIntervalFrames(mIntf->syncFramePeriodUs(), new_fps);
    }
    if (new_bitrate != prev_bitrate) cfg_mask |= VT_ENC_CFG_BITRATE;
    if (new_fps != prev_fps) cfg_mask |= VT_ENC_CFG_FPS;
    if (new_kf != prev_kf) cfg_mask |= VT_ENC_CFG_KEYFRAME_INT;
    if (cfg_mask != 0) {
        {
            std::lock_guard<std::mutex> lock(mStateMutex);
            mLastBitrate = new_bitrate;
            mLastFps = new_fps;
            mLastKeyframeInterval = new_kf;
        }
        (void)mas::codec2::VTSocketClient::shared().updateEncoderConfig(
            stream_id, cfg_mask, new_bitrate, new_fps, new_kf);
    }

    const bool is_eos = (work->input.flags & C2FrameData::FLAG_END_OF_STREAM) != 0;
    const uint64_t frame_index = work->input.ordinal.frameIndex.peekull();
    const int64_t pts_us = static_cast<int64_t>(work->input.ordinal.timestamp.peekull());

    // Empty input buffer (typically EOS).
    if (work->input.buffers.empty() || !work->input.buffers[0]) {
        if (is_eos) {
            (void)mas::codec2::VTSocketClient::shared().sendRawInputFrame(
                stream_id, nullptr, 0, enc_w, enc_h, 0, 0, pts_us, VT_FLAG_EOS);
            (void)mWorkTracker.waitUntilEmpty(std::chrono::milliseconds(1000));
            work->worklets.front()->output.flags = C2FrameData::FLAG_END_OF_STREAM;
        }
        work->worklets.front()->output.ordinal = work->input.ordinal;
        work->workletsProcessed = 1u;
        return;
    }

    const auto& graphic_blocks = work->input.buffers[0]->data().graphicBlocks();
    if (graphic_blocks.empty()) {
        work->result = C2_BAD_VALUE;
        work->workletsProcessed = 1u;
        return;
    }

    C2ConstGraphicBlock gblock = graphic_blocks.front();
    C2GraphicView rview = gblock.map().get();
    if (rview.error() != C2_OK) {
        ALOGE("Input C2GraphicView map failed: %d", rview.error());
        work->result = rview.error();
        work->workletsProcessed = 1u;
        return;
    }

    const C2PlanarLayout layout = rview.layout();
    const uint32_t frame_w = std::min<uint32_t>(rview.width(), enc_w);
    const uint32_t frame_h = std::min<uint32_t>(rview.height(), enc_h);
    bool packed = false;

    if (layout.type == C2PlanarLayout::TYPE_YUV && layout.numPlanes >= 3) {
        packed = mas::codec2::packYCbCr420ToNV12(
            rview.data()[C2PlanarLayout::PLANE_Y],
            rview.data()[C2PlanarLayout::PLANE_U],
            rview.data()[C2PlanarLayout::PLANE_V],
            layout.planes[C2PlanarLayout::PLANE_Y].rowInc,
            layout.planes[C2PlanarLayout::PLANE_U].rowInc,
            layout.planes[C2PlanarLayout::PLANE_V].rowInc,
            layout.planes[C2PlanarLayout::PLANE_Y].colInc,
            layout.planes[C2PlanarLayout::PLANE_U].colInc,
            layout.planes[C2PlanarLayout::PLANE_V].colInc,
            frame_w, frame_h, &mPackScratch);
    } else if ((layout.type == C2PlanarLayout::TYPE_RGB ||
                layout.type == C2PlanarLayout::TYPE_RGBA) &&
               layout.numPlanes >= 3 &&
               layout.planes[C2PlanarLayout::PLANE_R].colInc == 4) {
        const uint8_t* ptr_r = rview.data()[C2PlanarLayout::PLANE_R];
        const uint8_t* ptr_b = rview.data()[C2PlanarLayout::PLANE_B];
        const bool is_bgra = (ptr_b < ptr_r);
        const uint8_t* base_px = is_bgra ? ptr_b : ptr_r;
        const int32_t row_inc = layout.planes[C2PlanarLayout::PLANE_R].rowInc;
        packed = mas::codec2::packRGBAToEncoderInput(
            base_px, row_inc, frame_w, frame_h, is_bgra,
            VT_SHM_DEFAULT_SLOT_SIZE, &mPackScratch);
    } else {
        ALOGE("Unsupported encoder input layout type=%u numPlanes=%u (%ux%u)",
              static_cast<unsigned>(layout.type), static_cast<unsigned>(layout.numPlanes),
              frame_w, frame_h);
    }

    if (!packed) {
        work->result = C2_CORRUPTED;
        work->workletsProcessed = 1u;
        return;
    }

    uint32_t vt_flags = mPackScratch.pixel_flag;
    if (force_keyframe) vt_flags |= VT_FLAG_KEYFRAME;
    if (is_eos) vt_flags |= VT_FLAG_EOS;

    mWorkTracker.enqueue(frame_index, pts_us, is_eos);
    VTStatus st = mas::codec2::VTSocketClient::shared().sendRawInputFrame(
        stream_id,
        mPackScratch.data.data(),
        mPackScratch.data.size(),
        mPackScratch.width,
        mPackScratch.height,
        mPackScratch.stride_y,
        mPackScratch.stride_uv,
        pts_us,
        vt_flags);
    if (st != VT_STATUS_OK) {
        ALOGE("sendRawInputFrame(#%u) failed with status %d", stream_id, static_cast<int>(st));
        mSignalledError.store(true, std::memory_order_release);
        work->result = C2_CORRUPTED;
        work->workletsProcessed = 1u;
        return;
    }

    work->workletsProcessed = 0u;
}

c2_status_t C2MasVideoEnc::drain(uint32_t drainMode,
                                 const std::shared_ptr<C2BlockPool>& pool) {
    (void)pool;
    if (drainMode == NO_DRAIN) return C2_OK;
    uint32_t stream_id = 0;
    uint32_t enc_w = 0;
    uint32_t enc_h = 0;
    bool is_open = false;
    {
        std::lock_guard<std::mutex> lock(mStateMutex);
        stream_id = mStreamId;
        enc_w = mWidth;
        enc_h = mHeight;
        is_open = mStreamOpen;
    }
    if (is_open) {
        (void)mas::codec2::VTSocketClient::shared().sendRawInputFrame(
            stream_id, nullptr, 0, enc_w, enc_h, 0, 0, 0, VT_FLAG_EOS);
    }
    return C2_OK;
}

void C2MasVideoEnc::handleEncodedBitstream(mas::codec2::VTEncodedOutputPacket&& pkt,
                                           uint64_t init_generation) {
    (void)init_generation;
    const uint64_t current_gen = mFlushGeneration.load(std::memory_order_acquire);

    // CSD (SPS/PPS/VPS): stash and attach as C2StreamInitDataInfo::output on the
    // very next encoded frame's configUpdate so CCodec emits BUFFER_FLAG_CODEC_CONFIG
    // cleanly without consuming a C2Work frame slot.
    if ((pkt.flags & VT_FLAG_CSD) != 0) {
        std::lock_guard<std::mutex> lock(mStateMutex);
        if (mStreamOpen && !pkt.data.empty()) {
            mPendingCsd = std::move(pkt.data);
        }
        return;
    }

    std::shared_ptr<C2BlockPool> pool;
    std::vector<uint8_t> csd_to_attach;
    {
        std::lock_guard<std::mutex> lock(mStateMutex);
        if (!mStreamOpen || !mOutputPool) {
            return;
        }
        pool = mOutputPool;
        if (!mPendingCsd.empty()) {
            csd_to_attach.swap(mPendingCsd);
        }
    }

    if (mFlushGeneration.load(std::memory_order_acquire) != current_gen) {
        return;
    }

    auto pending = mWorkTracker.takeForPts(pkt.pts_us);
    if (!pending.has_value()) {
        return;
    }

    if ((pkt.flags & VT_FLAG_DROPPED) != 0) {
        const int64_t out_pts = pkt.pts_us;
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

    std::shared_ptr<C2LinearBlock> block;
    C2MemoryUsage usage = {C2MemoryUsage::CPU_READ, C2MemoryUsage::CPU_WRITE};
    // Quantize linear block capacity to 64 KiB buckets (minimum 64 KiB) so
    // AidlBufferPool recycles DMA-BUF blocks across variable-size frames rather
    // than allocating a fresh fd on every frame.
    const size_t alloc_size = std::max<size_t>(
        65536u, (pkt.data.size() + 65535u) & ~static_cast<size_t>(65535u));
    c2_status_t err = pool->fetchLinearBlock(alloc_size, usage, &block);
    if (err != C2_OK || !block) {
        ALOGE("fetchLinearBlock(%zu -> %zu) failed: %d", pkt.data.size(), alloc_size, err);
        return;
    }

    if (mFlushGeneration.load(std::memory_order_acquire) != current_gen) {
        return;
    }

    C2WriteView wview = block->map().get();
    if (wview.error() != C2_OK) {
        ALOGE("C2WriteView map failed: %d", wview.error());
        return;
    }
    if (!pkt.data.empty()) {
        std::memcpy(wview.data(), pkt.data.data(), pkt.data.size());
    }

    std::shared_ptr<C2Buffer> out_buffer =
        createLinearBuffer(std::move(block), 0, pkt.data.size());

    const int64_t out_pts = pkt.pts_us;
    const bool out_eos = pending->is_eos;
    const bool is_keyframe = (pkt.flags & VT_FLAG_KEYFRAME) != 0;

    finish(pending->frame_index,
           [out_buffer = std::move(out_buffer),
            csd = std::move(csd_to_attach),
            out_pts, out_eos, is_keyframe](const std::unique_ptr<C2Work>& work) {
               auto& worklet = work->worklets.front();
               worklet->output.flags = out_eos ? C2FrameData::FLAG_END_OF_STREAM
                                               : static_cast<C2FrameData::flags_t>(0);
               worklet->output.ordinal = work->input.ordinal;
               worklet->output.ordinal.timestamp = static_cast<uint64_t>(out_pts);
               worklet->output.buffers.clear();
               worklet->output.buffers.push_back(out_buffer);
               if (!csd.empty()) {
                   std::unique_ptr<C2StreamInitDataInfo::output> init_data =
                       C2StreamInitDataInfo::output::AllocUnique(csd.size(), 0u);
                   if (init_data) {
                       std::memcpy(init_data->m.value, csd.data(), csd.size());
                       worklet->output.configUpdate.push_back(std::move(init_data));
                   }
               }
               if (is_keyframe) {
                   worklet->output.configUpdate.push_back(
                       C2Param::Copy(C2StreamPictureTypeInfo::output(0u, C2Config::SYNC_FRAME)));
               }
               work->workletsProcessed = 1u;
               work->result = C2_OK;
           });
}

void C2MasVideoEnc::handleStreamError(VTStatus status, uint64_t init_generation) {
    (void)init_generation;
    ALOGE("Async VideoToolbox encoder error: %d", static_cast<int>(status));
    mSignalledError.store(true, std::memory_order_release);
}

}  // namespace android
