/*
 * Mac Android Subsystem - Persistent `mas-windowd` daemon entrypoint.
 *
 * Connects to `vendor.mas.display.IMasDisplayTransport/default`, multiplexes
 * per-window VirtualDisplays (`VirtualWindowSession`), injects input via
 * `InputInjector`, syncs clipboard bidirectionally, and pushes app orientation
 * changes to macOS windows without ADB polling.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

package com.mas.windowd;

import android.app.ActivityManager;
import android.app.IActivityTaskManager;
import android.app.TaskStackListener;
import android.content.ClipData;
import android.content.IClipboard;
import android.content.IOnPrimaryClipChangedListener;
import android.content.pm.ActivityInfo;
import android.os.IBinder;
import android.os.Looper;
import android.os.RemoteException;
import android.os.ServiceManager;
import android.util.Log;

import vendor.mas.display.IMasDisplayCallback;
import vendor.mas.display.IMasDisplayTransport;

import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicInteger;

public final class MasWindowDaemon {
    private static final String TAG = "MasWindowDaemon";
    private static final String TRANSPORT_SERVICE = "vendor.mas.display.IMasDisplayTransport/default";

    private final InputInjector inputInjector = new InputInjector();
    private final Map<Integer, VirtualWindowSession> sessions = new ConcurrentHashMap<>();
    private final Map<Integer, Integer> lastOrientation = new ConcurrentHashMap<>();
    private final AtomicInteger txSeq = new AtomicInteger(1);

    private volatile IMasDisplayTransport transport;
    private volatile String lastHostClipboard = "";
    private IClipboard clipboard;

    public static void main(String[] args) {
        Looper.prepareMainLooper();
        Log.i(TAG, "Starting mas-windowd (raw SHM virtual display daemon)");
        MasWindowDaemon daemon = new MasWindowDaemon();
        daemon.start();
        Looper.loop();
    }

    private void start() {
        setupClipboardListener();
        setupTaskOrientationListener();
        Thread connector = new Thread(this::connectLoop, "mas-windowd-connect");
        connector.setDaemon(true);
        connector.start();
    }

    private void connectLoop() {
        while (true) {
            try {
                IBinder binder = ServiceManager.waitForService(TRANSPORT_SERVICE);
                if (binder == null) {
                    Thread.sleep(500);
                    continue;
                }
                IMasDisplayTransport svc = IMasDisplayTransport.Stub.asInterface(binder);
                final Object deathLock = new Object();
                final boolean[] dead = new boolean[]{false};
                binder.linkToDeath(() -> {
                    Log.w(TAG, "Transport service died; tearing down active windows");
                    closeAllWindows();
                    synchronized (deathLock) {
                        dead[0] = true;
                        deathLock.notifyAll();
                    }
                }, 0);

                transport = svc;
                svc.registerCallback(callback);
                Log.i(TAG, "Connected to " + TRANSPORT_SERVICE);

                synchronized (deathLock) {
                    while (!dead[0]) {
                        deathLock.wait();
                    }
                }
            } catch (Throwable t) {
                Log.w(TAG, "Transport connection error: " + t.getMessage());
                closeAllWindows();
                try { Thread.sleep(500); } catch (InterruptedException ignored) {}
            }
        }
    }

    private final IMasDisplayCallback callback = new IMasDisplayCallback.Stub() {
        @Override
        public void onHostPacket(byte[] raw) {
            if (raw == null || raw.length < Protocol.HEADER_SIZE) return;
            ByteBuffer buf = ByteBuffer.wrap(raw).order(ByteOrder.LITTLE_ENDIAN);
            int magic = buf.getInt();
            short version = buf.getShort();
            int msgType = buf.getShort() & 0xFFFF;
            int windowId = buf.getInt();
            /* int flags = */ buf.getInt();
            int payloadLen = buf.getInt();
            int seq = buf.getInt();
            if (magic != Protocol.MAGIC || version != Protocol.VERSION) return;
            if (payloadLen < 0 || Protocol.HEADER_SIZE + payloadLen > raw.length) return;

            handlePacket(msgType, windowId, seq, buf, payloadLen);
        }

        @Override
        public void onHostDisconnected() {
            Log.i(TAG, "macOS host disconnected; closing all virtual displays");
            closeAllWindows();
        }

        @Override
        public int getInterfaceVersion() {
            return IMasDisplayCallback.VERSION;
        }

        @Override
        public String getInterfaceHash() {
            return IMasDisplayCallback.HASH;
        }
    };

    private void handlePacket(int msgType, int windowId, int seq, ByteBuffer payload, int payloadLen) {
        switch (msgType) {
            case Protocol.MSG_OPEN_WINDOW: {
                if (payloadLen < 20) return;
                int w = payload.getInt();
                int h = payload.getInt();
                int dpi = payload.getInt();
                int maxFps = payload.getInt();
                int openFlags = payload.getInt();
                String pkg = "";
                if (payloadLen > 20) {
                    byte[] pkgBytes = new byte[payloadLen - 20];
                    payload.get(pkgBytes);
                    pkg = new String(pkgBytes, StandardCharsets.UTF_8);
                }
                openWindow(windowId, seq, w, h, dpi, maxFps, openFlags, pkg);
                break;
            }
            case Protocol.MSG_CLOSE_WINDOW: {
                closeWindow(windowId);
                break;
            }
            case Protocol.MSG_RESIZE_WINDOW: {
                if (payloadLen < 12) return;
                int w = payload.getInt();
                int h = payload.getInt();
                int dpi = payload.getInt();
                VirtualWindowSession s = sessions.get(windowId);
                if (s != null) s.resize(w, h, dpi);
                break;
            }
            case Protocol.MSG_START_APP: {
                byte[] pkgBytes = new byte[payloadLen];
                payload.get(pkgBytes);
                String pkg = new String(pkgBytes, StandardCharsets.UTF_8);
                VirtualWindowSession s = sessions.get(windowId);
                if (s != null) s.launchPackage(pkg);
                break;
            }
            case Protocol.MSG_INJECT_TOUCH: {
                if (payloadLen < 36) return;
                VirtualWindowSession s = sessions.get(windowId);
                if (s == null) return;
                int action = payload.get() & 0xFF;
                payload.get(); // reserved0
                int pressureU16 = payload.getShort() & 0xFFFF;
                payload.getInt(); // reserved1
                long pointerId = payload.getLong();
                int x = payload.getInt();
                int y = payload.getInt();
                int width = payload.getShort() & 0xFFFF;
                int height = payload.getShort() & 0xFFFF;
                int actionButton = payload.getInt();
                int buttons = payload.getInt();
                inputInjector.injectTouch(s.getDisplayId(), action, pointerId, x, y,
                        width, height, pressureU16, actionButton, buttons);
                break;
            }
            case Protocol.MSG_INJECT_SCROLL: {
                if (payloadLen < 20) return;
                VirtualWindowSession s = sessions.get(windowId);
                if (s == null) return;
                int x = payload.getInt();
                int y = payload.getInt();
                int width = payload.getShort() & 0xFFFF;
                int height = payload.getShort() & 0xFFFF;
                short hScroll = payload.getShort();
                short vScroll = payload.getShort();
                int buttons = payload.getInt();
                inputInjector.injectScroll(s.getDisplayId(), x, y, width, height, hScroll, vScroll, buttons);
                break;
            }
            case Protocol.MSG_INJECT_KEY: {
                if (payloadLen < 16) return;
                VirtualWindowSession s = sessions.get(windowId);
                if (s == null) return;
                int action = payload.get() & 0xFF;
                payload.position(payload.position() + 3);
                int keycode = payload.getInt();
                int repeat = payload.getInt();
                int meta = payload.getInt();
                inputInjector.injectKey(s.getDisplayId(), action, keycode, repeat, meta);
                break;
            }
            case Protocol.MSG_INJECT_TEXT: {
                VirtualWindowSession s = sessions.get(windowId);
                if (s == null || payloadLen == 0) return;
                byte[] textBytes = new byte[payloadLen];
                payload.get(textBytes);
                inputInjector.injectText(s.getDisplayId(), new String(textBytes, StandardCharsets.UTF_8));
                break;
            }
            case Protocol.MSG_BACK_OR_SCREEN_ON: {
                if (payloadLen < 1) return;
                VirtualWindowSession s = sessions.get(windowId);
                if (s == null) return;
                int action = payload.get() & 0xFF;
                inputInjector.injectKey(s.getDisplayId(), action, android.view.KeyEvent.KEYCODE_BACK, 0, 0);
                break;
            }
            case Protocol.MSG_SET_CLIPBOARD: {
                if (payloadLen < 12) return;
                /* long cseq = */ payload.getLong();
                boolean paste = (payload.get() != 0);
                payload.position(payload.position() + 3);
                byte[] textBytes = new byte[payloadLen - 12];
                payload.get(textBytes);
                String text = new String(textBytes, StandardCharsets.UTF_8);
                setAndroidClipboard(text);
                if (paste) {
                    VirtualWindowSession s = sessions.get(windowId);
                    if (s != null) {
                        inputInjector.injectKey(s.getDisplayId(), 0, android.view.KeyEvent.KEYCODE_PASTE, 0, 0);
                        inputInjector.injectKey(s.getDisplayId(), 1, android.view.KeyEvent.KEYCODE_PASTE, 0, 0);
                    }
                }
                break;
            }
            case Protocol.MSG_REQUEST_COPY: {
                if (payloadLen < 1) return;
                boolean cut = (payload.get() != 0);
                VirtualWindowSession s = sessions.get(windowId);
                if (s != null) {
                    inputInjector.injectCopyOrCut(s.getDisplayId(), cut);
                }
                break;
            }
            case Protocol.MSG_UHID_CREATE: {
                if (payloadLen < 12) return;
                VirtualWindowSession s = sessions.get(windowId);
                if (s == null) return;
                int uhidId = payload.getShort() & 0xFFFF;
                int vendorId = payload.getShort() & 0xFFFF;
                int productId = payload.getShort() & 0xFFFF;
                int nameLen = payload.getShort() & 0xFFFF;
                int descLen = payload.getShort() & 0xFFFF;
                payload.getShort(); // reserved
                if (12 + nameLen + descLen > payloadLen) return;
                byte[] nameBytes = new byte[nameLen];
                payload.get(nameBytes);
                byte[] descBytes = new byte[descLen];
                payload.get(descBytes);
                s.uhidCreate(uhidId, vendorId, productId, new String(nameBytes, StandardCharsets.UTF_8), descBytes);
                break;
            }
            case Protocol.MSG_UHID_INPUT: {
                if (payloadLen < 4) return;
                VirtualWindowSession s = sessions.get(windowId);
                if (s == null) return;
                int uhidId = payload.getShort() & 0xFFFF;
                int reportLen = payload.getShort() & 0xFFFF;
                if (4 + reportLen > payloadLen) return;
                byte[] report = new byte[reportLen];
                payload.get(report);
                s.uhidInput(uhidId, report);
                break;
            }
            case Protocol.MSG_UHID_DESTROY: {
                if (payloadLen < 2) return;
                VirtualWindowSession s = sessions.get(windowId);
                if (s == null) return;
                int uhidId = payload.getShort() & 0xFFFF;
                s.uhidDestroy(uhidId);
                break;
            }
            default:
                break;
        }
    }

    private void openWindow(int windowId, int seq, int width, int height, int dpi, int maxFps,
                            int openFlags, String pkg) {
        IMasDisplayTransport svc = transport;
        if (svc == null) return;

        closeWindow(windowId);
        VirtualWindowSession session = new VirtualWindowSession(windowId, pkg, width, height, dpi, maxFps, svc);
        boolean showSoftKbd = (openFlags & Protocol.OPEN_FLAG_SHOW_SOFT_KBD) != 0;
        if (session.open(showSoftKbd)) {
            sessions.put(windowId, session);
            sendToHost(Protocol.buildWindowOpened(
                    windowId, seq, session.getDisplayId(), session.getWidth(), session.getHeight(), 0));
        } else {
            session.close();
            sendToHost(Protocol.buildWindowOpened(windowId, seq, 0, 0, 0, -1));
        }
    }

    private void closeWindow(int windowId) {
        VirtualWindowSession old = sessions.remove(windowId);
        lastOrientation.remove(windowId);
        if (old != null) {
            old.close();
        }
    }

    private void closeAllWindows() {
        for (Integer id : sessions.keySet().toArray(new Integer[0])) {
            closeWindow(id);
        }
    }

    private void sendToHost(byte[] packet) {
        IMasDisplayTransport svc = transport;
        if (svc == null) return;
        try {
            svc.sendPacket(packet);
        } catch (RemoteException re) {
            Log.w(TAG, "sendPacket failed: " + re.getMessage());
        }
    }

    // MARK: - Bidirectional Clipboard Sync

    private void setupClipboardListener() {
        try {
            clipboard = IClipboard.Stub.asInterface(ServiceManager.getService("clipboard"));
            if (clipboard == null) return;
            IOnPrimaryClipChangedListener listener = new IOnPrimaryClipChangedListener.Stub() {
                @Override
                public void dispatchPrimaryClipChanged() {
                    String text = getAndroidClipboard();
                    if (text != null && !text.equals(lastHostClipboard)) {
                        lastHostClipboard = text;
                        sendToHost(Protocol.buildClipboardChanged(0, txSeq.getAndIncrement(), text));
                    }
                }
            };
            addClipboardListenerCompat(listener);
        } catch (Throwable t) {
            Log.w(TAG, "setupClipboardListener failed: " + t.getMessage());
        }
    }

    private void addClipboardListenerCompat(IOnPrimaryClipChangedListener listener) throws Exception {
        for (Method m : clipboard.getClass().getMethods()) {
            if (!m.getName().equals("addPrimaryClipChangedListener")) continue;
            Class<?>[] p = m.getParameterTypes();
            if (p.length == 5) {
                m.invoke(clipboard, listener, "com.android.shell", null, 0, 0);
                return;
            } else if (p.length == 4) {
                m.invoke(clipboard, listener, "com.android.shell", null, 0);
                return;
            } else if (p.length == 3) {
                m.invoke(clipboard, listener, "com.android.shell", 0);
                return;
            }
        }
    }

    private String getAndroidClipboard() {
        if (clipboard == null) return null;
        try {
            ClipData clip = null;
            for (Method m : clipboard.getClass().getMethods()) {
                if (!m.getName().equals("getPrimaryClip")) continue;
                Class<?>[] p = m.getParameterTypes();
                if (p.length == 4) {
                    clip = (ClipData) m.invoke(clipboard, "com.android.shell", null, 0, 0);
                    break;
                } else if (p.length == 3) {
                    clip = (ClipData) m.invoke(clipboard, "com.android.shell", null, 0);
                    break;
                } else if (p.length == 2) {
                    clip = (ClipData) m.invoke(clipboard, "com.android.shell", 0);
                    break;
                }
            }
            if (clip != null && clip.getItemCount() > 0) {
                CharSequence cs = clip.getItemAt(0).getText();
                if (cs != null) return cs.toString();
            }
        } catch (Throwable ignored) {}
        return null;
    }

    private void setAndroidClipboard(String text) {
        if (clipboard == null || text == null) return;
        lastHostClipboard = text;
        ClipData clip = ClipData.newPlainText("mas", text);
        try {
            for (Method m : clipboard.getClass().getMethods()) {
                if (!m.getName().equals("setPrimaryClip")) continue;
                Class<?>[] p = m.getParameterTypes();
                if (p.length == 5) {
                    m.invoke(clipboard, clip, "com.android.shell", null, 0, 0);
                    return;
                } else if (p.length == 4) {
                    m.invoke(clipboard, clip, "com.android.shell", null, 0);
                    return;
                } else if (p.length == 3) {
                    m.invoke(clipboard, clip, "com.android.shell", 0);
                    return;
                }
            }
        } catch (Throwable t) {
            Log.w(TAG, "setAndroidClipboard failed: " + t.getMessage());
        }
    }

    // MARK: - Instant App Orientation Tracking (replaces 2s dumpsys polling)

    private void setupTaskOrientationListener() {
        try {
            IActivityTaskManager atm = IActivityTaskManager.Stub.asInterface(ServiceManager.getService("activity_task"));
            if (atm == null) return;
            atm.registerTaskStackListener(new TaskStackListener() {
                @Override
                public void onActivityRequestedOrientationChanged(int taskId, int requestedOrientation) {
                    notifyOrientationForTask(atm, taskId, requestedOrientation);
                }

                @Override
                public void onTaskMovedToFront(ActivityManager.RunningTaskInfo taskInfo) {
                    if (taskInfo != null && taskInfo.topActivityInfo != null) {
                        pushOrientationForDisplay(taskInfo.displayId, taskInfo.topActivityInfo.screenOrientation);
                    }
                }
            });
        } catch (Throwable t) {
            Log.w(TAG, "setupTaskOrientationListener failed: " + t.getMessage());
        }
    }

    private void notifyOrientationForTask(IActivityTaskManager atm, int taskId, int requestedOrientation) {
        try {
            for (VirtualWindowSession s : sessions.values()) {
                int dispId = s.getDisplayId();
                if (dispId <= 0) continue;
                List<ActivityManager.RunningTaskInfo> tasks = atm.getTasks(10, false, false, dispId);
                if (tasks == null) continue;
                for (ActivityManager.RunningTaskInfo ti : tasks) {
                    if (ti.taskId == taskId && ti.displayId == dispId) {
                        pushOrientationForDisplay(dispId, requestedOrientation);
                        return;
                    }
                }
            }
        } catch (Throwable ignored) {}
    }

    private void pushOrientationForDisplay(int displayId, int screenOrientation) {
        int mapped = Protocol.ORIENT_UNSPECIFIED;
        switch (screenOrientation) {
            case ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE:
            case ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE:
            case ActivityInfo.SCREEN_ORIENTATION_USER_LANDSCAPE:
            case ActivityInfo.SCREEN_ORIENTATION_REVERSE_LANDSCAPE:
                mapped = Protocol.ORIENT_LANDSCAPE;
                break;
            case ActivityInfo.SCREEN_ORIENTATION_PORTRAIT:
            case ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT:
            case ActivityInfo.SCREEN_ORIENTATION_USER_PORTRAIT:
            case ActivityInfo.SCREEN_ORIENTATION_REVERSE_PORTRAIT:
                mapped = Protocol.ORIENT_PORTRAIT;
                break;
            default:
                mapped = Protocol.ORIENT_UNSPECIFIED;
                break;
        }
        for (VirtualWindowSession s : sessions.values()) {
            if (s.getDisplayId() == displayId) {
                Integer prev = lastOrientation.put(s.windowId, mapped);
                if (prev == null || prev != mapped) {
                    sendToHost(Protocol.buildOrientationChanged(s.windowId, txSeq.getAndIncrement(), mapped));
                }
                return;
            }
        }
    }
}
