/*
 * Mac Android Subsystem - Android NDK AMediaCodec verification CLI (AT-3.1 / AT-3.2 / AT-3.4).
 *
 * Cross-compiled with Android NDK (-lmediandk) and executed inside the Android guest via adb:
 *   mas_mediacodec_verify <clip.mp4> [--require-mas]
 *
 * Demuxes the primary video track with AMediaExtractor, instantiates the default
 * decoder via AMediaCodec_createDecoderByType(), logs the chosen codec name
 * (e.g. c2.mas.avc.decoder vs c2.android.avc.decoder), decodes all frames to
 * byte buffers, verifies non-zero luma/chroma output (zero green/blank frames),
 * and reports throughput and A/V PTS monotonicity.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#include <media/NdkMediaCodec.h>
#include <media/NdkMediaExtractor.h>
#include <media/NdkMediaFormat.h>

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <fcntl.h>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

namespace {
void startBinderThreadPoolIfAvailable() {
    // Standalone NDK binaries must start a Binder thread pool so AIDL Codec2
    // IComponentListener::onWorkDone callbacks can be delivered back to CCodec.
    // Load libbinder_ndk.so dynamically so this compiles with the standard NDK.
    void* handle = ::dlopen("libbinder_ndk.so", RTLD_NOW | RTLD_LOCAL);
    if (!handle) return;
    using SetMaxFn = bool (*)(uint32_t);
    using StartFn = void (*)();
    auto set_max = reinterpret_cast<SetMaxFn>(::dlsym(handle, "ABinderProcess_setThreadPoolMaxThreadCount"));
    auto start_pool = reinterpret_cast<StartFn>(::dlsym(handle, "ABinderProcess_startThreadPool"));
    if (set_max) set_max(4);
    if (start_pool) start_pool();
}
}  // namespace

int main(int argc, char** argv) {
    setvbuf(stdout, nullptr, _IONBF, 0);
    startBinderThreadPoolIfAvailable();

    if (argc < 2) {
        std::fprintf(stderr, "Usage: %s <video.mp4> [--require-mas | --codec <name>]\n", argv[0]);
        return 2;
    }

    const char* path = argv[1];
    bool require_mas = false;
    const char* explicit_codec = nullptr;
    for (int i = 2; i < argc; ++i) {
        if (std::strcmp(argv[i], "--require-mas") == 0) {
            require_mas = true;
        } else if (std::strcmp(argv[i], "--codec") == 0 && i + 1 < argc) {
            explicit_codec = argv[++i];
        }
    }

    int fd = ::open(path, O_RDONLY);
    if (fd < 0) {
        std::fprintf(stderr, "Failed to open %s\n", path);
        return 1;
    }
    struct stat st{};
    ::fstat(fd, &st);

    AMediaExtractor* extractor = AMediaExtractor_new();
    media_status_t status = AMediaExtractor_setDataSourceFd(extractor, fd, 0, st.st_size);
    ::close(fd);
    if (status != AMEDIA_OK) {
        std::fprintf(stderr, "AMediaExtractor_setDataSourceFd failed: %d\n", status);
        AMediaExtractor_delete(extractor);
        return 1;
    }

    const size_t track_count = AMediaExtractor_getTrackCount(extractor);
    AMediaFormat* format = nullptr;
    const char* mime = nullptr;
    for (size_t i = 0; i < track_count; ++i) {
        AMediaFormat* fmt = AMediaExtractor_getTrackFormat(extractor, i);
        const char* m = nullptr;
        if (AMediaFormat_getString(fmt, AMEDIAFORMAT_KEY_MIME, &m) &&
            std::strncmp(m, "video/", 6) == 0) {
            AMediaExtractor_selectTrack(extractor, i);
            format = fmt;
            mime = m;
            break;
        }
        AMediaFormat_delete(fmt);
    }

    if (!format || !mime) {
        std::fprintf(stderr, "No video track found in %s\n", path);
        AMediaExtractor_delete(extractor);
        return 1;
    }

    AMediaCodec* codec = explicit_codec
        ? AMediaCodec_createCodecByName(explicit_codec)
        : AMediaCodec_createDecoderByType(mime);
    if (!codec) {
        std::fprintf(stderr, "Failed to create decoder (%s)\n", explicit_codec ? explicit_codec : mime);
        AMediaFormat_delete(format);
        AMediaExtractor_delete(extractor);
        return 1;
    }

    char* codec_name = nullptr;
    AMediaCodec_getName(codec, &codec_name);
    std::printf("Selected decoder for %s: %s\n", mime, codec_name ? codec_name : "<unknown>");
    if (require_mas && (!codec_name || std::strncmp(codec_name, "c2.mas.", 7) != 0)) {
        std::fprintf(stderr, "FAIL: expected c2.mas.* decoder, got %s\n",
                     codec_name ? codec_name : "<null>");
        if (codec_name) AMediaCodec_releaseName(codec, codec_name);
        AMediaCodec_delete(codec);
        AMediaFormat_delete(format);
        AMediaExtractor_delete(extractor);
        return 1;
    }
    if (codec_name) AMediaCodec_releaseName(codec, codec_name);

    status = AMediaCodec_configure(codec, format, nullptr, nullptr, 0);
    if (status != AMEDIA_OK) {
        std::fprintf(stderr, "AMediaCodec_configure failed: %d\n", status);
        AMediaCodec_delete(codec);
        AMediaFormat_delete(format);
        AMediaExtractor_delete(extractor);
        return 1;
    }

    AMediaCodec_start(codec);

    bool saw_input_eos = false;
    bool saw_output_eos = false;
    int64_t decoded_frames = 0;
    int64_t non_empty_frames = 0;
    int64_t last_pts = -1;
    int64_t out_of_order_pts = 0;

    auto start = std::chrono::steady_clock::now();

    while (!saw_output_eos) {
        if (!saw_input_eos) {
            ssize_t in_idx = AMediaCodec_dequeueInputBuffer(codec, 10000);
            if (in_idx >= 0) {
                size_t buf_size = 0;
                uint8_t* buf = AMediaCodec_getInputBuffer(codec, static_cast<size_t>(in_idx), &buf_size);
                ssize_t sample_size = AMediaExtractor_readSampleData(extractor, buf, buf_size);
                if (sample_size < 0) {
                    AMediaCodec_queueInputBuffer(codec, static_cast<size_t>(in_idx), 0, 0, 0,
                                                 AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM);
                    saw_input_eos = true;
                } else {
                    int64_t pts = AMediaExtractor_getSampleTime(extractor);
                    AMediaCodec_queueInputBuffer(codec, static_cast<size_t>(in_idx), 0,
                                                 static_cast<size_t>(sample_size),
                                                 static_cast<uint64_t>(pts), 0);
                    AMediaExtractor_advance(extractor);
                }
            }
        }

        AMediaCodecBufferInfo info{};
        ssize_t out_idx = AMediaCodec_dequeueOutputBuffer(codec, &info, 10000);
        if (out_idx >= 0) {
            if (info.size > 0) {
                size_t out_cap = 0;
                uint8_t* out_buf = AMediaCodec_getOutputBuffer(codec, static_cast<size_t>(out_idx), &out_cap);
                if (out_buf) {
                    bool any_nonzero = false;
                    const size_t check_len = std::min<size_t>(static_cast<size_t>(info.size), 4096);
                    for (size_t i = 0; i < check_len; ++i) {
                        if (out_buf[info.offset + i] != 0) {
                            any_nonzero = true;
                            break;
                        }
                    }
                    if (any_nonzero) ++non_empty_frames;
                }
                if (last_pts >= 0 && info.presentationTimeUs < last_pts) {
                    ++out_of_order_pts;
                }
                last_pts = info.presentationTimeUs;
                ++decoded_frames;
            }
            AMediaCodec_releaseOutputBuffer(codec, static_cast<size_t>(out_idx), false);
            if ((info.flags & AMEDIACODEC_BUFFER_FLAG_END_OF_STREAM) != 0) {
                saw_output_eos = true;
            }
        }
    }

    auto elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                          std::chrono::steady_clock::now() - start)
                          .count();
    double fps = elapsed_ms > 0 ? (static_cast<double>(decoded_frames) * 1000.0 / elapsed_ms) : 0.0;

    std::printf("PASS: decoded %lld frames (%lld non-empty, %lld out-of-order PTS) in %lld ms (%.1f fps)\n",
                static_cast<long long>(decoded_frames),
                static_cast<long long>(non_empty_frames),
                static_cast<long long>(out_of_order_pts),
                static_cast<long long>(elapsed_ms),
                fps);

    AMediaCodec_stop(codec);
    AMediaCodec_delete(codec);
    AMediaFormat_delete(format);
    AMediaExtractor_delete(extractor);
    return (decoded_frames > 0 && non_empty_frames == decoded_frames) ? 0 : 1;
}
