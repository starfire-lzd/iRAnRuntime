// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import java.io.DataInputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;

/** Panel messages encoded by the shared HostLink protocol schema. */
final class PanelCodec {
    enum Type { TOUCH, POWER, FOCUS, SENSOR_RATE, FRAME }

    static final class Event {
        final Type type;
        final int width, height;
        final HostLinkProtocol.EditorState editor;

        Event(Type type, int width, int height) {
            this.type = type;
            this.width = width;
            this.height = height;
            this.editor = null;
        }

        Event(int session, int display, HostLinkProtocol.EditorState editor) {
            this.type = Type.FOCUS;
            this.width = session;
            this.height = display;
            this.editor = editor;
        }
    }

    private final byte[] header = new byte[HostLinkProtocol.PANEL_OUTPUT_BYTES];
    private final byte[] discard = new byte[65536];

    Event read(DataInputStream stream) throws IOException {
        stream.readFully(header);
        try {
            HostLinkProtocol.PanelOutput fields = HostLinkProtocol.readPanelOutput(header, 0, header.length);
            int magic = fields.magic, width = fields.width, height = fields.height;
            if (magic == HostLinkProtocol.POWER_MAGIC) {
                HostLinkProtocol.PanelPower value = HostLinkProtocol.readPanelPower(header, 0, header.length);
                return new Event(Type.POWER, value.powered, value.frameRate);
            }
            if (magic == HostLinkProtocol.FOCUS_MAGIC) {
                int length = fields.sequence;
                if (length < 0 || length > 1048576) throw new IllegalArgumentException("editor state length");
                byte[] packet = java.util.Arrays.copyOf(header, header.length + length);
                stream.readFully(packet, header.length, length);
                HostLinkProtocol.PanelFocus value = HostLinkProtocol.readPanelFocus(packet, 0, packet.length);
                if (value.display < 0 || value.display > 1) throw new IllegalArgumentException("editor display");
                HostLinkProtocol.EditorState editor = value.session == 0 ? null
                        : HostLinkProtocol.readEditorState(value.data, 0, value.data.length);
                if (editor != null && (editor.flags & 2) != 0) editor.text = new byte[0];
                return new Event(value.session, value.display, editor);
            }
            if (magic == HostLinkProtocol.SENSOR_RATE_MAGIC) {
                HostLinkProtocol.PanelSensorRate value = HostLinkProtocol.readPanelSensorRate(header, 0, header.length);
                return new Event(Type.SENSOR_RATE, value.sensor, value.interval);
            }
            if (magic != HostLinkProtocol.FRAME_MAGIC) throw new IllegalArgumentException("unknown panel message");
            HostLinkProtocol.PanelFrame frame = new HostLinkProtocol.PanelFrame();
            frame.magic = magic;
            frame.width = width;
            frame.height = height;
            frame.sequence = fields.sequence;
            int remaining = HostLinkProtocol.sizePanelFrame(frame) - header.length;
            // A frame may already be in flight when the control-only request arrives.
            while (remaining > 0) {
                int count = Math.min(remaining, discard.length);
                stream.readFully(discard, 0, count);
                remaining -= count;
            }
            return new Event(Type.FRAME, width, height);
        } catch (IllegalArgumentException error) {
            throw new IOException("invalid native panel packet", error);
        }
    }

    static byte[] controlOnly() {
        HostLinkProtocol.PanelControl value = new HostLinkProtocol.PanelControl();
        value.magic = HostLinkProtocol.NO_PICTURES_MAGIC;
        value.version = 2;
        value.enabled = 1;
        return HostLinkProtocol.writePanelControl(value);
    }

    static byte[] utf8(CharSequence text) {
        return text.toString().getBytes(StandardCharsets.UTF_8);
    }

    static byte[] range(int first, int second) {
        HostLinkProtocol.EditorRange value = new HostLinkProtocol.EditorRange();
        value.first = first;
        value.second = second;
        return HostLinkProtocol.writeEditorRange(value);
    }

    static byte[] text(int session, int operation, byte[] data) {
        HostLinkProtocol.PanelText value = new HostLinkProtocol.PanelText();
        value.magic = HostLinkProtocol.TEXT_MAGIC;
        value.session = session;
        value.operation = operation;
        value.text = data;
        value.length = data.length;
        return HostLinkProtocol.writePanelText(value);
    }

    static byte[] touch(int finger, int phase, float x, float y) {
        HostLinkProtocol.PanelTouch value = new HostLinkProtocol.PanelTouch();
        value.magic = HostLinkProtocol.TOUCH_MAGIC;
        value.finger = finger;
        value.phase = phase;
        value.x = x;
        value.y = y;
        return HostLinkProtocol.writePanelTouch(value);
    }
}
