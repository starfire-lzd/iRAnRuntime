// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ipc;

import java.io.IOException;
import android.net.LocalSocketAddress;
import android.net.LocalSocket;

/** Owns the local connection and reader thread for a reconnecting stream. */
public final class SocketLink implements AutoCloseable {
    public interface Session {
        void read(LocalSocket socket) throws IOException;
        void disconnected();
        void error(IOException error);
    }

    private final String path;
    private final Session session;
    private final Thread worker;
    private volatile boolean stopped;
    private volatile LocalSocket connection;

    public SocketLink(String path, String name, Session session) {
        this.path = path;
        this.session = session;
        worker = new Thread(this::run, name);
    }

    public void start() { worker.start(); }
    public boolean isStopped() { return stopped; }
    public LocalSocket socket() { return connection; }

    private void run() {
        while (!stopped) {
            try (LocalSocket socket = new LocalSocket()) {
                synchronized (this) {
                    if (stopped) return;
                    connection = socket;
                }
                LocalSockets.connect(socket, path, LocalSocketAddress.Namespace.FILESYSTEM);
                session.read(socket);
            } catch (IOException error) {
                if (!stopped) session.error(error);
            } finally {
                connection = null;
                if (!stopped) session.disconnected();
            }
            if (!stopped) {
                try { Thread.sleep(500); }
                catch (InterruptedException end) { return; }
            }
        }
    }

    @Override public synchronized void close() {
        stopped = true;
        disconnect();
        worker.interrupt();
    }

    public void disconnect() {
        LocalSocket socket = connection;
        if (socket != null) LocalSockets.close(socket);
    }
}
