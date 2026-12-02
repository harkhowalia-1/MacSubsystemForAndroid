/*
 * Mac Android Subsystem - VideoToolbox Hardware Decoder Wire Protocol
 *
 * Shared binary framing protocol between the Android guest (C++ Codec2 HAL /
 * CLI tools) and the macOS host (Swift VideoToolboxBridge) over virtio-serial.
 *
 * All multi-byte integers are little-endian on the wire (both Apple Silicon
 * macOS hosts and arm64 Android guests are little-endian).
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#ifndef MAS_VT_PROTOCOL_H
#define MAS_VT_PROTOCOL_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Framing magic and protocol version */
#define VT_PACKET_MAGIC      ((uint32_t)0x4D415356u) /* "MASV" */
#define VT_PROTOCOL_VERSION  ((uint16_t)0x0001u)

/* Security and resource bounds (validated by host before allocation) */
#define VT_MAX_PAYLOAD_LEN   ((uint32_t)0x01000000u) /* 16 MiB (16 * 1024 * 1024) */
#define VT_MAX_VIDEO_WIDTH   ((uint32_t)7680u)       /* 8K UHD */
#define VT_MAX_VIDEO_HEIGHT  ((uint32_t)4320u)

/* Virtio-serial port identity */
#define VT_VIRTIO_PORT_NAME  "com.mas.videotoolbox"
#define VT_VIRTIO_PORT_PATH  "/dev/virtio-ports/com.mas.videotoolbox"

/* Message types (uint16_t on wire) */
typedef enum VTMsgType {
    VT_MSG_OPEN_STREAM   = 0x01, /* Guest -> Host: VTOpenStreamPayload */
    VT_MSG_OPEN_ACK      = 0x02, /* Host -> Guest: VTOpenAckPayload */
    VT_MSG_CSD_DATA      = 0x03, /* Guest -> Host: raw SPS/PPS/VPS bytes */
    VT_MSG_INPUT_FRAME   = 0x04, /* Guest -> Host: compressed frame bitstream */
    VT_MSG_OUTPUT_FRAME  = 0x05, /* Host -> Guest: VTOutputFrameHeader + NV12 */
    VT_MSG_FLUSH         = 0x06, /* Guest -> Host: empty payload */
    VT_MSG_CLOSE_STREAM  = 0x07, /* Guest -> Host: empty payload */
    VT_MSG_FLUSH_ACK     = 0x08, /* Host -> Guest: VTOpenAckPayload */
    VT_MSG_QUERY_CAPS       = 0x09, /* Guest -> Host: empty payload (Stage 4) */
    VT_MSG_CAPS_ACK         = 0x0A, /* Host -> Guest: VTCapsAckPayload (Stage 4) */
    VT_MSG_OUTPUT_FRAME_SHM   = 0x0B, /* Host -> Guest: 32-byte VTOutputFrameShmDescriptor (Stage 5) */
    VT_MSG_RELEASE_SLOT       = 0x0C, /* Guest -> Host: 8-byte VTReleaseSlotPayload (Stage 5) */
    VT_MSG_ERROR              = 0x0F, /* Host -> Guest: VTOpenAckPayload */
    VT_MSG_OPEN_ENCODER       = 0x10, /* Guest -> Host: 28-byte VTOpenEncoderPayload */
    VT_MSG_INPUT_FRAME_SHM    = 0x11, /* Guest -> Host: 32-byte VTOutputFrameShmDescriptor (raw input in encode SHM) */
    VT_MSG_ENCODE_CONFIG      = 0x12, /* Guest -> Host: 16-byte VTEncodeConfigPayload (dynamic bitrate/fps) */
    VT_MSG_OUTPUT_BITSTREAM   = 0x13, /* Host -> Guest: Annex-B H.264/HEVC NALU payload */
    VT_MSG_RELEASE_INPUT_SLOT = 0x14  /* Host -> Guest: 8-byte VTReleaseSlotPayload (encode SHM slot free) */
} VTMsgType;

/* Packet flags bitmask (uint32_t on wire) */
typedef enum VTPacketFlags {
    VT_FLAG_NONE       = 0u,
    VT_FLAG_KEYFRAME   = (1u << 0),
    VT_FLAG_CSD        = (1u << 1),
    VT_FLAG_EOS        = (1u << 2),
    VT_FLAG_SHM_READY  = (1u << 3), /* Guest OPEN_STREAM/OPEN_ENCODER: guest mapped shared-memory ring */
    VT_FLAG_DROPPED    = (1u << 4), /* Guest OPEN_STREAM: accepts drop notices; Host OUTPUT_FRAME: frame dropped (0-byte payload) */
    VT_FLAG_PIXEL_BGRA = (1u << 5), /* Encoder input: 32-bit BGRA (stride in stride_y) instead of NV12 */
    VT_FLAG_PIXEL_RGBA = (1u << 6), /* Encoder input: 32-bit RGBA (stride in stride_y) instead of NV12 */
    VT_FLAG_ECHO_TEST  = (1u << 15)
} VTPacketFlags;

/* Codec FourCC identifiers (matching Apple CMVideoCodecType numeric values) */
typedef enum VTCodecFourCC {
    VT_CODEC_AVC1 = 0x61766331u, /* 'avc1' - H.264 / AVC */
    VT_CODEC_HVC1 = 0x68766331u, /* 'hvc1' - H.265 / HEVC */
    VT_CODEC_VP09 = 0x76703039u, /* 'vp09' - VP9 */
    VT_CODEC_AV01 = 0x61763031u, /* 'av01' - AV1 */
    VT_CODEC_ECHO = 0x6563686Fu  /* 'echo' - Stage 1 transport echo test */
} VTCodecFourCC;

/* Status codes returned in VTOpenAckPayload / VT_MSG_ERROR */
typedef enum VTStatus {
    VT_STATUS_OK                   =  0,
    VT_STATUS_ERR_UNSUPPORTED      = -1,
    VT_STATUS_ERR_INVALID_PARAM    = -2,
    VT_STATUS_ERR_NO_MEMORY        = -3,
    VT_STATUS_ERR_DECODE           = -4,
    VT_STATUS_ERR_INTERNAL         = -5,
    VT_STATUS_ERR_PROTOCOL         = -6,
    VT_STATUS_ERR_STREAM_NOT_FOUND = -7
} VTStatus;

/* Host hardware decode capability flags (returned in VTCapsAckPayload) */
typedef enum VTCapabilityFlags {
    VT_CAP_NONE     = 0u,
    VT_CAP_AVC1     = (1u << 0), /* H.264 / AVC hardware decode */
    VT_CAP_HVC1     = (1u << 1), /* H.265 / HEVC hardware decode */
    VT_CAP_VP09     = (1u << 2), /* VP9 hardware decode */
    VT_CAP_AV01     = (1u << 3), /* AV1 hardware decode (M3/M4+) */
    VT_CAP_SHM_RING = (1u << 4), /* Zero-copy ivshmem/NVDIMM output ring active (Stage 5) */
    VT_CAP_ENC_AVC1 = (1u << 8), /* H.264 / AVC hardware encode (VTCompressionSession) */
    VT_CAP_ENC_HVC1 = (1u << 9)  /* H.265 / HEVC hardware encode (VTCompressionSession) */
} VTCapabilityFlags;

/*
 * Wire packet header (28 bytes packed).
 * Note: All fields are naturally aligned within the 28-byte structure.
 */
typedef struct __attribute__((packed)) VTPacketHeader {
    uint32_t magic;       /* VT_PACKET_MAGIC (0x4D415356) */
    uint16_t version;     /* VT_PROTOCOL_VERSION (0x0001) */
    uint16_t msg_type;    /* VTMsgType */
    uint32_t stream_id;   /* Unique decoder session ID allocated by guest */
    uint32_t flags;       /* VTPacketFlags bitmask */
    int64_t  pts_us;      /* Presentation timestamp in microseconds */
    uint32_t payload_len; /* Byte length immediately following header */
} VTPacketHeader;

/* Payload for VT_MSG_OPEN_STREAM (12 bytes packed) */
typedef struct __attribute__((packed)) VTOpenStreamPayload {
    uint32_t codec_fourcc; /* VTCodecFourCC */
    uint32_t width;        /* Initial coded width in pixels */
    uint32_t height;       /* Initial coded height in pixels */
} VTOpenStreamPayload;

/* Payload for VT_MSG_OPEN_ACK, VT_MSG_FLUSH_ACK, VT_MSG_ERROR (4 bytes packed) */
typedef struct __attribute__((packed)) VTOpenAckPayload {
    int32_t status; /* VTStatus: 0 = OK, <0 = error */
} VTOpenAckPayload;

/* Header prefix for VT_MSG_OUTPUT_FRAME payload (16 bytes packed), followed by NV12 bytes */
typedef struct __attribute__((packed)) VTOutputFrameHeader {
    uint32_t width;
    uint32_t height;
    uint32_t stride_y;
    uint32_t stride_uv;
} VTOutputFrameHeader;

/* Payload for VT_MSG_CAPS_ACK (16 bytes packed) */
typedef struct __attribute__((packed)) VTCapsAckPayload {
    uint32_t codec_mask; /* VTCapabilityFlags bitmask */
    uint32_t max_width;  /* Maximum supported coded width */
    uint32_t max_height; /* Maximum supported coded height */
    uint32_t max_fps;    /* Active MAS performance-mode target FPS (30/60/120) */
} VTCapsAckPayload;

/*
 * Stage 5 zero-copy shared-memory ring buffer descriptor (32 bytes packed).
 * Sent in VT_MSG_OUTPUT_FRAME_SHM instead of inline NV12 bytes when ivshmem is active.
 */
typedef struct __attribute__((packed)) VTOutputFrameShmDescriptor {
    uint32_t slot_index;  /* Ring buffer slot index [0 .. slot_count-1] */
    uint32_t generation;  /* Monotonic slot reuse generation counter */
    uint32_t byte_offset; /* Byte offset of NV12 data from start of shared memory region */
    uint32_t byte_length; /* Exact byte length of NV12 payload (y_bytes + uv_bytes) */
    uint32_t width;       /* Coded frame width in pixels */
    uint32_t height;      /* Coded frame height in pixels */
    uint32_t stride_y;    /* Y plane row stride in bytes */
    uint32_t stride_uv;   /* Interleaved UV plane row stride in bytes */
} VTOutputFrameShmDescriptor;

/* Payload for VT_MSG_RELEASE_SLOT and VT_MSG_RELEASE_INPUT_SLOT (8 bytes packed) */
typedef struct __attribute__((packed)) VTReleaseSlotPayload {
    uint32_t slot_index;
    uint32_t generation;
} VTReleaseSlotPayload;

/* Payload for VT_MSG_OPEN_ENCODER (28 bytes packed) */
typedef struct __attribute__((packed)) VTOpenEncoderPayload {
    uint32_t codec_fourcc;            /* VT_CODEC_AVC1 or VT_CODEC_HVC1 */
    uint32_t width;                   /* Coded width in pixels */
    uint32_t height;                  /* Coded height in pixels */
    uint32_t bitrate_bps;             /* Target average bitrate in bits/sec (0 = host default) */
    uint32_t fps_num;                 /* Expected framerate in fps (0 = 60) */
    uint32_t keyframe_interval_frames;/* Max GOP length in frames (0 = 2s * fps) */
    uint32_t profile_flags;           /* Bit 0: CBR hint; bits 1..3: H.264 profile (0=auto/high, 1=baseline, 2=main) */
} VTOpenEncoderPayload;

/* Update mask bits for VTEncodeConfigPayload::update_mask */
typedef enum VTEncodeConfigMask {
    VT_ENC_CFG_BITRATE      = (1u << 0),
    VT_ENC_CFG_FPS          = (1u << 1),
    VT_ENC_CFG_KEYFRAME_INT = (1u << 2)
} VTEncodeConfigMask;

/* Payload for VT_MSG_ENCODE_CONFIG (16 bytes packed) */
typedef struct __attribute__((packed)) VTEncodeConfigPayload {
    uint32_t update_mask;             /* VTEncodeConfigMask bitmask */
    uint32_t bitrate_bps;
    uint32_t fps_num;
    uint32_t keyframe_interval_frames;
} VTEncodeConfigPayload;

/* Shared-memory region header at offset 0 of ivshmem BAR2 / mmap backing file (64 bytes) */
#define VT_SHM_MAGIC               ((uint32_t)0x4D415353u) /* "MASS" */
#define VT_SHM_VERSION             ((uint32_t)0x0001u)
#define VT_SHM_HEADER_SIZE         ((uint32_t)4096u)
#define VT_SHM_DAX_HEADER_OFFSET   ((uint32_t)0x00200000u) /* 2 MiB mirror header for /dev/dax* (align=2M) */
#define VT_SHM_DAX_DATA_OFFSET     ((uint32_t)0x00400000u) /* 4 MiB hugepage-aligned slot 0 offset */
#define VT_SHM_DEFAULT_SLOTS       ((uint32_t)16u)
#define VT_SHM_DEFAULT_ENC_SLOTS   ((uint32_t)4u)          /* Top 4 slots reserved for guest->host encode input */
#define VT_SHM_DEFAULT_SLOT_SIZE   ((uint32_t)15728640u)   /* 15 MiB (fits 4K NV12 with stride alignment) */
#define VT_SHM_REGION_SIZE         ((uint32_t)0x10000000u) /* 256 MiB power-of-2 PCI BAR2 */

typedef struct __attribute__((packed)) VTShmRegionHeader {
    uint32_t magic;             /* VT_SHM_MAGIC */
    uint32_t version;           /* VT_SHM_VERSION */
    uint32_t region_size;       /* Total backing region size in bytes */
    uint32_t data_offset;       /* Byte offset to slot 0 (VT_SHM_HEADER_SIZE) */
    uint32_t slot_count;        /* Total number of frame slots (decode + encode) */
    uint32_t slot_size;         /* Byte stride per slot */
    uint32_t encode_slot_start; /* First slot index reserved for guest->host encode input */
    uint32_t encode_slot_count; /* Number of slots reserved for guest->host encode input */
    uint32_t reserved[8];
} VTShmRegionHeader;

#define VT_PACKET_HEADER_SIZE        ((size_t)28u)
#define VT_OPEN_STREAM_PAYLOAD_SIZE  ((size_t)12u)
#define VT_OPEN_ENCODER_PAYLOAD_SIZE ((size_t)28u)
#define VT_ENCODE_CONFIG_PAYLOAD_SIZE ((size_t)16u)
#define VT_OPEN_ACK_PAYLOAD_SIZE     ((size_t)4u)
#define VT_OUTPUT_FRAME_HEADER_SIZE  ((size_t)16u)
#define VT_CAPS_ACK_PAYLOAD_SIZE     ((size_t)16u)
#define VT_SHM_DESCRIPTOR_SIZE       ((size_t)32u)
#define VT_RELEASE_SLOT_SIZE         ((size_t)8u)
#define VT_SHM_REGION_HEADER_SIZE    ((size_t)64u)

#if defined(__cplusplus)
static_assert(sizeof(VTPacketHeader) == VT_PACKET_HEADER_SIZE,
              "VTPacketHeader wire size must be 28 bytes");
static_assert(sizeof(VTOpenStreamPayload) == VT_OPEN_STREAM_PAYLOAD_SIZE,
              "VTOpenStreamPayload wire size must be 12 bytes");
static_assert(sizeof(VTOpenEncoderPayload) == VT_OPEN_ENCODER_PAYLOAD_SIZE,
              "VTOpenEncoderPayload wire size must be 28 bytes");
static_assert(sizeof(VTEncodeConfigPayload) == VT_ENCODE_CONFIG_PAYLOAD_SIZE,
              "VTEncodeConfigPayload wire size must be 16 bytes");
static_assert(sizeof(VTOpenAckPayload) == VT_OPEN_ACK_PAYLOAD_SIZE,
              "VTOpenAckPayload wire size must be 4 bytes");
static_assert(sizeof(VTOutputFrameHeader) == VT_OUTPUT_FRAME_HEADER_SIZE,
              "VTOutputFrameHeader wire size must be 16 bytes");
static_assert(sizeof(VTCapsAckPayload) == VT_CAPS_ACK_PAYLOAD_SIZE,
              "VTCapsAckPayload wire size must be 16 bytes");
static_assert(sizeof(VTOutputFrameShmDescriptor) == VT_SHM_DESCRIPTOR_SIZE,
              "VTOutputFrameShmDescriptor wire size must be 32 bytes");
static_assert(sizeof(VTReleaseSlotPayload) == VT_RELEASE_SLOT_SIZE,
              "VTReleaseSlotPayload wire size must be 8 bytes");
static_assert(sizeof(VTShmRegionHeader) == VT_SHM_REGION_HEADER_SIZE,
              "VTShmRegionHeader wire size must be 64 bytes");
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(VTPacketHeader) == VT_PACKET_HEADER_SIZE,
               "VTPacketHeader wire size must be 28 bytes");
_Static_assert(sizeof(VTOpenStreamPayload) == VT_OPEN_STREAM_PAYLOAD_SIZE,
               "VTOpenStreamPayload wire size must be 12 bytes");
_Static_assert(sizeof(VTOpenEncoderPayload) == VT_OPEN_ENCODER_PAYLOAD_SIZE,
               "VTOpenEncoderPayload wire size must be 28 bytes");
_Static_assert(sizeof(VTEncodeConfigPayload) == VT_ENCODE_CONFIG_PAYLOAD_SIZE,
               "VTEncodeConfigPayload wire size must be 16 bytes");
_Static_assert(sizeof(VTOpenAckPayload) == VT_OPEN_ACK_PAYLOAD_SIZE,
               "VTOpenAckPayload wire size must be 4 bytes");
_Static_assert(sizeof(VTOutputFrameHeader) == VT_OUTPUT_FRAME_HEADER_SIZE,
               "VTOutputFrameHeader wire size must be 16 bytes");
_Static_assert(sizeof(VTCapsAckPayload) == VT_CAPS_ACK_PAYLOAD_SIZE,
               "VTCapsAckPayload wire size must be 16 bytes");
_Static_assert(sizeof(VTOutputFrameShmDescriptor) == VT_SHM_DESCRIPTOR_SIZE,
               "VTOutputFrameShmDescriptor wire size must be 32 bytes");
_Static_assert(sizeof(VTReleaseSlotPayload) == VT_RELEASE_SLOT_SIZE,
               "VTReleaseSlotPayload wire size must be 8 bytes");
_Static_assert(sizeof(VTShmRegionHeader) == VT_SHM_REGION_HEADER_SIZE,
               "VTShmRegionHeader wire size must be 64 bytes");
#endif

#ifdef __cplusplus
}
#endif

#endif /* MAS_VT_PROTOCOL_H */
