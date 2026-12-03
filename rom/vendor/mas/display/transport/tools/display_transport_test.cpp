/*
 * Mac Android Subsystem - Host-compilable C++ unit test for `DisplayShmWriter`
 * and `DisplayTransportClient` (`-Wall -Wextra -Werror`).
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#include "DisplayTransportClient.h"

#include <atomic>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <vector>

using namespace mas::display;

namespace {

bool writeExact(int fd, const void* buf, size_t len) {
    const auto* p = static_cast<const uint8_t*>(buf);
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = ::write(fd, p + sent, len - sent);
        if (n > 0) sent += static_cast<size_t>(n);
        else if (n < 0 && errno == EINTR) continue;
        else return false;
    }
    return true;
}

bool readExact(int fd, void* buf, size_t len) {
    auto* p = static_cast<uint8_t*>(buf);
    size_t got = 0;
    while (got < len) {
        ssize_t n = ::read(fd, p + got, len - got);
        if (n > 0) got += static_cast<size_t>(n);
        else if (n < 0 && errno == EINTR) continue;
        else return false;
    }
    return true;
}

}  // namespace

int main() {
    const std::string shm_path = "/tmp/mas_disp_cpp_shm_" + std::to_string(::getpid()) + ".bin";
    const std::string sock_path = "/tmp/mas_disp_cpp_sock_" + std::to_string(::getpid()) + ".sock";
    ::unlink(shm_path.c_str());
    ::unlink(sock_path.c_str());

    // 1. Create compact 16 MiB SHM test region (4 slots x 3 MiB + 4 MiB header).
    constexpr uint32_t kRegion = 16u * 1024u * 1024u;
    constexpr uint32_t kOffset = 4u * 1024u * 1024u;
    constexpr uint32_t kSlotSize = 3u * 1024u * 1024u;
    constexpr uint32_t kSlotCount = 4u;

    int shm_fd = ::open(shm_path.c_str(), O_RDWR | O_CREAT | O_TRUNC, 0600);
    assert(shm_fd >= 0);
    assert(::ftruncate(shm_fd, kRegion) == 0);
    MASDisplayShmHeader hdr{};
    hdr.magic = MAS_DISP_SHM_MAGIC;
    hdr.version = MAS_DISP_SHM_VERSION;
    hdr.region_size = kRegion;
    hdr.slot_offset = kOffset;
    hdr.slot_size = kSlotSize;
    hdr.slot_count = kSlotCount;
    hdr.flags = 1;
    assert(::pwrite(shm_fd, &hdr, sizeof(hdr), 0) == static_cast<ssize_t>(sizeof(hdr)));
    ::close(shm_fd);

    // 2. Listen on Unix socket simulating macOS MASDisplayBridge.
    int listen_fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    assert(listen_fd >= 0);
    struct sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    std::memcpy(addr.sun_path, sock_path.c_str(), sock_path.size() + 1);
    assert(::bind(listen_fd, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr)) == 0);
    assert(::listen(listen_fd, 4) == 0);

    std::atomic<int> received_pongs{0};
    std::atomic<int> received_frames{0};
    std::thread server([&]() {
        int cfd = ::accept(listen_fd, nullptr, nullptr);
        assert(cfd >= 0);
        // Expect initial PONG + 10 SHM frames, releasing each slot immediately.
        while (received_frames.load() < 10) {
            MASDisplayPacketHeader ph{};
            if (!readExact(cfd, &ph, sizeof(ph))) break;
            assert(ph.magic == MAS_DISP_PACKET_MAGIC);
            std::vector<uint8_t> payload(ph.payload_len);
            if (ph.payload_len > 0 && !readExact(cfd, payload.data(), payload.size())) break;
            if (ph.msg_type == MAS_DISP_MSG_PONG) {
                received_pongs.fetch_add(1);
            } else if (ph.msg_type == MAS_DISP_MSG_FRAME_READY_SHM) {
                assert(payload.size() == sizeof(MASDisplayFrameShmPayload));
                MASDisplayFrameShmPayload f{};
                std::memcpy(&f, payload.data(), sizeof(f));
                assert(f.width == 640 && f.height == 360 && f.stride_bytes == 2560);
                received_frames.fetch_add(1);

                MASDisplayPacketHeader rh{};
                rh.magic = MAS_DISP_PACKET_MAGIC;
                rh.version = MAS_DISP_PROTOCOL_VERSION;
                rh.msg_type = MAS_DISP_MSG_RELEASE_FRAME_SLOT;
                rh.window_id = ph.window_id;
                rh.payload_len = sizeof(MASDisplayReleaseSlotPayload);
                MASDisplayReleaseSlotPayload rel{f.slot_index, f.generation};
                assert(writeExact(cfd, &rh, sizeof(rh)));
                assert(writeExact(cfd, &rel, sizeof(rel)));
            }
        }
        ::close(cfd);
    });

    DisplayTransportClient client;
    assert(client.start(sock_path, shm_path, nullptr, nullptr));
    for (int i = 0; i < 50 && !client.isConnected(); ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    assert(client.isConnected());
    assert(client.hasShm());

    constexpr uint32_t kW = 640, kH = 360, kStride = 2560;
    std::vector<uint8_t> pixels(kStride * kH, 0xAB);
    for (int f = 0; f < 10; ++f) {
        assert(client.submitFrame(1, pixels.data(), pixels.size(), kW, kH, kStride, MAS_DISP_FMT_RGBA8888, f * 16666));
    }

    server.join();
    client.stop();
    ::close(listen_fd);
    ::unlink(shm_path.c_str());
    ::unlink(sock_path.c_str());

    assert(received_pongs.load() >= 1);
    assert(received_frames.load() == 10);
    std::printf("[PASS] DisplayShmWriter & DisplayTransportClient (10 SHM frames, 4-slot reuse)\n");
    return 0;
}
