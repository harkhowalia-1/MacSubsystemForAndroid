/*
 * Mac Android Subsystem - NV12 to Android C2GraphicView YCbCr 4:2:0 plane copy.
 *
 * Copies VideoToolbox NV12 output (bi-planar Y + interleaved UV) into Android
 * GraphicBuffer planes respecting arbitrary source and destination strides as
 * well as semi-planar (NV12 / NV21) and planar (I420 / YV12) destination layouts.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_NV12_PLANE_COPY_H
#define MAS_NV12_PLANE_COPY_H

#include <cstddef>
#include <cstdint>
#include <cstring>
#if defined(__ARM_NEON) || defined(__aarch64__)
#include <arm_neon.h>
#endif

namespace mas::codec2 {

struct YCbCr420Destination {
    uint8_t* y = nullptr;
    uint8_t* u = nullptr;
    uint8_t* v = nullptr;
    int32_t y_row_inc = 0;
    int32_t u_row_inc = 0;
    int32_t v_row_inc = 0;
    int32_t y_col_inc = 1;
    int32_t u_col_inc = 2;
    int32_t v_col_inc = 2;
};

/// Copies a VideoToolbox NV12 buffer into an Android YCbCr 4:2:0 graphic view.
/// Returns false if parameters are invalid or the source buffer is truncated.
inline bool copyNV12ToYCbCr420(const uint8_t* src_nv12,
                               size_t src_nv12_size,
                               uint32_t width,
                               uint32_t height,
                               uint32_t src_stride_y,
                               uint32_t src_stride_uv,
                               const YCbCr420Destination& dst) {
    if (!src_nv12 || !dst.y || !dst.u || !dst.v) return false;
    if (width == 0 || height == 0) return false;
    if (src_stride_y < width || src_stride_uv < width) return false;
    if (dst.y_row_inc < static_cast<int32_t>(width) || dst.y_col_inc != 1) return false;
    if (dst.u_row_inc <= 0 || dst.v_row_inc <= 0 || dst.u_col_inc <= 0 || dst.v_col_inc <= 0) {
        return false;
    }

    const uint32_t uv_height = (height + 1u) / 2u;
    const uint32_t uv_width = (width + 1u) / 2u;
    const size_t y_plane_bytes = static_cast<size_t>(src_stride_y) * height;
    const size_t uv_plane_bytes = static_cast<size_t>(src_stride_uv) * uv_height;
    if (src_nv12_size < y_plane_bytes + uv_plane_bytes) {
        return false;
    }

    const uint8_t* src_y = src_nv12;
    const uint8_t* src_uv = src_nv12 + y_plane_bytes;

    // 1. Copy Y plane row by row.
    if (src_stride_y == static_cast<uint32_t>(dst.y_row_inc) && src_stride_y == width) {
        std::memcpy(dst.y, src_y, y_plane_bytes);
    } else {
        for (uint32_t row = 0; row < height; ++row) {
            std::memcpy(dst.y + static_cast<size_t>(row) * dst.y_row_inc,
                        src_y + static_cast<size_t>(row) * src_stride_y,
                        width);
        }
    }

    // 2. Copy chroma (UV) plane.
    const bool is_nv12_dst = (dst.u_col_inc == 2 && dst.v_col_inc == 2 &&
                              dst.u_row_inc == dst.v_row_inc &&
                              dst.v == dst.u + 1);
    const size_t uv_copy_bytes = static_cast<size_t>(uv_width) * 2u;

    if (is_nv12_dst) {
        // Fast path: HAL_PIXEL_FORMAT_YCbCr_420_SP (NV12) — direct row memcpy.
        if (src_stride_uv == static_cast<uint32_t>(dst.u_row_inc) && src_stride_uv == uv_copy_bytes) {
            std::memcpy(dst.u, src_uv, uv_plane_bytes);
        } else {
            for (uint32_t row = 0; row < uv_height; ++row) {
                std::memcpy(dst.u + static_cast<size_t>(row) * dst.u_row_inc,
                            src_uv + static_cast<size_t>(row) * src_stride_uv,
                            uv_copy_bytes);
            }
        }
        return true;
    }

    // Fast path for planar I420 / YV12 (u_col_inc == 1 && v_col_inc == 1):
    // ARM64 NEON vld2q_u8 deinterleaves 32 UV bytes -> 16 U + 16 V per instruction.
    if (dst.u_col_inc == 1 && dst.v_col_inc == 1) {
        for (uint32_t row = 0; row < uv_height; ++row) {
            const uint8_t* srow = src_uv + static_cast<size_t>(row) * src_stride_uv;
            uint8_t* du = dst.u + static_cast<size_t>(row) * dst.u_row_inc;
            uint8_t* dv = dst.v + static_cast<size_t>(row) * dst.v_row_inc;
            uint32_t col = 0;
#if defined(__ARM_NEON) || defined(__aarch64__)
            for (; col + 16u <= uv_width; col += 16u) {
                uint8x16x2_t uv = vld2q_u8(srow + 2u * col);
                vst1q_u8(du + col, uv.val[0]);
                vst1q_u8(dv + col, uv.val[1]);
            }
#endif
            for (; col < uv_width; ++col) {
                du[col] = srow[2u * col];
                dv[col] = srow[2u * col + 1u];
            }
        }
        return true;
    }

    // General path: handles NV21 (VU interleaved) and arbitrary chroma strides.
    for (uint32_t row = 0; row < uv_height; ++row) {
        const uint8_t* srow = src_uv + static_cast<size_t>(row) * src_stride_uv;
        uint8_t* du = dst.u + static_cast<size_t>(row) * dst.u_row_inc;
        uint8_t* dv = dst.v + static_cast<size_t>(row) * dst.v_row_inc;
        for (uint32_t col = 0; col < uv_width; ++col) {
            du[static_cast<size_t>(col) * dst.u_col_inc] = srow[2u * col];
            dv[static_cast<size_t>(col) * dst.v_col_inc] = srow[2u * col + 1u];
        }
    }
    return true;
}

}  // namespace mas::codec2

#endif  // MAS_NV12_PLANE_COPY_H
