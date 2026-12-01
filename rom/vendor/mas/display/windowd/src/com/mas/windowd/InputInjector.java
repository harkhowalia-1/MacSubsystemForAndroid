/*
 * Mac Android Subsystem - Android InputManager event injection (touch, mouse,
 * hover, scroll, keyboard keycodes, UTF-8 text, and Back) targeted to a
 * specific virtual display ID.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

package com.mas.windowd;

import android.hardware.input.IInputManager;
import android.os.ServiceManager;
import android.os.SystemClock;
import android.util.Log;
import android.view.InputDevice;
import android.view.InputEvent;
import android.view.KeyCharacterMap;
import android.view.KeyEvent;
import android.view.MotionEvent;

import java.util.HashMap;
import java.util.Map;

final class InputInjector {
    private static final String TAG = "MasInputInjector";
    private static final long POINTER_MOUSE = -1L; // 0xFFFFFFFFFFFFFFFF
    private static final int BUTTON_PRIMARY = 1;
    private static final int INJECT_ASYNC = 0;

    private static final int MAX_POINTERS = 10;

    private final IInputManager inputManager;
    private final KeyCharacterMap keyCharMap = KeyCharacterMap.load(KeyCharacterMap.VIRTUAL_KEYBOARD);

    private static final class PointerState {
        final long id;
        final int localId;
        float x;
        float y;
        float pressure;
        boolean up;

        PointerState(long id, int localId) {
            this.id = id;
            this.localId = localId;
        }
    }

    private final Map<Long, PointerState> pointers = new HashMap<>();
    private final MotionEvent.PointerProperties[] pointerProps = new MotionEvent.PointerProperties[MAX_POINTERS];
    private final MotionEvent.PointerCoords[] pointerCoords = new MotionEvent.PointerCoords[MAX_POINTERS];
    private long lastTouchDownMs = 0;

    InputInjector() {
        inputManager = IInputManager.Stub.asInterface(ServiceManager.getService("input"));
        for (int i = 0; i < MAX_POINTERS; i++) {
            pointerProps[i] = new MotionEvent.PointerProperties();
            pointerCoords[i] = new MotionEvent.PointerCoords();
        }
    }

    synchronized void injectTouch(int displayId,
                                  int action,
                                  long pointerId,
                                  int x,
                                  int y,
                                  int width,
                                  int height,
                                  int pressureU16,
                                  int actionButton,
                                  int buttons) {
        if (inputManager == null || width <= 0 || height <= 0) return;

        final long now = SystemClock.uptimeMillis();
        final float fx = Math.max(0f, Math.min(x, width - 1));
        final float fy = Math.max(0f, Math.min(y, height - 1));
        final float pressure = Math.max(0f, Math.min(1f, pressureU16 / 65535.0f));

        // Follow scrcpy's pointer convention: mouse pointer with only primary button
        // (and not hover) maps to touchscreen so Android apps handle drag/scroll naturally.
        final boolean isMouse = (pointerId == POINTER_MOUSE);
        final boolean asMouse = isMouse && (action == MotionEvent.ACTION_HOVER_MOVE
                || (buttons != 0 && buttons != BUTTON_PRIMARY)
                || (actionButton != 0 && actionButton != BUTTON_PRIMARY));
        final int source = asMouse ? InputDevice.SOURCE_MOUSE : InputDevice.SOURCE_TOUCHSCREEN;
        final int toolType = asMouse ? MotionEvent.TOOL_TYPE_MOUSE : MotionEvent.TOOL_TYPE_FINGER;

        if (action == MotionEvent.ACTION_HOVER_MOVE) {
            pointerProps[0].clear();
            pointerProps[0].id = 0;
            pointerProps[0].toolType = MotionEvent.TOOL_TYPE_MOUSE;
            pointerCoords[0].clear();
            pointerCoords[0].x = fx;
            pointerCoords[0].y = fy;
            pointerCoords[0].pressure = 0f;
            MotionEvent ev = MotionEvent.obtain(
                    now, now, MotionEvent.ACTION_HOVER_MOVE, 1,
                    pointerProps, pointerCoords, 0, buttons, 1f, 1f, 0, 0,
                    InputDevice.SOURCE_MOUSE, 0);
            setEventDisplayId(ev, displayId);
            injectEvent(ev);
            ev.recycle();
            return;
        }

        PointerState state = pointers.get(pointerId);
        if (state == null) {
            if (pointers.size() >= MAX_POINTERS) return;
            state = new PointerState(pointerId, allocateLocalId());
            pointers.put(pointerId, state);
        }
        state.x = fx;
        state.y = fy;
        state.pressure = (action == MotionEvent.ACTION_UP) ? 0f : Math.max(pressure, 0.01f);
        state.up = (action == MotionEvent.ACTION_UP);

        int count = 0;
        int actionIndex = 0;
        for (PointerState ps : pointers.values()) {
            if (ps == state) actionIndex = count;
            pointerProps[count].clear();
            pointerProps[count].id = ps.localId;
            pointerProps[count].toolType = toolType;
            pointerCoords[count].clear();
            pointerCoords[count].x = ps.x;
            pointerCoords[count].y = ps.y;
            pointerCoords[count].pressure = ps.pressure;
            pointerCoords[count].size = 1f;
            count++;
        }

        int motionAction = action;
        if (action == MotionEvent.ACTION_DOWN) {
            if (count == 1) {
                lastTouchDownMs = now;
            } else {
                motionAction = MotionEvent.ACTION_POINTER_DOWN | (actionIndex << MotionEvent.ACTION_POINTER_INDEX_SHIFT);
            }
        } else if (action == MotionEvent.ACTION_UP) {
            if (count > 1) {
                motionAction = MotionEvent.ACTION_POINTER_UP | (actionIndex << MotionEvent.ACTION_POINTER_INDEX_SHIFT);
            }
        }

        final int buttonState = asMouse ? buttons : 0;
        MotionEvent ev = MotionEvent.obtain(
                lastTouchDownMs == 0 ? now : lastTouchDownMs,
                now,
                motionAction,
                count,
                pointerProps,
                pointerCoords,
                0,
                buttonState,
                1f,
                1f,
                0,
                0,
                source,
                0);
        setEventDisplayId(ev, displayId);
        injectEvent(ev);
        ev.recycle();

        if (asMouse && actionButton != 0) {
            if (action == MotionEvent.ACTION_DOWN) {
                MotionEvent press = MotionEvent.obtain(
                        lastTouchDownMs == 0 ? now : lastTouchDownMs, now,
                        MotionEvent.ACTION_BUTTON_PRESS, count,
                        pointerProps, pointerCoords, 0, buttons, 1f, 1f, 0, 0, source, 0);
                press.setActionButton(actionButton);
                setEventDisplayId(press, displayId);
                injectEvent(press);
                press.recycle();
            } else if (action == MotionEvent.ACTION_UP) {
                MotionEvent rel = MotionEvent.obtain(
                        lastTouchDownMs == 0 ? now : lastTouchDownMs, now,
                        MotionEvent.ACTION_BUTTON_RELEASE, count,
                        pointerProps, pointerCoords, 0, buttons, 1f, 1f, 0, 0, source, 0);
                rel.setActionButton(actionButton);
                setEventDisplayId(rel, displayId);
                injectEvent(rel);
                rel.recycle();
            }
        }

        if (state.up) {
            pointers.remove(pointerId);
        }
    }

    synchronized void injectScroll(int displayId,
                                   int x,
                                   int y,
                                   int width,
                                   int height,
                                   short hScrollI16,
                                   short vScrollI16,
                                   int buttons) {
        if (inputManager == null || width <= 0 || height <= 0) return;
        final long now = SystemClock.uptimeMillis();
        final float h = (hScrollI16 / 32768.0f) * 16.0f;
        final float v = (vScrollI16 / 32768.0f) * 16.0f;

        pointerProps[0].clear();
        pointerProps[0].id = 0;
        pointerProps[0].toolType = MotionEvent.TOOL_TYPE_MOUSE;
        pointerCoords[0].clear();
        pointerCoords[0].x = Math.max(0f, Math.min(x, width - 1));
        pointerCoords[0].y = Math.max(0f, Math.min(y, height - 1));
        pointerCoords[0].setAxisValue(MotionEvent.AXIS_HSCROLL, h);
        pointerCoords[0].setAxisValue(MotionEvent.AXIS_VSCROLL, v);

        MotionEvent ev = MotionEvent.obtain(
                now, now, MotionEvent.ACTION_SCROLL, 1,
                pointerProps, pointerCoords, 0, buttons, 1f, 1f, 0, 0,
                InputDevice.SOURCE_MOUSE, 0);
        setEventDisplayId(ev, displayId);
        injectEvent(ev);
        ev.recycle();
    }

    void injectKey(int displayId, int action, int keycode, int repeatCount, int metaState) {
        if (inputManager == null) return;
        final long now = SystemClock.uptimeMillis();
        KeyEvent ev = new KeyEvent(
                now, now,
                action == 0 ? KeyEvent.ACTION_DOWN : KeyEvent.ACTION_UP,
                keycode,
                repeatCount,
                metaState,
                KeyCharacterMap.VIRTUAL_KEYBOARD,
                0,
                0,
                InputDevice.SOURCE_KEYBOARD);
        setEventDisplayId(ev, displayId);
        injectEvent(ev);
    }

    void injectText(int displayId, String text) {
        if (inputManager == null || text == null || text.isEmpty()) return;
        final char[] chars = text.toCharArray();
        final KeyEvent[] events = keyCharMap.getEvents(chars);
        if (events != null) {
            for (KeyEvent ev : events) {
                setEventDisplayId(ev, displayId);
                injectEvent(ev);
            }
            return;
        }
        // Fallback: character-by-character so a single unsupported char doesn't drop ASCII siblings.
        for (int i = 0; i < chars.length; i++) {
            KeyEvent[] one = keyCharMap.getEvents(new char[]{chars[i]});
            if (one != null) {
                for (KeyEvent ev : one) {
                    setEventDisplayId(ev, displayId);
                    injectEvent(ev);
                }
            }
        }
    }

    void injectCopyOrCut(int displayId, boolean cut) {
        int code = cut ? KeyEvent.KEYCODE_CUT : KeyEvent.KEYCODE_COPY;
        injectKey(displayId, 0, code, 0, 0);
        injectKey(displayId, 1, code, 0, 0);
    }

    private int allocateLocalId() {
        for (int id = 0; id < MAX_POINTERS; id++) {
            boolean used = false;
            for (PointerState ps : pointers.values()) {
                if (ps.localId == id) {
                    used = true;
                    break;
                }
            }
            if (!used) return id;
        }
        return 0;
    }

    private void setEventDisplayId(InputEvent ev, int displayId) {
        try {
            ev.setDisplayId(displayId);
        } catch (Throwable t) {
            Log.w(TAG, "setDisplayId failed", t);
        }
    }

    private void injectEvent(InputEvent ev) {
        try {
            inputManager.injectInputEvent(ev, INJECT_ASYNC);
        } catch (Throwable t) {
            Log.w(TAG, "injectInputEvent failed: " + t.getMessage());
        }
    }
}
