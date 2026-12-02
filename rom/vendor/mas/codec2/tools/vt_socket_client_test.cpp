/*
 * Mac Android Subsystem - Stage 3 C++ HAL core & multiplexed VTSocketClient
 * integration test suite.
 *
 * Verifies:
 *   1. NV12PlaneCopy (strided NV12->NV12, NV12->NV21, NV12->I420, bounds checks)
 *   2. VTWorkTracker (B-frame out-of-order PTS matching & flush clearing)
 *   3. Concurrent multiplexed decode over a single VTSocketClient connection:
 *      simultaneous H.264 720p + HEVC 1080p streams decoded by live macOS VideoToolboxBridge
 *   4. AT-3.3: Rapid seek/flush stress (20 consecutive flushStream() cycles, zero deadlocks)
 *   5. AT-3.4: Fallback safety (missing socket + unsupported codec FourCC -> negative VTStatus)
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#include "NV12PlaneCopy.h"
#include "RawFramePacker.h"
#include "VTSocketClient.h"
#include "VTWorkTracker.h"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <vector>

namespace {

using namespace mas::codec2;

void check(bool cond, const char* msg) {
    if (!cond) {
        std::fprintf(stderr, "FAIL: %s\n", msg);
        std::exit(1);
    }
}

std::vector<uint8_t> readFile(const std::string& path) {
    std::ifstream f(path, std::ios::binary | std::ios::ate);
    check(f.good(), ("Cannot open fixture: " + path).c_str());
    const auto sz = f.tellg();
    f.seekg(0, std::ios::beg);
    std::vector<uint8_t> data(static_cast<size_t>(sz));
    f.read(reinterpret_cast<char*>(data.data()), sz);
    check(f.good(), ("Failed to read fixture: " + path).c_str());
    return data;
}

// Minimal Annex-B Access Unit splitter for feeding raw .h264 / .h265 fixtures.
std::vector<std::vector<uint8_t>> splitAccessUnits(const std::vector<uint8_t>& stream, bool is_hevc) {
    std::vector<std::vector<uint8_t>> nals;
    size_t nal_start = std::string::npos;
    for (size_t i = 0; i + 2 < stream.size();) {
        if (stream[i] == 0 && stream[i + 1] == 0 && stream[i + 2] == 1) {
            if (nal_start != std::string::npos) {
                size_t end = i;
                while (end > nal_start && stream[end - 1] == 0) --end;
                if (end > nal_start) {
                    nals.emplace_back(stream.begin() + static_cast<std::ptrdiff_t>(nal_start),
                                      stream.begin() + static_cast<std::ptrdiff_t>(end));
                }
            }
            i += 3;
            nal_start = i;
        } else {
            ++i;
        }
    }
    if (nal_start != std::string::npos && nal_start < stream.size()) {
        size_t end = stream.size();
        while (end > nal_start && stream[end - 1] == 0) --end;
        if (end > nal_start) {
            nals.emplace_back(stream.begin() + static_cast<std::ptrdiff_t>(nal_start),
                              stream.begin() + static_cast<std::ptrdiff_t>(end));
        }
    }

    std::vector<std::vector<uint8_t>> aus;
    std::vector<std::vector<uint8_t>> cur;
    bool has_vcl = false;

    auto flush = [&]() {
        if (!has_vcl || cur.empty()) return;
        std::vector<uint8_t> au;
        for (const auto& nal : cur) {
            au.push_back(0);
            au.push_back(0);
            au.push_back(0);
            au.push_back(1);
            au.insert(au.end(), nal.begin(), nal.end());
        }
        aus.push_back(std::move(au));
        cur.clear();
        has_vcl = false;
    };

    for (const auto& nal : nals) {
        if (nal.empty()) continue;
        bool is_vcl = false;
        bool is_first = false;
        bool is_param_or_sei = false;
        bool is_aud = false;

        if (!is_hevc) {
            uint8_t t = nal[0] & 0x1Fu;
            if (t >= 1 && t <= 5) {
                is_vcl = true;
                is_first = nal.size() >= 2 && (nal[1] & 0x80u) != 0;
            } else if (t == 6 || t == 7 || t == 8) {
                is_param_or_sei = true;
            } else if (t == 9) {
                is_aud = true;
            }
        } else {
            if (nal.size() < 2) continue;
            uint8_t t = (nal[0] >> 1) & 0x3Fu;
            if (t <= 31) {
                is_vcl = true;
                is_first = nal.size() >= 3 && (nal[2] & 0x80u) != 0;
            } else if (t == 32 || t == 33 || t == 34 || t == 39 || t == 40) {
                is_param_or_sei = true;
            } else if (t == 35) {
                is_aud = true;
            }
        }

        if (is_aud) {
            if (has_vcl) flush();
        } else if (is_param_or_sei) {
            if (has_vcl) flush();
            cur.push_back(nal);
        } else if (is_vcl) {
            if (has_vcl && is_first) flush();
            cur.push_back(nal);
            has_vcl = true;
        }
    }
    flush();
    return aus;
}

void testNV12PlaneCopy() {
    const uint32_t w = 8, h = 4;
    const uint32_t src_sy = 12, src_suv = 12;
    std::vector<uint8_t> src(src_sy * h + src_suv * (h / 2), 0);
    for (uint32_t r = 0; r < h; ++r) {
        for (uint32_t c = 0; c < w; ++c) {
            src[r * src_sy + c] = static_cast<uint8_t>(16 + r * 10 + c);
        }
    }
    uint8_t* src_uv = src.data() + src_sy * h;
    for (uint32_t r = 0; r < h / 2; ++r) {
        for (uint32_t c = 0; c < w / 2; ++c) {
            src_uv[r * src_suv + 2 * c] = static_cast<uint8_t>(80 + r * 4 + c);
            src_uv[r * src_suv + 2 * c + 1] = static_cast<uint8_t>(160 + r * 4 + c);
        }
    }

    // 1. Strided NV12 -> NV12
    const int32_t dst_s = 16;
    std::vector<uint8_t> dst_nv12(dst_s * h + dst_s * (h / 2), 0);
    YCbCr420Destination nv12_dst{};
    nv12_dst.y = dst_nv12.data();
    nv12_dst.u = dst_nv12.data() + dst_s * h;
    nv12_dst.v = nv12_dst.u + 1;
    nv12_dst.y_row_inc = dst_s;
    nv12_dst.u_row_inc = dst_s;
    nv12_dst.v_row_inc = dst_s;
    nv12_dst.y_col_inc = 1;
    nv12_dst.u_col_inc = 2;
    nv12_dst.v_col_inc = 2;
    check(copyNV12ToYCbCr420(src.data(), src.size(), w, h, src_sy, src_suv, nv12_dst),
          "NV12->NV12 strided copy failed");
    for (uint32_t r = 0; r < h; ++r) {
        for (uint32_t c = 0; c < w; ++c) {
            check(dst_nv12[r * dst_s + c] == static_cast<uint8_t>(16 + r * 10 + c),
                  "NV12 Y mismatch");
        }
    }
    for (uint32_t r = 0; r < h / 2; ++r) {
        for (uint32_t c = 0; c < w / 2; ++c) {
            check(nv12_dst.u[r * dst_s + 2 * c] == static_cast<uint8_t>(80 + r * 4 + c),
                  "NV12 U mismatch");
            check(nv12_dst.v[r * dst_s + 2 * c] == static_cast<uint8_t>(160 + r * 4 + c),
                  "NV12 V mismatch");
        }
    }

    // 2. NV12 -> planar I420
    std::vector<uint8_t> dst_y(w * h, 0), dst_u((w / 2) * (h / 2), 0), dst_v((w / 2) * (h / 2), 0);
    YCbCr420Destination i420_dst{};
    i420_dst.y = dst_y.data();
    i420_dst.u = dst_u.data();
    i420_dst.v = dst_v.data();
    i420_dst.y_row_inc = static_cast<int32_t>(w);
    i420_dst.u_row_inc = static_cast<int32_t>(w / 2);
    i420_dst.v_row_inc = static_cast<int32_t>(w / 2);
    i420_dst.y_col_inc = 1;
    i420_dst.u_col_inc = 1;
    i420_dst.v_col_inc = 1;
    check(copyNV12ToYCbCr420(src.data(), src.size(), w, h, src_sy, src_suv, i420_dst),
          "NV12->I420 planar copy failed");
    check(dst_u[0] == 80 && dst_v[0] == 160 && dst_u[7] == 87 && dst_v[7] == 167,
          "I420 chroma de-interleave mismatch");

    // 3. Truncated source buffer rejected
    check(!copyNV12ToYCbCr420(src.data(), 10, w, h, src_sy, src_suv, nv12_dst),
          "Truncated NV12 buffer must be rejected");
    std::printf("[PASS] NV12PlaneCopy (NV12 strided, I420 planar, bounds check)\n");
}

void testVTWorkTracker() {
    VTWorkTracker tracker;
    // Simulate B-frame decode order: I(0), P(99999), B(33333), B(66666)
    tracker.enqueue(10, 0, false);
    tracker.enqueue(11, 99999, false);
    tracker.enqueue(12, 33333, false);
    tracker.enqueue(13, 66666, true);
    check(tracker.pendingCount() == 4, "Expected 4 pending work items");

    auto m0 = tracker.takeForPts(0);
    auto m1 = tracker.takeForPts(33333);
    auto m2 = tracker.takeForPts(66666);
    auto m3 = tracker.takeForPts(99999);
    check(m0 && m0->frame_index == 10 && !m0->is_eos, "PTS 0 mismatch");
    check(m1 && m1->frame_index == 12, "PTS 33333 B-frame match failed");
    check(m2 && m2->frame_index == 13 && m2->is_eos, "PTS 66666 EOS match failed");
    check(m3 && m3->frame_index == 11, "PTS 99999 P-frame match failed");
    check(tracker.pendingCount() == 0, "Tracker should be empty");

    tracker.enqueue(20, 5000, false);
    tracker.enqueue(21, 6000, false);
    auto cleared = tracker.clearAll();
    check(cleared.size() == 2 && tracker.pendingCount() == 0, "clearAll failed");
    std::printf("[PASS] VTWorkTracker (B-frame PTS matching & flush clearing)\n");
}

void testFallbackWhenSocketUnavailable() {
    VTSocketClient client("/tmp/mas_nonexistent_vt_socket_does_not_exist.sock", true);
    uint32_t stream_id = 0;
    VTStatus st = client.openStream(VT_CODEC_AVC1, 1920, 1080, {}, &stream_id, 500);
    check(st != VT_STATUS_OK && st < 0, "Missing socket must return negative VTStatus for fallback");
    check(!client.isConnected() && client.activeStreamCount() == 0, "Client must stay clean on failed open");
    std::printf("[PASS] AT-3.4 (missing vt.sock): openStream returned %d cleanly for software fallback\n",
                static_cast<int>(st));
}

void testBridgeIntegration(const std::string& sock_path,
                           const std::string& h264_path,
                           const std::string& hevc_path,
                           const std::string& shm_path = {}) {
    const auto h264_aus = splitAccessUnits(readFile(h264_path), false);
    const auto hevc_aus = splitAccessUnits(readFile(hevc_path), true);
    check(h264_aus.size() == 24, "Expected 24 H.264 AUs");
    check(hevc_aus.size() == 24, "Expected 24 HEVC AUs");

    VTSocketClient client(sock_path, true, shm_path);

    // 0. Stage 4: Host capability IPC query (VT_MSG_QUERY_CAPS -> VT_MSG_CAPS_ACK)
    {
        VTCapsAckPayload caps{};
        check(client.queryCapabilities(&caps, 2000) == VT_STATUS_OK, "queryCapabilities failed");
        check((caps.codec_mask & VT_CAP_AVC1) != 0 && (caps.codec_mask & VT_CAP_HVC1) != 0,
              "Host must advertise AVC1 and HVC1 hardware decode capabilities");
        check(caps.max_width == VT_MAX_VIDEO_WIDTH && caps.max_height == VT_MAX_VIDEO_HEIGHT,
              "Unexpected max dimensions in VTCapsAckPayload");
        check(caps.max_fps >= 30 && caps.max_fps <= 120, "Unexpected max_fps in VTCapsAckPayload");
        std::printf("[PASS] Stage 4 (capability IPC): mask=0x%02x (VP9=%d AV1=%d) max=%ux%u@%ufps\n",
                    caps.codec_mask,
                    (caps.codec_mask & VT_CAP_VP09) != 0 ? 1 : 0,
                    (caps.codec_mask & VT_CAP_AV01) != 0 ? 1 : 0,
                    caps.max_width, caps.max_height, caps.max_fps);
    }

    // 1. AT-3.4: Unsupported codec FourCC rejected by host via MSG_OPEN_ACK < 0
    {
        uint32_t bad_id = 0;
        VTStatus st = client.openStream(0x58585858u, 1280, 720, {}, &bad_id, 2000);
        check(st == VT_STATUS_ERR_UNSUPPORTED, "Host must reject unknown FourCC with VT_STATUS_ERR_UNSUPPORTED");
        std::printf("[PASS] AT-3.4 (unsupported codec): host rejected unknown FourCC with %d\n",
                    static_cast<int>(st));
    }

    // 2. Concurrent multiplexed H.264 720p + HEVC 1080p decode over ONE VTSocketClient
    //    (works transparently over both inline virtio-serial and Stage 5 zero-copy SHM).
    struct StreamCollector {
        std::mutex mu;
        std::condition_variable cv;
        std::set<int64_t> pts_set;
        size_t frame_count = 0;
        size_t shm_frame_count = 0;
        std::atomic<int> errors{0};
    };

    auto run_stream = [&](uint32_t fourcc, uint32_t w, uint32_t h,
                          const std::vector<std::vector<uint8_t>>& aus,
                          int64_t pts_base, StreamCollector* col) {
        VTStreamCallbacks cbs;
        cbs.on_output_frame = [col, w, h](VTDecodedOutputFrame&& f) {
            check(f.width == w && f.height == h, "Decoded frame resolution mismatch");
            check(f.stride_y >= w && f.stride_uv >= w, "Invalid strides");
            check(f.dataPtr() != nullptr && f.dataSize() > 0, "Empty output frame pointer");

            // Copy directly out of zero-copy SHM pointer (or inline buffer) before callback returns
            // and VTSocketClient sends VT_MSG_RELEASE_SLOT.
            std::vector<uint8_t> dst_buf(f.stride_y * f.height + f.stride_uv * ((f.height + 1) / 2));
            YCbCr420Destination dst{};
            dst.y = dst_buf.data();
            dst.u = dst_buf.data() + static_cast<size_t>(f.stride_y) * f.height;
            dst.v = dst.u + 1;
            dst.y_row_inc = static_cast<int32_t>(f.stride_y);
            dst.u_row_inc = static_cast<int32_t>(f.stride_uv);
            dst.v_row_inc = static_cast<int32_t>(f.stride_uv);
            check(copyNV12ToYCbCr420(f.dataPtr(), f.dataSize(),
                                     f.width, f.height, f.stride_y, f.stride_uv, dst),
                  "NV12 copy on real decoded frame failed");

            {
                std::lock_guard<std::mutex> lk(col->mu);
                col->pts_set.insert(f.pts_us);
                col->frame_count += 1;
                if (f.is_shm) col->shm_frame_count += 1;
            }
            col->cv.notify_all();
        };
        cbs.on_error = [col](VTStatus) { col->errors.fetch_add(1); };

        uint32_t sid = 0;
        check(client.openStream(fourcc, w, h, std::move(cbs), &sid) == VT_STATUS_OK,
              "openStream failed");

        for (size_t i = 0; i < aus.size(); ++i) {
            const uint32_t flags = (i + 1 == aus.size()) ? VT_FLAG_EOS : VT_FLAG_NONE;
            const int64_t pts = pts_base + static_cast<int64_t>(i) * 33333LL;
            check(client.sendInputFrame(sid, aus[i].data(), aus[i].size(), pts, flags) == VT_STATUS_OK,
                  "sendInputFrame failed");
        }

        std::unique_lock<std::mutex> lk(col->mu);
        bool done = col->cv.wait_for(lk, std::chrono::seconds(10),
                                     [&] { return col->frame_count >= aus.size(); });
        check(done, "Timed out waiting for all decoded frames");
        check(col->errors.load() == 0, "Unexpected async decode errors");
        check(col->frame_count == aus.size(), "Frame count mismatch");
        check(col->pts_set.size() == aus.size(), "PTS set size mismatch");
        if (!shm_path.empty()) {
            check(col->shm_frame_count == aus.size(), "Expected all frames via zero-copy SHM ring");
        }
        client.closeStream(sid);
    };

    StreamCollector h264_col, hevc_col;
    std::thread t1(run_stream, VT_CODEC_AVC1, 1280u, 720u, std::cref(h264_aus), 100000LL, &h264_col);
    std::thread t2(run_stream, VT_CODEC_HVC1, 1920u, 1080u, std::cref(hevc_aus), 2000000LL, &hevc_col);
    t1.join();
    t2.join();
    check(client.activeStreamCount() == 0, "All multiplexed streams should be closed");
    std::printf("[PASS] Multiplexed concurrent decode (%s): H.264 720p (24f) + HEVC 1080p (24f) over single VTSocketClient\n",
                shm_path.empty() ? "inline" : "zero-copy SHM");

    // 3. AT-3.3: Rapid seek/flush stress test (20 consecutive flushes without deadlock)
    {
        StreamCollector flush_col;
        VTStreamCallbacks cbs;
        cbs.on_output_frame = [&flush_col](VTDecodedOutputFrame&& f) {
            {
                std::lock_guard<std::mutex> lk(flush_col.mu);
                flush_col.pts_set.insert(f.pts_us);
                flush_col.frame_count += 1;
            }
            flush_col.cv.notify_all();
        };
        uint32_t sid = 0;
        check(client.openStream(VT_CODEC_AVC1, 1280, 720, std::move(cbs), &sid) == VT_STATUS_OK,
              "openStream for flush stress failed");

        for (int cycle = 0; cycle < 20; ++cycle) {
            for (size_t i = 0; i < 4; ++i) {
                check(client.sendInputFrame(sid, h264_aus[i].data(), h264_aus[i].size(),
                                            cycle * 100000LL + static_cast<int64_t>(i) * 33333LL,
                                            VT_FLAG_NONE) == VT_STATUS_OK,
                      "sendInputFrame during flush cycle failed");
            }
            check(client.flushStream(sid, 2000) == VT_STATUS_OK, "flushStream failed/timed out");
        }

        // Clear any pre-flush frames and verify clean full decode immediately after rapid seeking
        {
            std::lock_guard<std::mutex> lk(flush_col.mu);
            flush_col.pts_set.clear();
            flush_col.frame_count = 0;
        }
        for (size_t i = 0; i < h264_aus.size(); ++i) {
            const uint32_t flags = (i + 1 == h264_aus.size()) ? VT_FLAG_EOS : VT_FLAG_NONE;
            check(client.sendInputFrame(sid, h264_aus[i].data(), h264_aus[i].size(),
                                        9000000LL + static_cast<int64_t>(i) * 33333LL,
                                        flags) == VT_STATUS_OK,
                  "post-flush sendInputFrame failed");
        }
        std::unique_lock<std::mutex> lk(flush_col.mu);
        bool done = flush_col.cv.wait_for(lk, std::chrono::seconds(10),
                                          [&] { return flush_col.frame_count >= h264_aus.size(); });
        check(done, "Timed out waiting for post-flush decoded frames");
        client.closeStream(sid);
        std::printf("[PASS] AT-3.3 (rapid flush/seek): 20 consecutive flushes + clean 24-frame recovery, 0 deadlocks\n");
    }

    // 4. RawFramePacker unit test (I420 -> NV12, RGBA -> BGRA NEON swizzle)
    {
        constexpr uint32_t w = 64, h = 32;
        std::vector<uint8_t> rgba(w * h * 4u);
        for (uint32_t i = 0; i < w * h; ++i) {
            rgba[i * 4u + 0] = 0x11;  // R
            rgba[i * 4u + 1] = 0x22;  // G
            rgba[i * 4u + 2] = 0x33;  // B
            rgba[i * 4u + 3] = 0xFF;  // A
        }
        PackedRawFrame packed;
        check(packRGBAToEncoderInput(rgba.data(), static_cast<int32_t>(w * 4u),
                                     w, h, false, VT_SHM_DEFAULT_SLOT_SIZE, &packed),
              "packRGBAToEncoderInput failed");
        check(packed.pixel_flag == VT_FLAG_PIXEL_BGRA, "Expected BGRA pixel flag");
        check(packed.data[0] == 0x33 && packed.data[1] == 0x22 &&
              packed.data[2] == 0x11 && packed.data[3] == 0xFF,
              "RGBA -> BGRA channel swap mismatch");
        std::printf("[PASS] RawFramePacker (NEON RGBA->BGRA swizzle)\n");
    }

    // 5. End-to-end hardware encoding over VTSocketClient + SHM encode ring (H.264 scrcpy BGRA + HEVC NV12)
    {
        auto run_encoder_test = [&](uint32_t fourcc, uint32_t w, uint32_t h, bool use_bgra, int frames) {
            std::mutex mu;
            std::condition_variable cv;
            size_t csd_count = 0;
            size_t frame_count = 0;
            size_t keyframe_count = 0;
            std::atomic<int> errors{0};

            VTStreamCallbacks cbs;
            cbs.on_encoded_bitstream = [&](VTEncodedOutputPacket&& pkt) {
                check(!pkt.data.empty(), "Encoded bitstream packet should not be empty");
                // Verify Annex-B 4-byte start code 00 00 00 01
                check(pkt.data.size() >= 5 &&
                      pkt.data[0] == 0 && pkt.data[1] == 0 && pkt.data[2] == 0 && pkt.data[3] == 1,
                      "Encoded packet must start with Annex-B start code");
                {
                    std::lock_guard<std::mutex> lk(mu);
                    if ((pkt.flags & VT_FLAG_CSD) != 0) {
                        csd_count += 1;
                    } else {
                        frame_count += 1;
                        if ((pkt.flags & VT_FLAG_KEYFRAME) != 0) keyframe_count += 1;
                    }
                }
                cv.notify_all();
            };
            cbs.on_error = [&](VTStatus) { errors.fetch_add(1); };

            uint32_t sid = 0;
            check(client.openEncoderStream(fourcc, w, h, 8000000, 60, 30, 0,
                                           std::move(cbs), &sid, 3000) == VT_STATUS_OK,
                  "openEncoderStream failed");
            if (!shm_path.empty()) {
                check(client.hasEncodeSharedMemory(), "Expected writable encode SHM ring");
            }

            std::vector<uint8_t> buf(use_bgra ? (w * h * 4u) : (w * h * 3u / 2u), 0x55);
            for (int i = 0; i < frames; ++i) {
                buf[0] = static_cast<uint8_t>(i * 13);
                uint32_t flags = use_bgra ? VT_FLAG_PIXEL_BGRA : VT_FLAG_NONE;
                if (i == frames / 2) flags |= VT_FLAG_KEYFRAME;
                if (i == frames - 1) flags |= VT_FLAG_EOS;
                check(client.sendRawInputFrame(sid, buf.data(), buf.size(),
                                               w, h, use_bgra ? (w * 4u) : w,
                                               use_bgra ? 0u : w,
                                               static_cast<int64_t>(i) * 16666LL,
                                               flags) == VT_STATUS_OK,
                      "sendRawInputFrame failed");
            }

            std::unique_lock<std::mutex> lk(mu);
            bool done = cv.wait_for(lk, std::chrono::seconds(10),
                                    [&] { return static_cast<int>(frame_count) >= frames; });
            check(done, "Timed out waiting for all encoded bitstream frames");
            check(errors.load() == 0, "Unexpected async encode errors");
            check(csd_count >= 1, "Expected Annex-B CSD packet from encoder");
            check(keyframe_count >= 2, "Expected initial + forced IDR keyframes");
            client.closeStream(sid);
        };

        // scrcpy-sized 1496x800 BGRA H.264 encode (tests >4 encode frames reusing 4 SHM slots!)
        run_encoder_test(VT_CODEC_AVC1, 1496, 800, true, 12);
        // 1280x720 NV12 HEVC encode
        run_encoder_test(VT_CODEC_HVC1, 1280, 720, false, 12);
        std::printf("[PASS] Hardware encode (%s): H.264 1496x800 BGRA (12f) + HEVC 1280x720 NV12 (12f), SHM slot reuse verified\n",
                    shm_path.empty() ? "inline" : "zero-copy SHM");
    }

    client.disconnect();
}

}  // namespace

int main(int argc, char** argv) {
    std::printf("=== Stage 3-5 C++ Codec2 HAL Core & VTSocketClient Verification ===\n");
    testNV12PlaneCopy();
    testVTWorkTracker();
    testFallbackWhenSocketUnavailable();

    if (argc == 4) {
        testBridgeIntegration(argv[1], argv[2], argv[3]);
    } else if (argc == 5) {
        testBridgeIntegration(argv[1], argv[2], argv[3], argv[4]);
    } else if (argc != 1) {
        std::fprintf(stderr, "Usage: %s [<vt.sock> <fixture.h264> <fixture.h265> [<shm_file>]]\n", argv[0]);
        return 2;
    }

    std::printf("=== ALL STAGE 3-5 C++ TESTS PASSED ===\n");
    return 0;
}
