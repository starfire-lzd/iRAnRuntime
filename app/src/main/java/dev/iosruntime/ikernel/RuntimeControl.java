// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;
import dev.iosruntime.ipc.FilesystemLocalServer;
import dev.iosruntime.ipc.LocalSockets;

import android.net.LocalSocket;
import java.io.DataInputStream;
import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.Collections;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.Executor;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;
import java.util.function.Consumer;

/** Guest-owned process and scene state over the runtime's control socket. */
final class RuntimeControl implements AutoCloseable {
    private static final java.util.Set<Consumer<Boolean>> idleSleepObservers =
            new java.util.concurrent.CopyOnWriteArraySet<>();
    private static volatile boolean preventIdleSleep;

    static void observeIdleSleep(Consumer<Boolean> observer, boolean observe) {
        if (observe) {
            idleSleepObservers.add(observer);
            observer.accept(preventIdleSleep);
        } else idleSleepObservers.remove(observer);
    }

    private void updateIdleSleep(boolean enabled) {
        preventIdleSleep = enabled;
        main.execute(() -> {
            for (Consumer<Boolean> observer : idleSleepObservers) observer.accept(enabled);
        });
    }

    private final FilesystemLocalServer server;
    private final Executor main;
    private final Consumer<Map<String, RuntimeControlProtocol.ProcessRecord>> snapshot;
    private final java.util.concurrent.ExecutorService writer = Executors.newSingleThreadExecutor();
    private final ScheduledExecutorService deadlines = Executors.newSingleThreadScheduledExecutor();
    private final Map<Integer, Pending> requests = new HashMap<>();
    private Map<String, RuntimeControlProtocol.ProcessRecord> processes = Collections.emptyMap();
    private Consumer<RuntimeControlProtocol.SecondaryScene> display;
    private Consumer<RuntimeControlProtocol.ProcessExit> exit;
    private LocalSocket peer;
    private boolean started, closed, ready;
    private int nextId;
    private Consumer<String> readiness;
    private Runnable connectedListener;

    private static final class Pending {
        final String bundle;
        final int operation;
        final Consumer<String> done;
        byte[] expectedDisplay;
        boolean accepted, observed;
        ScheduledFuture<?> timeout;
        Pending(String bundle, int operation, Consumer<String> done) {
            this.bundle = bundle;
            this.operation = operation;
            this.done = done;
        }
    }

    RuntimeControl(File root, Executor main,
            Consumer<Map<String, RuntimeControlProtocol.ProcessRecord>> snapshot) throws IOException {
        server = new FilesystemLocalServer(new File(root, "private/var/tmp/runtime-control.sock"));
        this.main = main;
        this.snapshot = snapshot;
    }

    synchronized void start() {
        if (started || closed) return;
        started = true;
        new Thread(this::listen, "Guest lifecycle control").start();
    }

    synchronized void whenReady(Consumer<String> done) {
        if (closed) main.execute(() -> done.accept("运行环境已关闭"));
        else if (ready) main.execute(() -> done.accept(null));
        else readiness = done;
    }

    synchronized void setConnectedListener(Runnable callback) {
        connectedListener = callback;
    }

    synchronized void syncCatalog(String id, Consumer<String> done) {
        send(id, RuntimeControlProtocol.CONTROL_CATALOG, id.getBytes(StandardCharsets.UTF_8), done);
    }

    void shutdown(Consumer<String> done) {
        send(null, RuntimeControlProtocol.CONTROL_SHUTDOWN, new byte[0], done);
    }

    void setDevice(boolean connected, Consumer<String> done) {
        RuntimeControlProtocol.DeviceState state = new RuntimeControlProtocol.DeviceState();
        state.connected = connected ? 1 : 0;
        send(null, RuntimeControlProtocol.CONTROL_DEVICE, RuntimeControlProtocol.writeDeviceState(state), done);
    }

    void observeExit(Consumer<RuntimeControlProtocol.ProcessExit> exit) {
        this.exit = exit;
    }

    void observeDisplay(Consumer<RuntimeControlProtocol.SecondaryScene> display) {
        this.display = display;
    }

    void request(String id, boolean terminate, Consumer<String> done) {
        send(id, terminate ? RuntimeControlProtocol.CONTROL_TERMINATE : RuntimeControlProtocol.CONTROL_LAUNCH,
                id.getBytes(StandardCharsets.UTF_8), done);
    }

    synchronized int generation(String id) {
        RuntimeControlProtocol.ProcessRecord record = processes.get(id);
        return record == null ? 0 : record.generation;
    }

    void removeTask(String id, Consumer<String> done) {
        send(id, RuntimeControlProtocol.CONTROL_REMOVE_TASK, id.getBytes(StandardCharsets.UTF_8), done);
    }

    void closePrimary(String id, Consumer<String> done) {
        send(id, RuntimeControlProtocol.CONTROL_CLOSE_PRIMARY, id.getBytes(StandardCharsets.UTF_8), done);
    }

    void setSecondary(String id, int width, int height, Consumer<String> done) {
        RuntimeControlProtocol.SecondaryScene scene = new RuntimeControlProtocol.SecondaryScene();
        scene.width = width;
        scene.height = height;
        scene.bundle = id == null ? new byte[0] : id.getBytes(StandardCharsets.UTF_8);
        scene.bundleLength = scene.bundle.length;
        send(id, RuntimeControlProtocol.CONTROL_SECONDARY, RuntimeControlProtocol.writeSecondaryScene(scene), done);
    }

    private synchronized void send(String id, int operation, byte[] payload, Consumer<String> done) {
        if (!ready || closed) {
            main.execute(() -> done.accept("应用管理连接尚未就绪"));
            return;
        }
        int requestId;
        do { requestId = ++nextId; } while (requestId == 0 || requests.containsKey(requestId));
        Pending pending = new Pending(id, operation, done);
        if (operation == RuntimeControlProtocol.CONTROL_SECONDARY)
            pending.expectedDisplay = id == null ? new byte[0] : payload;
        requests.put(requestId, pending);
        final int key = requestId;
        pending.timeout = deadlines.schedule(() -> {
            synchronized (RuntimeControl.this) { finish(key, "应用管理请求超时"); }
        }, 15, TimeUnit.SECONDS);
        RuntimeControlProtocol.ControlFrame frame = new RuntimeControlProtocol.ControlFrame();
        frame.magic = RuntimeControlProtocol.CONTROL_MAGIC;
        frame.op = operation;
        frame.requestId = requestId;
        frame.payload = payload;
        frame.length = frame.payload.length;
        LocalSocket destination = peer;
        writer.execute(() -> {
            synchronized (RuntimeControl.this) {
                if (peer != destination || !requests.containsKey(key)) return;
            }
            try {
                destination.getOutputStream().write(RuntimeControlProtocol.writeControlFrame(frame));
            } catch (IOException error) {
                synchronized (RuntimeControl.this) {
                    if (peer == destination) disconnect();
                }
            }
        });
    }

    private void listen() {
        for (;;) {
            synchronized (this) { if (closed) return; }
            LocalSocket connection = null;
            try {
                connection = server.accept();
                synchronized (this) {
                    if (closed) { connection.close(); return; }
                    peer = connection;
                }
                DataInputStream input = new DataInputStream(connection.getInputStream());
                for (;;) {
                    byte[] header = new byte[RuntimeControlProtocol.CONTROL_HEADER_BYTES];
                    input.readFully(header);
                    RuntimeControlProtocol.ControlHeader decoded = RuntimeControlProtocol.readControlHeader(header, 0, header.length);
                    byte[] bytes = new byte[header.length + decoded.length];
                    System.arraycopy(header, 0, bytes, 0, header.length);
                    input.readFully(bytes, header.length, decoded.length);
                    receive(RuntimeControlProtocol.readControlFrame(bytes, 0, bytes.length));
                }
            } catch (IOException | IllegalArgumentException error) {
                synchronized (this) { disconnect(); }
            } finally {
                if (connection != null) {
                    try { connection.close(); } catch (IOException ignored) { }
                    server.release(connection);
                }
            }
        }
    }

    private synchronized void receive(RuntimeControlProtocol.ControlFrame frame) throws IOException {
        if (closed) return;
        if (frame.op == RuntimeControlProtocol.CONTROL_SNAPSHOT && frame.requestId == 0) {
            Map<String, RuntimeControlProtocol.ProcessRecord> current = new LinkedHashMap<>();
            int offset = 0;
            while (offset < frame.payload.length) {
                RuntimeControlProtocol.ProcessRecord record = RuntimeControlProtocol.readProcessRecord(
                        frame.payload, offset, frame.payload.length - offset);
                offset += RuntimeControlProtocol.sizeProcessRecord(record);
                current.put(new String(record.bundle, StandardCharsets.UTF_8), record);
            }
            processes = Collections.unmodifiableMap(current);
            boolean connected = !ready;
            ready = true;
            Consumer<String> onReady = readiness;
            readiness = null;
            Map<String, RuntimeControlProtocol.ProcessRecord> update = processes;
            main.execute(() -> snapshot.accept(update));
            if (onReady != null) main.execute(() -> onReady.accept(null));
            Runnable onConnected = connectedListener;
            if (connected && onConnected != null) main.execute(onConnected);
            for (Integer key : requests.keySet().toArray(new Integer[0])) {
                Pending pending = requests.get(key);
                if (pending.operation == RuntimeControlProtocol.CONTROL_SECONDARY ||
                        pending.operation == RuntimeControlProtocol.CONTROL_DEVICE ||
                        pending.operation == RuntimeControlProtocol.CONTROL_SHUTDOWN ||
                        pending.operation == RuntimeControlProtocol.CONTROL_CATALOG ||
                        pending.operation == RuntimeControlProtocol.CONTROL_REMOVE_TASK ||
                        pending.operation == RuntimeControlProtocol.CONTROL_CLOSE_PRIMARY) continue;
                RuntimeControlProtocol.ProcessRecord record = processes.get(pending.bundle);
                pending.observed = pending.operation == RuntimeControlProtocol.CONTROL_TERMINATE ? record == null : record != null && record.state == 2;
                if (pending.accepted && pending.observed) finish(key, null);
            }
        } else if (frame.op == RuntimeControlProtocol.CONTROL_EXIT && frame.requestId == 0) {
            RuntimeControlProtocol.ProcessExit record =
                    RuntimeControlProtocol.readProcessExit(frame.payload, 0, frame.payload.length);
            if (exit != null) main.execute(() -> exit.accept(record));
            // The last app can leave before the manager sends an empty snapshot.
            String id = new String(record.bundle, StandardCharsets.UTF_8);
            RuntimeControlProtocol.ProcessRecord current = processes.get(id);
            if (current == null || current.pid != record.pid || current.generation != record.generation) return;
            for (Integer key : requests.keySet().toArray(new Integer[0])) {
                Pending pending = requests.get(key);
                if (pending.operation != RuntimeControlProtocol.CONTROL_TERMINATE || !id.equals(pending.bundle)) continue;
                pending.observed = true;
                if (pending.accepted) finish(key, null);
            }
        } else if (frame.op == RuntimeControlProtocol.CONTROL_DISPLAY && frame.requestId == 0) {
            RuntimeControlProtocol.SecondaryScene scene = frame.payload.length == 0 ? null :
                    RuntimeControlProtocol.readSecondaryScene(frame.payload, 0, frame.payload.length);
            if (display != null) main.execute(() -> display.accept(scene));
            for (Integer key : requests.keySet().toArray(new Integer[0])) {
                Pending pending = requests.get(key);
                if (pending.operation != RuntimeControlProtocol.CONTROL_SECONDARY) continue;
                pending.observed = java.util.Arrays.equals(pending.expectedDisplay, frame.payload);
                if (pending.accepted && pending.observed) finish(key, null);
            }
        } else if (frame.op == RuntimeControlProtocol.CONTROL_IDLE_SLEEP) {
            if (frame.payload.length != RuntimeControlProtocol.IDLE_SLEEP_STATE_MIN_BYTES)
                throw new IOException("Invalid idle sleep state size");
            RuntimeControlProtocol.IdleSleepState state = RuntimeControlProtocol.readIdleSleepState(
                    frame.payload, 0, frame.payload.length);
            updateIdleSleep(state.enabled != 0);
        } else if (frame.op == RuntimeControlProtocol.CONTROL_RESULT) {
            if (frame.payload.length != RuntimeControlProtocol.CONTROL_RESULT_MIN_BYTES)
                throw new IOException("Invalid control result size");
            RuntimeControlProtocol.ControlResult result = RuntimeControlProtocol.readControlResult(frame.payload, 0, frame.payload.length);
            Pending pending = requests.get(frame.requestId);
            if (pending == null) return;
            if (result.error != 0) finish(frame.requestId, "应用管理操作失败（" + result.error + "）");
            else {
                pending.accepted = true;
                if (pending.observed || pending.operation == RuntimeControlProtocol.CONTROL_DEVICE ||
                        pending.operation == RuntimeControlProtocol.CONTROL_SHUTDOWN ||
                        pending.operation == RuntimeControlProtocol.CONTROL_CATALOG ||
                        pending.operation == RuntimeControlProtocol.CONTROL_REMOVE_TASK ||
                        pending.operation == RuntimeControlProtocol.CONTROL_CLOSE_PRIMARY)
                    finish(frame.requestId, null);
            }
        } else throw new IOException("Unexpected control message");
    }

    private void finish(int key, String error) {
        Pending pending = requests.remove(key);
        if (pending == null) return;
        if (pending.timeout != null) pending.timeout.cancel(false);
        main.execute(() -> pending.done.accept(error));
    }

    private void disconnect() {
        ready = false;
        updateIdleSleep(false);
        if (peer != null) {
            LocalSockets.close(peer);
            peer = null;
        }
        for (Integer key : requests.keySet().toArray(new Integer[0])) finish(key, "应用管理连接已断开");
        processes = Collections.emptyMap();
        main.execute(() -> snapshot.accept(Collections.emptyMap()));
    }

    @Override public synchronized void close() {
        if (closed) return;
        closed = true;
        Consumer<String> onReady = readiness;
        readiness = null;
        if (onReady != null) main.execute(() -> onReady.accept("运行环境已关闭"));
        disconnect();
        writer.shutdownNow();
        deadlines.shutdownNow();
        try { server.close(); } catch (IOException ignored) { }
    }
}
