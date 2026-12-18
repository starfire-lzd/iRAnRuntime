// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.Activity;
import android.content.Intent;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.RectF;
import android.os.Bundle;
import android.util.Log;
import android.view.MotionEvent;
import android.view.View;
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

/** Displays ikernel's native panel and returns digitizer events over its panel link. */
public final class NativePanelActivity extends Activity {
    private final ExecutorService input = Executors.newSingleThreadExecutor();
    private volatile boolean stopped;
    private volatile Socket connection;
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
        panel = new PanelView();
        setContentView(panel);
        WindowInsetsController controls = getWindow().getInsetsController();
        if (controls != null) controls.hide(WindowInsets.Type.systemBars());
        new Thread(() -> connect(port), "Native iOS panel").start();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        int previous = getIntent().getIntExtra("panel_port", 0);
        setIntent(intent);
        if (intent.getIntExtra("panel_port", 0) != previous) recreate();
    }

    private void connect(int port) {
        while (!stopped) {
            try (Socket socket = new Socket()) {
                connection = socket;
                socket.connect(new InetSocketAddress("127.0.0.1", port), 1000);
                socket.setTcpNoDelay(true);
                socket.getOutputStream().write(ByteBuffer.allocate(20).order(ByteOrder.LITTLE_ENDIAN)
                        .putInt(0x504e4449).putInt(0).putInt(0).putInt(0).putInt(0).array());
                DataInputStream stream = new DataInputStream(socket.getInputStream());
                byte[] header = new byte[16];
                while (!stopped) {
                    stream.readFully(header);
                    ByteBuffer fields = ByteBuffer.wrap(header).order(ByteOrder.LITTLE_ENDIAN);
                    int magic = fields.getInt(), width = fields.getInt(), height = fields.getInt();
                    long sequence = Integer.toUnsignedLong(fields.getInt());
                    if (magic == 0x57504449 || magic == 0x52534449) continue;
                    if (magic != 0x42464449 || width < 1 || height < 1 || width > 8192 || height > 8192)
                        throw new IOException("invalid native panel frame");
                    byte[] rgba = new byte[width * height * 4];
                    stream.readFully(rgba);
                    int[] pixels = new int[width * height];
                    for (int i = 0, j = 0; i < pixels.length; ++i, j += 4)
                        pixels[i] = ((rgba[j + 3] & 255) << 24) | ((rgba[j] & 255) << 16)
                                | ((rgba[j + 1] & 255) << 8) | (rgba[j + 2] & 255);
                    Bitmap frame = Bitmap.createBitmap(pixels, width, height, Bitmap.Config.ARGB_8888);
                    runOnUiThread(() -> {
                        if (!stopped) panel.show(frame);
                    });
                    Log.i("NativePanel", "IDFB received seq=" + sequence + " " + width + "x" + height);
                }
            } catch (IOException error) {
                if (!stopped) {
                    Log.i("NativePanel", "Panel connection: " + error.getMessage());
                    runOnUiThread(() -> { if (!stopped) panel.show(null); });
                }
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
        input.execute(() -> {
            Socket socket = connection;
            if (socket == null || !socket.isConnected() || socket.isClosed()) return;
            try {
                OutputStream output = socket.getOutputStream();
                output.write(packet);
                output.flush();
            } catch (IOException error) {
                Log.i("NativePanel", "Touch connection: " + error.getMessage());
            }
        });
    }

    @Override protected void onResume() {
        super.onResume();
        locationBridge.resume();
    }
    @Override protected void onPause() {
        locationBridge.pause();
        super.onPause();
    }
    @Override public void onRequestPermissionsResult(int code, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(code, permissions, results);
        if (code == AndroidLocationBridge.PERMISSION_REQUEST) locationBridge.permissionResult();
    }

    @Override
    protected void onDestroy() {
        locationBridge.close();
        stopped = true;
        Socket socket = connection;
        if (socket != null) {
            try { socket.close(); } catch (IOException ignored) { }
        }
        input.shutdown();
        super.onDestroy();
    }

    private final class PanelView extends View {
        private final Paint paint = new Paint(Paint.FILTER_BITMAP_FLAG);
        private final RectF bounds = new RectF();
        private Bitmap frame;

        PanelView() { super(NativePanelActivity.this); }

        void show(Bitmap image) {
            frame = image;
            invalidate();
        }

        @Override
        protected void onDraw(Canvas canvas) {
            canvas.drawColor(Color.BLACK);
            if (frame == null) {
                paint.setColor(Color.WHITE);
                paint.setTextSize(18 * getResources().getDisplayMetrics().scaledDensity);
                paint.setTextAlign(Paint.Align.CENTER);
                canvas.drawText("正在连接 iOS…", getWidth() / 2f, getHeight() / 2f, paint);
                return;
            }
            float scale = Math.min((float)getWidth() / frame.getWidth(), (float)getHeight() / frame.getHeight());
            float width = frame.getWidth() * scale, height = frame.getHeight() * scale;
            float left = (getWidth() - width) / 2, top = (getHeight() - height) / 2;
            bounds.set(left, top, left + width, top + height);
            canvas.drawBitmap(frame, null, bounds, paint);
        }

        @Override
        public boolean onTouchEvent(MotionEvent event) {
            if (frame == null || bounds.isEmpty()) return false;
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
