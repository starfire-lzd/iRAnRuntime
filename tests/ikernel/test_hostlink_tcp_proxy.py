# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]


class HostLinkTcpProxyTest(unittest.TestCase):
    def test_local_adapter_forwards_reconnects_and_closes(self):
        with tempfile.TemporaryDirectory(dir='/tmp', prefix='hlproxy-') as temporary:
            root = Path(temporary)
            (root / 'LocalSocket.java').write_text(LOCAL)
            (root / 'FilesystemLocalServer.java').write_text(SERVER)
            (root / 'ProxyCheck.java').write_text(HARNESS)
            subprocess.run(['javac', '-d', '.', 'LocalSocket.java', 'FilesystemLocalServer.java',
                            'ProxyCheck.java', REPO / 'app/src/debug/java/dev/iosruntime/ikernel/HostLinkTcpProxy.java'],
                           cwd=root, check=True)
            subprocess.run(['java', '-cp', '.', 'dev.iosruntime.ikernel.ProxyCheck',
                            str(root / 'proxy.sock')], cwd=root, check=True, timeout=15)


LOCAL = r'''
package android.net;
import java.io.*;
import java.nio.*;
import java.nio.channels.*;
public final class LocalSocket implements AutoCloseable {
    private final SocketChannel channel;
    public LocalSocket(SocketChannel channel) { this.channel=channel; }
    public InputStream getInputStream() {
        return new InputStream() {
            public int read() throws IOException { byte[] b=new byte[1]; return read(b)<0 ? -1 : b[0]&255; }
            public int read(byte[] b,int offset,int length) throws IOException {
                return channel.read(ByteBuffer.wrap(b,offset,length));
            }
        };
    }
    public OutputStream getOutputStream() {
        return new OutputStream() {
            public void write(int b) throws IOException { write(new byte[]{(byte)b}); }
            public void write(byte[] b,int offset,int length) throws IOException {
                ByteBuffer data=ByteBuffer.wrap(b,offset,length);
                while(data.hasRemaining()) channel.write(data);
            }
        };
    }
    public void close() throws IOException { channel.close(); }
}
'''
SERVER = r'''
package dev.iosruntime.ipc;
import android.net.LocalSocket;
import java.io.*;
import java.net.*;
import java.nio.channels.*;
import java.nio.file.*;
import java.util.*;
public final class FilesystemLocalServer implements AutoCloseable {
    final ServerSocketChannel listener;
    final Path path;
    final Set<LocalSocket> peers=new HashSet<>();
    public FilesystemLocalServer(File file) throws IOException {
        path=file.toPath(); listener=ServerSocketChannel.open(StandardProtocolFamily.UNIX);
        listener.bind(UnixDomainSocketAddress.of(path));
    }
    public LocalSocket accept() throws IOException {
        LocalSocket peer=new LocalSocket(listener.accept());
        synchronized(this) { peers.add(peer); }
        return peer;
    }
    public synchronized void release(LocalSocket peer) { peers.remove(peer); }
    public synchronized void close() throws IOException {
        listener.close();
        for(LocalSocket peer:peers) peer.close();
        peers.clear(); Files.deleteIfExists(path);
    }
}
'''
HARNESS = r'''
package dev.iosruntime.ikernel;
import java.io.*;
import java.net.*;
import java.nio.*;
import java.nio.channels.*;
import java.nio.file.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.*;
public class ProxyCheck {
    static void check(boolean value) { if(!value) throw new AssertionError(); }
    public static void main(String[] args) throws Exception {
        AtomicReference<Throwable> failure=new AtomicReference<>();
        CountDownLatch accepted=new CountDownLatch(1), closed=new CountDownLatch(1);
        try(ServerSocket remote=new ServerSocket(0)) {
            Thread server=new Thread(()->{
                try {
                    try(Socket first=remote.accept()) {
                        first.setSoTimeout(5000);
                        check(first.getInputStream().read()==23);
                        first.getOutputStream().write(42);
                    }
                    try(Socket second=remote.accept()) {
                        second.setSoTimeout(5000); accepted.countDown();
                        check(second.getInputStream().read()==-1); closed.countDown();
                    }
                } catch(Throwable error) {failure.set(error);closed.countDown();}
            });
            server.start();
            HostLinkTcpProxy proxy=new HostLinkTcpProxy(args[0],remote.getLocalPort());
            try {
                try(SocketChannel first=SocketChannel.open(StandardProtocolFamily.UNIX)) {
                    first.connect(UnixDomainSocketAddress.of(args[0]));
                    first.write(ByteBuffer.wrap(new byte[]{23}));
                    ByteBuffer reply=ByteBuffer.allocate(1);
                    check(first.read(reply)==1 && reply.array()[0]==42);
                    check(first.read(ByteBuffer.allocate(1))==-1);
                }
                try(SocketChannel second=SocketChannel.open(StandardProtocolFamily.UNIX)) {
                    second.connect(UnixDomainSocketAddress.of(args[0]));
                    check(accepted.await(5,TimeUnit.SECONDS)); proxy.close();
                    check(closed.await(5,TimeUnit.SECONDS));
                    check(second.read(ByteBuffer.allocate(1))==-1);
                }
            } finally {proxy.close();}
            server.join(5000); check(!server.isAlive());
            if(failure.get()!=null) throw new AssertionError(failure.get());
            check(!Files.exists(Path.of(args[0])));
        }
    }
}
'''
