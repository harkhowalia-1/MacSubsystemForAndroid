/*
 * Mac Android Subsystem - Per-window Android VirtualDisplay + RGBA ImageReader
 * capture + page-aligned memfd staging + UHID gamepad association.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

package com.mas.windowd;

import android.app.ActivityOptions;
import android.app.IActivityManager;
import android.app.IActivityTaskManager;
import android.content.Intent;
import android.content.pm.IPackageManager;
import android.content.pm.ResolveInfo;
import android.graphics.PixelFormat;
import android.hardware.display.DisplayManager;
import android.hardware.display.IDisplayManager;
import android.hardware.display.IVirtualDisplayCallback;
import android.hardware.display.VirtualDisplayConfig;
import android.hardware.input.IInputManager;
import android.media.Image;
import android.media.ImageReader;
import android.os.Binder;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.ParcelFileDescriptor;
import android.os.RemoteException;
import android.os.ServiceManager;
import android.os.SystemClock;
import android.util.Log;
import android.view.Display;
import android.view.IWindowManager;
import android.view.Surface;

import vendor.mas.display.IMasDisplayTransport;

import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

final class VirtualWindowSession {
    private static final String TAG = "MasVirtualWindow";
    private static final int NUM_STAGING_BUFFERS = 3;
    private static final int STRIDE_ALIGN_BYTES = 256; // Matches Apple Silicon Metal linear texture alignment
    private static final int PAGE_SIZE = 4096;

    // VirtualDisplay flags matching scrcpy's trusted virtual display setup.
    private static final int VD_FLAGS =
            DisplayManager.VIRTUAL_DISPLAY_FLAG_PUBLIC
                    | DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY
                    | DisplayManager.VIRTUAL_DISPLAY_FLAG_DESTROY_CONTENT_ON_REMOVAL
                    | DisplayManager.VIRTUAL_DISPLAY_FLAG_TRUSTED
                    | DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_DISPLAY_GROUP
                    | DisplayManager.VIRTUAL_DISPLAY_FLAG_ALWAYS_UNLOCKED
                    | DisplayManager.VIRTUAL_DISPLAY_FLAG_TOUCH_FEEDBACK_DISABLED
                    | DisplayManager.VIRTUAL_DISPLAY_FLAG_ROTATES_WITH_CONTENT;

    private static final class StagingBuffer {
        final int index;
        final int fd;
        final long mappedAddr;
        final int capacity;

        StagingBuffer(int index, int fd, long mappedAddr, int capacity) {
            this.index = index;
            this.fd = fd;
            this.mappedAddr = mappedAddr;
            this.capacity = capacity;
        }

        void close() {
            MasNative.nativeMunmap(mappedAddr, capacity);
            MasNative.nativeCloseFd(fd);
        }
    }

    private static final class UhidDevice {
        final int fd;
        final String uniq;

        UhidDevice(int fd, String uniq) {
            this.fd = fd;
            this.uniq = uniq;
        }
    }

    final int windowId;
    final String packageName;
    private final IMasDisplayTransport transport;
    private final HandlerThread imageThread;
    private final Handler imageHandler;

    private final IDisplayManager displayManager;
    private final IWindowManager windowManager;
    private final IInputManager inputManager;
    private final IVirtualDisplayCallback vdCallback = new IVirtualDisplayCallback.Stub() {
        @Override public void onPaused() {}
        @Override public void onResumed() {}
        @Override public void onStopped() {}
    };

    private final Object lock = new Object();
    private int displayId = Display.INVALID_DISPLAY;
    private String displayUniqueId = null;
    private int width;
    private int height;
    private int dpi;
    private int dstStrideBytes;
    private long minFrameIntervalNs;
    private long lastSubmittedNs = 0;
    private boolean closed = false;

    private ImageReader imageReader;
    private StagingBuffer[] stagingBuffers;
    private int nextStagingIndex = 0;
    private final Map<Integer, UhidDevice> uhidDevices = new HashMap<>();

    VirtualWindowSession(int windowId,
                         String packageName,
                         int width,
                         int height,
                         int dpi,
                         int maxFps,
                         IMasDisplayTransport transport) {
        this.windowId = windowId;
        this.packageName = packageName != null ? packageName : "";
        this.width = alignEven(clamp(width, 64, 4096));
        this.height = alignEven(clamp(height, 64, 2160));
        this.dpi = clamp(dpi, 120, 640);
        this.minFrameIntervalNs = maxFps > 0 ? (1_000_000_000L / Math.min(maxFps, 120)) : 0L;
        this.transport = transport;

        this.displayManager = IDisplayManager.Stub.asInterface(ServiceManager.getService("display"));
        this.windowManager = IWindowManager.Stub.asInterface(ServiceManager.getService("window"));
        this.inputManager = IInputManager.Stub.asInterface(ServiceManager.getService("input"));

        this.imageThread = new HandlerThread("mas-win-" + windowId);
        this.imageThread.start();
        this.imageHandler = new Handler(imageThread.getLooper());
    }

    int getDisplayId() {
        synchronized (lock) {
            return displayId;
        }
    }

    int getWidth() {
        synchronized (lock) {
            return width;
        }
    }

    int getHeight() {
        synchronized (lock) {
            return height;
        }
    }

    boolean open(boolean showSoftKeyboard) {
        synchronized (lock) {
            if (closed || displayManager == null) return false;
            if (!allocateCapturePipelineLocked(width, height)) {
                return false;
            }
            final Surface surface = imageReader.getSurface();
            int flags = VD_FLAGS;
            final VirtualDisplayConfig config = new VirtualDisplayConfig.Builder(
                    "mas-" + windowId, width, height, dpi)
                    .setSurface(surface)
                    .setFlags(flags)
                    .build();

            int createdId = createVirtualDisplayCompat(config);
            if (createdId == Display.INVALID_DISPLAY || createdId <= 0) {
                Log.e(TAG, "createVirtualDisplay failed for window #" + windowId);
                releaseCapturePipelineLocked();
                return false;
            }
            displayId = createdId;
            try {
                Object info = displayManager.getDisplayInfo(displayId);
                if (info != null) {
                    java.lang.reflect.Field f = info.getClass().getField("uniqueId");
                    Object val = f.get(info);
                    if (val instanceof String) displayUniqueId = (String) val;
                }
            } catch (Throwable ignored) {}

            configureDisplayWindowingAndIme(displayId, showSoftKeyboard);
            Log.i(TAG, "Opened VirtualDisplay id=" + displayId + " (" + width + "x" + height + "@" + dpi + ") for window #" + windowId);
        }

        if (!packageName.isEmpty()) {
            launchPackage(packageName);
        }
        return true;
    }

    void resize(int newWidth, int newHeight, int newDpi) {
        final int w = alignEven(clamp(newWidth, 64, 4096));
        final int h = alignEven(clamp(newHeight, 64, 2160));
        final int d = newDpi > 0 ? clamp(newDpi, 120, 640) : dpi;

        synchronized (lock) {
            if (closed || displayId == Display.INVALID_DISPLAY) return;
            if (w == width && h == height && d == dpi) return;

            ImageReader oldReader = imageReader;
            StagingBuffer[] oldBuffers = stagingBuffers;
            imageReader = null;
            stagingBuffers = null;

            width = w;
            height = h;
            dpi = d;

            if (!allocateCapturePipelineLocked(w, h)) {
                imageReader = oldReader;
                stagingBuffers = oldBuffers;
                return;
            }

            try {
                displayManager.resizeVirtualDisplay(vdCallback, w, h, d);
                displayManager.setVirtualDisplaySurface(vdCallback, imageReader.getSurface());
            } catch (Throwable t) {
                Log.w(TAG, "resizeVirtualDisplay failed: " + t.getMessage());
            }

            if (oldReader != null) {
                try { oldReader.close(); } catch (Throwable ignored) {}
            }
            if (oldBuffers != null) {
                for (StagingBuffer b : oldBuffers) {
                    if (b != null) b.close();
                }
            }
            Log.i(TAG, "Resized window #" + windowId + " (display " + displayId + ") to " + w + "x" + h);
        }
    }

    void launchPackage(String pkg) {
        if (pkg == null || pkg.isEmpty()) return;
        final int targetDisplay = getDisplayId();
        if (targetDisplay == Display.INVALID_DISPLAY) return;

        try {
            Intent query = new Intent(Intent.ACTION_MAIN);
            query.addCategory(Intent.CATEGORY_LAUNCHER);
            query.setPackage(pkg);

            IPackageManager pm = IPackageManager.Stub.asInterface(ServiceManager.getService("package"));
            Intent launchIntent = null;
            if (pm != null) {
                List<ResolveInfo> list = queryIntentActivitiesCompat(pm, query);
                if (list != null && !list.isEmpty()) {
                    ResolveInfo ri = list.get(0);
                    launchIntent = new Intent(Intent.ACTION_MAIN);
                    launchIntent.addCategory(Intent.CATEGORY_LAUNCHER);
                    launchIntent.setClassName(ri.activityInfo.packageName, ri.activityInfo.name);
                    launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED);
                }
            }
            if (launchIntent == null) {
                launchIntent = new Intent(Intent.ACTION_MAIN);
                launchIntent.addCategory(Intent.CATEGORY_LAUNCHER);
                launchIntent.setPackage(pkg);
                launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            }

            ActivityOptions opts = ActivityOptions.makeBasic();
            opts.setLaunchDisplayId(targetDisplay);

            IActivityTaskManager atm = IActivityTaskManager.Stub.asInterface(ServiceManager.getService("activity_task"));
            if (atm != null) {
                startActivityAsUserCompat(atm, launchIntent, opts.toBundle());
                return;
            }
            IActivityManager am = IActivityManager.Stub.asInterface(ServiceManager.getService("activity"));
            if (am != null) {
                startActivityAsUserCompat(am, launchIntent, opts.toBundle());
            }
        } catch (Throwable t) {
            Log.w(TAG, "launchPackage(" + pkg + ") failed: " + t.getMessage());
        }
    }

    void uhidCreate(int uhidId, int vendorId, int productId, String name, byte[] reportDesc) {
        synchronized (lock) {
            if (closed) return;
            uhidDestroyLocked(uhidId);
            final String uniq = "mas:" + windowId + ":" + uhidId;
            if (displayUniqueId != null && inputManager != null) {
                addUniqueIdAssociationCompat(uniq, displayUniqueId);
            }
            int fd = MasNative.nativeUhidCreate(vendorId, productId, name, uniq, reportDesc);
            if (fd >= 0) {
                uhidDevices.put(uhidId, new UhidDevice(fd, uniq));
            }
        }
    }

    void uhidInput(int uhidId, byte[] report) {
        int fd;
        synchronized (lock) {
            UhidDevice dev = uhidDevices.get(uhidId);
            if (dev == null) return;
            fd = dev.fd;
        }
        MasNative.nativeUhidInput(fd, report);
    }

    void uhidDestroy(int uhidId) {
        synchronized (lock) {
            uhidDestroyLocked(uhidId);
        }
    }

    void close() {
        synchronized (lock) {
            if (closed) return;
            closed = true;

            for (Integer id : uhidDevices.keySet().toArray(new Integer[0])) {
                uhidDestroyLocked(id);
            }
            if (displayId != Display.INVALID_DISPLAY && displayManager != null) {
                try {
                    displayManager.releaseVirtualDisplay(vdCallback);
                } catch (Throwable ignored) {}
                displayId = Display.INVALID_DISPLAY;
            }
            releaseCapturePipelineLocked();
        }
        try {
            transport.unregisterFrameBuffers(windowId);
        } catch (Throwable ignored) {}
        imageThread.quitSafely();
    }

    // MARK: - Frame Capture

    private boolean allocateCapturePipelineLocked(int w, int h) {
        final int stride = ((w * 4) + STRIDE_ALIGN_BYTES - 1) & ~(STRIDE_ALIGN_BYTES - 1);
        final int rawBytes = stride * h;
        final int capacity = (rawBytes + PAGE_SIZE - 1) & ~(PAGE_SIZE - 1);

        StagingBuffer[] bufs = new StagingBuffer[NUM_STAGING_BUFFERS];
        for (int i = 0; i < NUM_STAGING_BUFFERS; i++) {
            int fd = MasNative.nativeCreateMemfd("mas_w" + windowId + "_b" + i, capacity);
            if (fd < 0) {
                for (int j = 0; j < i; j++) bufs[j].close();
                return false;
            }
            long addr = MasNative.nativeMmapReadWrite(fd, capacity);
            if (addr == 0) {
                MasNative.nativeCloseFd(fd);
                for (int j = 0; j < i; j++) bufs[j].close();
                return false;
            }
            try (ParcelFileDescriptor pfd = ParcelFileDescriptor.dup(createFileDescriptor(fd))) {
                transport.registerFrameBuffer(windowId, i, pfd, capacity);
            } catch (Throwable t) {
                Log.e(TAG, "registerFrameBuffer failed: " + t.getMessage());
                MasNative.nativeMunmap(addr, capacity);
                MasNative.nativeCloseFd(fd);
                for (int j = 0; j < i; j++) bufs[j].close();
                return false;
            }
            bufs[i] = new StagingBuffer(i, fd, addr, capacity);
        }

        ImageReader reader = ImageReader.newInstance(w, h, PixelFormat.RGBA_8888, NUM_STAGING_BUFFERS);
        reader.setOnImageAvailableListener(this::onImageAvailable, imageHandler);

        dstStrideBytes = stride;
        stagingBuffers = bufs;
        imageReader = reader;
        nextStagingIndex = 0;
        return true;
    }

    private void releaseCapturePipelineLocked() {
        if (imageReader != null) {
            try { imageReader.close(); } catch (Throwable ignored) {}
            imageReader = null;
        }
        if (stagingBuffers != null) {
            for (StagingBuffer b : stagingBuffers) {
                if (b != null) b.close();
            }
            stagingBuffers = null;
        }
    }

    private void onImageAvailable(ImageReader reader) {
        Image image = null;
        try {
            image = reader.acquireLatestImage();
            if (image == null) return;

            final long nowNs = SystemClock.elapsedRealtimeNanos();
            if (minFrameIntervalNs > 0 && lastSubmittedNs > 0 && (nowNs - lastSubmittedNs) < (minFrameIntervalNs * 3 / 4)) {
                return;
            }

            final StagingBuffer buf;
            final int dstStride;
            final int imgW = image.getWidth();
            final int imgH = image.getHeight();
            synchronized (lock) {
                if (closed || reader != imageReader || stagingBuffers == null) return;
                buf = stagingBuffers[nextStagingIndex];
                nextStagingIndex = (nextStagingIndex + 1) % stagingBuffers.length;
                dstStride = dstStrideBytes;
            }

            final Image.Plane plane = image.getPlanes()[0];
            final ByteBuffer src = plane.getBuffer();
            if (src == null) return;

            final boolean copied = MasNative.nativeCopyRgbaToMapped(
                    src,
                    imgW,
                    imgH,
                    plane.getRowStride(),
                    plane.getPixelStride(),
                    buf.mappedAddr,
                    dstStride,
                    buf.capacity);
            if (!copied) return;

            final long ptsUs = image.getTimestamp() / 1000L;
            lastSubmittedNs = nowNs;
            transport.submitFrame(windowId, buf.index, imgW, imgH, dstStride, Protocol.FMT_RGBA8888, ptsUs);
        } catch (RemoteException re) {
            Log.w(TAG, "submitFrame remote error: " + re.getMessage());
        } catch (Throwable t) {
            Log.w(TAG, "onImageAvailable error: " + t.getMessage());
        } finally {
            if (image != null) {
                try { image.close(); } catch (Throwable ignored) {}
            }
        }
    }

    private void uhidDestroyLocked(int uhidId) {
        UhidDevice dev = uhidDevices.remove(uhidId);
        if (dev != null) {
            MasNative.nativeUhidDestroy(dev.fd);
            if (inputManager != null) {
                removeUniqueIdAssociationCompat(dev.uniq);
            }
        }
    }

    // MARK: - Android 16/17 Framework Compatibility Helpers

    private int createVirtualDisplayCompat(VirtualDisplayConfig config) {
        try {
            for (Method m : displayManager.getClass().getMethods()) {
                if (!m.getName().equals("createVirtualDisplay")) continue;
                Class<?>[] p = m.getParameterTypes();
                if (p.length == 4 && p[0] == VirtualDisplayConfig.class) {
                    Object res = m.invoke(displayManager, config, vdCallback, null, "com.android.shell");
                    if (res instanceof Integer) return (Integer) res;
                } else if (p.length == 5 && p[0] == VirtualDisplayConfig.class) {
                    Object res = m.invoke(displayManager, config, vdCallback, null, null, "com.android.shell");
                    if (res instanceof Integer) return (Integer) res;
                }
            }
        } catch (Throwable t) {
            Log.e(TAG, "createVirtualDisplayCompat failed", t);
        }
        return Display.INVALID_DISPLAY;
    }

    private void configureDisplayWindowingAndIme(int targetDisplayId, boolean showSoftKeyboard) {
        if (windowManager == null) return;
        try {
            // WINDOWING_MODE_FULLSCREEN = 1 (prevents PC freeform sub-windows inside our Mac window).
            Method m = windowManager.getClass().getMethod("setDisplayWindowingMode", int.class, int.class);
            m.invoke(windowManager, targetDisplayId, 1);
        } catch (Throwable t) {
            // Fallback via IActivityTaskManager if moved in newer Android builds.
            try {
                IActivityTaskManager atm = IActivityTaskManager.Stub.asInterface(ServiceManager.getService("activity_task"));
                if (atm != null) {
                    Method m = atm.getClass().getMethod("setDisplayWindowingMode", int.class, int.class);
                    m.invoke(atm, targetDisplayId, 1);
                }
            } catch (Throwable ignored) {}
        }
        try {
            // DISPLAY_IME_POLICY_LOCAL = 0, DISPLAY_IME_POLICY_HIDE = 2
            int policy = showSoftKeyboard ? 0 : 2;
            Method m = windowManager.getClass().getMethod("setDisplayImePolicy", int.class, int.class);
            m.invoke(windowManager, targetDisplayId, policy);
        } catch (Throwable ignored) {}
    }

    private void addUniqueIdAssociationCompat(String uniq, String displayUniqueId) {
        try {
            for (Method m : inputManager.getClass().getMethods()) {
                if (m.getName().equals("addUniqueIdAssociationByDescriptor")
                        || m.getName().equals("addUniqueIdAssociationByPort")
                        || m.getName().equals("addUniqueIdAssociation")) {
                    if (m.getParameterTypes().length == 2) {
                        m.invoke(inputManager, uniq, displayUniqueId);
                        return;
                    }
                }
            }
        } catch (Throwable ignored) {}
    }

    private void removeUniqueIdAssociationCompat(String uniq) {
        try {
            for (Method m : inputManager.getClass().getMethods()) {
                if (m.getName().equals("removeUniqueIdAssociationByDescriptor")
                        || m.getName().equals("removeUniqueIdAssociationByPort")
                        || m.getName().equals("removeUniqueIdAssociation")) {
                    if (m.getParameterTypes().length == 1) {
                        m.invoke(inputManager, uniq);
                        return;
                    }
                }
            }
        } catch (Throwable ignored) {}
    }

    @SuppressWarnings("unchecked")
    private static List<ResolveInfo> queryIntentActivitiesCompat(IPackageManager pm, Intent intent) throws Exception {
        for (Method m : pm.getClass().getMethods()) {
            if (!m.getName().equals("queryIntentActivities")) continue;
            Class<?>[] p = m.getParameterTypes();
            if (p.length == 4 && p[2] == long.class) {
                Object slice = m.invoke(pm, intent, null, 0L, 0);
                if (slice != null) {
                    Method getList = slice.getClass().getMethod("getList");
                    return (List<ResolveInfo>) getList.invoke(slice);
                }
            } else if (p.length == 4 && p[2] == int.class) {
                Object slice = m.invoke(pm, intent, null, 0, 0);
                if (slice != null) {
                    Method getList = slice.getClass().getMethod("getList");
                    return (List<ResolveInfo>) getList.invoke(slice);
                }
            }
        }
        return null;
    }

    private static void startActivityAsUserCompat(Object svc, Intent intent, android.os.Bundle options) throws Exception {
        for (Method m : svc.getClass().getMethods()) {
            if (!m.getName().equals("startActivityAsUser")) continue;
            Class<?>[] p = m.getParameterTypes();
            if (p.length == 11) {
                m.invoke(svc, null, "com.android.shell", null, intent, null, null, null, 0, 0, null, options);
                return;
            } else if (p.length == 12) {
                m.invoke(svc, null, "com.android.shell", null, intent, null, null, null, 0, 0, null, options, 0);
                return;
            }
        }
    }

    private static java.io.FileDescriptor createFileDescriptor(int rawFd) throws Exception {
        java.io.FileDescriptor fd = new java.io.FileDescriptor();
        Method setInt = java.io.FileDescriptor.class.getDeclaredMethod("setInt$", int.class);
        setInt.setAccessible(true);
        setInt.invoke(fd, rawFd);
        return fd;
    }

    private static int clamp(int v, int lo, int hi) {
        return Math.max(lo, Math.min(hi, v));
    }

    private static int alignEven(int v) {
        return v & ~1;
    }
}
