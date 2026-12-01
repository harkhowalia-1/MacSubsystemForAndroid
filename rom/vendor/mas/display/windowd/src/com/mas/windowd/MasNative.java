/*
 * Mac Android Subsystem - JNI bridge for memfd frame staging and /dev/uhid.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

package com.mas.windowd;

import java.nio.ByteBuffer;

final class MasNative {
    static {
        System.loadLibrary("mas_windowd_jni");
    }

    private MasNative() {}

    static native int nativeCreateMemfd(String name, int size);
    static native long nativeMmapReadWrite(int fd, int size);
    static native void nativeMunmap(long addr, int size);
    static native void nativeCloseFd(int fd);

    static native boolean nativeCopyRgbaToMapped(
            ByteBuffer srcBuffer,
            int width,
            int height,
            int srcRowStride,
            int srcPixelStride,
            long dstAddr,
            int dstRowStride,
            int dstCapacity);

    static native int nativeUhidCreate(
            int vendorId,
            int productId,
            String name,
            String uniq,
            byte[] reportDescriptor);

    static native boolean nativeUhidInput(int fd, byte[] report);
    static native void nativeUhidDestroy(int fd);
}
