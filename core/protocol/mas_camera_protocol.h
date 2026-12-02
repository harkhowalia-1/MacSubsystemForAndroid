/*
 * Mac Android Subsystem - Host <-> Guest camera streaming wire protocol.
 *
 * Transport: QEMU virtio-serial port `com.mas.camera`
 *   - Host Unix socket: ~/Library/Application Support/Mac Android Subsystem/camera.sock
 *   - Guest device:     /dev/virtio-ports/com.mas.camera
 *
 * All multi-byte fields are little-endian.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_CAMERA_PROTOCOL_H
#define MAS_CAMERA_PROTOCOL_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MAS_CAM_MAGIC       0x4D415343u /* 'MASC' */
#define MAS_CAM_VERSION     1u
#define MAS_CAM_MAX_PAYLOAD 8388608u    /* 8 MiB */

#define MAS_CAM_DEFAULT_WIDTH   1280u
#define MAS_CAM_DEFAULT_HEIGHT  720u
#define MAS_CAM_DEFAULT_FPS     30u

typedef enum {
    MAS_CAM_MSG_PING   = 1, /* Guest -> Host: probe readiness */
    MAS_CAM_MSG_PONG   = 2, /* Host -> Guest: payload = mas_cam_info_t */
    MAS_CAM_MSG_STATUS = 3, /* Host -> Guest: payload = mas_cam_info_t (enabled/disabled/changed) */
    MAS_CAM_MSG_START  = 4, /* Guest -> Host: payload = mas_cam_start_t */
    MAS_CAM_MSG_STOP   = 5, /* Guest -> Host: empty payload */
    MAS_CAM_MSG_FRAME  = 6, /* Host -> Guest: payload = mas_cam_frame_t + NV12 bytes */
} mas_cam_msg_type_t;

typedef struct __attribute__((packed)) {
    uint32_t magic;       /* MAS_CAM_MAGIC */
    uint16_t version;     /* MAS_CAM_VERSION */
    uint16_t msg_type;    /* mas_cam_msg_type_t */
    uint32_t seq;         /* monotonic sequence number */
    uint32_t payload_len; /* bytes following this header */
} mas_cam_hdr_t;

typedef struct __attribute__((packed)) {
    uint32_t enabled;     /* 1 if user allowed camera access and a Mac camera is available */
    uint32_t width;       /* sensor / capture width (e.g. 1280) */
    uint32_t height;      /* sensor / capture height (e.g. 720) */
    uint32_t fps;         /* nominal frame rate (e.g. 30) */
} mas_cam_info_t;

typedef struct __attribute__((packed)) {
    uint32_t width;       /* requested capture width (0 = default) */
    uint32_t height;      /* requested capture height (0 = default) */
    uint32_t fps;         /* requested fps (0 = default) */
} mas_cam_start_t;

/* Followed immediately by (y_stride * height) bytes of Y plane
 * and (uv_stride * (height / 2)) bytes of interleaved UV (NV12) plane. */
typedef struct __attribute__((packed)) {
    uint32_t width;
    uint32_t height;
    uint32_t y_stride;
    uint32_t uv_stride;
    uint64_t timestamp_ns;
} mas_cam_frame_t;

#ifdef __cplusplus
}
#endif

#endif /* MAS_CAMERA_PROTOCOL_H */
