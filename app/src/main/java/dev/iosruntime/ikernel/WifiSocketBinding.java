// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.net.LocalSocket;
import android.net.Network;
import android.os.ParcelFileDescriptor;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import dev.iosruntime.ipc.FilesystemLocalServer;
import java.io.File;
import java.io.FileDescriptor;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;

/** Attaches a guest socket to its explicitly selected Android network. */
final class WifiSocketBinding implements AutoCloseable {
    static { System.loadLibrary("runtime_display"); }
    private static native int bindNetwork(int fd, long network);
    private final FilesystemLocalServer server;
    private final WifiNetworks networks;
    private volatile boolean closed;

    WifiSocketBinding(String path, WifiNetworks networks) throws IOException {
        this.networks = networks;
        server = new FilesystemLocalServer(new File(path + ".bind"));
        new Thread(this::serve, "wifi-socket-binding").start();
    }

    private void serve() {
        while (!closed) {
            LocalSocket peer = null;
            try {
                peer = server.accept();
                peer.setSoTimeout(2000);
                byte[] request = new byte[4];
                int have = peer.getInputStream().read(request);
                FileDescriptor[] fds = peer.getAncillaryFileDescriptors();
                int result = OsConstants.EINVAL;
                try {
                    while (have > 0 && have < request.length) {
                        int n = peer.getInputStream().read(request, have, request.length - have);
                        if (n < 0) break;
                        have += n;
                    }
                    if (have == request.length && fds != null && fds.length == 1) {
                        int index = ByteBuffer.wrap(request).order(ByteOrder.LITTLE_ENDIAN).getInt();
                        Network network = index == 0 ? null : networks.networkForIndex(index);
                        if (index != 0 && network == null) result = OsConstants.ENETDOWN;
                        else try (ParcelFileDescriptor copy = ParcelFileDescriptor.dup(fds[0])) {
                            result = bindNetwork(copy.getFd(), network == null ? 0 : network.getNetworkHandle());
                        }
                    }
                } finally {
                    if (fds != null) for (FileDescriptor fd : fds) {
                        try { Os.close(fd); } catch (ErrnoException ignored) { }
                    }
                }
                peer.getOutputStream().write(ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN)
                        .putInt(result).array());
            } catch (IOException ignored) {
                // The caller observes a failed request or a closed bridge.
            } finally {
                if (peer != null) {
                    server.release(peer);
                    try { peer.close(); } catch (IOException ignored) { }
                }
            }
        }
    }

    @Override public void close() {
        closed = true;
        try { server.close(); } catch (IOException ignored) { }
    }
}
