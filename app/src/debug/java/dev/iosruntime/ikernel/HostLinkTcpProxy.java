// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;
import dev.iosruntime.ipc.FilesystemLocalServer;

import android.net.LocalSocket;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.util.HashSet;
import java.util.Set;

/** Connects a test APK's Unix client to an independent shell-owned TCP probe. */
final class HostLinkTcpProxy implements AutoCloseable {
    private final FilesystemLocalServer server;
    private final int port;
    private final Set<Socket> remotes = new HashSet<>();
    private volatile boolean closed;

    HostLinkTcpProxy(String path, int port) throws IOException {
        this.server = new FilesystemLocalServer(new File(path));
        this.port = port;
        new Thread(this::accept, "HostLink probe listener").start();
    }

    private void accept() {
        while (!closed) {
            try {
                LocalSocket peer = server.accept();
                new Thread(() -> forward(peer), "HostLink probe connection").start();
            } catch (IOException error) {
                if (!closed) close();
            }
        }
    }

    private void forward(LocalSocket peer) {
        Socket remote = new Socket();
        synchronized (remotes) {
            if (closed) { close(peer); return; }
            remotes.add(remote);
        }
        try {
            remote.connect(new InetSocketAddress("127.0.0.1", port), 2000);
            remote.setTcpNoDelay(true);
            Thread input = new Thread(() -> {
                try { copy(peer.getInputStream(), remote.getOutputStream()); }
                catch (IOException ignored) { }
                finally { close(peer); close(remote); }
            }, "HostLink probe input");
            input.start();
            copy(remote.getInputStream(), peer.getOutputStream());
        } catch (IOException ignored) { }
        finally {
            close(peer);
            close(remote);
            server.release(peer);
            synchronized (remotes) { remotes.remove(remote); }
        }
    }

    private static void copy(InputStream input, OutputStream output) throws IOException {
        byte[] buffer = new byte[65536];
        for (int count; (count = input.read(buffer)) >= 0;) {
            if (count != 0) output.write(buffer, 0, count);
        }
    }

    private static void close(AutoCloseable resource) {
        try { resource.close(); } catch (Exception ignored) { }
    }

    @Override public void close() {
        closed = true;
        close(server);
        synchronized (remotes) {
            for (Socket remote : remotes) close(remote);
            remotes.clear();
        }
    }
}
