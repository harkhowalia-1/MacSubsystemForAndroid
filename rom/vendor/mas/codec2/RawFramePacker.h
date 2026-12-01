/*
 * Mac Android Subsystem - Fast ARM64 NEON raw frame packing helpers for
 * C2MasVideoEnc (YCbCr420 -> NV12, RGBA/RGBX -> BGRA or NV12).
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_RAW_FRAME_PACKER_H
#define MAS_RAW_FRAME_PACKER_H

#include "vt_protocol.h"

#include <cstddef>
#include <cstdint>
#include <cstring>
#include <vector>

#if defined(__ARM_NEON) || defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace mas::codec2 {

struct PackedRawFrame {
    std::vector<uint8_t> data;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t stride_y = 0;
    uint32_t stride_uv = 0;
    uint32_t pixel_flag = VT_FLAG_NONE;  // VT_FLAG_NONE (NV12) or VT_FLAG_PIXEL_BGRA
};

/// Packs a YCbCr 4:2:0 source (planar I420/YV12 or semi-planar NV12/NV21) into
/// tightly-packed NV12 bytes ready for VTSocketClient::sendRawInputFrame().
inline bool packYCbCr420ToNV12(const uint8_t* src_y,
                               const uint8_t* src_u,
                               const uint8_t* src_v,
                               int32_t y_row_inc,
                               int32_t u_row_inc,
                               int32_t v_row_inc,
                               int32_t y_col_inc,
                               int32_t u_col_inc,
                               int32_t v_col_inc,
                               uint32_t width,
                               uint32_t height,
                               PackedRawFrame* out) {
    if (!src_y || !src_u || !src_v || !out || width < 2 || height < 2) return false;
    const uint32_t uv_w = (width + 1u) / 2u;
    const uint32_t uv_h = (height + 1u) / 2u;
    const uint32_t dst_stride_y = (width + 1u) & ~1u;
    const uint32_t dst_stride_uv = uv_w * 2u;
    const size_t y_bytes = static_cast<size_t>(dst_stride_y) * height;
    const size_t uv_bytes = static_cast<size_t>(dst_stride_uv) * uv_h;

    out->data.resize(y_bytes + uv_bytes);
    out->width = width;
    out->height = height;
    out->stride_y = dst_stride_y;
    out->stride_uv = dst_stride_uv;
    out->pixel_flag = VT_FLAG_NONE;

    uint8_t* dst_y = out->data.data();
    uint8_t* dst_uv = out->data.data() + y_bytes;

    // 1. Copy Y plane
    for (uint32_t row = 0; row < height; ++row) {
        const uint8_t* s = src_y + static_cast<ptrdiff_t>(row) * y_row_inc;
        uint8_t* d = dst_y + static_cast<size_t>(row) * dst_stride_y;
        if (y_col_inc == 1) {
            std::memcpy(d, s, width);
        } else {
            for (uint32_t x = 0; x < width; ++x) {
                d[x] = s[static_cast<ptrdiff_t>(x) * y_col_inc];
            }
        }
    }

    // 2. Pack UV plane into interleaved NV12 (U, V, U, V...)
    const bool already_nv12 = (u_col_inc == 2 && v_col_inc == 2 &&
                               u_row_inc == v_row_inc && (src_v == src_u + 1));
    const bool is_planar_uv = (u_col_inc == 1 && v_col_inc == 1);

    for (uint32_t row = 0; row < uv_h; ++row) {
        const uint8_t* su = src_u + static_cast<ptrdiff_t>(row) * u_row_inc;
        const uint8_t* sv = src_v + static_cast<ptrdiff_t>(row) * v_row_inc;
        uint8_t* d = dst_uv + static_cast<size_t>(row) * dst_stride_uv;
        if (already_nv12) {
            std::memcpy(d, su, dst_stride_uv);
        } else if (is_planar_uv) {
            uint32_t x = 0;
#if defined(__ARM_NEON) || defined(__aarch64__)
            for (; x + 16u <= uv_w; x += 16u) {
                uint8x16x2_t uv;
                uv.val[0] = vld1q_u8(su + x);
                uv.val[1] = vld1q_u8(sv + x);
                vst2q_u8(d + x * 2u, uv);
            }
#endif
            for (; x < uv_w; ++x) {
                d[x * 2u] = su[x];
                d[x * 2u + 1u] = sv[x];
            }
        } else {
            for (uint32_t x = 0; x < uv_w; ++x) {
                d[x * 2u] = su[static_cast<ptrdiff_t>(x) * u_col_inc];
                d[x * 2u + 1u] = sv[static_cast<ptrdiff_t>(x) * v_col_inc];
            }
        }
    }
    return true;
}

/// Packs 32-bit RGBA/RGBX (Android SurfaceFlinger default) into either:
///  - tightly-packed BGRA (via ARM64 NEON vld4q/vst4q) when <= max_bgra_bytes
///    (Apple Silicon VTCompressionSession converts BGRA->YUV in hardware), or
///  - tightly-packed NV12 (BT.709 limited-range) when frame exceeds SHM slot size
///    in BGRA (e.g., 4K RGBA = 33 MiB > 15 MiB slot -> 4K NV12 = 12.4 MiB).
inline bool packRGBAToEncoderInput(const uint8_t* src_rgba,
                                   int32_t row_inc,
                                   uint32_t width,
                                   uint32_t height,
                                   bool is_already_bgra,
                                   size_t max_bgra_bytes,
                                   PackedRawFrame* out) {
    if (!src_rgba || !out || width < 2 || height < 2 || row_inc < static_cast<int32_t>(width * 4u)) {
        return false;
    }
    const size_t bgra_bytes = static_cast<size_t>(width) * height * 4u;
    if (bgra_bytes <= max_bgra_bytes) {
        const uint32_t dst_stride = width * 4u;
        out->data.resize(bgra_bytes);
        out->width = width;
        out->height = height;
        out->stride_y = dst_stride;
        out->stride_uv = 0;
        out->pixel_flag = VT_FLAG_PIXEL_BGRA;

        for (uint32_t row = 0; row < height; ++row) {
            const uint8_t* s = src_rgba + static_cast<ptrdiff_t>(row) * row_inc;
            uint8_t* d = out->data.data() + static_cast<size_t>(row) * dst_stride;
            if (is_already_bgra) {
                std::memcpy(d, s, dst_stride);
            } else {
                uint32_t x = 0;
#if defined(__ARM_NEON) || defined(__aarch64__)
                for (; x + 16u <= width; x += 16u) {
                    uint8x16x4_t px = vld4q_u8(s + x * 4u);
                    uint8x16_t tmp = px.val[0];
                    px.val[0] = px.val[2];
                    px.val[2] = tmp;
                    vst4q_u8(d + x * 4u, px);
                }
#endif
                for (; x < width; ++x) {
                    const size_t off = static_cast<size_t>(x) * 4u;
                    d[off + 0] = s[off + 2];
                    d[off + 1] = s[off + 1];
                    d[off + 2] = s[off + 0];
                    d[off + 3] = s[off + 3];
                }
            }
        }
        return true;
    }

    // Fallback for >15 MiB RGBA (e.g., 4K Surface): convert RGBA/BGRA -> NV12 (BT.709).
    const uint32_t uv_w = (width + 1u) / 2u;
    const uint32_t uv_h = (height + 1u) / 2u;
    const uint32_t dst_stride_y = (width + 1u) & ~1u;
    const uint32_t dst_stride_uv = uv_w * 2u;
    const size_t y_bytes = static_cast<size_t>(dst_stride_y) * height;
    const size_t uv_bytes = static_cast<size_t>(dst_stride_uv) * uv_h;

    out->data.resize(y_bytes + uv_bytes);
    out->width = width;
    out->height = height;
    out->stride_y = dst_stride_y;
    out->stride_uv = dst_stride_uv;
    out->pixel_flag = VT_FLAG_NONE;

    uint8_t* dst_y = out->data.data();
    uint8_t* dst_uv = out->data.data() + y_bytes;
    const int r_idx = is_already_bgra ? 2 : 0;
    const int b_idx = is_already_bgra ? 0 : 2;

    for (uint32_t y = 0; y < height; ++y) {
        const uint8_t* s = src_rgba + static_cast<ptrdiff_t>(y) * row_inc;
        uint8_t* dy = dst_y + static_cast<size_t>(y) * dst_stride_y;
        for (uint32_t x = 0; x < width; ++x) {
            const int r = s[x * 4u + r_idx];
            const int g = s[x * 4u + 1];
            const int b = s[x * 4u + b_idx];
            dy[x] = static_cast<uint8_t>(((47 * r + 157 * g + 16 * b + 128) >> 8) + 16);
        }
        if ((y & 1u) == 0) {
            uint8_t* duv = dst_uv + static_cast<size_t>(y >> 1u) * dst_stride_uv;
            for (uint32_t x = 0; x < uv_w; ++x) {
                const uint32_t sx = x * 2u;
                const int r = s[sx * 4u + r_idx];
                const int g = s[sx * 4u + 1];
                const int b = s[sx * 4u + b_idx];
                duv[x * 2u]     = static_cast<uint8_t>(((-26 * r - 87 * g + 112 * b + 128) >> 8) + 128);
                duv[x * 2u + 1] = static_cast<uint8_t>(((112 * r - 102 * g - 10 * b + 128) >> 8) + 128);
            }
        }
    }
    return true;
}

}  // namespace mas::codec2

#endif  // MAS_RAW_FRAME_PACKER_H
