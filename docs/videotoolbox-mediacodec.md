# Architecture: VideoToolbox MediaCodec Bridge

## 1. High-Level Data Flow

```text
┌──────────────────────────────────────────────────────────────────────┐
│ Android Guest (LineageOS 24.0 / Android 16 - virtio_arm64only)       │
│                                                                      │
│  [Android App / ExoPlayer / MediaPlayer]                             │
│         │  (Java/NDK MediaCodec API)                                 │
│         ▼                                                            │
│  [MediaCodecService / Codec2 Framework]                              │
│         │  (AIDL android.hardware.media.c2)                          │
│         ▼                                                            │
│  [vendor.mas.media.c2@1.0-service]  (SimpleC2Component subclasses)   │
│         │  Reads /dev/vport0p1 (virtio-serial)                       │
└─────────┼────────────────────────────────────────────────────────────┘
          │  QEMU virtserialport <-> Unix Domain Socket
══════════╪═════════════════════════════════════════════════════════════
          │  ~/Library/Application Support/Mac Android Subsystem/vt.sock
┌─────────┼────────────────────────────────────────────────────────────┐
│ macOS Host (apple/Subsystem/)                                        │
│         ▼                                                            │
│  [VideoToolboxBridge.swift]  (Unix Socket Server & Stream Muxer)     │
│         │  Dispatches per-session work queues                        │
│         ▼                                                            │
│  [VTDecoderSession.swift]    (Annex-B -> CMBlockBuffer/CMSampleBuffer│
│         │                     + VTDecompressionSession)              │
│         ▼                                                            │
│  [Apple Silicon Media Engine] -> CVPixelBuffer (NV12)                │
└──────────────────────────────────────────────────────────────────────┘
```

## 2. Repository Integration Points

| Path | Responsibility |
| :--- | :--- |
| `apple/Subsystem/Model/VirtualMachine.swift` | Add QEMU `-device virtio-serial-pci` and `-chardev socket` arguments exposing `vt.sock`. |
| `apple/Subsystem/Media/` *(New)* | `VideoToolboxBridge.swift`, `VTDecoderSession.swift`, `AnnexBParser.swift`, `VTProtocol.swift`. |
| `rom/build-rom.sh` | Include `vendor/mas/codec2` in `PRODUCT_PACKAGES` and configure device SELinux policies. |
| `rom/vendor/mas/codec2/` *(New)* | C++ Codec2 HAL service (`SimpleC2Component`), `media_codecs_mas.xml`, and `init.mas.c2.rc`. |

## 3. Transport Layer Design

### Why `virtio-serial` over Unix Domain Socket?
- macOS lacks kernel `vhost-vsock`, making `AF_VSOCK` unavailable in standard QEMU builds on macOS.
- QEMU's `virtio-serial-pci` + `virtserialport` maps cleanly to a character device (`/dev/vport0p1`) in the Linux kernel (`CONFIG_VIRTIO_CONSOLE=y`, already enabled in `virtio_arm64only`) and a standard Unix domain socket (`vt.sock`) on macOS.
- Supports multiplexed concurrent streams via a lightweight framing header (`stream_id`).

### QEMU CLI Addition (`VirtualMachine.swift`)
```bash
-device virtio-serial-pci,id=virtio-serial0 \
-chardev socket,id=vt_chardev,path=/path/to/vt.sock,server=on,wait=off \
-device virtserialport,bus=virtio-serial0.0,chardev=vt_chardev,name=com.mas.videotoolbox
```
Inside Android, udev/ueventd exposes this port at `/dev/virtio-ports/com.mas.videotoolbox` (symlinked to `/dev/vport0p1`).

## 4. Wire Protocol Specification (`VTProtocol`)

All multi-byte integers are **little-endian**. Every packet begins with a 24-byte header:

```c
struct __attribute__((packed)) VTPacketHeader {
    uint32_t magic;       // 0x4D415356 ("MASV")
    uint16_t version;     // 0x0001
    uint16_t msg_type;    // Command/Event enum
    uint32_t stream_id;   // Unique decoder session ID allocated by guest
    uint32_t flags;       // Bitmask (e.g., KEYFRAME = 1, CSD = 2, EOS = 4)
    int64_t  pts_us;      // Presentation timestamp in microseconds
    uint32_t payload_len; // Byte length immediately following header
};
```

### Message Types (`msg_type`)
1. `0x01` `MSG_OPEN_STREAM` (Guest -> Host): Payload = `{ uint32_t codec_fourcc; uint32_t width; uint32_t height; }` (`'avc1'`, `'hvc1'`, `'vp09'`, `'av01'`).
2. `0x02` `MSG_OPEN_ACK` (Host -> Guest): Payload = `{ int32_t status; }` (`0` = OK, `<0` = unsupported/error; triggers guest fallback to `c2.android.*`).
3. `0x03` `MSG_CSD_DATA` (Guest -> Host): Payload = Raw codec-specific config (SPS/PPS for H.264; VPS/SPS/PPS for HEVC).
4. `0x04` `MSG_INPUT_FRAME` (Guest -> Host): Payload = Compressed frame bitstream (Annex-B for AVC/HEVC; raw OBU/frame for AV1/VP9).
5. `0x05` `MSG_OUTPUT_FRAME` (Host -> Guest): Payload = `{ uint32_t width; uint32_t height; uint32_t stride_y; uint32_t stride_uv; uint8_t nv12_bytes[]; }`.
6. `0x06` `MSG_FLUSH` (Guest -> Host): Clears pending reorder frames on seek.
7. `0x07` `MSG_CLOSE_STREAM` (Guest -> Host): Tears down `VTDecompressionSession`.

## 5. Guest Codec2 HAL Architecture (`rom/vendor/mas/codec2/`)

- **Base Class:** Inherit from `android::SimpleC2Component` (AOSP `frameworks/av/media/codec2/components/base`).
- **Component Registration:** Register `C2MasAvcDec` (`c2.mas.avc.decoder`) and `C2MasHevcDec` (`c2.mas.hevc.decoder`) via an AIDL `IComponentStore` service (`vendor.mas.media.c2@1.0-service`).
- **Codec Priority:** Declare components in `/vendor/etc/media_codecs_mas.xml` (included by `media_codecs.xml`) without `rank` overrides (default rank beats `c2.android.*` rank `0x100`).
- **Buffer Handling:**
  - Input: Map `C2ConstLinearBlock` via `C2ReadView`, package with `work->input.ordinal.timestamp`, and write to the shared socket muxer.
  - Output: Background reader thread receives `MSG_OUTPUT_FRAME`, fetches a `C2GraphicBlock` (`HAL_PIXEL_FORMAT_YCbCr_420_SP`) from `outputBlockPool`, maps via `C2GraphicView`, copies Y and interleaved UV planes respecting `stride_y` and `stride_uv`, and finishes the corresponding `C2Work` item in `pts_us` order.

## 6. Host VideoToolbox Bridge Architecture (`apple/Subsystem/Media/`)

- **Format Description Creation:**
  - Parse Annex-B start codes (`0x000001` / `0x00000001`) in `MSG_CSD_DATA` to extract parameter sets.
  - Call `CMVideoFormatDescriptionCreateFromH264ParameterSets` or `CMVideoFormatDescriptionCreateFromHEVCParameterSets`.
- **Sample Conversion:**
  - Replace Annex-B start codes in `MSG_INPUT_FRAME` with 4-byte big-endian NAL unit length headers (AVCC/HVCC format).
  - Wrap in `CMBlockBuffer` -> `CMSampleBuffer` with `CMSampleTimingInfo` set from `pts_us`.
- **Decoding & Reordering:**
  - Create `VTDecompressionSession` requesting `kCVPixelBufferPixelFormatType_420YpCbCr8BiPlanarVideoRange` and `kCVPixelBufferIOSurfacePropertiesKey: [:]`.
  - Because B-frames decode out of presentation order, buffer output `CVPixelBuffer`s in a small min-heap keyed by `pts_us` (or rely on guest `MediaCodec` reordering, since Android's `CCodec` handles PTS reordering natively when `C2Work` returns out-of-order timestamps).

## 7. Security & Sandboxing
- `vt.sock` is created with `0600` permissions inside `~/Library/Application Support/Mac Android Subsystem/`.
- Host validates `payload_len <= 16 MB` and `width <= 7680, height <= 4320` before allocating buffers to prevent malformed guest packets from exhausting host RAM.
- SELinux policy (`mas_c2.te`) grants only `vendor_mas_media_c2` read/write access to `virtio_device` (`com.mas.videotoolbox`).

