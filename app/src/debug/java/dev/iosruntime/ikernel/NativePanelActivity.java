// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.Activity;
import android.content.Intent;
import android.graphics.RectF;
import android.os.Bundle;
import android.util.Log;
import android.view.MotionEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.WindowManager;

import java.io.DataInputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Displays GPU buffers and returns digitizer events over ikernel's panel control link. */
public final class NativePanelActivity extends Activity {
    private final ExecutorService input = Executors.newSingleThreadExecutor();
    private volatile boolean stopped;
    private volatile Socket connection;
    private boolean resumed;
    private PanelView panel;
    private android.widget.TextView connectionStatus;
    private AndroidTextInputBridge textInput;
    private AndroidLocationBridge locationBridge;

    @Override
    public void onCreate(Bundle state) {
        super.onCreate(state);
        startService(new Intent(this, AndroidTrustService.class));
        locationBridge = new AndroidLocationBridge(this);
        boolean desktop = !getIntent().hasExtra("panel_port");
        int port = getIntent().getIntExtra("panel_port", 39784);
        if (desktop) startForegroundService(new Intent(this, AmapRuntimeService.class));
        if (port < 1024 || port > 65535) {
            finish();
            return;
        }
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        getWindow().setDecorFitsSystemWindows(false);
        getWindow().setBackgroundDrawableResource(android.R.color.black);
        panel = new PanelView();
        textInput = new AndroidTextInputBridge(panel, this::text);
        DisplayLink.setSizeListener(() -> panel.post(() -> {
            if (!stopped) panel.updateGeometry();
        }));
        android.widget.FrameLayout content = new android.widget.FrameLayout(this);
        content.addView(panel);
        connectionStatus = new android.widget.TextView(this);
        connectionStatus.setText("正在连接高德地图…");
        connectionStatus.setTextColor(android.graphics.Color.WHITE);
        connectionStatus.setGravity(android.view.Gravity.CENTER);
        content.addView(connectionStatus, new android.widget.FrameLayout.LayoutParams(
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT,
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT));
        setContentView(content);
        getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
                android.window.OnBackInvokedDispatcher.PRIORITY_OVERLAY,
                () -> {
                    if (connection == null) moveTaskToBack(true);
                    else sendPacket(ByteBuffer.allocate(20).order(ByteOrder.LITTLE_ENDIAN)
                            .putInt(0x4b424449).putInt(0).putInt(0).putInt(0).putInt(0).array());
                });
        WindowInsetsController controls = getWindow().getInsetsController();
        if (controls != null) controls.hide(WindowInsets.Type.systemBars());
        new Thread(() -> connect(port), "Native iOS panel controls").start();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        int previous = getIntent().getIntExtra("panel_port", 39784);
        setIntent(intent);
        if (!intent.hasExtra("panel_port")) startForegroundService(new Intent(this, AmapRuntimeService.class));
        if (intent.getIntExtra("panel_port", 39784) != previous) recreate();
    }

    private void connect(int port) {
        byte[] discard = new byte[65536];
        while (!stopped) {
            try (Socket socket = new Socket()) {
                socket.connect(new InetSocketAddress("127.0.0.1", port), 1000);
                socket.setTcpNoDelay(true);
                socket.getOutputStream().write(ByteBuffer.allocate(20).order(ByteOrder.LITTLE_ENDIAN)
                        .putInt(0x504e4449).putInt(2).putInt(1).putInt(0).putInt(0).array());
                connection = socket;
                runOnUiThread(() -> {
                    if (!stopped) {
                        connectionStatus.setVisibility(android.view.View.GONE);
                        panel.updateGeometry();
                    }
                });
                DataInputStream stream = new DataInputStream(socket.getInputStream());
                byte[] header = new byte[16];
                while (!stopped) {
                    stream.readFully(header);
                    ByteBuffer fields = ByteBuffer.wrap(header).order(ByteOrder.LITTLE_ENDIAN);
                    int magic = fields.getInt(), width = fields.getInt(), height = fields.getInt();
                    if (magic == 0x57504449) {
                        runOnUiThread(() -> {
                            if (!stopped) {
                                panel.powered = width != 0;
                                DisplayLink.setFrameRate(height);
                                panel.updateGeometry();
                            }
                        });
                        continue;
                    }
                    if (magic == 0x46494449) {
                        runOnUiThread(() -> { if (!stopped) textInput.focus(width != 0); });
                        continue;
                    }
                    if (magic == 0x52424449) {
                        if (width == 0) runOnUiThread(() -> moveTaskToBack(true));
                        continue;
                    }
                    if (magic == 0x52534449) continue;
                    if (magic != 0x42464449 || width < 1 || height < 1 || width > 8192 || height > 8192)
                        throw new IOException("invalid native panel packet");
                    // A frame may already be in flight when the control-only request arrives.
                    int remaining = width * height * 4;
                    while (remaining > 0) {
                        int count = Math.min(remaining, discard.length);
                        stream.readFully(discard, 0, count);
                        remaining -= count;
                    }
                }
            } catch (IOException error) {
                if (!stopped) Log.i("NativePanel", "Panel connection: " + error.getMessage());
            } finally {
                connection = null;
                runOnUiThread(() -> {
                    if (!stopped) {
                        textInput.focus(false);
                        connectionStatus.setText("高德连接已断开，正在重新连接…");
                        connectionStatus.setVisibility(android.view.View.VISIBLE);
                        panel.updateGeometry();
                    }
                });
            }
            if (!stopped) {
                try { Thread.sleep(500); }
                catch (InterruptedException end) { return; }
            }
        }
    }

    private void text(String text) {
        byte[] bytes = text.getBytes(java.nio.charset.StandardCharsets.UTF_8);
        byte[] packet = ByteBuffer.allocate(20 + bytes.length).order(ByteOrder.LITTLE_ENDIAN)
                .putInt(0x58544449).putInt(bytes.length).putInt(0).putInt(0).putInt(0).put(bytes).array();
        sendPacket(packet);
    }

    private void sendPacket(byte[] packet) {
        Socket target = connection;
        input.execute(() -> {
            if (target == null || target != connection || target.isClosed()) return;
            try {
                target.getOutputStream().write(packet);
                target.getOutputStream().flush();
            } catch (IOException error) {
                Log.i("NativePanel", "Input connection: " + error.getMessage());
            }
        });
    }

    private void touch(int finger, int phase, float x, float y) {
        if (phase != 1) Log.d("NativePanel", "Touch finger=" + finger + " phase=" + phase + " at=" + x + "," + y);
        byte[] packet = ByteBuffer.allocate(20).order(ByteOrder.LITTLE_ENDIAN)
                .putInt(0x43544449).putInt(finger).putInt(phase).putFloat(x).putFloat(y).array();
        sendPacket(packet);
    }

    @Override protected void onResume() {
        super.onResume();
        resumed = true;
        locationBridge.resume();
        if (panel != null && panel.getHolder().getSurface().isValid()) {
            DisplayLink.setSurface(panel.getHolder().getSurface());
            panel.updateGeometry();
        }
    }

    @Override protected void onPause() {
        resumed = false;
        locationBridge.pause();
        if (panel != null) DisplayLink.setSurface(null);
        super.onPause();
    }

    @Override public void onRequestPermissionsResult(int code, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(code, permissions, results);
        if (code == AndroidLocationBridge.PERMISSION_REQUEST) locationBridge.permissionResult();
    }

    @Override protected void onDestroy() {
        stopped = true;
        if (textInput != null) textInput.close();
        locationBridge.close();
        if (panel != null) {
            DisplayLink.setSizeListener(null);
            DisplayLink.setSurface(null);
        }
        Socket socket = connection;
        if (socket != null) {
            try { socket.close(); } catch (IOException ignored) { }
        }
        input.shutdown();
        super.onDestroy();
    }

    private final class PanelView extends SurfaceView implements SurfaceHolder.Callback {
        private final RectF bounds = new RectF();
        private boolean powered = true;

        PanelView() {
            super(NativePanelActivity.this);
            getHolder().addCallback(this);
            setFocusableInTouchMode(true);
        }

        @Override public boolean onCheckIsTextEditor() { return true; }

        @Override public android.view.inputmethod.InputConnection onCreateInputConnection(
                android.view.inputmethod.EditorInfo info) {
            return textInput.connection(info);
        }

        void updateGeometry() {
            long size = DisplayLink.frameSizeNative();
            int frameWidth = (int)(size >>> 32), frameHeight = (int)size;
            if (frameWidth == 0 || frameHeight == 0) {
                bounds.setEmpty();
                DisplayLink.setPanel(0, 0, 0, 0, false);
                return;
            }
            float scale = Math.min((float)getWidth() / frameWidth, (float)getHeight() / frameHeight);
            int width = Math.round(frameWidth * scale), height = Math.round(frameHeight * scale);
            int left = (getWidth() - width) / 2, top = (getHeight() - height) / 2;
            bounds.set(left, top, left + width, top + height);
            DisplayLink.setPanel(left, top, width, height, resumed && powered && connection != null);
        }

        @Override public void surfaceCreated(SurfaceHolder holder) {
            if (resumed && !stopped) DisplayLink.setSurface(holder.getSurface());
            updateGeometry();
        }

        @Override public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
            updateGeometry();
        }

        @Override public void surfaceDestroyed(SurfaceHolder holder) {
            DisplayLink.setSurface(null);
            bounds.setEmpty();
        }

        @Override public boolean onTouchEvent(MotionEvent event) {
            if (!powered || bounds.isEmpty()) return false;
            int action = event.getActionMasked(), index = event.getActionIndex();
            if (action == MotionEvent.ACTION_DOWN && !bounds.contains(event.getX(), event.getY())) return false;
            for (int i = 0; i < event.getPointerCount(); ++i) {
                if (action != MotionEvent.ACTION_MOVE && action != MotionEvent.ACTION_CANCEL && i != index) continue;
                int phase;
                if (action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_POINTER_DOWN) phase = 0;
                else if (action == MotionEvent.ACTION_MOVE) phase = 1;
                else if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_POINTER_UP) phase = 2;
                else if (action == MotionEvent.ACTION_CANCEL) phase = 3;
                else continue;
                float x = Math.max(0, Math.min(1, (event.getX(i) - bounds.left) / bounds.width()));
                float y = Math.max(0, Math.min(1, (event.getY(i) - bounds.top) / bounds.height()));
                touch(event.getPointerId(i), phase, x, y);
            }
            return true;
        }
    }
}
