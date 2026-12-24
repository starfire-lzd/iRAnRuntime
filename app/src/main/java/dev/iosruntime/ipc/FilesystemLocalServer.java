// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ipc;

import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.os.Process;
import android.system.ErrnoException;
import android.system.Os;
import java.io.File;
import java.io.IOException;
import java.util.HashSet;
import java.util.Set;

/** Owns a private filesystem listener and its accepted connections. */
public final class FilesystemLocalServer implements AutoCloseable {
    private final File endpoint;
    private final LocalSocket bound;
    private final LocalServerSocket listener;
    private final Set<LocalSocket> peers = new HashSet<>();
    private boolean closed;

    public FilesystemLocalServer(File path) throws IOException {
        endpoint = path;
        File parent = path.getParentFile();
        if (!parent.isDirectory() && !parent.mkdirs())
            throw new IOException("Cannot create socket directory: " + parent);
        if (path.exists()) {
            try {
                android.system.StructStat old = Os.lstat(path.getPath());
                if (!android.system.OsConstants.S_ISSOCK(old.st_mode) || old.st_uid != Process.myUid())
                    throw new IOException("Endpoint path in use: " + path);
            } catch (ErrnoException error) {
                throw new IOException(error);
            }
            boolean active = false;
            try (LocalSocket probe = new LocalSocket()) {
                LocalSockets.connect(probe, path.getAbsolutePath(), LocalSocketAddress.Namespace.FILESYSTEM);
                active = true;
            } catch (IOException ignored) { }
            if (active) throw new IOException("Socket already listening: " + path);
            if (!path.delete()) throw new IOException("Cannot remove socket: " + path);
        }
        bound = new LocalSocket();
        try {
            bound.bind(new LocalSocketAddress(path.getAbsolutePath(), LocalSocketAddress.Namespace.FILESYSTEM));
            Os.listen(bound.getFileDescriptor(), 16);
            listener = new LocalServerSocket(bound.getFileDescriptor());
        } catch (IOException | ErrnoException error) {
            bound.close();
            path.delete();
            throw new IOException("Cannot listen on " + path, error);
        }
    }

    public LocalSocket accept() throws IOException {
        LocalSocket peer = listener.accept();
        synchronized (this) {
            if (closed || peer.getPeerCredentials().getUid() != Process.myUid()) {
                peer.close();
                throw new IOException("Local peer unavailable or UID mismatch");
            }
            peers.add(peer);
        }
        return peer;
    }

    public synchronized void release(LocalSocket peer) {
        peers.remove(peer);
    }

    private static void shutdown(LocalSocket socket) {
        java.io.FileDescriptor fd = socket.getFileDescriptor();
        if (fd == null) return;
        try { Os.shutdown(fd, android.system.OsConstants.SHUT_RDWR); }
        catch (ErrnoException ignored) { }
    }

    @Override public synchronized void close() throws IOException {
        if (closed) return;
        closed = true;
        // close alone leaves the kernel listener alive while accept holds its file.
        shutdown(bound);
        try {
            listener.close();
        } finally {
            try {
                bound.close();
            } finally {
                for (LocalSocket peer : peers) {
                    // The session owning this descriptor closes it after leaving read or poll.
                    shutdown(peer);
                }
                peers.clear();
                endpoint.delete();
            }
        }
    }
}
