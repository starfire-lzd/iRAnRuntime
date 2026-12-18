// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.Activity;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.RectF;
import android.os.Bundle;
import android.os.SystemClock;
import android.util.Log;
import android.view.View;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.WindowManager;

import java.io.DataInputStream;
import java.io.EOFException;
import java.io.IOException;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;

public final class LiveSurfaceActivity extends Activity {
    private static final String TAG = "RuntimeLiveSurface";
    private static final int IRSF = 0x46535249;
    private static final int MAX_EDGE = 2048;
    private final Object sockets = new Object();
    private boolean stopped;
    private ServerSocket server;
    private Socket client;
    private SurfaceView surface;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        int port = getIntent().getIntExtra("iosruntime_surface_port", 0);
        if (port < 1024 || port > 65535) {
            finish();
            return;
        }
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        getWindow().setDecorFitsSystemWindows(false);
        surface = new SurfaceView();
        setContentView(surface);
        WindowInsetsController controls = getWindow().getInsetsController();
        if (controls != null) {
            controls.hide(WindowInsets.Type.systemBars());
        }
        new Thread(() -> listen(port), "Runtime IOSurface receiver").start();
    }

    private void listen(int port) {
        try (ServerSocket listener = new ServerSocket()) {
            listener.setReuseAddress(true);
            listener.bind(new InetSocketAddress(InetAddress.getByName("127.0.0.1"), port));
            synchronized (sockets) {
                if (stopped) return;
                server = listener;
            }
            Log.i(TAG, "IRSF listening port=" + port);
            try (Socket stream = listener.accept()) {
                synchronized (sockets) {
                    if (stopped) return;
                    client = stream;
                }
                receive(new DataInputStream(stream.getInputStream()));
            }
        } catch (EOFException end) {
            Log.i(TAG, "IRSF sender closed");
        } catch (IOException error) {
            synchronized (sockets) {
                if (!stopped) Log.e(TAG, "IRSF receiver: " + error.getMessage());
            }
        }
    }

    private void receive(DataInputStream stream) throws IOException {
        ByteBuffer header = ByteBuffer.allocate(24).order(ByteOrder.LITTLE_ENDIAN);
        long previousSequence = 0;
        long previousTimestamp = 0;
        for (;;) {
            stream.readFully(header.array());
            header.rewind();
            int magic = header.getInt();
            int width = header.getInt();
            int height = header.getInt();
            long sequence = Integer.toUnsignedLong(header.getInt());
            long timestamp = header.getLong();
            if (magic != IRSF || width < 1 || width > MAX_EDGE || height < 1 || height > MAX_EDGE ||
                    sequence <= previousSequence || timestamp <= previousTimestamp) {
                throw new IOException("invalid frame header");
            }
            byte[] packed = new byte[width * height * Integer.BYTES];
            stream.readFully(packed);
            int[] pixels = new int[width * height];
            ByteBuffer.wrap(packed).order(ByteOrder.LITTLE_ENDIAN).asIntBuffer().get(pixels);
            Bitmap bitmap = Bitmap.createBitmap(pixels, width, height, Bitmap.Config.ARGB_8888);
            Frame frame = new Frame(bitmap, sequence, timestamp, pixels[(height / 2) * width + width / 2]);
            runOnUiThread(() -> {
                if (!isDestroyed()) surface.show(frame);
            });
            previousSequence = sequence;
            previousTimestamp = timestamp;
        }
    }

    @Override
    protected void onDestroy() {
        synchronized (sockets) {
            stopped = true;
            try {
                if (client != null) client.close();
            } catch (IOException ignored) {
                // The sender may already have disconnected.
            }
            try {
                if (server != null) server.close();
            } catch (IOException ignored) {
                // The listener may already have stopped.
            }
        }
        super.onDestroy();
    }

    private static final class Frame {
        final Bitmap bitmap;
        final long sequence;
        final long timestamp;
        final int center;

        Frame(Bitmap bitmap, long sequence, long timestamp, int center) {
            this.bitmap = bitmap;
            this.sequence = sequence;
            this.timestamp = timestamp;
            this.center = center;
        }
    }

    private final class SurfaceView extends View {
        private final Paint paint = new Paint(Paint.FILTER_BITMAP_FLAG);
        private final RectF bounds = new RectF();
        private Frame frame;
        private long shown;

        SurfaceView() {
            super(LiveSurfaceActivity.this);
        }

        void show(Frame updated) {
            frame = updated;
            invalidate();
        }

        @Override
        protected void onDraw(Canvas canvas) {
            canvas.drawColor(Color.BLACK);
            if (frame == null) return;
            float scale = Math.min((float) getWidth() / frame.bitmap.getWidth(),
                                   (float) getHeight() / frame.bitmap.getHeight());
            float width = frame.bitmap.getWidth() * scale;
            float height = frame.bitmap.getHeight() * scale;
            float x = (getWidth() - width) / 2;
            float y = (getHeight() - height) / 2;
            bounds.set(x, y, x + width, y + height);
            canvas.drawBitmap(frame.bitmap, null, bounds, paint);
            if (frame.sequence != shown) {
                shown = frame.sequence;
                Log.i(TAG, "IRSF displayed seq=" + shown + " guest_ns=" + frame.timestamp +
                      " android_ns=" + SystemClock.elapsedRealtimeNanos() +
                      " center=" + Integer.toHexString(frame.center));
            }
        }
    }
}
