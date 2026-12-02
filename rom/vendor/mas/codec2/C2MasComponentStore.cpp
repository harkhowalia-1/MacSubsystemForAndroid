/*
 * Mac Android Subsystem - Codec2 ComponentStore & factories for
 * c2.mas.avc.decoder and c2.mas.hevc.decoder.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#define LOG_TAG "C2MasComponentStore"

#include "C2MasVideoDec.h"
#include "C2MasVideoEnc.h"

#include <C2ComponentFactory.h>
#include <C2PlatformSupport.h>
#include <SimpleC2Interface.h>
#include <log/log.h>
#include <media/stagefright/foundation/MediaDefs.h>

#include <map>
#include <memory>
#include <string>
#include <vector>

namespace android {

namespace {

constexpr char kAvcDecoderName[] = "c2.mas.avc.decoder";
constexpr char kHevcDecoderName[] = "c2.mas.hevc.decoder";
constexpr char kVp9DecoderName[] = "c2.mas.vp9.decoder";
constexpr char kAv1DecoderName[] = "c2.mas.av1.decoder";
constexpr char kAvcEncoderName[] = "c2.mas.avc.encoder";
constexpr char kHevcEncoderName[] = "c2.mas.hevc.encoder";

// Default hardware vendor rank (beats c2.android.* software rank 0x100/0x200).
constexpr uint32_t kMasHardwareRank = 0x10;

class C2MasComponentFactory : public C2ComponentFactory {
public:
    C2MasComponentFactory(std::string name,
                          C2MasVideoDec::CodecType codec,
                          std::shared_ptr<C2ReflectorHelper> reflector)
        : mName(std::move(name)), mCodec(codec), mReflector(std::move(reflector)) {}

    c2_status_t createComponent(c2_node_id_t id,
                                std::shared_ptr<C2Component>* const component,
                                ComponentDeleter deleter) override {
        return C2MasVideoDec::createComponent(mName.c_str(), id, mCodec, mReflector, component, deleter);
    }

    c2_status_t createInterface(c2_node_id_t id,
                                std::shared_ptr<C2ComponentInterface>* const interface,
                                InterfaceDeleter deleter) override {
        return C2MasVideoDec::createInterface(mName.c_str(), id, mCodec, mReflector, interface, deleter);
    }

private:
    std::string mName;
    C2MasVideoDec::CodecType mCodec;
    std::shared_ptr<C2ReflectorHelper> mReflector;
};

class C2MasEncoderFactory : public C2ComponentFactory {
public:
    C2MasEncoderFactory(std::string name,
                        C2MasVideoEnc::CodecType codec,
                        std::shared_ptr<C2ReflectorHelper> reflector)
        : mName(std::move(name)), mCodec(codec), mReflector(std::move(reflector)) {}

    c2_status_t createComponent(c2_node_id_t id,
                                std::shared_ptr<C2Component>* const component,
                                ComponentDeleter deleter) override {
        return C2MasVideoEnc::createComponent(mName.c_str(), id, mCodec, mReflector, component, deleter);
    }

    c2_status_t createInterface(c2_node_id_t id,
                                std::shared_ptr<C2ComponentInterface>* const interface,
                                InterfaceDeleter deleter) override {
        return C2MasVideoEnc::createInterface(mName.c_str(), id, mCodec, mReflector, interface, deleter);
    }

private:
    std::string mName;
    C2MasVideoEnc::CodecType mCodec;
    std::shared_ptr<C2ReflectorHelper> mReflector;
};

std::shared_ptr<const C2Component::Traits> makeTraits(const char* name,
                                                      const char* mime,
                                                      C2Component::kind_t kind) {
    auto traits = std::make_shared<C2Component::Traits>();
    traits->name = name;
    traits->domain = C2Component::DOMAIN_VIDEO;
    traits->kind = kind;
    traits->mediaType = mime;
    traits->rank = kMasHardwareRank;
    return traits;
}

class C2MasComponentStore : public C2ComponentStore {
public:
    C2MasComponentStore()
        : mReflector(std::make_shared<C2ReflectorHelper>()),
          mPlatformStore(android::GetCodec2PlatformComponentStore()) {
        // Query macOS host VideoToolbox capabilities at boot so only codecs
        // supported by the host are advertised (e.g., AV1 is hidden on M1/M2
        // hosts and enabled on M3/M4+ hosts). If the host bridge is unavailable
        // (e.g., ROM running under an older MAS app), register no c2.mas.*
        // components so Android falls back seamlessly to c2.android.* software
        // decoders instead of failing in apps without codec fallback.
        VTCapsAckPayload caps{};
        caps.codec_mask = 0;
        VTStatus st = mas::codec2::VTSocketClient::shared().queryCapabilities(&caps);
        if (st == VT_STATUS_OK) {
            ALOGI("Host VideoToolbox caps: mask=0x%02x max=%ux%u@%ufps",
                  caps.codec_mask, caps.max_width, caps.max_height, caps.max_fps);
        } else {
            caps.codec_mask = 0;
            ALOGW("Host VideoToolbox bridge unavailable (%d); registering no c2.mas.* decoders",
                  static_cast<int>(st));
        }

        if ((caps.codec_mask & VT_CAP_AVC1) != 0) {
            registerCodec(kAvcDecoderName, MEDIA_MIMETYPE_VIDEO_AVC, C2MasVideoDec::CodecType::kAvc);
        }
        if ((caps.codec_mask & VT_CAP_HVC1) != 0) {
            registerCodec(kHevcDecoderName, MEDIA_MIMETYPE_VIDEO_HEVC, C2MasVideoDec::CodecType::kHevc);
        }
        if ((caps.codec_mask & VT_CAP_VP09) != 0) {
            registerCodec(kVp9DecoderName, MEDIA_MIMETYPE_VIDEO_VP9, C2MasVideoDec::CodecType::kVp9);
        }
        if ((caps.codec_mask & VT_CAP_AV01) != 0) {
            registerCodec(kAv1DecoderName, MEDIA_MIMETYPE_VIDEO_AV1, C2MasVideoDec::CodecType::kAv1);
        }
        if ((caps.codec_mask & VT_CAP_ENC_AVC1) != 0) {
            registerEncoder(kAvcEncoderName, MEDIA_MIMETYPE_VIDEO_AVC, C2MasVideoEnc::CodecType::kAvc);
        }
        if ((caps.codec_mask & VT_CAP_ENC_HVC1) != 0) {
            registerEncoder(kHevcEncoderName, MEDIA_MIMETYPE_VIDEO_HEVC, C2MasVideoEnc::CodecType::kHevc);
        }
    }

    C2String getName() const override { return "mas"; }

    c2_status_t createComponent(C2String name,
                                std::shared_ptr<C2Component>* const component) override {
        auto it = mFactories.find(name);
        if (it == mFactories.end()) return C2_NOT_FOUND;
        return it->second->createComponent(0, component);
    }

    c2_status_t createInterface(C2String name,
                                std::shared_ptr<C2ComponentInterface>* const interface) override {
        auto it = mFactories.find(name);
        if (it == mFactories.end()) return C2_NOT_FOUND;
        return it->second->createInterface(0, interface);
    }

    std::vector<std::shared_ptr<const C2Component::Traits>> listComponents() override {
        return mTraits;
    }

    c2_status_t copyBuffer(std::shared_ptr<C2GraphicBuffer> src,
                           std::shared_ptr<C2GraphicBuffer> dst) override {
        (void)src;
        (void)dst;
        return C2_OMITTED;
    }

    c2_status_t query_sm(const std::vector<C2Param*>& stackParams,
                         const std::vector<C2Param::Index>& heapParamIndices,
                         std::vector<std::unique_ptr<C2Param>>* const heapParams) const override {
        if (mPlatformStore && mPlatformStore.get() != this) {
            return mPlatformStore->query_sm(stackParams, heapParamIndices, heapParams);
        }
        return C2_OMITTED;
    }

    c2_status_t config_sm(const std::vector<C2Param*>& params,
                          std::vector<std::unique_ptr<C2SettingResult>>* const failures) override {
        if (mPlatformStore && mPlatformStore.get() != this) {
            return mPlatformStore->config_sm(params, failures);
        }
        return C2_OMITTED;
    }

    std::shared_ptr<C2ParamReflector> getParamReflector() const override {
        return mReflector;
    }

    c2_status_t querySupportedParams_nb(
        std::vector<std::shared_ptr<C2ParamDescriptor>>* const params) const override {
        if (mPlatformStore && mPlatformStore.get() != this) {
            return mPlatformStore->querySupportedParams_nb(params);
        }
        return C2_OK;
    }

    c2_status_t querySupportedValues_sm(
        std::vector<C2FieldSupportedValuesQuery>& fields) const override {
        if (mPlatformStore && mPlatformStore.get() != this) {
            return mPlatformStore->querySupportedValues_sm(fields);
        }
        return C2_OK;
    }

private:
    void registerCodec(const char* name, const char* mime, C2MasVideoDec::CodecType codec) {
        mTraits.push_back(makeTraits(name, mime, C2Component::KIND_DECODER));
        mFactories[name] = std::make_shared<C2MasComponentFactory>(name, codec, mReflector);
    }

    void registerEncoder(const char* name, const char* mime, C2MasVideoEnc::CodecType codec) {
        mTraits.push_back(makeTraits(name, mime, C2Component::KIND_ENCODER));
        mFactories[name] = std::make_shared<C2MasEncoderFactory>(name, codec, mReflector);
    }

    std::shared_ptr<C2ReflectorHelper> mReflector;
    std::shared_ptr<C2ComponentStore> mPlatformStore;
    std::vector<std::shared_ptr<const C2Component::Traits>> mTraits;
    std::map<C2String, std::shared_ptr<C2ComponentFactory>> mFactories;
};

}  // namespace

std::shared_ptr<C2ComponentStore> CreateMasComponentStore() {
    return std::make_shared<C2MasComponentStore>();
}

}  // namespace android
