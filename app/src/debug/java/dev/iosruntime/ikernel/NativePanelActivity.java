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
    private AndroidLocationBridge locationBridge;

    @Override
    public void onCreate(Bundle state) {
        super.onCreate(state);
        startService(new Intent(this, AndroidTrustService.class));
        locationBridge = new AndroidLocationBridge(this);
        int port = getIntent().getIntExtra("panel_port", 0);
        if (port < 1024 || port > 65535) {
            finish();
            return;
        }
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        getWindow().setDecorFitsSystemWindows(false);
        getWindow().setBackgroundDrawableResource(android.R.color.black);
        panel = new PanelView();
        DisplayLink.setSizeListener(() -> panel.post(() -> {
            if (!stopped) panel.updateGeometry();
        }));
        setContentView(panel);
        WindowInsetsController controls = getWindow().getInsetsController();
        if (controls != null) controls.hide(WindowInsets.Type.systemBars());
        new Thread(() -> connect(port), "Native iOS panel controls").start();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        int previous = getIntent().getIntExtra("panel_port", 0);
        setIntent(intent);
        if (intent.getIntExtra("panel_port", 0) != previous) recreate();
    }

    private void connect(int port) {
        byte[] discard = new byte[65536];
        while (!stopped) {
            try (Socket socket = new Socket()) {
                socket.connect(new InetSocketAddress("127.0.0.1", port), 1000);
                socket.setTcpNoDelay(true);
                socket.getOutputStream().write(ByteBuffer.allocate(20).order(ByteOrder.LITTLE_ENDIAN)
                        .putInt(0x504e4449).putInt(2).putInt(0).putInt(0).putInt(0).array());
                connection = socket;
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
            }
            if (!stopped) {
                try { Thread.sleep(500); }
                catch (InterruptedException end) { return; }
            }
        }
    }

    private void touch(int finger, int phase, float x, float y) {
        if (phase != 1) Log.d("NativePanel", "Touch finger=" + finger + " phase=" + phase + " at=" + x + "," + y);
        byte[] packet = ByteBuffer.allocate(20).order(ByteOrder.LITTLE_ENDIAN)
                .putInt(0x43544449).putInt(finger).putInt(phase).putFloat(x).putFloat(y).array();
        Socket target = connection;
        input.execute(() -> {
            if (target == null || target != connection || target.isClosed()) return;
            try {
                OutputStream output = target.getOutputStream();
                output.write(packet);
                output.flush();
            } catch (IOException error) {
                Log.i("NativePanel", "Touch connection: " + error.getMessage());
            }
        });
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
            DisplayLink.setPanel(left, top, width, height, resumed && powered);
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
