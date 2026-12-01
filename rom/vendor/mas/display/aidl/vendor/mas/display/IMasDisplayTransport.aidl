/*
 * Mac Android Subsystem - VINTF AIDL transport HAL bridging `mas-windowd`
 * (system_ext / shell) with QEMU's virtio-serial (`com.mas.display`) and
 * NVDIMM shared memory (`/dev/block/pmem*`).
 *
 * Licensed under the GNU General Public License v3 or later.
 */

package vendor.mas.display;

import android.os.ParcelFileDescriptor;
import vendor.mas.display.IMasDisplayCallback;

@VintfStability
interface IMasDisplayTransport {
    /** Registers `mas-windowd` to receive host->guest control packets. */
    void registerCallback(in IMasDisplayCallback callback);

    /**
     * Registers a page-aligned memfd staging buffer for `(windowId, bufIndex)`
     * so subsequent `submitFrame` calls write directly to NVDIMM SHM with zero
     * per-frame fd duplication or extra buffer copies.
     */
    void registerFrameBuffer(int windowId, int bufIndex, in ParcelFileDescriptor memfd, int capacityBytes);

    /** Unmaps and releases all registered memfd buffers for `windowId`. */
    void unregisterFrameBuffers(int windowId);

    /**
     * Copies `strideBytes * height` bytes from the registered memfd directly into
     * the next free NVDIMM SHM slot and sends `FRAME_READY_SHM` (or inline
     * fallback) to the macOS host.
     */
    void submitFrame(int windowId, int bufIndex, int width, int height,
                     int strideBytes, int pixelFormat, long ptsUs);

    /** Sends an arbitrary framed MASDisplayPacket (WINDOW_OPENED, CLIPBOARD, etc.) to macOS. */
    void sendPacket(in byte[] packet);
}
