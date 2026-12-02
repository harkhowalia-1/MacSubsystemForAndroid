#!/bin/bash
# Bundle QEMU for the Mac app: qemu-system-aarch64 and qemu-img built from source
# with SDL audio, virtio-gpu-gl Venus (Apple Silicon Metal via ANGLE + virglrenderer +
# KosmicKrisp Vulkan ICD), headless Cocoa Metal support, their libraries (install names
# rewritten to point inside the app), and the arm64 UEFI firmware.
# Output: build/payload/qemu/{Helpers,Frameworks/qemu,share}
#
#   core/scripts/bundle-qemu.sh
#
# Built rather than taken from Homebrew because Homebrew's QEMU has neither SDL audio
# (Core Audio has max_voices_in = 0) nor macOS virtio-gpu Venus + headless Cocoa Metal.
# Run on an Apple-silicon Mac (or macOS runner) with Homebrew. QEMU runs as its own
# process, so its GPLv2 licence sits beside the app's GPLv3 one; NOTICE.md says where
# its source comes from.
set -euo pipefail

QEMU_VERSION=11.1.2
# SHA-256 of https://download.qemu.org/qemu-${QEMU_VERSION}.tar.xz; update both together.
QEMU_SHA256=731b5681e4bb18be313231579b8efd0296c5b015fa36dc533874b639ba838016

# Prebuilt KosmicKrisp Vulkan-on-Metal ICD + Vulkan loader (startergo/homebrew-qemu-virgl-kosmickrisp v1.0.30).
KOSMICKRISP_VERSION=1.0.30
KOSMICKRISP_BOTTLE_URL="https://github.com/startergo/homebrew-qemu-virgl-kosmickrisp/releases/download/v${KOSMICKRISP_VERSION}/qemu-${KOSMICKRISP_VERSION}.arm64_tahoe.bottle.tar.gz"
KOSMICKRISP_BOTTLE_SHA256=4541a75c4703095452e954f85a6f82a3b4824f40c558250a4b9044d6f89f7276

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${ROOT}/build/payload/qemu"
SRC="${ROOT}/build/qemu-${QEMU_VERSION}"
QEMU="${ROOT}/build/qemu-venus-install"
PATCH_DIR="${ROOT}/core/qemu-patches"
KOSMICKRISP_DIR="${ROOT}/build/venus-deps/kosmickrisp"

command -v brew >/dev/null || { echo "Homebrew is required"; exit 1; }
MISSING_DEPS=()
for dep in meson ninja pkgconf glib pixman libslirp dtc capstone zstd sdl2 dylibbundler \
           startergo/angle/angle startergo/libepoxy/libepoxy startergo/virglrenderer/virglrenderer; do
    brew list --formula "${dep##*/}" >/dev/null 2>&1 || MISSING_DEPS+=("${dep}")
done
if [ "${#MISSING_DEPS[@]}" -gt 0 ]; then
    brew tap startergo/angle >/dev/null 2>&1 || true
    brew tap startergo/libepoxy >/dev/null 2>&1 || true
    brew tap startergo/virglrenderer >/dev/null 2>&1 || true
    HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_UPGRADE=1 brew install --quiet "${MISSING_DEPS[@]}"
fi

BREW_PREFIX="$(brew --prefix)"
ANGLE_PREFIX="$(brew --prefix angle)"
EPOXY_PREFIX="$(brew --prefix libepoxy)"
VIRGL_PREFIX="${ROOT}/build/virglrenderer-install"

# Build virglrenderer 1.3.0 with macOS Venus thread worker + SOCK_STREAM framing fix.
# (The Homebrew virglrenderer bottle builds with render-server-worker=process / SOCK_SEQPACKET,
# which fails on macOS with EPROTONOSUPPORT and leaves Venus capsets zeroed.)
if [ ! -f "${VIRGL_PREFIX}/lib/libvirglrenderer.1.dylib" ]; then
    VSRC="${ROOT}/build/virglrenderer-1.3.0"
    TAP_PATCHES="$(brew --repository startergo/virglrenderer)/patches"
    rm -rf "${VSRC}"
    mkdir -p "${VSRC}"
    curl -fL -s "https://gitlab.freedesktop.org/virgl/virglrenderer/-/archive/1.3.0/virglrenderer-1.3.0.tar.gz?ref_type=tags" \
        | tar -xz --strip-components=1 -C "${VSRC}"
    for p in \
        virglrenderer-debug-init-logging.patch \
        virglrenderer-default-debug-log.patch \
        virglrenderer-macos-unified.patch \
        virglrenderer-venus-metal-func-ptrs.patch \
        virglrenderer-gallium-endian.patch \
        virglrenderer-macos-a8-swizzle.patch \
        virglrenderer-corefoundation-link.patch \
        virglrenderer-a8-shader-swizzle.patch \
        virglrenderer-a8-shader-swizzle-texture.patch \
        virglrenderer-a8-unpack-alignment.patch \
        virglrenderer-bgra-upload-swizzle-core.patch \
        virglrenderer-msaa-assertion-fix.patch \
        virglrenderer-ignore-surface0-clear.patch \
        virglrenderer-venus-errno-debug.patch \
        virglrenderer-macos-profile-forcing.patch \
        virglrenderer-macos-egl-profile.patch \
        virglrenderer-texture-swizzle-core.patch \
        virglrenderer-bgra-unified.patch \
        virglrenderer-core-profile-frag-datalocation.patch \
        virglrenderer-macos-core-profile-fixes.patch \
        virglrenderer-gles-dual-source-output.patch \
        virglrenderer-apple-cgl-workarounds.patch \
        virglrenderer-gltexbuffer-crash-guard.patch \
        virglrenderer-venus-mtlheap-opaque-fd.patch \
        virglrenderer-venus-metal-protocol-sync.patch; do
        patch -d "${VSRC}" -p1 --batch -s -i "${TAP_PATCHES}/${p}"
    done
    patch -d "${VSRC}" -p1 --batch -s -i "${PATCH_DIR}/virglrenderer-macos-venus-fix.patch"
    python3 -m venv "${VSRC}/.venv"
    "${VSRC}/.venv/bin/pip" install --quiet pyyaml
    (
        export PATH="${VSRC}/.venv/bin:${PATH}"
        export PKG_CONFIG_PATH="${ANGLE_PREFIX}/lib/pkgconfig:${EPOXY_PREFIX}/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
        cd "${VSRC}"
        meson setup build --prefix="${VIRGL_PREFIX}" --buildtype=release \
            -Dc_args="-I${ANGLE_PREFIX}/include" -Dcpp_args="-I${ANGLE_PREFIX}/include" \
            '-Ddrm-renderers=[]' -Dvenus=true -Drender-server-worker=thread \
            -Dvulkan-dload=true -Dtests=false -Dvideo=false -Dtracing=none
        meson compile -C build
        meson install -C build
    )
fi

if [ ! -x "${QEMU}/bin/qemu-system-aarch64" ]; then
    mkdir -p "${ROOT}/build"
    if [ ! -d "${SRC}" ]; then
        TARBALL="${ROOT}/build/qemu-${QEMU_VERSION}.tar.xz"
        curl -fL -o "${TARBALL}" "https://download.qemu.org/qemu-${QEMU_VERSION}.tar.xz"
        echo "${QEMU_SHA256}  ${TARBALL}" | shasum -a 256 -c -
        tar -xJf "${TARBALL}" -C "${ROOT}/build"
        rm -f "${TARBALL}"
    fi
    if [ ! -f "${SRC}/.mas-venus-patched" ]; then
        for p in \
            qemu-venus-console-h.patch \
            qemu-venus-console-c.patch \
            qemu-venus-virtio-gpu-virgl.patch \
            qemu-venus-virtio-gpu.patch \
            qemu-venus-egl-helpers.patch \
            qemu-venus-build.patch \
            qemu-venus-frontends.patch \
            qemu-venus-cocoa.patch \
            gpu-spike-resolution-fix.patch \
            mas-headless-cocoa.patch \
            mas-cocoa-gl-listener.patch \
            mas-macos-egl-fix.patch \
            mas-virgl-fast-fence-poll.patch; do
            echo "Applying ${p}"
            patch -d "${SRC}" -p1 < "${PATCH_DIR}/${p}"
        done
        touch "${SRC}/.mas-venus-patched"
    fi
    export PKG_CONFIG_PATH="${VIRGL_PREFIX}/lib/pkgconfig:${EPOXY_PREFIX}/lib/pkgconfig:${ANGLE_PREFIX}/lib/pkgconfig:${BREW_PREFIX}/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
    (cd "${SRC}" && rm -rf build && ./configure --prefix="${QEMU}" \
        --target-list=aarch64-softmmu \
        --disable-docs --disable-guest-agent --disable-bsd-user \
        --disable-pvg --disable-gtk --enable-cocoa --enable-sdl \
        --enable-opengl --enable-virglrenderer \
        --enable-slirp --enable-capstone --enable-fdt=system --enable-zstd \
        --audio-drv-list=coreaudio,sdl \
        --extra-cflags="-I${ANGLE_PREFIX}/include -I${EPOXY_PREFIX}/include -I${VIRGL_PREFIX}/include -I${BREW_PREFIX}/include" \
        --extra-ldflags="-L${ANGLE_PREFIX}/lib -L${EPOXY_PREFIX}/lib -L${VIRGL_PREFIX}/lib -L${BREW_PREFIX}/lib -Wl,-rpath,${ANGLE_PREFIX}/lib -Wl,-rpath,${EPOXY_PREFIX}/lib -Wl,-rpath,${VIRGL_PREFIX}/lib" \
        && make -j"$(sysctl -n hw.ncpu)" install)
fi

"${QEMU}/bin/qemu-system-aarch64" -audiodev help | grep -qx sdl || { echo "QEMU built without SDL audio"; exit 1; }
"${QEMU}/bin/qemu-system-aarch64" -device help | grep -q '"virtio-gpu-gl-pci"' || { echo "QEMU built without virtio-gpu-gl-pci"; exit 1; }
"${QEMU}/bin/qemu-system-aarch64" -device virtio-gpu-gl-pci,help | grep -q 'venus=' || { echo "QEMU built without Venus support"; exit 1; }
echo "Bundling $(${QEMU}/bin/qemu-system-aarch64 --version | head -1) (with virtio-gpu Venus + Metal)"

# Ensure KosmicKrisp Vulkan-on-Metal ICD + Vulkan loader are available.
KK_LIB="${KOSMICKRISP_DIR}/qemu/${KOSMICKRISP_VERSION}/lib"
if [ ! -f "${KK_LIB}/libvulkan_kosmickrisp.dylib" ] || [ ! -f "${KK_LIB}/libvulkan.1.dylib" ]; then
    mkdir -p "${KOSMICKRISP_DIR}"
    BOTTLE="${KOSMICKRISP_DIR}/kosmickrisp.tar.gz"
    curl -fL -o "${BOTTLE}" "${KOSMICKRISP_BOTTLE_URL}"
    echo "${KOSMICKRISP_BOTTLE_SHA256}  ${BOTTLE}" | shasum -a 256 -c -
    tar -xzf "${BOTTLE}" -C "${KOSMICKRISP_DIR}" \
        "qemu/${KOSMICKRISP_VERSION}/lib/libvulkan_kosmickrisp.dylib" \
        "qemu/${KOSMICKRISP_VERSION}/lib/libvulkan.1.4.335.dylib" \
        "qemu/${KOSMICKRISP_VERSION}/lib/libvulkan.1.dylib" \
        "qemu/${KOSMICKRISP_VERSION}/lib/libvulkan.dylib" \
        "qemu/${KOSMICKRISP_VERSION}/share/vulkan/icd.d/libkosmickrisp_icd.json"
    rm -f "${BOTTLE}"
fi

rm -rf "${OUT}"
mkdir -p "${OUT}/Helpers" "${OUT}/Frameworks/qemu" "${OUT}/share/vulkan/icd.d"
cp "${QEMU}/bin/qemu-system-aarch64" "${QEMU}/bin/qemu-img" "${OUT}/Helpers/"
chmod u+w "${OUT}/Helpers/"*

# Copy every non-system linked dylib next to the app and rewrite install names.
dylibbundler --overwrite-files --bundle-deps --create-dir \
    --fix-file "${OUT}/Helpers/qemu-system-aarch64" \
    --fix-file "${OUT}/Helpers/qemu-img" \
    --dest-dir "${OUT}/Frameworks/qemu" \
    --install-path "@executable_path/../Frameworks/qemu/" \
    --search-path "${VIRGL_PREFIX}/lib" \
    --search-path "${EPOXY_PREFIX}/lib" \
    --search-path "${ANGLE_PREFIX}/lib" \
    --search-path "${BREW_PREFIX}/lib"

# Deduplicate LC_RPATH entries (dylibbundler rewrites multiple build-time rpaths to the
# same @executable_path/../Frameworks/qemu/, which macOS dyld rejects as duplicate) and
# leave exactly one @executable_path/../Frameworks/qemu so dlopen("libEGL.dylib"),
# dlopen("libGLESv2.dylib"), dlopen("libvulkan.1.dylib"), and dlopen("libSDL3.dylib")
# resolve strictly inside the app bundle even under Hardened Runtime.
for bin in "${OUT}/Helpers/qemu-system-aarch64" "${OUT}/Helpers/qemu-img"; do
    while read -r rpath; do
        [ -n "${rpath}" ] || continue
        install_name_tool -delete_rpath "${rpath}" "${bin}" 2>/dev/null || true
    done < <(otool -l "${bin}" | awk '/cmd LC_RPATH/{f=1;next} f&&/path /{print $2; f=0}')
    install_name_tool -add_rpath "@executable_path/../Frameworks/qemu" "${bin}"
    codesign --force --preserve-metadata=entitlements,requirements,flags,runtime --sign - "${bin}"
done

# Ensure our patched virglrenderer 1.3.0 (in-process thread server + SOCK_STREAM + HVF map_fixed fix)
# is always bundled even if QEMU's build tree previously linked against Homebrew's virglrenderer.
if [ -f "${VIRGL_PREFIX}/lib/libvirglrenderer.1.dylib" ]; then
    cp -fL "${VIRGL_PREFIX}/lib/libvirglrenderer.1.dylib" "${OUT}/Frameworks/qemu/libvirglrenderer.1.dylib"
    chmod u+w "${OUT}/Frameworks/qemu/libvirglrenderer.1.dylib"
    install_name_tool -id "@executable_path/../Frameworks/qemu/libvirglrenderer.1.dylib" "${OUT}/Frameworks/qemu/libvirglrenderer.1.dylib"
    for dep in $(otool -L "${OUT}/Frameworks/qemu/libvirglrenderer.1.dylib" | awk 'NR>1 {print $1}' | grep -E '^/opt/homebrew|^/Users/'); do
        install_name_tool -change "${dep}" "@executable_path/../Frameworks/qemu/$(basename "${dep}")" "${OUT}/Frameworks/qemu/libvirglrenderer.1.dylib"
    done
    codesign --force --sign - "${OUT}/Frameworks/qemu/libvirglrenderer.1.dylib"
fi

# Helper to copy a dlopen'd library, fix its install name, and ad-hoc sign it.
bundle_dlopen_lib() {
    local src="$1"
    local dst_name="$2"
    local dst="${OUT}/Frameworks/qemu/${dst_name}"
    cp -L "${src}" "${dst}"
    chmod u+w "${dst}"
    install_name_tool -id "@loader_path/${dst_name}" "${dst}" 2>/dev/null
    codesign --force --sign - "${dst}"
}

# Homebrew's SDL2 is sdl2-compat, which dlopens SDL3 from beside itself; without it,
# QEMU hangs on an error dialog at start.
bundle_dlopen_lib "$(brew --prefix sdl3)/lib/libSDL3.0.dylib" "libSDL3.dylib"

# libepoxy dlopens ANGLE Metal EGL/GLESv2 by bare filename.
bundle_dlopen_lib "${ANGLE_PREFIX}/lib/libEGL.dylib" "libEGL.dylib"
bundle_dlopen_lib "${ANGLE_PREFIX}/lib/libGLESv2.dylib" "libGLESv2.dylib"

# virglrenderer Venus dlopens libvulkan.1.dylib, which loads KosmicKrisp via the ICD manifest.
# Thin libvulkan to arm64 if universal so it matches the arm64 app bundle cleanly.
if lipo -info "${KK_LIB}/libvulkan.1.dylib" 2>/dev/null | grep -q "arm64" && \
   lipo -info "${KK_LIB}/libvulkan.1.dylib" 2>/dev/null | grep -q "x86_64"; then
    lipo -thin arm64 "${KK_LIB}/libvulkan.1.dylib" -output "${OUT}/Frameworks/qemu/libvulkan.1.dylib"
    chmod u+w "${OUT}/Frameworks/qemu/libvulkan.1.dylib"
    install_name_tool -id "@loader_path/libvulkan.1.dylib" "${OUT}/Frameworks/qemu/libvulkan.1.dylib" 2>/dev/null
    codesign --force --sign - "${OUT}/Frameworks/qemu/libvulkan.1.dylib"
else
    bundle_dlopen_lib "${KK_LIB}/libvulkan.1.dylib" "libvulkan.1.dylib"
fi
ln -sf "libvulkan.1.dylib" "${OUT}/Frameworks/qemu/libvulkan.dylib"
bundle_dlopen_lib "${KK_LIB}/libvulkan_kosmickrisp.dylib" "libvulkan_kosmickrisp.dylib"

# Inside the app bundle this sits at Contents/Resources/qemu/vulkan/icd.d/libkosmickrisp_icd.json;
# four parent traversals reach Contents/Frameworks/qemu/libvulkan_kosmickrisp.dylib.
cat > "${OUT}/share/vulkan/icd.d/libkosmickrisp_icd.json" <<'EOF'
{
    "ICD": {
        "api_version": "1.3.0",
        "library_path": "../../../../Frameworks/qemu/libvulkan_kosmickrisp.dylib"
    },
    "file_format_version": "1.0.0"
}
EOF

cp "${QEMU}/share/qemu/edk2-aarch64-code.fd" "${OUT}/share/"
# QEMU's licence travels with it.
cp "${SRC}/LICENSE" "${OUT}/share/QEMU-LICENSE" 2>/dev/null || true
"${QEMU}/bin/qemu-system-aarch64" --version | head -1 > "${OUT}/share/QEMU-VERSION"

du -sh "${OUT}"
echo "Wrote ${OUT}"
