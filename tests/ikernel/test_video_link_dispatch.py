# SPDX-License-Identifier: GPL-3.0-or-later
"""无解码器时，视频宿主仍接收编码请求。"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
JAVA = ROOT / 'app/src/main/java/dev/iosruntime/ikernel'


@unittest.skipUnless(shutil.which('javac') and shutil.which('java'), '需要 JDK')
class VideoLinkDispatchTest(unittest.TestCase):
    def test_encoder_dispatch_precedes_decoder_admission(self):
        source = (JAVA / 'VideoDecoderLink.java').read_text()
        start = source.index('    private void servePeer(LocalSocket socket)')
        end = source.index('\n    // The factory runs', start)
        harness = r'''package dev.iosruntime.ikernel;
import java.io.*;
public class Check {
    static final String TAG = "test";
    int available, decoded, finished;
    boolean closed;
    File path = new File("/unused/avc.sock");
    Server server = new Server();
    static class Server { int released; void release(LocalSocket peer) { released++; } }
    static class ErrnoException extends Exception {}
    static class Log { static void w(String tag, String message) {} }
    static class Credentials { int getPid() { return 1; } }
    static class LocalSocket {
        final ByteArrayInputStream input;
        final ByteArrayOutputStream output = new ByteArrayOutputStream();
        boolean closed;
        LocalSocket(int magic) throws IOException {
            ByteArrayOutputStream data = new ByteArrayOutputStream();
            DataOutputStream out = new DataOutputStream(data);
            out.writeInt(magic);
            out.writeInt(640);
            input = new ByteArrayInputStream(data.toByteArray());
        }
        void setSoTimeout(int timeout) {}
        void setSendBufferSize(int size) throws IOException {}
        void setReceiveBufferSize(int size) throws IOException {}
        InputStream getInputStream() { return input; }
        OutputStream getOutputStream() { return output; }
        Credentials getPeerCredentials() { return new Credentials(); }
        void close() throws IOException { closed = true; }
    }
    static class VideoEncoderLink {
        static int encoded;
        static void serve(LocalSocket socket, boolean hevc) throws IOException {
            if (new DataInputStream(socket.getInputStream()).readInt() != 640)
                throw new AssertionError("encoder header consumed");
            encoded = hevc ? 2 : 1;
        }
    }
    static class AerialDecoder implements AutoCloseable {
        static AerialDecoder open(File home, int pid) throws ErrnoException { return null; }
        public void close() {}
    }
    class Session {
        void run(LocalSocket socket, DataInputStream in, int magic, AerialDecoder aerial)
                throws IOException, ErrnoException {
            if (magic != 0x49415631) throw new AssertionError("decoder magic");
            decoded++;
        }
    }
    void finished(LocalSocket socket) { finished++; }
METHOD
    static void check(int mask, int magic, int encoded, int decoded) throws Exception {
        Check link = new Check();
        link.available = mask;
        LocalSocket socket = new LocalSocket(magic);
        VideoEncoderLink.encoded = 0;
        link.servePeer(socket);
        if (VideoEncoderLink.encoded != encoded || link.decoded != decoded)
            throw new AssertionError("wrong dispatch mask=" + mask + " magic=" + magic);
        byte[] reply = socket.output.toByteArray();
        if (reply.length != 1 || (reply[0] & 255) != mask)
            throw new AssertionError("capability admission changed");
        if (!socket.closed || link.finished != 1 || link.server.released != 1)
            throw new AssertionError("session not released");
    }
    public static void main(String[] args) throws Exception {
        for (int mask : new int[] {0x80, 0x80 | AvcProtocol.SURFACES, 0x80 | AvcProtocol.AVC}) {
            check(mask, AvcProtocol.ENCODE_AVC, 1, 0);
            check(mask, AvcProtocol.ENCODE_HEVC, 2, 0);
        }
        check(0x80, 0x49415631, 0, 0);
        check(0x80 | AvcProtocol.SURFACES, 0x49415631, 0, 0);
        check(0x80 | AvcProtocol.AVC, 0x49415631, 0, 1);
    }
}
'''.replace('METHOD', source[start:end])
        output = ROOT / 'build/video/host'
        output.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=output) as directory:
            work = Path(directory)
            check = work / 'Check.java'
            check.write_text(harness)
            subprocess.run(['javac', '-d', directory, str(JAVA / 'AvcProtocol.java'), str(check)], check=True)
            subprocess.run(['java', '-cp', directory, 'dev.iosruntime.ikernel.Check'], check=True)


if __name__ == '__main__':
    unittest.main()
