# SPDX-License-Identifier: GPL-3.0-or-later
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
JAVA = ROOT / 'app/src/main/java/dev/iosruntime/ikernel'


class WifiSocketBrokerTest(unittest.TestCase):
    def test_selection_descriptor_cleanup_and_close(self):
        source = (JAVA / 'WifiSocketBinding.java').read_text()
        source = source.replace('static { System.loadLibrary("runtime_display"); }', '')
        source = source.replace('private static native int bindNetwork(int fd, long network);', '''
            private static int bindNetwork(int fd, long network) {
                Check.fd = fd; Check.handle = network; ++Check.calls;
                return Check.bindError;
            }''')
        stubs = {
            'android/net/Network.java': '''package android.net;
                public class Network { public long getNetworkHandle(){return 123456789L;} }''',
            'android/net/LocalSocket.java': '''package android.net;
                import java.io.*;
                public class LocalSocket {
                    public final ByteArrayOutputStream output=new ByteArrayOutputStream();
                    private final InputStream input;
                    public volatile boolean closed;
                    private final FileDescriptor[] fds;
                    public LocalSocket(byte[] bytes,FileDescriptor[] fds) {
                        this.fds=fds; input=new ByteArrayInputStream(bytes) {
                            public synchronized int read(byte[] b,int off,int len) {
                                return super.read(b,off,Math.min(len,1));
                            }
                        };
                    }
                    public void setSoTimeout(int n){}
                    public InputStream getInputStream(){return input;}
                    public OutputStream getOutputStream(){return output;}
                    public FileDescriptor[] getAncillaryFileDescriptors(){return fds;}
                    public void close() throws IOException {closed=true;}
                }''',
            'android/os/ParcelFileDescriptor.java': '''package android.os;
                import java.io.*;
                public class ParcelFileDescriptor implements AutoCloseable {
                    public static int copies,closed;
                    public static ParcelFileDescriptor dup(FileDescriptor fd) throws IOException {
                        ++copies;return new ParcelFileDescriptor();
                    }
                    public int getFd(){return 71;}
                    public void close(){++closed;}
                }''',
            'android/system/ErrnoException.java': '''package android.system;
                public class ErrnoException extends Exception {}''',
            'android/system/OsConstants.java': '''package android.system;
                public class OsConstants {public static final int EINVAL=22,ENETDOWN=100;}''',
            'android/system/Os.java': '''package android.system;
                import java.io.FileDescriptor;
                public class Os {public static int closed;
                    public static void close(FileDescriptor fd) throws ErrnoException {++closed;}
                }''',
            'dev/iosruntime/ipc/FilesystemLocalServer.java': '''package dev.iosruntime.ipc;
                import android.net.LocalSocket;
                import java.io.*;
                import java.util.concurrent.*;
                public class FilesystemLocalServer {
                    public static FilesystemLocalServer current;
                    public final BlockingQueue<LocalSocket> queue=new LinkedBlockingQueue<>();
                    public volatile boolean closed,exited;
                    public int released;
                    public FilesystemLocalServer(File file) throws IOException {
                        if(!file.getPath().endsWith("hl-wifi.bind"))throw new AssertionError();current=this;
                    }
                    public LocalSocket accept() throws IOException {
                        while(!closed)try {
                            LocalSocket next=queue.poll(10,TimeUnit.MILLISECONDS);
                            if(next!=null)return next;
                        } catch(InterruptedException error){throw new IOException(error);}
                        exited=true;throw new IOException("closed");
                    }
                    public void release(LocalSocket peer){++released;}
                    public void close() throws IOException {closed=true;}
                }''',
            'dev/iosruntime/ikernel/WifiNetworks.java': '''package dev.iosruntime.ikernel;
                import android.net.Network;
                final class WifiNetworks {
                    Network networkForIndex(int index){return index==19 ? new Network() : null;}
                }''',
            'dev/iosruntime/ikernel/Check.java': '''package dev.iosruntime.ikernel;
                import android.net.LocalSocket;
                import android.os.ParcelFileDescriptor;
                import android.system.Os;
                import dev.iosruntime.ipc.FilesystemLocalServer;
                import java.io.FileDescriptor;
                import java.nio.*;
                public class Check {
                    static int fd,calls,bindError;static long handle;
                    static void check(boolean value){if(!value)throw new AssertionError();}
                    static void waitFor(java.util.function.BooleanSupplier condition) throws Exception {
                        long until=System.nanoTime()+2_000_000_000L;
                        while(!condition.getAsBoolean() && System.nanoTime()<until)Thread.sleep(1);
                        check(condition.getAsBoolean());
                    }
                    static void request(int index,int count,int expected) throws Exception {
                        FileDescriptor[] fds=new FileDescriptor[count];
                        for(int i=0;i<count;++i)fds[i]=new FileDescriptor();
                        LocalSocket peer=new LocalSocket(ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN)
                            .putInt(index).array(),fds);
                        FilesystemLocalServer.current.queue.add(peer);
                        waitFor(()->peer.closed);
                        check(ByteBuffer.wrap(peer.output.toByteArray()).order(ByteOrder.LITTLE_ENDIAN)
                            .getInt()==expected);
                    }
                    public static void main(String[] args) throws Exception {
                        WifiSocketBinding broker=new WifiSocketBinding("/runtime/hl-wifi",new WifiNetworks());
                        request(19,1,0);check(fd==71 && handle==123456789L && calls==1);
                        request(0,1,0);check(handle==0 && calls==2);
                        request(21,1,100);check(calls==2);
                        bindError=13;request(19,1,13);check(calls==3);
                        request(19,2,22);check(calls==3);
                        check(Os.closed==6 && ParcelFileDescriptor.copies==3 && ParcelFileDescriptor.closed==3);
                        broker.close();waitFor(()->FilesystemLocalServer.current.exited);
                        check(FilesystemLocalServer.current.closed && FilesystemLocalServer.current.released==5);
                    }
                }''',
        }
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            stubs['dev/iosruntime/ikernel/WifiSocketBinding.java'] = source
            for name, content in stubs.items():
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(content)
            subprocess.run(['javac', '-d', folder, *[str(root / name) for name in stubs]], check=True)
            subprocess.run(['java', '-cp', folder, 'dev.iosruntime.ikernel.Check'], check=True, timeout=10)


if __name__ == '__main__':
    unittest.main()
