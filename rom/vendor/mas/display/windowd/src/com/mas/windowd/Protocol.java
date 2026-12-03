/*
 * Mac Android Subsystem - Little-endian wire protocol constants & framing
 * matching `core/protocol/mas_display_protocol.h`.
 *
 * Licensed under the GNU General Public License v3 or later.
 */

package com.mas.windowd;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;

final class Protocol {
    static final int MAGIC = 0x4D415344; // 'MASD'
    static final short VERSION = 1;
    static final int HEADER_SIZE = 24;

    static final int FMT_RGBA8888 = 1;

    static final int OPEN_FLAG_SHOW_SOFT_KBD = 1 << 0;
    static final int OPEN_FLAG_SYSTEM_DECOR = 1 << 1;

    static final int ORIENT_UNSPECIFIED = 0;
    static final int ORIENT_PORTRAIT = 1;
    static final int ORIENT_LANDSCAPE = 2;

    // Host -> Guest
    static final int MSG_PING = 0x0001;
    static final int MSG_OPEN_WINDOW = 0x0002;
    static final int MSG_CLOSE_WINDOW = 0x0003;
    static final int MSG_RESIZE_WINDOW = 0x0004;
    static final int MSG_RELEASE_FRAME_SLOT = 0x0005;
    static final int MSG_INJECT_TOUCH = 0x0006;
    static final int MSG_INJECT_SCROLL = 0x0007;
    static final int MSG_INJECT_KEY = 0x0008;
    static final int MSG_INJECT_TEXT = 0x0009;
    static final int MSG_SET_CLIPBOARD = 0x000A;
    static final int MSG_REQUEST_COPY = 0x000B;
    static final int MSG_UHID_CREATE = 0x000C;
    static final int MSG_UHID_INPUT = 0x000D;
    static final int MSG_UHID_DESTROY = 0x000E;
    static final int MSG_START_APP = 0x000F;
    static final int MSG_BACK_OR_SCREEN_ON = 0x0010;

    // Guest -> Host
    static final int MSG_PONG = 0x0081;
    static final int MSG_WINDOW_OPENED = 0x0082;
    static final int MSG_WINDOW_CLOSED = 0x0083;
    static final int MSG_CLIPBOARD_CHANGED = 0x0086;
    static final int MSG_ORIENTATION_CHANGED = 0x0087;

    private Protocol() {}

    static byte[] buildPacket(int msgType, int windowId, int seq, byte[] payload) {
        final int plen = payload != null ? payload.length : 0;
        ByteBuffer buf = ByteBuffer.allocate(HEADER_SIZE + plen).order(ByteOrder.LITTLE_ENDIAN);
        buf.putInt(MAGIC);
        buf.putShort(VERSION);
        buf.putShort((short) (msgType & 0xFFFF));
        buf.putInt(windowId);
        buf.putInt(0); // flags
        buf.putInt(plen);
        buf.putInt(seq);
        if (plen > 0) buf.put(payload);
        return buf.array();
    }

    static byte[] buildWindowOpened(int windowId, int seq, int displayId, int width, int height, int status) {
        ByteBuffer p = ByteBuffer.allocate(16).order(ByteOrder.LITTLE_ENDIAN);
        p.putInt(displayId);
        p.putInt(width);
        p.putInt(height);
        p.putInt(status);
        return buildPacket(MSG_WINDOW_OPENED, windowId, seq, p.array());
    }

    static byte[] buildWindowClosed(int windowId, int seq, int reason) {
        ByteBuffer p = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN);
        p.putInt(reason);
        return buildPacket(MSG_WINDOW_CLOSED, windowId, seq, p.array());
    }

    static byte[] buildClipboardChanged(int windowId, int seq, String text) {
        byte[] utf8 = text != null ? text.getBytes(StandardCharsets.UTF_8) : new byte[0];
        return buildPacket(MSG_CLIPBOARD_CHANGED, windowId, seq, utf8);
    }

    static byte[] buildOrientationChanged(int windowId, int seq, int orientation) {
        ByteBuffer p = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN);
        p.putInt(orientation);
        return buildPacket(MSG_ORIENTATION_CHANGED, windowId, seq, p.array());
    }
}
