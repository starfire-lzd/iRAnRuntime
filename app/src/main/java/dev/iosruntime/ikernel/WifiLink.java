// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;
import dev.iosruntime.ipc.SocketLink;

import android.net.LocalSocket;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.ScheduledThreadPoolExecutor;
import java.util.concurrent.TimeUnit;

/** Multiplexes registered network services over one reconnecting control connection. */
final class WifiLink implements AutoCloseable {
    interface Endpoint {
        boolean accepts(int operation);
        void connected() throws IOException;
        void command(WifiCodec.Command command) throws IOException;
    }

    interface Action { void run() throws IOException; }

    private final String path;
    private final Map<Endpoint, Registration> endpoints = new LinkedHashMap<>();
    private Session session;
    private boolean closed;

    private final class Registration {
        final Endpoint endpoint;
        final Session owner;
        Registration(Endpoint endpoint, Session owner) { this.endpoint = endpoint; this.owner = owner; }
        void run(Action action) {
            synchronized (this) {
                synchronized (WifiLink.this) {
                    if (endpoints.get(endpoint) != this) return;
                }
                try { action.run(); }
                catch (IOException error) { owner.disconnect(); }
            }
        }
    }

    WifiLink(String path) { this.path = path; }

    void register(Endpoint endpoint) {
        synchronized (this) {
            if (closed || endpoints.containsKey(endpoint)) return;
            boolean created = session == null;
            if (created) session = new Session();
            Registration registration = new Registration(endpoint, session);
            endpoints.put(endpoint, registration);
            if (created) session.transport.start();
            else if (session.connected) session.executor.execute(() -> registration.run(endpoint::connected));
        }
    }

    void unregister(Endpoint endpoint) {
        Registration registration;
        Session stopped = null;
        synchronized (this) {
            registration = endpoints.remove(endpoint);
            if (endpoints.isEmpty()) { stopped = session; session = null; }
        }
        if (registration != null) synchronized (registration) { }
        if (stopped != null) stopped.close();
    }

    void execute(Endpoint endpoint, Action action) {
        synchronized (this) {
            Registration registration = endpoints.get(endpoint);
            if (registration != null) registration.owner.executor.execute(() -> registration.run(action));
        }
    }

    ScheduledFuture<?> schedule(Endpoint endpoint, Action action, long delayMillis) {
        synchronized (this) {
            Registration registration = endpoints.get(endpoint);
            return registration == null ? null : registration.owner.executor.schedule(
                    () -> registration.run(action), delayMillis, TimeUnit.MILLISECONDS);
        }
    }

    ScheduledFuture<?> repeat(Endpoint endpoint, Action action, long intervalMillis) {
        synchronized (this) {
            Registration registration = endpoints.get(endpoint);
            return registration == null ? null : registration.owner.executor.scheduleWithFixedDelay(
                    () -> registration.run(action), intervalMillis, intervalMillis, TimeUnit.MILLISECONDS);
        }
    }

    boolean send(byte[] message) throws IOException {
        Session current;
        synchronized (this) { current = session; }
        return current != null && current.send(message);
    }

    void disconnect() {
        Session current;
        synchronized (this) { current = session; }
        if (current != null) current.disconnect();
    }

    @Override public void close() {
        Endpoint[] registered;
        synchronized (this) {
            closed = true;
            registered = endpoints.keySet().toArray(new Endpoint[0]);
        }
        for (Endpoint endpoint : registered) unregister(endpoint);
    }

    private final class Session implements SocketLink.Session, AutoCloseable {
        final ScheduledThreadPoolExecutor executor = new ScheduledThreadPoolExecutor(1,
                task -> new Thread(task, "network-control-events"));
        final SocketLink transport = new SocketLink(path, "network-control-reader", this);
        volatile boolean connected;
        private OutputStream output;

        Session() { executor.setRemoveOnCancelPolicy(true); }

        @Override public void read(LocalSocket socket) throws IOException {
            try {
                synchronized (this) { output = socket.getOutputStream(); }
                synchronized (WifiLink.this) {
                    connected = true;
                    if (session == this)
                        for (Registration registration : endpoints.values())
                            executor.execute(() -> registration.run(registration.endpoint::connected));
                }
                InputStream input = socket.getInputStream();
                byte[] raw = new byte[WifiCodec.COMMAND_SIZE];
                while (!transport.isStopped()) {
                    int have = 0;
                    while (have < raw.length) {
                        int count = input.read(raw, have, raw.length - have);
                        if (count < 0) throw new IOException("network control closed");
                        have += count;
                    }
                    WifiCodec.Command command = WifiCodec.command(raw);
                    if (command == null) continue;
                    synchronized (WifiLink.this) {
                        if (session != this) break;
                        for (Registration registration : endpoints.values()) {
                            if (!registration.endpoint.accepts(command.operation)) continue;
                            executor.execute(() -> registration.run(() -> registration.endpoint.command(command)));
                            break;
                        }
                    }
                }
            } finally {
                synchronized (this) { output = null; connected = false; }
            }
        }

        @Override public void disconnected() { }
        @Override public void error(IOException error) { }

        synchronized boolean send(byte[] message) throws IOException {
            if (output == null) return false;
            output.write(message);
            output.flush();
            return true;
        }

        void disconnect() { transport.disconnect(); }

        @Override public void close() {
            transport.close();
            executor.shutdownNow();
        }
    }
}
