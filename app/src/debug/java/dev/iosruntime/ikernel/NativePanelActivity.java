// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.RectF;
import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioTrack;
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
import java.io.File;
import java.nio.file.Files;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Displays GPU buffers and returns digitizer events over ikernel's panel control link. */
public final class NativePanelActivity extends Activity {
    private static final int BLUETOOTH_PERMISSION_REQUEST = 0x424c;
    private final ExecutorService input = Executors.newSingleThreadExecutor();
    private volatile boolean stopped;
    private volatile Socket connection;
    private volatile Socket audioConnection;
    private volatile AndroidWifiBridge wifiBridge;
    private volatile AndroidBluetoothBridge bluetoothBridge;
    private boolean bridgeLocationBound;
    private final android.content.ServiceConnection bridgeLocationConnection = new android.content.ServiceConnection() {
        @Override public void onServiceConnected(android.content.ComponentName name, android.os.IBinder binder) {
            if (stopped || isFinishing()) return;
            if (!((CarplayBridgeLocationService.LocalBinder) binder).isReady()) {
                Log.e("CarplayBridges", "Location foreground service unavailable");
                finish();
                return;
            }
            startCarplayBridges(getIntent().getIntExtra("panel_port", 39784));
            moveTaskToBack(true);
        }
        @Override public void onServiceDisconnected(android.content.ComponentName name) { finish(); }
    };
    private boolean trustBound;
    private final android.content.ServiceConnection trustConnection = new android.content.ServiceConnection() {
        @Override public void onServiceConnected(android.content.ComponentName name, android.os.IBinder service) { }
        @Override public void onServiceDisconnected(android.content.ComponentName name) { }
    };
    private boolean resumed;
    private android.content.BroadcastReceiver bridgeStop;

    private PanelView panel;
    private android.widget.TextView connectionStatus;
    private AndroidTextInputBridge textInput;
    private AndroidLocationBridge locationBridge;

    @Override
    public void onCreate(Bundle state) {
        super.onCreate(state);
        trustBound = bindService(new Intent(this, AndroidTrustService.class),
                trustConnection, BIND_AUTO_CREATE);
        locationBridge = new AndroidLocationBridge(this);
        boolean carplayViewer = getIntent().getBooleanExtra("carplay_viewer", false);
        boolean bundled = !getIntent().getBooleanExtra("carplay_bridges_only", false)
                && !getIntent().hasExtra("panel_port");
        int port = getIntent().getIntExtra("panel_port", 39784);
        if (bundled) {
            startForegroundService(new Intent(this, AmapRuntimeService.class)
                    .putExtra("carplay_viewer", carplayViewer));
        }
        if (port < 1024 || port > 65535) {
            finish();
            return;
        }
        if (getIntent().getBooleanExtra("carplay_bridges_only", false)) {
            bridgeStop = new android.content.BroadcastReceiver() {
                @Override public void onReceive(android.content.Context context, Intent intent) {
                    if (getIntent().getStringExtra("bridge_owner").equals(intent.getStringExtra("bridge_owner")))
                        finish();
                }
            };
            registerReceiver(bridgeStop, new android.content.IntentFilter("dev.androidruntime.STOP_CARPLAY_BRIDGES"),
                    android.content.Context.RECEIVER_EXPORTED);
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
        connectionStatus.setText(carplayViewer ? "正在连接车载显示…" : "正在连接高德地图…");
        connectionStatus.setTextColor(android.graphics.Color.WHITE);
        connectionStatus.setGravity(android.view.Gravity.CENTER);
        content.addView(connectionStatus, new android.widget.FrameLayout.LayoutParams(
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT,
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT));
        if (bundled) {
            android.widget.Button home = new android.widget.Button(this);
            home.setText("返回测试首页");
            home.setOnClickListener(v -> finish());
            content.addView(home, new android.widget.FrameLayout.LayoutParams(-2, -2,
                    android.view.Gravity.TOP | android.view.Gravity.END));
            if (carplayViewer) panel.postDelayed(checkPrompt, 1000);
        }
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
        if (!getIntent().getBooleanExtra("panel_control", !carplayViewer))
            connectionStatus.setVisibility(android.view.View.GONE);
        else
            new Thread(() -> connect(port), "Native iOS panel controls").start();
        if (!bundled || carplayViewer)
            new Thread(() -> audio(port), "Native iOS audio link").start();
        if (carplayViewer) startCarplayBridges(port);
    }

    private android.app.AlertDialog confirmation;
    private File pendingRequest;
    private final Runnable checkPrompt = new Runnable() {
        @Override public void run() {
            if (stopped) return;
            panel.postDelayed(this, 1000);
            if (confirmation != null && !pendingRequest.exists()) confirmation.dismiss();
            if (!resumed || confirmation != null || isFinishing()) return;
            File tmp = new File(getFilesDir(), "amap/root/private/var/tmp");
            File[] dirs = tmp.listFiles(f -> f.getName().startsWith("carplay-prompts."));
            if (dirs == null) return;
            for (File dir : dirs) {
                File[] requests = dir.listFiles(f -> f.getName().endsWith(".request"));
                if (requests == null) continue;
                for (File request : requests) {
                    File choice = new File(request.getPath() + ".choice");
                    if (choice.exists()) continue;
                    try {
                        if (!new String(Files.readAllBytes(request.toPath()), java.nio.charset.StandardCharsets.UTF_8)
                                .startsWith("prompt=assetConnect\n")) continue;
                    } catch (IOException expired) { continue; }
                    pendingRequest = request;
                    confirmation = new android.app.AlertDialog.Builder(NativePanelActivity.this)
                            .setTitle("无线连接请求")
                            .setMessage("允许当前接收端连接到此设备吗？")
                            .setPositiveButton("允许", (d, w) -> respond(request, choice, true))
                            .setNegativeButton("拒绝", (d, w) -> respond(request, choice, false))
                            .setOnCancelListener(d -> respond(request, choice, false))
                            .setOnDismissListener(d -> confirmation = null).show();
                    return;
                }
            }
        }
    };

    private void respond(File request, File choice, boolean allow) {
        if (!request.isFile()) return;
        try {
            Files.write(choice.toPath(), (allow ? "yes" : "no").getBytes(java.nio.charset.StandardCharsets.UTF_8));
        } catch (IOException error) { Log.w("NativePanel", "Connection request expired", error); }
    }

    private void startCarplayBridges(int port) {
        wifiBridge = new AndroidWifiBridge(this, port);
        new Thread(wifiBridge::run, "Native iOS wifi link").start();
        bluetoothBridge = new AndroidBluetoothBridge(this, port);
        java.util.ArrayList<String> missing = new java.util.ArrayList<>();
        if (!bluetoothBridge.hasConnectPermission())
            missing.add(Manifest.permission.BLUETOOTH_CONNECT);
        if (checkSelfPermission("android.permission.NEARBY_WIFI_DEVICES")
            != android.content.pm.PackageManager.PERMISSION_GRANTED)
            missing.add("android.permission.NEARBY_WIFI_DEVICES");
        if (checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
            missing.add(Manifest.permission.ACCESS_COARSE_LOCATION);
            missing.add(Manifest.permission.ACCESS_FINE_LOCATION);
        }
        if (missing.isEmpty()) {
            bluetoothBridge.start();
        } else if (getIntent().getBooleanExtra("carplay_bridges_only", false)) {
            Log.w("CarplayBridges", "Missing existing permissions: " + missing);
        } else {
            requestPermissions(missing.toArray(new String[0]), BLUETOOTH_PERMISSION_REQUEST);
        }
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        int previous = getIntent().getIntExtra("panel_port", 39784);
        boolean previousViewer = getIntent().getBooleanExtra("carplay_viewer", false);
        boolean previousBridges = getIntent().getBooleanExtra("carplay_bridges_only", false);
        setIntent(intent);
        if (intent.getIntExtra("panel_port", 39784) != previous
                || previousBridges != intent.getBooleanExtra("carplay_bridges_only", false)
                || previousViewer != intent.getBooleanExtra("carplay_viewer", false)
                || previousBridges) recreate();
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
                        if (getIntent().getBooleanExtra("carplay_viewer", false) && !getIntent().hasExtra("panel_port")) {
                            connectionStatus.setText("无线桌面已启动\n请在接收端启动接收，并在此确认连接");
                        } else {
                            connectionStatus.setVisibility(android.view.View.GONE);
                        }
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
                        connectionStatus.setText(getIntent().getBooleanExtra("carplay_viewer", false)
                                ? "车载显示已断开，正在重新连接…" : "高德连接已断开，正在重新连接…");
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

    private void audio(int panelPort) {
        while (!stopped) {
            try (Socket socket = new Socket()) {
                socket.connect(new InetSocketAddress("127.0.0.1", panelPort + 1), 1000);
                audioConnection = socket;
                Log.i("NativePanel", "Audio link connected on port " + (panelPort + 1));
                DataInputStream stream = new DataInputStream(socket.getInputStream());
                byte[] header = new byte[16];
                stream.readFully(header);
                ByteBuffer fields = ByteBuffer.wrap(header).order(ByteOrder.LITTLE_ENDIAN);
                int magic = fields.getInt(), rate = fields.getInt(),
                        channels = fields.getInt(), bits = fields.getInt();
                if (magic != 0x55414449 || rate < 8000 || rate > 192000
                        || channels < 1 || channels > 2 || (bits != 16 && bits != 32)) {
                    Log.i("NativePanel", "Unsupported audio format magic=" + Integer.toHexString(magic)
                            + " rate=" + rate + " channels=" + channels + " bits=" + bits);
                    continue;
                }
                int channelMask = channels == 1
                        ? AudioFormat.CHANNEL_OUT_MONO : AudioFormat.CHANNEL_OUT_STEREO;
                int encoding = bits == 16
                        ? AudioFormat.ENCODING_PCM_16BIT : AudioFormat.ENCODING_PCM_FLOAT;
                int minBuffer = AudioTrack.getMinBufferSize(rate, channelMask, encoding);
                int bufferBytes = Math.max(minBuffer, rate * channels * (bits / 8) / 5);
                AudioTrack track = new AudioTrack.Builder()
                        .setAudioAttributes(new AudioAttributes.Builder()
                                .setUsage(AudioAttributes.USAGE_MEDIA)
                                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
                        .setAudioFormat(new AudioFormat.Builder()
                                .setSampleRate(rate).setChannelMask(channelMask)
                                .setEncoding(encoding).build())
                        .setBufferSizeInBytes(bufferBytes)
                        .setTransferMode(AudioTrack.MODE_STREAM)
                        .build();
                track.play();
                Log.i("NativePanel", "Audio playback " + rate + " Hz channels=" + channels + " bits=" + bits);
                byte[] pcm = new byte[Math.max(1024, (bits / 8) * channels * 256)];
                while (!stopped) {
                    int count = stream.read(pcm);
                    if (count < 0) break;
                    if (count > 0) track.write(pcm, 0, count);
                }
                track.stop();
                track.release();
            } catch (IOException error) {
                if (!stopped) Log.i("NativePanel", "Audio link: " + error.getMessage());
            } finally {
                audioConnection = null;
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
        if (getIntent().getBooleanExtra("carplay_bridges_only", false) && !bridgeLocationBound && !isFinishing()) {
            if (checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
                Log.e("CarplayBridges", "Existing fine location permission required");
                finish();
                return;
            }
            bridgeLocationBound = bindService(new Intent(this, CarplayBridgeLocationService.class),
                    bridgeLocationConnection, BIND_AUTO_CREATE);
            if (!bridgeLocationBound) finish();
        }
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
        if (code == BLUETOOTH_PERMISSION_REQUEST) {
            AndroidBluetoothBridge bridge = bluetoothBridge;
            if (bridge != null && bridge.hasConnectPermission()) bridge.start();
        }
    }

    @Override protected void onDestroy() {
        stopped = true;
        if (panel != null) panel.removeCallbacks(checkPrompt);
        if (confirmation != null) confirmation.dismiss();
        if (trustBound) {
            unbindService(trustConnection);
            trustBound = false;
        }
        if (bridgeStop != null) unregisterReceiver(bridgeStop);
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
        Socket audioSocket = audioConnection;
        if (audioSocket != null) {
            try { audioSocket.close(); } catch (IOException ignored) { }
        }
        AndroidWifiBridge bridge = wifiBridge;
        if (bridge != null) {
            bridge.close();
            wifiBridge = null;
        }
        AndroidBluetoothBridge bt = bluetoothBridge;
        if (bt != null) {
            bt.close();
            bluetoothBridge = null;
        }
        if (bridgeLocationBound) {
            unbindService(bridgeLocationConnection);
            bridgeLocationBound = false;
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
