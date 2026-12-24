// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;
import dev.iosruntime.ipc.FilesystemLocalServer;

import android.app.AlertDialog;
import android.net.LocalSocket;
import android.util.Log;
import java.io.DataInputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Map;

/** Owns setup confirmation sessions, pending requests, and their dialogs. */
final class PromptLink implements AutoCloseable {
    private final NativePanelActivity activity;
    private final Map<Integer, String> requests = new LinkedHashMap<>();
    private FilesystemLocalServer server;
    private LocalSocket presenter;
    private boolean connectPending;
    private volatile boolean stopped;
    private boolean resumed;
    private AlertDialog dialog;
    private int displayed;

    PromptLink(NativePanelActivity activity) { this.activity = activity; }

    void start() {
        try {
            server = new FilesystemLocalServer(new java.io.File(RuntimeStorage.base(activity), "root/private/var/tmp/carplay-prompt.sock"));
        } catch (IOException error) {
            Log.e("PromptLink", "Cannot start setup confirmation", error);
            return;
        }
        new Thread(() -> {
            while (!stopped) {
                try {
                    LocalSocket peer = server.accept();
                    new Thread(() -> read(peer), "RuntimePromptPeer").start();
                } catch (IOException error) {
                    if (!stopped) Log.w("PromptLink", "Setup listener disconnected", error);
                    return;
                }
            }
        }, "RuntimePrompt").start();
    }

    private void read(LocalSocket peer) {
        try (LocalSocket socket = peer) {
            DataInputStream input = new DataInputStream(socket.getInputStream());
            byte[] header = new byte[CarPlayPromptProtocol.PROMPT_HEADER_MIN_BYTES];
            while (!stopped) {
                input.readFully(header);
                CarPlayPromptProtocol.PromptHeader fields = CarPlayPromptProtocol.readPromptHeader(header, 0, header.length);
                byte[] packet = java.util.Arrays.copyOf(header, header.length + fields.length);
                input.readFully(packet, header.length, fields.length);
                CarPlayPromptProtocol.PromptMessage message = CarPlayPromptProtocol.readPromptMessage(packet, 0, packet.length);
                activity.runOnUiThread(() -> received(socket, message));
            }
        } catch (IOException | IllegalArgumentException error) {
            if (!stopped) Log.d("PromptLink", "Setup peer disconnected: " + error.getMessage());
        } finally {
            server.release(peer);
            activity.runOnUiThread(() -> {
                if (presenter == peer) {
                    presenter = null;
                    requests.clear();
                    dismiss();
                }
            });
        }
    }

    private void received(LocalSocket peer, CarPlayPromptProtocol.PromptMessage message) {
        if (stopped) return;
        switch (message.command) {
            case CarPlayPromptProtocol.PROMPT_HELLO:
                if (presenter != null && presenter != peer) {
                    try { presenter.close(); } catch (IOException ignored) { }
                    requests.clear();
                    dismiss();
                }
                presenter = peer;
                if (connectPending && send(CarPlayPromptProtocol.PROMPT_CONNECT, 0, false)) connectPending = false;
                break;
            case CarPlayPromptProtocol.PROMPT_CONNECT:
                connectPending = !send(CarPlayPromptProtocol.PROMPT_CONNECT, 0, false);
                break;
            case CarPlayPromptProtocol.PROMPT_REQUEST:
                if (peer != presenter) return;
                requests.put(message.requestId, new String(message.payload, StandardCharsets.UTF_8));
                showNext();
                break;
            case CarPlayPromptProtocol.PROMPT_CANCEL:
                if (peer != presenter) return;
                requests.remove(message.requestId);
                if (displayed == message.requestId) dismiss();
                break;
            default:
                break;
        }
    }

    void setResumed(boolean value) {
        resumed = value;
        if (value) showNext();
    }

    private void showNext() {
        if (stopped || !resumed || dialog != null || activity.isFinishing()) return;
        for (Map.Entry<Integer, String> request : requests.entrySet()) {
            if (!"assetConnect".equals(request.getValue())) continue;
            displayed = request.getKey();
            final int identifier = displayed;
            dialog = new AlertDialog.Builder(activity)
                    .setTitle("无线连接请求")
                    .setMessage("允许当前接收端连接到此设备吗？")
                    .setPositiveButton("允许", (d, w) -> respond(identifier, true))
                    .setNegativeButton("拒绝", (d, w) -> respond(identifier, false))
                    .setOnCancelListener(d -> respond(identifier, false))
                    .setOnDismissListener(d -> { dialog = null; displayed = 0; showNext(); })
                    .show();
            return;
        }
    }

    private void respond(int identifier, boolean accepted) {
        if (requests.remove(identifier) != null) send(CarPlayPromptProtocol.PROMPT_RESPONSE, identifier, accepted);
    }

    private boolean send(int command, int identifier, boolean accepted) {
        if (presenter == null) return false;
        CarPlayPromptProtocol.PromptMessage message = new CarPlayPromptProtocol.PromptMessage();
        message.magic = CarPlayPromptProtocol.PROMPT_MAGIC;
        message.command = command;
        message.requestId = identifier;
        message.value = accepted ? 1 : 0;
        try {
            presenter.getOutputStream().write(CarPlayPromptProtocol.writePromptMessage(message));
            return true;
        } catch (IOException error) {
            Log.w("PromptLink", "Cannot answer setup request", error);
            return false;
        }
    }

    private void dismiss() { if (dialog != null) dialog.dismiss(); }

    @Override public void close() {
        stopped = true;
        requests.clear();
        dismiss();
        if (server != null) {
            try { server.close(); } catch (IOException error) { Log.w("PromptLink", "Cannot close setup listener", error); }
        }
    }
}
