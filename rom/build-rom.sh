#!/bin/bash
# Build the Android image the Subsystem downloads: LineageOS for its
# virtio_arm64only target (the one LineageOS made for QEMU and UTM on Apple
# silicon), as a UTM package zip.
#
#   rom/build-rom.sh [output-dir]
#
# Environment:
#   LINEAGE_BRANCH   default lineage-24.0 (Android 17)
#   BUILD_VARIANT    default userdebug
#   WORKDIR          where the ~300 GB source tree lives (default ./lineage)
#
# Needs Ubuntu (22.04 or later), about 300 GB of disk, 32 GB of RAM and several
# hours. Based on LineageOS's "Building and installing for UTM virtual machine on
# Apple Silicon Mac" guide and jqssun/android-lineage-qemu's build script.
#
# What we change from stock LineageOS, and why:
#   * ADB doesn't ask "Allow USB debugging?". The VM has no screen anyone sees,
#     and its adbd is only reachable through 127.0.0.1 on the Mac (QEMU forwards
#     127.0.0.1:58526 to it), so the prompt protects nothing and blocks everything.
#   * No Google apps: the image is the lightest one LineageOS offers.
set -euo pipefail

OUT_DIR="$(mkdir -p "${1:-$PWD/out}" && cd "${1:-$PWD/out}" && pwd)"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BRANCH="${LINEAGE_BRANCH:-lineage-24.0}"
VARIANT="${BUILD_VARIANT:-userdebug}"
TARGET="virtio_arm64only"
WORKDIR="${WORKDIR:-$PWD/lineage}"

echo "Building LineageOS ${BRANCH} ${TARGET} (${VARIANT}) in ${WORKDIR}"

if command -v apt-get >/dev/null; then
    export DEBIAN_FRONTEND=noninteractive
    sudo apt-get update
    sudo apt-get install -y bc bison build-essential ccache curl flex g++-multilib gcc-multilib git git-lfs \
        gnupg gperf imagemagick protobuf-compiler python3-protobuf lib32readline-dev lib32z1-dev libdw-dev \
        libelf-dev lz4 libsdl1.2-dev libssl-dev libxml2 libxml2-utils lzop pngcrush rsync schedtool \
        squashfs-tools xsltproc zip zlib1g-dev python-is-python3 python3-yaml qemu-utils \
        glslang-tools python3-mako meson
fi
git config --global user.name >/dev/null || git config --global user.name "Mac Android Subsystem"
git config --global user.email >/dev/null || git config --global user.email "build@localhost"
git config --global color.ui false
git lfs install

mkdir -p "${WORKDIR}/bin"
if [ ! -x "${WORKDIR}/bin/repo" ]; then
    curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o "${WORKDIR}/bin/repo"
    chmod a+x "${WORKDIR}/bin/repo"
fi
export PATH="${WORKDIR}/bin:${PATH}"
export USE_CCACHE=1 CCACHE_EXEC="$(command -v ccache)"
ccache -M 50G >/dev/null || true

mkdir -p "${WORKDIR}/android"
cd "${WORKDIR}/android"
repo init -u https://github.com/LineageOS/android.git -b "${BRANCH}" --git-lfs --no-clone-bundle --depth 1
repo sync -c --prune --force-sync --no-tags --retry-fetches=8 -j"$(nproc)"

# ADB without the authorization prompt (see above). vendor/lineage/config/common.mk
# sets ro.adb.secure=0 when WITH_ADB_INSECURE is defined.
export WITH_ADB_INSECURE=true

# Stage MAS VideoToolbox Codec2 HAL + raw-SHM display daemon into the ROM tree.
MAS_VENDOR_DST="${WORKDIR}/android/vendor/mas/codec2"
mkdir -p "${MAS_VENDOR_DST}/include"
rsync -a --delete --exclude 'include/' "${REPO_ROOT}/rom/vendor/mas/codec2/" "${MAS_VENDOR_DST}/"
cp -f "${REPO_ROOT}/core/protocol/vt_protocol.h" "${MAS_VENDOR_DST}/include/vt_protocol.h"
chmod +x "${MAS_VENDOR_DST}/init.mas.vt-ports.sh"

MAS_DISPLAY_DST="${WORKDIR}/android/vendor/mas/display"
mkdir -p "${MAS_DISPLAY_DST}/transport/include"
rsync -a --delete --exclude 'transport/include/' "${REPO_ROOT}/rom/vendor/mas/display/" "${MAS_DISPLAY_DST}/"
cp -f "${REPO_ROOT}/core/protocol/mas_display_protocol.h" "${MAS_DISPLAY_DST}/transport/include/mas_display_protocol.h"

MAS_CAMERA_DST="${WORKDIR}/android/vendor/mas/camera"
mkdir -p "${MAS_CAMERA_DST}/include"
rsync -a --delete --exclude 'include/' "${REPO_ROOT}/rom/vendor/mas/camera/" "${MAS_CAMERA_DST}/"
cp -f "${REPO_ROOT}/core/protocol/mas_camera_protocol.h" "${MAS_CAMERA_DST}/include/mas_camera_protocol.h"

# LineageOS envsetup.sh / breakfast reference optional unset vars, so relax -u here.
# Run breakfast first so roomservice fetches device/*/${TARGET} on a clean sync.
set +u
# shellcheck disable=SC1091
source build/envsetup.sh
breakfast "${TARGET}" "${VARIANT}"
set -u

# Wire vendor/mas/codec2/mas_vt.mk into the virtio_arm64only product makefile idempotently.
VIRTIO_PRODUCT_MK="$(find "${WORKDIR}/android/device" -maxdepth 4 -name "lineage_${TARGET}.mk" 2>/dev/null | head -1 || true)"
if [ -z "${VIRTIO_PRODUCT_MK}" ]; then
    echo "error: could not locate lineage_${TARGET}.mk under ${WORKDIR}/android/device after breakfast" >&2
    exit 1
fi
if ! grep -q "vendor/mas/codec2/mas_vt.mk" "${VIRTIO_PRODUCT_MK}"; then
    printf '\n# Mac Android Subsystem VideoToolbox hardware video bridge\n$(call inherit-product, vendor/mas/codec2/mas_vt.mk)\n' >> "${VIRTIO_PRODUCT_MK}"
fi

# Wire Device DAX kernel config fragment into BoardConfig.mk for zero-copy /dev/dax* mmap.
VIRTIO_BOARD_MK="$(dirname "${VIRTIO_PRODUCT_MK}")/BoardConfig.mk"
if [ -f "${VIRTIO_BOARD_MK}" ] && ! grep -q "vendor/mas/codec2/mas_dax.config" "${VIRTIO_BOARD_MK}"; then
    printf '\n# Mac Android Subsystem Device DAX (/dev/dax*) zero-copy NVDIMM mmap\nTARGET_KERNEL_CONFIG_EXT += vendor/mas/codec2/mas_dax.config\n' >> "${VIRTIO_BOARD_MK}"
fi

# Apply Apple Silicon 16 KiB HVF hostmem alignment patch for virtio-gpu Venus blobs.
if [ -f "${WORKDIR}/android/kernel/virt/virtio/drivers/gpu/drm/virtio/virtgpu_vram.c" ] && \
   ! grep -q "SZ_16K" "${WORKDIR}/android/kernel/virt/virtio/drivers/gpu/drm/virtio/virtgpu_vram.c"; then
    patch -d "${WORKDIR}/android/kernel/virt/virtio" -p1 < "${REPO_ROOT}/rom/patches/kernel-virtgpu-16k-hostmem.patch"
fi

# Apply minigbm-upstream NV12/P010 emulation fallback for non-GBM ANGLE Metal virgl hosts.
if [ -f "${WORKDIR}/android/external/minigbm-upstream/virtgpu_virgl.c" ] && \
   ! grep -q "use_flags & ~BO_USE_SCANOUT" "${WORKDIR}/android/external/minigbm-upstream/virtgpu_virgl.c"; then
    patch -d "${WORKDIR}/android/external/minigbm-upstream" -p1 < "${REPO_ROOT}/rom/patches/minigbm-virgl-nv12-emulation.patch"
fi

# Re-run lunch/breakfast so Soong/Kati picks up the newly added vendor/mas/codec2/mas_vt.mk.
set +u
breakfast "${TARGET}" "${VARIANT}"
m vm-utm-zip
set -u

ZIP="$(ls out/target/product/${TARGET}/VirtualMachine/UTM/UTM-VM-lineage-*.zip | head -1)"
cp "${ZIP}" "${OUT_DIR}/"
echo "Wrote ${OUT_DIR}/$(basename "${ZIP}")"
