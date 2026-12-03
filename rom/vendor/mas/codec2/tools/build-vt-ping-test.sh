#!/bin/bash
# Cross-compile vt_ping_test for Android arm64 (using Android NDK) and/or macOS host.
#
#   rom/vendor/mas/codec2/tools/build-vt-ping-test.sh [output-dir]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../../../../.." && pwd)"
CODEC2_DIR="${REPO_ROOT}/rom/vendor/mas/codec2"
SRC="${CODEC2_DIR}/tools/vt_ping_test.cpp"
INC="${REPO_ROOT}/core/protocol"
OUT_DIR="${1:-${REPO_ROOT}/build/vt-tools}"
mkdir -p "${OUT_DIR}"

# 1. Build native macOS binaries (for direct Unix socket host testing).
if command -v clang++ >/dev/null 2>&1; then
    clang++ -std=c++17 -O2 -Wall -Wextra -Werror -I"${INC}" "${SRC}" -o "${OUT_DIR}/vt_ping_test_macos"
    echo "Built ${OUT_DIR}/vt_ping_test_macos"
    clang++ -std=c++17 -O2 -Wall -Wextra -Werror -pthread \
        -I"${INC}" -I"${CODEC2_DIR}" \
        "${CODEC2_DIR}/VTSocketClient.cpp" \
        "${CODEC2_DIR}/tools/vt_socket_client_test.cpp" \
        -o "${OUT_DIR}/vt_socket_client_test_macos"
    echo "Built ${OUT_DIR}/vt_socket_client_test_macos"
fi

# 2. Build Android arm64 binaries if Android NDK is installed.
NDK_DIR="${ANDROID_NDK_HOME:-}"
if [ -z "${NDK_DIR}" ] && [ -d "${HOME}/Library/Android/sdk/ndk" ]; then
    NDK_DIR="$(ls -1d "${HOME}/Library/Android/sdk/ndk"/* 2>/dev/null | sort -V | tail -1 || true)"
fi

if [ -n "${NDK_DIR}" ]; then
    TOOLCHAIN="${NDK_DIR}/toolchains/llvm/prebuilt/darwin-x86_64/bin/aarch64-linux-android34-clang++"
    if [ ! -x "${TOOLCHAIN}" ]; then
        TOOLCHAIN="$(ls -1 "${NDK_DIR}"/toolchains/llvm/prebuilt/*/bin/aarch64-linux-android*-clang++ 2>/dev/null | sort -V | tail -1 || true)"
    fi
    if [ -n "${TOOLCHAIN}" ] && [ -x "${TOOLCHAIN}" ]; then
        "${TOOLCHAIN}" -std=c++17 -O2 -Wall -Wextra -Werror -static-libstdc++ \
            -I"${INC}" "${SRC}" -o "${OUT_DIR}/vt_ping_test_android_arm64"
        echo "Built ${OUT_DIR}/vt_ping_test_android_arm64 (using $(basename "${TOOLCHAIN}"))"

        "${TOOLCHAIN}" -std=c++17 -O2 -Wall -Wextra -Werror -static-libstdc++ -pthread \
            -I"${INC}" -I"${CODEC2_DIR}" \
            "${CODEC2_DIR}/VTSocketClient.cpp" \
            "${CODEC2_DIR}/tools/vt_socket_client_test.cpp" \
            -o "${OUT_DIR}/vt_socket_client_test_android_arm64"
        echo "Built ${OUT_DIR}/vt_socket_client_test_android_arm64"

        "${TOOLCHAIN}" -std=c++17 -O2 -Wall -Wextra -Werror -static-libstdc++ \
            "${CODEC2_DIR}/tools/mas_mediacodec_verify.cpp" -lmediandk -ldl \
            -o "${OUT_DIR}/mas_mediacodec_verify_android_arm64"
        echo "Built ${OUT_DIR}/mas_mediacodec_verify_android_arm64"
    else
        echo "warning: Android NDK found at ${NDK_DIR}, but aarch64 clang++ was not found" >&2
    fi
else
    echo "note: Android NDK not found; skipped Android arm64 cross-compile" >&2
fi
