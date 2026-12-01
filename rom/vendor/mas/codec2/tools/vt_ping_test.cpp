/*
 * Mac Android Subsystem - VideoToolbox virtio-serial transport test (Stage 1)
 *
 * Exercises AT-1.1 (port discovery), AT-1.2 (1,000 round-trip MSG_OPEN_STREAM +
 * 64 KB MSG_INPUT_FRAME echo verification), and AT-1.3 (reconnect resilience).
 *
 * Works both inside the Android guest (over /dev/virtio-ports/com.mas.videotoolbox
 * or /dev/vportXpY) and directly on macOS (over --unix <vt.sock>).
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#include "vt_protocol.h"

#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <vector>

namespace {

bool write_exact(int fd, const void* buf, size_t len) {
    const uint8_t* ptr = static_cast<const uint8_t*>(buf);
    size_t written = 0;
    while (written < len) {
        ssize_t n = ::write(fd, ptr + written, len - written);
        if (n > 0) {
            written += static_cast<size_t>(n);
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            std::fprintf(stderr, "write() failed after %zu/%zu bytes: %s (errno %d)\n",
                         written, len, std::strerror(errno), errno);
            return false;
        }
    }
    return true;
}

bool read_exact(int fd, void* buf, size_t len) {
    uint8_t* ptr = static_cast<uint8_t*>(buf);
    size_t got = 0;
    while (got < len) {
        ssize_t n = ::read(fd, ptr + got, len - got);
        if (n > 0) {
            got += static_cast<size_t>(n);
        } else if (n == 0) {
            std::fprintf(stderr, "read() hit EOF after %zu/%zu bytes\n", got, len);
            return false;
        } else if (errno == EINTR) {
            continue;
        } else {
            std::fprintf(stderr, "read() failed after %zu/%zu bytes: %s (errno %d)\n",
                         got, len, std::strerror(errno), errno);
            return false;
        }
    }
    return true;
}

bool send_packet(int fd, uint16_t msg_type, uint32_t stream_id, uint32_t flags,
                 int64_t pts_us, const void* payload, uint32_t payload_len) {
    VTPacketHeader hdr{};
    hdr.magic = VT_PACKET_MAGIC;
    hdr.version = VT_PROTOCOL_VERSION;
    hdr.msg_type = msg_type;
    hdr.stream_id = stream_id;
    hdr.flags = flags;
    hdr.pts_us = pts_us;
    hdr.payload_len = payload_len;

    if (!write_exact(fd, &hdr, sizeof(hdr))) return false;
    if (payload_len > 0 && !write_exact(fd, payload, payload_len)) return false;
    return true;
}

bool recv_packet(int fd, VTPacketHeader* out_hdr, std::vector<uint8_t>* out_payload) {
    if (!read_exact(fd, out_hdr, sizeof(*out_hdr))) return false;
    if (out_hdr->magic != VT_PACKET_MAGIC) {
        std::fprintf(stderr, "corrupted magic: got 0x%08x expected 0x%08x\n",
                     out_hdr->magic, VT_PACKET_MAGIC);
        return false;
    }
    if (out_hdr->version != VT_PROTOCOL_VERSION) {
        std::fprintf(stderr, "unexpected protocol version: got %u expected %u\n",
                     out_hdr->version, VT_PROTOCOL_VERSION);
        return false;
    }
    if (out_hdr->payload_len > VT_MAX_PAYLOAD_LEN) {
        std::fprintf(stderr, "oversized response payload: %u bytes\n", out_hdr->payload_len);
        return false;
    }
    out_payload->resize(out_hdr->payload_len);
    if (out_hdr->payload_len > 0 && !read_exact(fd, out_payload->data(), out_hdr->payload_len)) {
        return false;
    }
    return true;
}

std::string discover_virtio_port() {
    struct stat st{};
    if (::stat(VT_VIRTIO_PORT_PATH, &st) == 0) {
        return VT_VIRTIO_PORT_PATH;
    }

    const char* sys_dir = "/sys/class/virtio-ports";
    DIR* dir = ::opendir(sys_dir);
    if (!dir) return {};

    std::string found;
    while (struct dirent* ent = ::readdir(dir)) {
        if (std::strncmp(ent->d_name, "vport", 5) != 0) continue;
        std::string name_path = std::string(sys_dir) + "/" + ent->d_name + "/name";
        FILE* f = std::fopen(name_path.c_str(), "r");
        if (!f) continue;
        char buf[128]{};
        if (std::fgets(buf, sizeof(buf), f)) {
            size_t len = std::strlen(buf);
            while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r')) {
                buf[--len] = '\0';
            }
            if (std::strcmp(buf, VT_VIRTIO_PORT_NAME) == 0) {
                found = std::string("/dev/") + ent->d_name;
                std::fclose(f);
                break;
            }
        }
        std::fclose(f);
    }
    ::closedir(dir);
    return found;
}

int connect_unix_socket(const std::string& path) {
    int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        std::fprintf(stderr, "socket() failed: %s\n", std::strerror(errno));
        return -1;
    }
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    if (path.size() >= sizeof(addr.sun_path)) {
        std::fprintf(stderr, "Unix socket path too long: %s\n", path.c_str());
        ::close(fd);
        return -1;
    }
    std::strncpy(addr.sun_path, path.c_str(), sizeof(addr.sun_path) - 1);
    if (::connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0) {
        std::fprintf(stderr, "connect(%s) failed: %s\n", path.c_str(), std::strerror(errno));
        ::close(fd);
        return -1;
    }
    return fd;
}

void fill_pattern(std::vector<uint8_t>& buf, uint32_t iter) {
    uint32_t seed = 0x9E3779B9u ^ (iter * 2654435761u);
    for (size_t i = 0; i < buf.size(); ++i) {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        buf[i] = static_cast<uint8_t>(seed & 0xFFu);
    }
}

void usage(const char* prog) {
    std::fprintf(stderr,
                 "Usage: %s [options]\n"
                 "  --device <path>        Virtio-serial device path (default: auto-discover %s)\n"
                 "  --unix <path>          Connect to a Unix domain socket directly (for macOS host testing)\n"
                 "  --count <N>            Number of round-trip iterations (default: 1000)\n"
                 "  --payload-size <bytes> Payload size per MSG_INPUT_FRAME (default: 65536)\n"
                 "  --stream-id <id>       Starting stream_id (default: 1)\n"
                 "  --single-stream        Open stream once and send <count> frames before closing\n"
                 "  --no-close             Exit without sending MSG_CLOSE_STREAM (tests host reconnect cleanup)\n"
                 "  --help                 Show this message\n",
                 prog, VT_VIRTIO_PORT_PATH);
}

}  // namespace

int main(int argc, char** argv) {
    std::string device_path;
    std::string unix_path;
    uint32_t count = 1000;
    uint32_t payload_size = 65536;
    uint32_t base_stream_id = 1;
    bool single_stream = false;
    bool no_close = false;

    for (int i = 1; i < argc; ++i) {
        if (std::strcmp(argv[i], "--device") == 0 && i + 1 < argc) {
            device_path = argv[++i];
        } else if (std::strcmp(argv[i], "--unix") == 0 && i + 1 < argc) {
            unix_path = argv[++i];
        } else if (std::strcmp(argv[i], "--count") == 0 && i + 1 < argc) {
            count = static_cast<uint32_t>(std::strtoul(argv[++i], nullptr, 10));
        } else if (std::strcmp(argv[i], "--payload-size") == 0 && i + 1 < argc) {
            payload_size = static_cast<uint32_t>(std::strtoul(argv[++i], nullptr, 10));
        } else if (std::strcmp(argv[i], "--stream-id") == 0 && i + 1 < argc) {
            base_stream_id = static_cast<uint32_t>(std::strtoul(argv[++i], nullptr, 10));
        } else if (std::strcmp(argv[i], "--single-stream") == 0) {
            single_stream = true;
        } else if (std::strcmp(argv[i], "--no-close") == 0) {
            no_close = true;
        } else if (std::strcmp(argv[i], "--help") == 0 || std::strcmp(argv[i], "-h") == 0) {
            usage(argv[0]);
            return 0;
        } else {
            std::fprintf(stderr, "Unknown option: %s\n", argv[i]);
            usage(argv[0]);
            return 2;
        }
    }

    int fd = -1;
    std::string target_desc;
    if (!unix_path.empty()) {
        fd = connect_unix_socket(unix_path);
        target_desc = "unix:" + unix_path;
    } else {
        if (device_path.empty()) {
            device_path = discover_virtio_port();
        }
        if (device_path.empty()) {
            std::fprintf(stderr, "Could not locate %s or any virtio-port named '%s'\n",
                         VT_VIRTIO_PORT_PATH, VT_VIRTIO_PORT_NAME);
            return 1;
        }
        fd = ::open(device_path.c_str(), O_RDWR | O_CLOEXEC);
        if (fd < 0) {
            std::fprintf(stderr, "open(%s) failed: %s (errno %d)\n",
                         device_path.c_str(), std::strerror(errno), errno);
            return 1;
        }
        target_desc = device_path;
    }

    if (fd < 0) return 1;

    std::printf("vt_ping_test: connected to %s (count=%u, payload=%u bytes, mode=%s)\n",
                target_desc.c_str(), count, payload_size,
                single_stream ? "single-stream" : "open-per-iteration");

    std::vector<uint8_t> tx_payload(payload_size);
    std::vector<uint8_t> rx_payload;
    rx_payload.reserve(payload_size);

    auto start = std::chrono::steady_clock::now();

    auto open_stream = [&](uint32_t stream_id) -> bool {
        VTOpenStreamPayload open_req{};
        open_req.codec_fourcc = VT_CODEC_ECHO;
        open_req.width = 1920;
        open_req.height = 1080;

        if (!send_packet(fd, VT_MSG_OPEN_STREAM, stream_id, VT_FLAG_NONE, 0,
                         &open_req, sizeof(open_req))) {
            return false;
        }

        VTPacketHeader ack_hdr{};
        if (!recv_packet(fd, &ack_hdr, &rx_payload)) return false;
        if (ack_hdr.msg_type != VT_MSG_OPEN_ACK || ack_hdr.stream_id != stream_id ||
            rx_payload.size() != sizeof(VTOpenAckPayload)) {
            std::fprintf(stderr, "Unexpected OPEN_ACK header (type=%u stream=%u len=%zu)\n",
                         ack_hdr.msg_type, ack_hdr.stream_id, rx_payload.size());
            return false;
        }
        VTOpenAckPayload ack{};
        std::memcpy(&ack, rx_payload.data(), sizeof(ack));
        if (ack.status != VT_STATUS_OK) {
            std::fprintf(stderr, "OPEN_ACK returned error status %d for stream %u\n",
                         ack.status, stream_id);
            return false;
        }
        return true;
    };

    if (single_stream) {
        if (!open_stream(base_stream_id)) {
            ::close(fd);
            return 1;
        }
    }

    for (uint32_t i = 0; i < count; ++i) {
        const uint32_t stream_id = single_stream ? base_stream_id : (base_stream_id + i);
        if (!single_stream) {
            if (!open_stream(stream_id)) {
                ::close(fd);
                return 1;
            }
        }

        fill_pattern(tx_payload, i);
        const uint32_t flags = (i % 30 == 0) ? VT_FLAG_KEYFRAME : VT_FLAG_NONE;
        const int64_t pts_us = static_cast<int64_t>(i) * 16667LL;

        if (!send_packet(fd, VT_MSG_INPUT_FRAME, stream_id, flags, pts_us,
                         tx_payload.data(), payload_size)) {
            ::close(fd);
            return 1;
        }

        VTPacketHeader rx_hdr{};
        if (!recv_packet(fd, &rx_hdr, &rx_payload)) {
            ::close(fd);
            return 1;
        }

        if (rx_hdr.msg_type != VT_MSG_OUTPUT_FRAME ||
            rx_hdr.stream_id != stream_id ||
            rx_hdr.flags != flags ||
            rx_hdr.pts_us != pts_us ||
            rx_hdr.payload_len != payload_size ||
            rx_payload.size() != payload_size ||
            std::memcmp(tx_payload.data(), rx_payload.data(), payload_size) != 0) {
            std::fprintf(stderr,
                         "Frame mismatch at iter %u: type=%u stream=%u flags=%u pts=%lld len=%u\n",
                         i, rx_hdr.msg_type, rx_hdr.stream_id, rx_hdr.flags,
                         static_cast<long long>(rx_hdr.pts_us), rx_hdr.payload_len);
            ::close(fd);
            return 1;
        }

        if (!single_stream && !(no_close && i + 1 == count)) {
            if (!send_packet(fd, VT_MSG_CLOSE_STREAM, stream_id, VT_FLAG_NONE, 0, nullptr, 0)) {
                ::close(fd);
                return 1;
            }
        }
    }

    if (single_stream && !no_close) {
        if (!send_packet(fd, VT_MSG_CLOSE_STREAM, base_stream_id, VT_FLAG_NONE, 0, nullptr, 0)) {
            ::close(fd);
            return 1;
        }
    }

    auto elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                          std::chrono::steady_clock::now() - start)
                          .count();
    double total_mb = (static_cast<double>(count) * payload_size * 2.0) / (1024.0 * 1024.0);
    double mb_per_s = elapsed_ms > 0 ? (total_mb * 1000.0 / elapsed_ms) : 0.0;

    std::printf("PASS: %u round-trip packets (%u B each, %.1f MiB bidirectional) in %lld ms (%.1f MiB/s), 0 errors\n",
                count, payload_size, total_mb, static_cast<long long>(elapsed_ms), mb_per_s);

    ::close(fd);
    return 0;
}
