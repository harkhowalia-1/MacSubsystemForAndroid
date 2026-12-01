/*
 * Mac Android Subsystem - Shared Display & Window Control Wire Protocol
 *
 * Shared between:
 *   - macOS host router (`MASDisplayBridge.swift`) & window host (`AndroidAppHost`)
 *   - Android vendor transport HAL (`vendor.mas.display@1.0-service`)
 *   - Android window daemon (`mas-windowd`)
 *
 * Transports raw RGBA_8888 frames from Android virtual displays directly over
 * a dedicated 256 MiB NVDIMM shared-memory ring (`display_shm.bin` <-> /dev/block/pmem*)
 * and multiplexes window lifecycle, touch/mouse/scroll/keyboard, clipboard,
 * orientation, and UHID gamepad messages over virtio-serial (`com.mas.display`).
 *
 * All multi-byte fields are little-endian on the wire.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_DISPLAY_PROTOCOL_H
#define MAS_DISPLAY_PROTOCOL_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MAS_DISP_VIRTIO_PORT_NAME    "com.mas.display"
#define MAS_DISP_PACKET_MAGIC        0x4D415344u /* 'MASD' */
#define MAS_DISP_PROTOCOL_VERSION    0x0001u
#define MAS_DISP_MAX_PAYLOAD_LEN     (40u * 1024u * 1024u) /* 40 MiB max inline fallback */
#define MAS_DISP_MAX_WIDTH           4096u
#define MAS_DISP_MAX_HEIGHT          2160u

/*
 * NVDIMM Shared-Memory Layout (`display_shm.bin` -> /dev/dax* or /dev/block/pmem*):
 *   Offset 0 .. 63             : Primary MASDisplayShmHeader (pmem* & host reader)
 *   Offset 4 KiB .. 8 KiB - 1  : Reserved for Linux nd_dax nd_pfn_sb metadata
 *   Offset 2 MiB .. 2 MiB + 63 : Mirror MASDisplayShmHeader (/dev/dax* offset 0)
 *   Offset 4 MiB + i * 36 MiB  : Slot i raw pixel buffer (i = 0 .. 6)
 *   Total                      : 4 + 7 * 36 = 256 MiB (268,435,456 bytes)
 *
 * Each 36 MiB slot fits a full 4K (4096x2160x4 = 35,389,440 B) RGBA_8888 frame
 * with 2 MiB hugepage alignment for Linux Device DAX (`MAP_SHARED` zero-copy mmap)
 * and Apple Silicon Metal zero-copy `makeBuffer(bytesNoCopy:)`.
 */
#define MAS_DISP_SHM_MAGIC             0x4D415344u /* 'MASD' */
#define MAS_DISP_SHM_VERSION           1u
#define MAS_DISP_SHM_DAX_HEADER_OFFSET (2u * 1024u * 1024u)   /*   2 MiB */
#define MAS_DISP_SHM_REGION_SIZE       (256u * 1024u * 1024u) /* 256 MiB */
#define MAS_DISP_SHM_SLOT_OFFSET     (4u * 1024u * 1024u)   /*   4 MiB */
#define MAS_DISP_SHM_SLOT_SIZE       (36u * 1024u * 1024u)  /*  36 MiB */
#define MAS_DISP_SHM_SLOT_COUNT      7u

/* Pixel formats for MASDisplayFrameShmPayload / MASDisplayFrameInlineHeader */
typedef enum MASDisplayPixelFormat {
    MAS_DISP_FMT_RGBA8888 = 1u,
    MAS_DISP_FMT_BGRA8888 = 2u,
    MAS_DISP_FMT_RGBX8888 = 3u
} MASDisplayPixelFormat;

/* Capability flags reported in MASDisplayPongPayload */
typedef enum MASDisplayCaps {
    MAS_DISP_CAP_NONE        = 0u,
    MAS_DISP_CAP_SHM         = (1u << 0),
    MAS_DISP_CAP_UHID        = (1u << 1),
    MAS_DISP_CAP_CLIPBOARD   = (1u << 2),
    MAS_DISP_CAP_ORIENTATION = (1u << 3)
} MASDisplayCaps;

/* Window open flags */
typedef enum MASDisplayOpenFlags {
    MAS_DISP_OPEN_NONE              = 0u,
    MAS_DISP_OPEN_SHOW_SOFT_KBD     = (1u << 0),
    MAS_DISP_OPEN_SYSTEM_DECOR      = (1u << 1)
} MASDisplayOpenFlags;

/* Orientation values in MASDisplayOrientationPayload */
typedef enum MASDisplayOrientation {
    MAS_DISP_ORIENT_UNSPECIFIED = 0u,
    MAS_DISP_ORIENT_PORTRAIT    = 1u,
    MAS_DISP_ORIENT_LANDSCAPE   = 2u
} MASDisplayOrientation;

/* Wire message types (uint16_t on wire) */
typedef enum MASDisplayMsgType {
    /* Host -> Guest */
    MAS_DISP_MSG_PING               = 0x0001u,
    MAS_DISP_MSG_OPEN_WINDOW        = 0x0002u,
    MAS_DISP_MSG_CLOSE_WINDOW       = 0x0003u,
    MAS_DISP_MSG_RESIZE_WINDOW      = 0x0004u,
    MAS_DISP_MSG_RELEASE_FRAME_SLOT = 0x0005u,
    MAS_DISP_MSG_INJECT_TOUCH       = 0x0006u,
    MAS_DISP_MSG_INJECT_SCROLL      = 0x0007u,
    MAS_DISP_MSG_INJECT_KEY         = 0x0008u,
    MAS_DISP_MSG_INJECT_TEXT        = 0x0009u,
    MAS_DISP_MSG_SET_CLIPBOARD      = 0x000Au,
    MAS_DISP_MSG_REQUEST_COPY       = 0x000Bu,
    MAS_DISP_MSG_UHID_CREATE        = 0x000Cu,
    MAS_DISP_MSG_UHID_INPUT         = 0x000Du,
    MAS_DISP_MSG_UHID_DESTROY       = 0x000Eu,
    MAS_DISP_MSG_START_APP          = 0x000Fu,
    MAS_DISP_MSG_BACK_OR_SCREEN_ON  = 0x0010u,

    /* Guest -> Host */
    MAS_DISP_MSG_PONG               = 0x0081u,
    MAS_DISP_MSG_WINDOW_OPENED      = 0x0082u,
    MAS_DISP_MSG_WINDOW_CLOSED      = 0x0083u,
    MAS_DISP_MSG_FRAME_READY_SHM    = 0x0084u,
    MAS_DISP_MSG_FRAME_INLINE       = 0x0085u,
    MAS_DISP_MSG_CLIPBOARD_CHANGED  = 0x0086u,
    MAS_DISP_MSG_ORIENTATION_CHANGED = 0x0087u
} MASDisplayMsgType;

/* 64-byte SHM header at offset 0 of display_shm.bin */
typedef struct __attribute__((packed)) MASDisplayShmHeader {
    uint32_t magic;       /* MAS_DISP_SHM_MAGIC ('MASD') */
    uint32_t version;     /* MAS_DISP_SHM_VERSION (1) */
    uint32_t region_size; /* 256 MiB */
    uint32_t slot_offset; /* 4 MiB */
    uint32_t slot_size;   /* 36 MiB */
    uint32_t slot_count;  /* 7 */
    uint32_t flags;       /* bit 0: active */
    uint32_t reserved[9]; /* zero-filled */
} MASDisplayShmHeader;

/* 24-byte packet header for every wire message */
typedef struct __attribute__((packed)) MASDisplayPacketHeader {
    uint32_t magic;       /* MAS_DISP_PACKET_MAGIC ('MASD') */
    uint16_t version;     /* MAS_DISP_PROTOCOL_VERSION (1) */
    uint16_t msg_type;    /* MASDisplayMsgType */
    uint32_t window_id;   /* 0 = global, 1..N = window session */
    uint32_t flags;       /* message-specific flags */
    uint32_t payload_len; /* bytes immediately following header */
    uint32_t seq;         /* monotonic sequence number */
} MASDisplayPacketHeader;

/* MAS_DISP_MSG_PONG payload (16 bytes) */
typedef struct __attribute__((packed)) MASDisplayPongPayload {
    uint32_t capabilities;
    uint32_t shm_slot_count;
    uint32_t max_width;
    uint32_t max_height;
} MASDisplayPongPayload;

/* MAS_DISP_MSG_OPEN_WINDOW fixed prefix (20 bytes) + UTF-8 package name */
typedef struct __attribute__((packed)) MASDisplayOpenWindowPayload {
    uint32_t width;
    uint32_t height;
    uint32_t dpi;
    uint32_t max_fps;
    uint32_t open_flags;  /* MASDisplayOpenFlags */
} MASDisplayOpenWindowPayload;

/* MAS_DISP_MSG_WINDOW_OPENED payload (16 bytes) */
typedef struct __attribute__((packed)) MASDisplayWindowOpenedPayload {
    uint32_t display_id;
    uint32_t width;
    uint32_t height;
    int32_t  status;      /* 0 = OK, negative = error */
} MASDisplayWindowOpenedPayload;

/* MAS_DISP_MSG_WINDOW_CLOSED payload (4 bytes) */
typedef struct __attribute__((packed)) MASDisplayWindowClosedPayload {
    int32_t reason;
} MASDisplayWindowClosedPayload;

/* MAS_DISP_MSG_RESIZE_WINDOW payload (12 bytes) */
typedef struct __attribute__((packed)) MASDisplayResizePayload {
    uint32_t width;
    uint32_t height;
    uint32_t dpi;
} MASDisplayResizePayload;

/* MAS_DISP_MSG_FRAME_READY_SHM payload (48 bytes) */
typedef struct __attribute__((packed)) MASDisplayFrameShmPayload {
    uint32_t slot_index;
    uint32_t generation;
    uint32_t width;
    uint32_t height;
    uint32_t stride_bytes;
    uint32_t pixel_format; /* MASDisplayPixelFormat */
    int64_t  pts_us;
    uint32_t dirty_x;
    uint32_t dirty_y;
    uint32_t dirty_w;
    uint32_t dirty_h;
} MASDisplayFrameShmPayload;

/* MAS_DISP_MSG_FRAME_INLINE fixed header (24 bytes) + raw RGBA bytes */
typedef struct __attribute__((packed)) MASDisplayFrameInlineHeader {
    uint32_t width;
    uint32_t height;
    uint32_t stride_bytes;
    uint32_t pixel_format;
    int64_t  pts_us;
} MASDisplayFrameInlineHeader;

/* MAS_DISP_MSG_RELEASE_FRAME_SLOT payload (8 bytes) */
typedef struct __attribute__((packed)) MASDisplayReleaseSlotPayload {
    uint32_t slot_index;
    uint32_t generation;
} MASDisplayReleaseSlotPayload;

/* MAS_DISP_MSG_INJECT_TOUCH payload (36 bytes) */
typedef struct __attribute__((packed)) MASDisplayTouchPayload {
    uint8_t  action;       /* 0=down, 1=up, 2=move, 7=hoverMove */
    uint8_t  reserved0;
    uint16_t pressure_u16; /* 0..65535 */
    uint32_t reserved1;
    uint64_t pointer_id;   /* 0xFFFFFFFFFFFFFFFF = mouse */
    int32_t  x;
    int32_t  y;
    uint16_t width;
    uint16_t height;
    uint32_t action_button;
    uint32_t buttons;
} MASDisplayTouchPayload;

/* MAS_DISP_MSG_INJECT_SCROLL payload (20 bytes) */
typedef struct __attribute__((packed)) MASDisplayScrollPayload {
    int32_t  x;
    int32_t  y;
    uint16_t width;
    uint16_t height;
    int16_t  h_scroll_i16; /* fixed-point -32768..32767 -> -16..16 */
    int16_t  v_scroll_i16;
    uint32_t buttons;
} MASDisplayScrollPayload;

/* MAS_DISP_MSG_INJECT_KEY payload (16 bytes) */
typedef struct __attribute__((packed)) MASDisplayKeyPayload {
    uint8_t  action;      /* 0=down, 1=up */
    uint8_t  reserved[3];
    int32_t  keycode;
    int32_t  repeat_count;
    int32_t  meta_state;
} MASDisplayKeyPayload;

/* MAS_DISP_MSG_BACK_OR_SCREEN_ON payload (4 bytes) */
typedef struct __attribute__((packed)) MASDisplayBackPayload {
    uint8_t  action;      /* 0=down, 1=up */
    uint8_t  reserved[3];
} MASDisplayBackPayload;

/* MAS_DISP_MSG_SET_CLIPBOARD fixed prefix (12 bytes) + UTF-8 text */
typedef struct __attribute__((packed)) MASDisplaySetClipboardHeader {
    uint64_t sequence;
    uint8_t  paste;
    uint8_t  reserved[3];
} MASDisplaySetClipboardHeader;

/* MAS_DISP_MSG_REQUEST_COPY payload (4 bytes) */
typedef struct __attribute__((packed)) MASDisplayRequestCopyPayload {
    uint8_t  cut;         /* 0=copy, 1=cut */
    uint8_t  reserved[3];
} MASDisplayRequestCopyPayload;

/* MAS_DISP_MSG_UHID_CREATE fixed prefix (12 bytes) + name bytes + report_desc bytes */
typedef struct __attribute__((packed)) MASDisplayUhidCreateHeader {
    uint16_t uhid_id;
    uint16_t vendor_id;
    uint16_t product_id;
    uint16_t name_len;
    uint16_t desc_len;
    uint16_t reserved;
} MASDisplayUhidCreateHeader;

/* MAS_DISP_MSG_UHID_INPUT fixed prefix (4 bytes) + report bytes */
typedef struct __attribute__((packed)) MASDisplayUhidInputHeader {
    uint16_t uhid_id;
    uint16_t report_len;
} MASDisplayUhidInputHeader;

/* MAS_DISP_MSG_UHID_DESTROY payload (4 bytes) */
typedef struct __attribute__((packed)) MASDisplayUhidDestroyPayload {
    uint16_t uhid_id;
    uint16_t reserved;
} MASDisplayUhidDestroyPayload;

/* MAS_DISP_MSG_ORIENTATION_CHANGED payload (4 bytes) */
typedef struct __attribute__((packed)) MASDisplayOrientationPayload {
    uint32_t orientation; /* MASDisplayOrientation */
} MASDisplayOrientationPayload;

#if defined(__cplusplus)
static_assert(sizeof(MASDisplayShmHeader) == 64, "MASDisplayShmHeader must be 64 bytes");
static_assert(sizeof(MASDisplayPacketHeader) == 24, "MASDisplayPacketHeader must be 24 bytes");
static_assert(sizeof(MASDisplayPongPayload) == 16, "MASDisplayPongPayload must be 16 bytes");
static_assert(sizeof(MASDisplayOpenWindowPayload) == 20, "MASDisplayOpenWindowPayload must be 20 bytes");
static_assert(sizeof(MASDisplayWindowOpenedPayload) == 16, "MASDisplayWindowOpenedPayload must be 16 bytes");
static_assert(sizeof(MASDisplayWindowClosedPayload) == 4, "MASDisplayWindowClosedPayload must be 4 bytes");
static_assert(sizeof(MASDisplayResizePayload) == 12, "MASDisplayResizePayload must be 12 bytes");
static_assert(sizeof(MASDisplayFrameShmPayload) == 48, "MASDisplayFrameShmPayload must be 48 bytes");
static_assert(sizeof(MASDisplayFrameInlineHeader) == 24, "MASDisplayFrameInlineHeader must be 24 bytes");
static_assert(sizeof(MASDisplayReleaseSlotPayload) == 8, "MASDisplayReleaseSlotPayload must be 8 bytes");
static_assert(sizeof(MASDisplayTouchPayload) == 36, "MASDisplayTouchPayload must be 36 bytes");
static_assert(sizeof(MASDisplayScrollPayload) == 20, "MASDisplayScrollPayload must be 20 bytes");
static_assert(sizeof(MASDisplayKeyPayload) == 16, "MASDisplayKeyPayload must be 16 bytes");
static_assert(sizeof(MASDisplayBackPayload) == 4, "MASDisplayBackPayload must be 4 bytes");
static_assert(sizeof(MASDisplaySetClipboardHeader) == 12, "MASDisplaySetClipboardHeader must be 12 bytes");
static_assert(sizeof(MASDisplayRequestCopyPayload) == 4, "MASDisplayRequestCopyPayload must be 4 bytes");
static_assert(sizeof(MASDisplayUhidCreateHeader) == 12, "MASDisplayUhidCreateHeader must be 12 bytes");
static_assert(sizeof(MASDisplayUhidInputHeader) == 4, "MASDisplayUhidInputHeader must be 4 bytes");
static_assert(sizeof(MASDisplayUhidDestroyPayload) == 4, "MASDisplayUhidDestroyPayload must be 4 bytes");
static_assert(sizeof(MASDisplayOrientationPayload) == 4, "MASDisplayOrientationPayload must be 4 bytes");
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(MASDisplayShmHeader) == 64, "MASDisplayShmHeader must be 64 bytes");
_Static_assert(sizeof(MASDisplayPacketHeader) == 24, "MASDisplayPacketHeader must be 24 bytes");
_Static_assert(sizeof(MASDisplayFrameShmPayload) == 48, "MASDisplayFrameShmPayload must be 48 bytes");
#endif

#ifdef __cplusplus
}
#endif

#endif /* MAS_DISPLAY_PROTOCOL_H */
