# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class BluetoothPeerTest(unittest.TestCase):
    def test_private_metadata_precedes_raw_stream_and_never_reaches_rfcomm(self):
        source = (ROOT / 'app/src/main/java/dev/iosruntime/ikernel/AndroidBluetoothBridge.java').read_text()
        start = source.index('    private static void writePeer(')
        end = source.index('    private static void closeQuietly(', start)
        methods = source[start:end]
        harness = r'''
package dev.iosruntime.ikernel;
import java.io.*;
import java.util.*;
import java.util.concurrent.CountDownLatch;
public class BluetoothPeerTest {
    static boolean stopped;
    static String path="private";
    static String TAG="test";
    static final byte[] RAW={-1,85,2,0,42}, REPLY={99,0,55};
    static final CountDownLatch sent=new CountDownLatch(1), replied=new CountDownLatch(1);
    static final ByteArrayOutputStream hostBytes=new ByteArrayOutputStream(), radioBytes=new ByteArrayOutputStream();
    static class Log { static void i(String a,String b) {} }
    static class Device { String getAddress() { return "12:34:56:78:9A:BC"; } }
    static void waitFor(CountDownLatch latch) throws IOException {
        try { latch.await(); } catch(InterruptedException e) { throw new IOException(e); }
    }
    static class BluetoothSocket implements AutoCloseable {
        Device getRemoteDevice() { return new Device(); }
        InputStream getInputStream() { return new InputStream() {
            boolean first=true;
            public int read() { return -1; }
            public int read(byte[] bytes) throws IOException {
                if(first) { first=false; System.arraycopy(RAW,0,bytes,0,RAW.length); return RAW.length; }
                waitFor(replied); return -1;
            }
        }; }
        OutputStream getOutputStream() { return radioBytes; }
        public void close() {}
    }
    static class LocalSocket {
        InputStream getInputStream() { return new InputStream() {
            boolean first=true;
            public int read() { return -1; }
            public int read(byte[] bytes) throws IOException {
                if(!first) { replied.countDown(); return -1; }
                waitFor(sent); first=false; System.arraycopy(REPLY,0,bytes,0,REPLY.length); return REPLY.length;
            }
        }; }
        OutputStream getOutputStream() { return new OutputStream() {
            public void write(int value) { hostBytes.write(value); }
            public void write(byte[] bytes,int offset,int count) {
                hostBytes.write(bytes,offset,count);
                if(hostBytes.size()>HostLinkProtocol.BLUETOOTH_PEER_MIN_BYTES) sent.countDown();
            }
        }; }
        void shutdownOutput() throws IOException {}
    }
    static class LocalSocketAddress { enum Namespace { FILESYSTEM } }
    static class LocalSockets {
        static LocalSocket connect(LocalSocket socket,String path,LocalSocketAddress.Namespace namespace) throws IOException { return socket; }
    }
    static class RfcommSession {
        BluetoothSocket socket=new BluetoothSocket(); volatile boolean closed;
        boolean own(LocalSocket value) { return true; }
        void close() { closed=true; }
    }
    static class SerialConnectionSession {
        static void await(Thread thread) {
            if(thread!=null) try { thread.join(); } catch(InterruptedException e) { throw new RuntimeException(e); }
        }
    }
'''
        runner = r'''
    public static void main(String[] args) throws Exception {
        new BluetoothPeerTest().sessionLoop(new RfcommSession());
        byte[] bytes=hostBytes.toByteArray();
        HostLinkProtocol.BluetoothPeer peer=HostLinkProtocol.readBluetoothPeer(bytes,0,HostLinkProtocol.BLUETOOTH_PEER_MIN_BYTES);
        if(peer.address!=0x123456789ABCL) throw new AssertionError("remote address");
        if(!Arrays.equals(Arrays.copyOfRange(bytes,HostLinkProtocol.BLUETOOTH_PEER_MIN_BYTES,bytes.length),RAW))
            throw new AssertionError("raw radio bytes changed");
        if(!Arrays.equals(radioBytes.toByteArray(),REPLY)) throw new AssertionError("private metadata leaked to radio");
    }
}
'''
        with tempfile.TemporaryDirectory() as directory:
            code = Path(directory) / 'BluetoothPeerTest.java'
            code.write_text(harness + methods + runner)
            protocol = ROOT / 'app/build/generated/hostlink/java/dev/iosruntime/ikernel/HostLinkProtocol.java'
            subprocess.run(['javac', '-d', directory, str(protocol), str(code)], check=True)
            subprocess.run(['java', '-cp', directory, 'dev.iosruntime.ikernel.BluetoothPeerTest'], check=True, timeout=8)


if __name__ == '__main__':
    unittest.main()
