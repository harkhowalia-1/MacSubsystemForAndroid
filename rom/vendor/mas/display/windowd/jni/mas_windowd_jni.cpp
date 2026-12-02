/*
 * Mac Android Subsystem - Native JNI helpers for `mas-windowd`:
 *   1. Page-aligned `memfd_create` staging buffers + fast row-strided copy from
 *      `ImageReader` DirectByteBuffer (aligning output stride to 256 bytes so
 *      Apple Silicon Metal renders directly via `makeBuffer(bytesNoCopy:)`).
 *   2. `/dev/uhid` virtual gamepad lifecycle (UHID_CREATE2, UHID_INPUT2, UHID_DESTROY).
 *
 * Licensed under the GNU General Public License v3 or later.
 */

#define LOG_TAG "mas_windowd_jni"

#include <jni.h>
#include <log/log.h>

#include <cerrno>
#include <cstdint>
#include <cstring>
#include <fcntl.h>
#include <linux/uhid.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

namespace {

int createMemfdImpl(const char* name, size_t size) {
    int fd = static_cast<int>(::syscall(__NR_memfd_create, name, MFD_CLOEXEC));
    if (fd < 0) {
        ALOGE("memfd_create(%s) failed: errno=%d", name, errno);
        return -1;
    }
    if (::ftruncate(fd, static_cast<off_t>(size)) != 0) {
        ALOGE("ftruncate(memfd, %zu) failed: errno=%d", size, errno);
        ::close(fd);
        return -1;
    }
    return fd;
}

}  // namespace

extern "C" {

JNIEXPORT jint JNICALL
Java_com_mas_windowd_MasNative_nativeCreateMemfd(JNIEnv* env, jclass /*clazz*/,
                                                 jstring jname, jint size) {
    if (size <= 0) return -1;
    const char* name = jname ? env->GetStringUTFChars(jname, nullptr) : "mas_frame";
    int fd = createMemfdImpl(name ? name : "mas_frame", static_cast<size_t>(size));
    if (jname && name) env->ReleaseStringUTFChars(jname, name);
    return fd;
}

JNIEXPORT jlong JNICALL
Java_com_mas_windowd_MasNative_nativeMmapReadWrite(JNIEnv* /*env*/, jclass /*clazz*/,
                                                   jint fd, jint size) {
    if (fd < 0 || size <= 0) return 0;
    void* ptr = ::mmap(nullptr, static_cast<size_t>(size),
                       PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (ptr == MAP_FAILED || !ptr) {
        ALOGE("mmap(memfd=%d, %d) failed: errno=%d", fd, size, errno);
        return 0;
    }
    return reinterpret_cast<jlong>(ptr);
}

JNIEXPORT void JNICALL
Java_com_mas_windowd_MasNative_nativeMunmap(JNIEnv* /*env*/, jclass /*clazz*/,
                                            jlong addr, jint size) {
    if (addr != 0 && size > 0) {
        ::munmap(reinterpret_cast<void*>(addr), static_cast<size_t>(size));
    }
}

JNIEXPORT void JNICALL
Java_com_mas_windowd_MasNative_nativeCloseFd(JNIEnv* /*env*/, jclass /*clazz*/, jint fd) {
    if (fd >= 0) ::close(fd);
}

JNIEXPORT jboolean JNICALL
Java_com_mas_windowd_MasNative_nativeCopyRgbaToMapped(JNIEnv* env, jclass /*clazz*/,
                                                      jobject src_buffer,
                                                      jint width,
                                                      jint height,
                                                      jint src_row_stride,
                                                      jint src_pixel_stride,
                                                      jlong dst_addr,
                                                      jint dst_row_stride,
                                                      jint dst_capacity) {
    if (!src_buffer || dst_addr == 0 || width <= 0 || height <= 0) return JNI_FALSE;
    if (src_pixel_stride != 4) return JNI_FALSE;

    const auto* src = static_cast<const uint8_t*>(env->GetDirectBufferAddress(src_buffer));
    const jlong src_cap = env->GetDirectBufferCapacity(src_buffer);
    if (!src || src_cap <= 0) return JNI_FALSE;

    const size_t row_bytes = static_cast<size_t>(width) * 4u;
    const size_t src_stride = static_cast<size_t>(src_row_stride);
    const size_t dst_stride = static_cast<size_t>(dst_row_stride);
    if (src_stride < row_bytes || dst_stride < row_bytes) return JNI_FALSE;

    const size_t src_needed = (static_cast<size_t>(height) - 1u) * src_stride + row_bytes;
    const size_t dst_needed = static_cast<size_t>(height) * dst_stride;
    if (src_needed > static_cast<size_t>(src_cap) ||
        dst_needed > static_cast<size_t>(dst_capacity)) {
        return JNI_FALSE;
    }

    auto* dst = reinterpret_cast<uint8_t*>(dst_addr);
    if (src_stride == dst_stride) {
        std::memcpy(dst, src, src_needed);
    } else {
        for (int y = 0; y < height; ++y) {
            std::memcpy(dst + static_cast<size_t>(y) * dst_stride,
                        src + static_cast<size_t>(y) * src_stride,
                        row_bytes);
        }
    }
    return JNI_TRUE;
}

JNIEXPORT jint JNICALL
Java_com_mas_windowd_MasNative_nativeUhidCreate(JNIEnv* env, jclass /*clazz*/,
                                                jint vendor_id,
                                                jint product_id,
                                                jstring jname,
                                                jstring juniq,
                                                jbyteArray jdesc) {
    if (!jdesc) return -1;
    const jsize desc_len = env->GetArrayLength(jdesc);
    if (desc_len <= 0 || desc_len > HID_MAX_DESCRIPTOR_SIZE) return -1;

    int fd = ::open("/dev/uhid", O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        ALOGE("open(/dev/uhid) failed: errno=%d", errno);
        return -1;
    }

    struct uhid_event ev{};
    ev.type = UHID_CREATE2;

    if (jname) {
        const char* cname = env->GetStringUTFChars(jname, nullptr);
        if (cname) {
            std::strncpy(reinterpret_cast<char*>(ev.u.create2.name), cname,
                         sizeof(ev.u.create2.name) - 1);
            env->ReleaseStringUTFChars(jname, cname);
        }
    }
    if (juniq) {
        const char* cuniq = env->GetStringUTFChars(juniq, nullptr);
        if (cuniq) {
            std::strncpy(reinterpret_cast<char*>(ev.u.create2.uniq), cuniq,
                         sizeof(ev.u.create2.uniq) - 1);
            env->ReleaseStringUTFChars(juniq, cuniq);
        }
    }
    ev.u.create2.bus = BUS_VIRTUAL;
    ev.u.create2.vendor = static_cast<uint32_t>(vendor_id & 0xFFFF);
    ev.u.create2.product = static_cast<uint32_t>(product_id & 0xFFFF);
    ev.u.create2.version = 0;
    ev.u.create2.country = 0;
    ev.u.create2.rd_size = static_cast<uint16_t>(desc_len);
    env->GetByteArrayRegion(jdesc, 0, desc_len,
                            reinterpret_cast<jbyte*>(ev.u.create2.rd_data));

    const ssize_t n = ::write(fd, &ev, sizeof(ev));
    if (n != static_cast<ssize_t>(sizeof(ev))) {
        ALOGE("UHID_CREATE2 write failed: n=%zd errno=%d", n, errno);
        ::close(fd);
        return -1;
    }
    return fd;
}

JNIEXPORT jboolean JNICALL
Java_com_mas_windowd_MasNative_nativeUhidInput(JNIEnv* env, jclass /*clazz*/,
                                               jint fd, jbyteArray jreport) {
    if (fd < 0 || !jreport) return JNI_FALSE;
    const jsize len = env->GetArrayLength(jreport);
    if (len <= 0 || len > UHID_DATA_MAX) return JNI_FALSE;

    struct uhid_event ev{};
    ev.type = UHID_INPUT2;
    ev.u.input2.size = static_cast<uint16_t>(len);
    env->GetByteArrayRegion(jreport, 0, len,
                            reinterpret_cast<jbyte*>(ev.u.input2.data));

    const ssize_t n = ::write(fd, &ev, sizeof(ev));
    return n == static_cast<ssize_t>(sizeof(ev)) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL
Java_com_mas_windowd_MasNative_nativeUhidDestroy(JNIEnv* /*env*/, jclass /*clazz*/, jint fd) {
    if (fd < 0) return;
    struct uhid_event ev{};
    ev.type = UHID_DESTROY;
    (void)::write(fd, &ev, sizeof(ev));
    ::close(fd);
}

}  // extern "C"
