// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;
import dev.iosruntime.ipc.SocketLink;

import java.io.DataInputStream;
import java.io.IOException;
import android.net.LocalSocket;
import java.util.EnumMap;
import java.util.function.Consumer;
import java.util.concurrent.Executor;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** One ordered control stream. Wire message types select independently bound devices. */
final class PanelLink implements HostDevice {
    interface Listener {
        void connected();
        void disconnected();
        void error(IOException error);
    }

    private final EnumMap<PanelCodec.Type, Endpoint> routes = new EnumMap<>(PanelCodec.Type.class);
    private final EnumMap<PanelCodec.Type, PanelCodec.Event> state = new EnumMap<>(PanelCodec.Type.class);

    private final PanelCodec.Event[] editors = new PanelCodec.Event[2];

    // Registration and delivery are serialized on the callback executor (the UI thread).
    final class Endpoint implements HostDevice {
        private final PanelCodec.Type type;
        private final Consumer<PanelCodec.Event> receiver;

        Endpoint(PanelCodec.Type type, Consumer<PanelCodec.Event> receiver) {
            this.type = type;
            this.receiver = receiver;
        }

        @Override public void start() {
            if (stopped || routes.get(type) == this) return;
            if (routes.containsKey(type)) throw new IllegalStateException("Duplicate panel route " + type);
            routes.put(type, this);
            if (type == PanelCodec.Type.FOCUS) {
                for (PanelCodec.Event editor : editors) if (editor != null) receiver.accept(editor);
            } else {
                PanelCodec.Event latest = state.get(type);
                if (latest != null) receiver.accept(latest);
            }
        }

        void send(byte[] packet) {
            if (routes.get(type) == this) PanelLink.this.send(packet);
        }

        @Override public void close() {
            routes.remove(type, this);
        }
    }

    private void route(PanelCodec.Event event) {
        if (event.type == PanelCodec.Type.POWER) state.put(event.type, event);
        if (event.type == PanelCodec.Type.FOCUS) editors[event.height] = event;
        Endpoint endpoint = routes.get(event.type);
        if (endpoint != null) endpoint.receiver.accept(event);
    }

    private final Executor callbacks;
    private final Listener listener;
    private final ExecutorService input = Executors.newSingleThreadExecutor();
    private final SocketLink transport;
    private volatile boolean stopped;
    private volatile boolean connected;

    PanelLink(String path, Executor callbacks, Listener listener) {
        this.callbacks = callbacks;
        this.listener = listener;
        transport = new SocketLink(path, "Native iOS panel controls", new SocketLink.Session() {
            @Override public void read(LocalSocket socket) throws IOException {
                socket.getOutputStream().write(PanelCodec.controlOnly());
                connected = true;
                dispatch(listener::connected);
                PanelCodec codec = new PanelCodec();
                DataInputStream stream = new DataInputStream(socket.getInputStream());
                while (!stopped) {
                    PanelCodec.Event event = codec.read(stream);
                    dispatch(() -> route(event));
                }
            }
            @Override public void disconnected() {
                connected = false;
                dispatch(() -> { state.clear(); editors[0] = editors[1] = null; listener.disconnected(); });
            }
            @Override public void error(IOException error) {
                dispatch(() -> listener.error(error));
            }
        });
    }

    @Override public void start() { transport.start(); }

    boolean isConnected() { return connected; }

    private void dispatch(Runnable action) {
        callbacks.execute(() -> { if (!stopped) action.run(); });
    }

    private synchronized void send(byte[] packet) {
        if (stopped) return;
        LocalSocket target = transport.socket();
        if (!connected || target == null) return;
        input.execute(() -> {
            if (stopped || target != transport.socket()) return;
            try {
                target.getOutputStream().write(packet);
                target.getOutputStream().flush();
            } catch (IOException error) {
                dispatch(() -> listener.error(error));
            }
        });
    }

    @Override public synchronized void close() {
        stopped = true;
        connected = false;
        routes.clear();
        state.clear();
        editors[0] = editors[1] = null;
        transport.close();
        input.shutdown();
    }
}
