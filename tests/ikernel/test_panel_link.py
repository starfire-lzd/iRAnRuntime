#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""面板协议、设备复用与 UDS 重连的宿主回归。"""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
JAVA = ROOT / 'app/src/main/java/dev/iosruntime/ikernel'


@unittest.skipUnless(shutil.which('javac') and shutil.which('java'), '需要 JDK')
class PanelLinkTest(unittest.TestCase):
    def test_codec_and_reconnect(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary)
            protocol = output / 'HostLinkProtocol.java'
            subprocess.run([sys.executable, str(ROOT / 'scripts/generate-protocol.py'),
                            '--schema', str(ROOT / 'scripts/hostlink-protocol.json'),
                            '--schema', str(ROOT / 'scripts/hostlink-panel.json'),
                            '--java', str(protocol)], check=True)
            address = output / 'LocalSocketAddress.java'
            address.write_text(r'''package android.net;
public final class LocalSocketAddress {
    public enum Namespace { FILESYSTEM }
    final String name;
    public LocalSocketAddress(String name, Namespace namespace) { this.name = name; }
}
''')
            local = output / 'LocalSocket.java'
            local.write_text(r'''package android.net;
import java.io.*;
import java.net.*;
import java.nio.*;
import java.nio.channels.*;
public final class LocalSocket implements AutoCloseable {
    private final SocketChannel channel;
    public LocalSocket() throws IOException { channel = SocketChannel.open(StandardProtocolFamily.UNIX); }
    public void connect(LocalSocketAddress address) throws IOException {
        channel.connect(UnixDomainSocketAddress.of(address.name));
    }
    public InputStream getInputStream() {
        return new InputStream() {
            public int read() throws IOException { byte[] b = new byte[1]; return read(b) < 0 ? -1 : b[0] & 255; }
            public int read(byte[] b, int offset, int length) throws IOException {
                return channel.read(ByteBuffer.wrap(b, offset, length));
            }
        };
    }
    public OutputStream getOutputStream() {
        return new OutputStream() {
            public void write(int b) throws IOException { write(new byte[]{(byte)b}); }
            public void write(byte[] b, int offset, int length) throws IOException {
                ByteBuffer buffer = ByteBuffer.wrap(b, offset, length);
                while (buffer.hasRemaining()) channel.write(buffer);
            }
        };
    }
    public void shutdownInput() throws IOException { channel.shutdownInput(); }
    public void close() throws IOException { channel.close(); }
}
''')
            harness = output / 'PanelLinkCheck.java' 
            harness.write_text(r'''
package dev.iosruntime.ikernel;
import java.io.*;
import java.net.*;
import java.nio.*;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.*;

public class PanelLinkCheck {
    static void check(boolean ok) { if (!ok) throw new AssertionError(); }
    static byte[] message(int magic, int a, int b) {
        return ByteBuffer.allocate(16).order(ByteOrder.LITTLE_ENDIAN)
                .putInt(magic).putInt(a).putInt(b).putInt(0).array();
    }
    static byte[] focus(int session, int display, String text) {
        HostLinkProtocol.EditorState state = new HostLinkProtocol.EditorState();
        state.flags = 1; state.keyboardType = 7; state.returnKeyType = 6;
        state.selectionStart = state.selectionEnd = text.length();
        state.markedStart = state.markedEnd = -1;
        state.text = PanelCodec.utf8(text); state.length = state.text.length;
        HostLinkProtocol.PanelFocus focus = new HostLinkProtocol.PanelFocus();
        focus.magic = HostLinkProtocol.FOCUS_MAGIC; focus.session = session; focus.display = display;
        focus.data = session == 0 ? new byte[0] : HostLinkProtocol.writeEditorState(state);
        focus.length = focus.data.length;
        return HostLinkProtocol.writePanelFocus(focus);
    }
    static ByteBuffer fields(byte[] bytes) {
        return ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN);
    }
    static void codec() throws Exception {
        ByteBuffer control = fields(PanelCodec.controlOnly());
        check(control.remaining() == 20 && control.getInt() == 0x504e4449
                && control.getInt() == 2 && control.getInt() == 1);
        ByteBuffer touch = fields(PanelCodec.touch(3, 2, 0.25f, 0.75f));
        check(touch.getInt() == 0x43544449 && touch.getInt() == 3 && touch.getInt() == 2
                && touch.getFloat() == 0.25f && touch.getFloat() == 0.75f);
        byte[] text = PanelCodec.text(17, HostLinkProtocol.EDIT_COMMIT, PanelCodec.utf8("地图\n"));
        byte[] utf8 = "地图\n".getBytes(java.nio.charset.StandardCharsets.UTF_8);
        check(fields(text).getInt(4) == utf8.length);
        check(Arrays.equals(utf8, Arrays.copyOfRange(text, 20, text.length)));
        check(PanelCodec.text(17, HostLinkProtocol.EDIT_FINISH, new byte[0]).length == 20);
        HostLinkProtocol.PanelText decoded = HostLinkProtocol.readPanelText(text, 0, text.length);
        check(Arrays.equals(decoded.text, utf8));
        check(decoded.session == 17 && decoded.operation == HostLinkProtocol.EDIT_COMMIT);
        HostLinkProtocol.EditorRange range = HostLinkProtocol.readEditorRange(PanelCodec.range(2, 3), 0, 8);
        check(range.first == 2 && range.second == 3);
        PanelCodec focusCodec = new PanelCodec();
        PanelCodec.Event focused = focusCodec.read(new DataInputStream(new ByteArrayInputStream(focus(17, 1, "地图😀"))));
        check(focused.width == 17 && focused.height == 1 && focused.editor.selectionStart == 4);
        check(new String(focused.editor.text, java.nio.charset.StandardCharsets.UTF_8).equals("地图😀"));
        check(focused.editor.markedStart == -1);
        PanelCodec.Event blurred = focusCodec.read(new DataInputStream(new ByteArrayInputStream(focus(0, 1, ""))));
        check(blurred.width == 0 && blurred.height == 1 && blurred.editor == null);
        for (int operation : new int[] {HostLinkProtocol.EDIT_COMPOSE, HostLinkProtocol.EDIT_FINISH,
                HostLinkProtocol.EDIT_DELETE, HostLinkProtocol.EDIT_SELECT, HostLinkProtocol.EDIT_RETURN}) {
            byte[] payload = operation == HostLinkProtocol.EDIT_DELETE || operation == HostLinkProtocol.EDIT_SELECT
                    ? PanelCodec.range(1, 2) : new byte[0];
            byte[] packet = PanelCodec.text(29, operation, payload);
            HostLinkProtocol.PanelText edit = HostLinkProtocol.readPanelText(packet, 0, packet.length);
            check(edit.session == 29 && edit.operation == operation && Arrays.equals(edit.text, payload));
        }
        HostLinkProtocol.PanelFrame maximum = new HostLinkProtocol.PanelFrame();
        maximum.magic = HostLinkProtocol.FRAME_MAGIC;
        maximum.width = maximum.height = 8192;
        check(HostLinkProtocol.sizePanelFrame(maximum) == 16 + 8192 * 8192 * 4);
        HostLinkProtocol.AudioHeader audio = new HostLinkProtocol.AudioHeader();
        audio.magic = HostLinkProtocol.AUDIO_MAGIC;
        audio.rate = 48000; audio.channels = 2; audio.bits = 16;
        byte[] audioBytes = HostLinkProtocol.writeAudioHeader(audio);
        check(audioBytes.length == 16 && fields(audioBytes).getInt() == 0x55414449
                && fields(audioBytes).getInt(4) == 48000 && fields(audioBytes).getInt(8) == 2);
        check(fields(audioBytes).getInt(12) == 16);
        check(HostLinkProtocol.readAudioHeader(audioBytes, 0, audioBytes.length).rate == 48000);
        audio.rate = 1;
        try { HostLinkProtocol.writeAudioHeader(audio); throw new AssertionError(); }
        catch (IllegalArgumentException expected) { }
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        bytes.write(message(0x42464449, 2, 1));
        bytes.write(new byte[8]);
        bytes.write(focus(1, 0, ""));
        bytes.write(message(0x57504449, 0, 60));
        bytes.write(message(0x52534449, 30, 0));
        DataInputStream stream = new DataInputStream(new ByteArrayInputStream(bytes.toByteArray()));
        PanelCodec codec = new PanelCodec();
        check(codec.read(stream).type == PanelCodec.Type.FRAME);
        check(codec.read(stream).type == PanelCodec.Type.FOCUS);
        PanelCodec.Event power = codec.read(stream);
        check(power.type == PanelCodec.Type.POWER && power.width == 0 && power.height == 60);
        check(codec.read(stream).type == PanelCodec.Type.SENSOR_RATE);
        for (byte[] bad : new byte[][] { message(0, 1, 1), message(0x42464449, 8193, 1),
                Arrays.copyOf(message(0x46494449, 1, 0), 15), message(0x42464449, 1, 1) }) {
            try {
                codec.read(new DataInputStream(new ByteArrayInputStream(bad)));
                throw new AssertionError("accepted malformed packet");
            } catch (IOException expected) { }
        }
    }
    static void connection() throws Exception {
        BlockingQueue<String> events = new LinkedBlockingQueue<>();
        AtomicReference<Throwable> failure = new AtomicReference<>();
        CountDownLatch closed = new CountDownLatch(1);
        java.nio.file.Path directory = java.nio.file.Files.createTempDirectory(java.nio.file.Path.of("/tmp"), "panel-");
        java.nio.file.Path path = directory.resolve("panel.sock");
        try (java.nio.channels.ServerSocketChannel server = java.nio.channels.ServerSocketChannel.open(StandardProtocolFamily.UNIX)) {
            server.bind(UnixDomainSocketAddress.of(path));
            Thread peer = new Thread(() -> {
                try {
                    for (int attempt = 0; attempt < 2; attempt++) {
                        try (java.nio.channels.SocketChannel socket = server.accept()) {
                            DataInputStream input = new DataInputStream(java.nio.channels.Channels.newInputStream(socket));
                            byte[] hello = new byte[20]; input.readFully(hello);
                            check(Arrays.equals(hello, PanelCodec.controlOnly()));
                            java.nio.channels.Channels.newOutputStream(socket).write(focus(attempt + 1, 0, ""));
                            java.nio.channels.Channels.newOutputStream(socket).write(focus(attempt + 101, 1, "副屏"));
                            java.nio.channels.Channels.newOutputStream(socket).write(message(0x57504449, attempt, 60));
                            if (attempt == 0) {
                                byte[] text = PanelCodec.text(17, HostLinkProtocol.EDIT_COMMIT, PanelCodec.utf8("应用"));
                                byte[] received = new byte[text.length]; input.readFully(received);
                                check(Arrays.equals(received, text));
                            } else {
                                check(input.read() == -1);
                                closed.countDown();
                            }
                        }
                    }
                } catch (Throwable error) { failure.set(error); closed.countDown(); }
            });
            peer.start();
            PanelLink link = new PanelLink(path.toString(), Runnable::run, new PanelLink.Listener() {
                public void connected() { events.add("connected"); }
                public void disconnected() { events.add("disconnected"); }
                    public void error(IOException error) { }
            });
            PanelLink.Endpoint keyboard = link.new Endpoint(PanelCodec.Type.FOCUS,
                    event -> events.add("focus" + event.width));
            PanelLink.Endpoint power = link.new Endpoint(PanelCodec.Type.POWER,
                    event -> events.add("power" + event.width));
            try {
                keyboard.start();
                power.start();
                link.start();
                check("connected".equals(events.poll(5, TimeUnit.SECONDS)));
                check("focus1".equals(events.poll(5, TimeUnit.SECONDS)));
                check("focus101".equals(events.poll(5, TimeUnit.SECONDS)));
                check("power0".equals(events.poll(5, TimeUnit.SECONDS)));
                keyboard.close();
                keyboard.send(PanelCodec.text(17, HostLinkProtocol.EDIT_COMMIT, PanelCodec.utf8("stopped")));
                check(link.isConnected());
                keyboard.start();
                check("focus1".equals(events.poll(5, TimeUnit.SECONDS)));
                check("focus101".equals(events.poll(5, TimeUnit.SECONDS)));
                power.close();
                keyboard.send(PanelCodec.text(17, HostLinkProtocol.EDIT_COMMIT, PanelCodec.utf8("应用")));
                check("disconnected".equals(events.poll(5, TimeUnit.SECONDS)));
                check("connected".equals(events.poll(5, TimeUnit.SECONDS)));
                check("focus2".equals(events.poll(5, TimeUnit.SECONDS)));
                check("focus102".equals(events.poll(5, TimeUnit.SECONDS)));
                check(events.poll(150, TimeUnit.MILLISECONDS) == null);
                power.start();
                check("power1".equals(events.poll(5, TimeUnit.SECONDS)));
                check(link.isConnected());
            } finally { link.close(); }
            check(!link.isConnected());
            check(closed.await(5, TimeUnit.SECONDS));
            peer.join(5000);
            if (failure.get() != null) throw new AssertionError(failure.get());
            check(events.isEmpty());
        } finally {
            java.nio.file.Files.deleteIfExists(path);
            java.nio.file.Files.deleteIfExists(directory);
        }
    }
    public static void main(String[] args) throws Exception { codec(); connection(); }
}
''')
            subprocess.run(['javac', '-d', temporary, str(protocol), str(address), str(local), str(JAVA / 'PanelCodec.java'),
                            str(JAVA / 'HostDevice.java'), str(JAVA.parent / 'ipc/SocketLink.java'), str(JAVA.parent / 'ipc/LocalSockets.java'),
                            str(JAVA / 'PanelLink.java'), str(harness)], check=True)
            subprocess.run(['java', '-cp', temporary, 'dev.iosruntime.ikernel.PanelLinkCheck'],
                           check=True, timeout=30)


if __name__ == '__main__':
    unittest.main()
