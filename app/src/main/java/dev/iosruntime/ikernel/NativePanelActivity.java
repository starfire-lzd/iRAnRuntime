// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.RectF;
import android.os.Bundle;
import android.util.Log;
import android.view.MotionEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.WindowInsets;
import android.view.WindowInsetsController;

import java.io.IOException;

/** Displays GPU buffers and returns digitizer events over ikernel's panel control link. */
public final class NativePanelActivity extends Activity {
    static final String ACTION_CONNECT_DEVICE = "dev.iosruntime.CONNECT_DEVICE";
    private static final int BLUETOOTH_PERMISSION_REQUEST = 0x424c;
    private volatile boolean stopped;
    private PanelLink panelLink;
    private PanelLink.Endpoint keyboard, digitizer;
    private final HostDevices devices = new HostDevices();
    private HostDevices wirelessDevices;
    private HostEndpoints endpoints;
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
            startCarplayBridges();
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
    private final java.util.function.Consumer<Boolean> idleSleepObserver = enabled -> {
        if (this.panel != null) this.panel.setKeepScreenOn(resumed && !this.stopped && enabled);
    };
    private android.content.BroadcastReceiver bridgeStop;

    private static java.lang.ref.WeakReference<NativePanelActivity> session =
            new java.lang.ref.WeakReference<>(null);

    static boolean consumeDeviceRequest(Intent intent, boolean restored) {
        boolean requested = ACTION_CONNECT_DEVICE.equals(intent.getAction());
        if (requested) intent.setAction(null);
        return requested && !restored;
    }

    static void finishSession() {
        NativePanelActivity activity = session.get();
        if (activity == null) return;
        if (activity.getIntent().hasExtra("runtime_bundle_id")) activity.finishAndRemoveTask();
        else activity.finish();
    }

    static void finishEmptySceneSession() {
        NativePanelActivity activity = session.get();
        if (activity == null || activity.stopped || activity.getIntent().getBooleanExtra("carplay_viewer", false) || RuntimeService.wireless ||
                RuntimeService.bundleId != null || RuntimeService.secondaryBundle != null) return;
        activity.startActivity(new Intent(activity, RuntimeHomeActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP));
        finishSession();
    }

    private final Runnable showProgress = new Runnable() {
        @Override public void run() {
            if (stopped || panelLink != null && panelLink.isConnected()) return;
            String progress = RuntimeService.status;
            if (!progress.isEmpty()) connectionStatus.setText(progress);
            panel.postDelayed(this, 500);
        }
    };

    private String pendingApplication;
    private boolean switchingApplication;
    private PanelView panel;
    private android.widget.FrameLayout content, secondaryHost;
    private android.widget.LinearLayout displayControls;
    private android.widget.TextView displayStatus;
    private VirtualPanelDisplay virtualPanel;
    private final PanelCodec.Event[] editorStates = new PanelCodec.Event[2];
    private android.view.View secondaryInputView;

    static void refreshDevices() {
        NativePanelActivity activity = session.get();
        if (activity != null) activity.runOnUiThread(() -> activity.updateDevices(RuntimeService.wireless));
    }

    static void refreshRuntime() {
        NativePanelActivity activity = session.get();
        if (activity != null) activity.runOnUiThread(() -> {
            if (activity.stopped || activity.connectionStatus == null) return;
            if (activity.panelLink != null && activity.panelLink.isConnected()) {
                boolean empty = RuntimeService.activeBundles.isEmpty();
                activity.connectionStatus.setText("运行环境已就绪，请从首页选择应用");
                activity.connectionStatus.setVisibility(empty ? android.view.View.VISIBLE : android.view.View.GONE);
            }
        });
    }

    private void updateDevices(boolean connected) {
        if (stopped) return;
        if (connected) {
            startCarplayBridges();
            if (promptLink == null) {
                promptLink = new PromptLink(this);
                promptLink.start();
                promptLink.setResumed(resumed);
            }
        } else {
            if (promptLink != null) { promptLink.close(); promptLink = null; }
            if (wirelessDevices != null) { wirelessDevices.close(); wirelessDevices = null; }
            wifiBridge = null;
            bluetoothBridge = null;
        }
    }

    static void refreshDisplays() {
        NativePanelActivity activity = session.get();
        if (activity != null) activity.runOnUiThread(activity::updateDisplays);
    }

    private void updateDisplays() {
        if (stopped || panel == null) return;
        String secondary = RuntimeService.secondaryBundle;
        displayControls.setVisibility(secondary == null ? android.view.View.GONE : android.view.View.VISIBLE);
        secondaryHost.setVisibility(secondary == null ? android.view.View.GONE : android.view.View.VISIBLE);
        DisplayLink.setSplit(secondary != null);
        if (secondary == null) {
            if (virtualPanel != null) virtualPanel.close();
            virtualPanel = null;
            secondaryInputView = null;
            backFocus = 0;
            editorStates[1] = null;
            selectInput(panel);
            return;
        }
        int width = RuntimeService.secondaryWidth, height = RuntimeService.secondaryHeight;
        displayStatus.setText("副屏 " + width + "×" + height);
        if (virtualPanel != null) {
            virtualPanel.resize(width, height);
            virtualPanel.setResumed(resumed);
            return;
        }
        SurfaceView output = new SurfaceView(this) {
            @Override public boolean onCheckIsTextEditor() { return true; }
            @Override public android.view.inputmethod.InputConnection onCreateInputConnection(
                    android.view.inputmethod.EditorInfo info) {
                return inputView == this ? textInput.connection(info) : null;
            }
            @Override public boolean onTouchEvent(MotionEvent event) {
                if (getWidth() == 0 || getHeight() == 0) return false;
                selectInput(this);
                return dispatchTouch(event, VirtualPanelDisplay.bounds(RuntimeService.secondaryWidth,
                        RuntimeService.secondaryHeight), (float)RuntimeService.secondaryWidth / getWidth(),
                        (float)RuntimeService.secondaryHeight / getHeight(), true);
            }
        };
        secondaryInputView = output;
        output.setFocusableInTouchMode(true);
        virtualPanel = new VirtualPanelDisplay(this, secondaryHost, output, width, height,
                new VirtualPanelDisplay.Listener() {
            @Override public void failed(String error) {
                virtualPanel = null;
                secondaryHost.setVisibility(android.view.View.GONE);
                selectInput(panel);
                Log.e("RuntimeDisplay", "Virtual display failed: " + error);
                android.widget.Toast.makeText(NativePanelActivity.this,
                        "副屏不可用，已恢复主屏：" + error, android.widget.Toast.LENGTH_LONG).show();
                RuntimeService.setSecondary(null, width, height, result -> {
                    if (result != null) Log.e("RuntimeDisplay", "Close secondary scene: " + result);
                    else updateDisplays();
                });
            }
        });
        virtualPanel.setResumed(resumed);
    }

    private android.view.View inputView;
    private void selectInput(android.view.View view) {
        if (inputView == view) return;
        backSwipe.cancel();
        if (textInput != null) textInput.close();
        inputView = view;
        textInput = new AndroidTextInputBridge(view, this::text);
        PanelCodec.Event editor = editorStates[view == panel ? 0 : 1];
        if (editor != null) textInput.update(editor.width, editor.editor);
    }

    private void resizeSecondary() {
        android.widget.LinearLayout fields = new android.widget.LinearLayout(this);
        fields.setOrientation(android.widget.LinearLayout.VERTICAL);
        android.widget.EditText width = new android.widget.EditText(this);
        android.widget.EditText height = new android.widget.EditText(this);
        width.setHint("宽度（像素）");
        height.setHint("高度（像素）");
        width.setInputType(android.text.InputType.TYPE_CLASS_NUMBER);
        height.setInputType(android.text.InputType.TYPE_CLASS_NUMBER);
        width.setText(Integer.toString(RuntimeService.secondaryWidth));
        height.setText(Integer.toString(RuntimeService.secondaryHeight));
        fields.addView(width);
        fields.addView(height);
        android.app.AlertDialog dialog = new android.app.AlertDialog.Builder(this)
                .setTitle("副屏尺寸").setView(fields).setNegativeButton("取消", null)
                .setPositiveButton("应用", null).show();
        dialog.getButton(android.app.AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            int w, h;
            try { w = Integer.parseInt(width.getText().toString()); h = Integer.parseInt(height.getText().toString()); }
            catch (NumberFormatException error) { width.setError("请输入有效尺寸"); return; }
            if (w < 1 || h < 1 || w > 8192 || h > 8192) {
                width.setError("宽高范围为 1–8192 像素");
                return;
            }
            String id = RuntimeService.secondaryBundle;
            if (id == null) { dialog.dismiss(); return; }
            RuntimeService.setSecondary(id, w, h, error -> {
                if (error != null) android.widget.Toast.makeText(this, error, android.widget.Toast.LENGTH_LONG).show();
                else dialog.dismiss();
            });
        });
    }
    private android.widget.TextView connectionStatus;
    private AndroidTextInputBridge textInput;
    private AndroidLocationBridge locationBridge;

    @Override
    public void onCreate(Bundle state) {
        super.onCreate(state);
        if (!restoreInstallation()) {
            stopped = true;
            return;
        }
        NativePanelActivity previous = session.get();
        if (previous != null && !getIntent().hasExtra("panel_socket")
                && !getIntent().getBooleanExtra("carplay_bridges_only", false)) {
            previous.releasePanel(true);
            previous.finish();
        }
        endpoints = new HostEndpoints(RuntimeStorage.base(this));
        trustBound = bindService(new Intent(this, AndroidTrustService.class),
                trustConnection, BIND_AUTO_CREATE);
        boolean connectRequested = consumeDeviceRequest(getIntent(), state != null);
        boolean existingRuntime = RuntimeService.running;
        boolean carplayViewer = getIntent().getBooleanExtra("carplay_viewer", false);
        boolean bundled = !getIntent().getBooleanExtra("carplay_bridges_only", false)
                && !getIntent().hasExtra("panel_socket");

        if (bundled) locationBridge = RuntimeService.locationBridge(this);
        else {
            locationBridge = new AndroidLocationBridge(this);
            devices.start(locationBridge);
        }
        locationBridge.bind(this);
        if (!bundled) devices.start(new AudioLink(endpoints.path("audio")));
        if (bundled && existingRuntime) {
            String id = getIntent().getStringExtra("runtime_bundle_id");
            if (id != null) {
                // After a foreground exit, the buffer can still belong to the departed app.
                DisplayLink.beginSceneChange();
                if (id.equals(RuntimeService.bundleId)) pendingApplication = id;
                else activateApplication(id);
            }
        }
        if (bundled) {
            carplayViewer = RuntimeService.wireless || connectRequested;
            if (!existingRuntime) startForegroundService(new Intent(this, RuntimeService.class)
                    .putExtra("runtime_bundle_id", getIntent().getStringExtra("runtime_bundle_id"))
                    .putExtra("repair_assets", state == null && getIntent().getBooleanExtra("repair_assets", false))
                    .putExtra("carplay_viewer", carplayViewer));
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
        getWindow().setDecorFitsSystemWindows(false);
        getWindow().setBackgroundDrawableResource(android.R.color.black);
        panel = new PanelView();
        selectInput(panel);
        DisplayLink.setSizeListener(() -> panel.post(() -> {
            if (!stopped) {
                panel.updateGeometry();
                if (virtualPanel != null) virtualPanel.updateGeometry();
            }
        }));
        content = new android.widget.FrameLayout(this);
        android.widget.LinearLayout displays = new android.widget.LinearLayout(this);
        displays.setOrientation(android.widget.LinearLayout.HORIZONTAL);
        android.widget.FrameLayout mainHost = new android.widget.FrameLayout(this);
        mainHost.addView(panel);
        displays.addView(mainHost, new android.widget.LinearLayout.LayoutParams(0, -1, 1));
        secondaryHost = new android.widget.FrameLayout(this);
        secondaryHost.setVisibility(android.view.View.GONE);
        displays.addView(secondaryHost, new android.widget.LinearLayout.LayoutParams(0, -1, 1));
        content.addView(displays);
        connectionStatus = new android.widget.TextView(this);
        connectionStatus.setText(carplayViewer ? "正在连接车载显示…" : "正在连接应用…");
        connectionStatus.setTextColor(android.graphics.Color.WHITE);
        connectionStatus.setGravity(android.view.Gravity.CENTER);
        content.addView(connectionStatus, new android.widget.FrameLayout.LayoutParams(
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT,
                android.widget.FrameLayout.LayoutParams.MATCH_PARENT));
        if (bundled) {
            android.widget.Button home = new android.widget.Button(this);
            session = new java.lang.ref.WeakReference<>(this);
            if (!existingRuntime) panel.post(showProgress);
            else if (!carplayViewer) {
                connectionStatus.setVisibility(android.view.View.GONE);
                panel.postDelayed(() -> {
                    if (stopped || panelLink == null || panelLink.isConnected()) return;
                    connectionStatus.setText("正在连接应用显示…");
                    connectionStatus.setVisibility(android.view.View.VISIBLE);
                }, 500);
            }
            home.setText("返回首页");
            home.setOnClickListener(v -> startActivity(new Intent(this, RuntimeHomeActivity.class)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP)));
            content.addView(home, new android.widget.FrameLayout.LayoutParams(-2, -2,
                    android.view.Gravity.TOP | android.view.Gravity.END));
            if (carplayViewer || RuntimeService.wireless) updateDevices(true);
        }
        displayControls = new android.widget.LinearLayout(this);
        displayControls.setGravity(android.view.Gravity.CENTER_VERTICAL);
        displayControls.setBackgroundColor(0xcc000000);
        displayStatus = new android.widget.TextView(this);
        displayStatus.setTextColor(android.graphics.Color.WHITE);
        displayControls.addView(displayStatus);
        android.widget.Button resize = new android.widget.Button(this);
        resize.setText("副屏尺寸");
        resize.setOnClickListener(v -> resizeSecondary());
        displayControls.addView(resize);
        if (!carplayViewer && !RuntimeService.wireless) {
            android.widget.Button closePrimary = new android.widget.Button(this);
            closePrimary.setText("关闭主屏窗口");
            closePrimary.setOnClickListener(v -> RuntimeService.closePrimary(error -> {
                if (error != null) android.widget.Toast.makeText(this, error, android.widget.Toast.LENGTH_LONG).show();
                else if (secondaryInputView != null) selectInput(secondaryInputView);
            }));
            displayControls.addView(closePrimary);
        }
        android.widget.Button closeDisplay = new android.widget.Button(this);
        closeDisplay.setText("关闭副屏");
        closeDisplay.setOnClickListener(v -> RuntimeService.setSecondary(null,
                RuntimeService.secondaryWidth, RuntimeService.secondaryHeight, error -> {
                    if (error != null) android.widget.Toast.makeText(this, error, android.widget.Toast.LENGTH_LONG).show();
                }));
        displayControls.addView(closeDisplay);
        displayControls.setVisibility(android.view.View.GONE);
        content.addView(displayControls, new android.widget.FrameLayout.LayoutParams(-2, -2,
                android.view.Gravity.BOTTOM | android.view.Gravity.CENTER_HORIZONTAL));
        setContentView(content);
        getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
                android.window.OnBackInvokedDispatcher.PRIORITY_DEFAULT,
                android.os.Build.VERSION.SDK_INT >= 34 ? animatedBack() : this::commitBack);
        WindowInsetsController controls = getWindow().getInsetsController();
        if (controls != null) controls.hide(WindowInsets.Type.systemBars());
        if (!getIntent().getBooleanExtra("panel_control", !carplayViewer))
            connectionStatus.setVisibility(android.view.View.GONE);
        else
            startPanelLink();
        if (carplayViewer || bundled && RuntimeService.wireless) updateDevices(true);
        if (connectRequested && existingRuntime) RuntimeService.setDevice(true, error -> {
            if (error != null) android.widget.Toast.makeText(this, error, android.widget.Toast.LENGTH_LONG).show();
        });
    }

    private PromptLink promptLink;

    private void startCarplayBridges() {
        if (wifiBridge != null) return;
        wirelessDevices = new HostDevices();
        wifiBridge = new AndroidWifiBridge(this, endpoints.path("wifi"));
        wirelessDevices.start(wifiBridge);
        bluetoothBridge = new AndroidBluetoothBridge(this, endpoints.path("bluetooth"));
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
            wirelessDevices.start(bluetoothBridge);
        } else if (getIntent().getBooleanExtra("carplay_bridges_only", false)) {
            Log.w("CarplayBridges", "Missing existing permissions: " + missing);
        } else {
            requestPermissions(missing.toArray(new String[0]), BLUETOOTH_PERMISSION_REQUEST);
        }
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        String previous = getIntent().getStringExtra("panel_socket");
        boolean previousBridges = getIntent().getBooleanExtra("carplay_bridges_only", false);
        boolean connectRequested = consumeDeviceRequest(intent, false);
        setIntent(intent);
        if (!java.util.Objects.equals(previous, intent.getStringExtra("panel_socket"))
                || previousBridges != intent.getBooleanExtra("carplay_bridges_only", false)
                || previousBridges) recreate();
        else if (connectRequested) {
            updateDevices(true);
            RuntimeService.setDevice(true, error -> {
                if (error != null) android.widget.Toast.makeText(this, error, android.widget.Toast.LENGTH_LONG).show();
            });
        }
    }

    private void activateApplication(String id) {
        switchingApplication = true;
        RuntimeService.requestApplication(id, false, error -> {
            if (stopped || isFinishing()) return;
            switchingApplication = false;
            if (error == null) {
                panel.updateGeometry();
                return;
            }
            android.widget.Toast.makeText(this, error, android.widget.Toast.LENGTH_LONG).show();
            finishAndRemoveTask();
        });
    }

    private void startPanelLink() {
        String path = getIntent().getStringExtra("panel_socket");
        panelLink = new PanelLink(path == null ? endpoints.path("panel") : path, this::runOnUiThread, new PanelLink.Listener() {
            @Override public void connected() {
                if (getIntent().getBooleanExtra("carplay_viewer", false) && !getIntent().hasExtra("panel_socket")) {
                    connectionStatus.setText("无线桌面已启动\n请在接收端启动接收，并在此确认连接");
                } else {
                    connectionStatus.setVisibility(android.view.View.GONE);
                }
                panel.updateGeometry();
                refreshRuntime();
            }

            @Override public void disconnected() {
                backSwipe.reset();
                occupiedFingers = 0;
                editorStates[0] = editorStates[1] = null;
                textInput.close();
                connectionStatus.setText(getIntent().getBooleanExtra("carplay_viewer", false)
                        ? "车载显示已断开，正在重新连接…" : "应用显示连接已断开，正在重新连接…");
                connectionStatus.setVisibility(android.view.View.VISIBLE);
                panel.updateGeometry();
            }

            @Override public void error(IOException error) {
                Log.i("NativePanel", "Panel connection: " + error.getMessage());
            }
        });
        devices.start(panelLink);
        devices.start(panelLink.new Endpoint(PanelCodec.Type.POWER, event -> {
            panel.powered = event.width != 0;
            DisplayLink.setFrameRate(event.height);
            panel.updateGeometry();
        }));
        keyboard = panelLink.new Endpoint(PanelCodec.Type.FOCUS, event -> {
            editorStates[event.height] = event;
            android.view.View target = event.height == 0 ? panel : secondaryInputView;
            if (inputView == target) textInput.update(event.width, event.editor);
        });
        digitizer = panelLink.new Endpoint(PanelCodec.Type.TOUCH, null);
        devices.start(keyboard);
        devices.start(digitizer);
    }

    private android.view.View backTarget;
    private int backFocus, backGeneration;
    private String backBundle;
    private boolean backSplit, trackingBack, fromRight;
    private int occupiedFingers;
    private final RectF backBounds = new RectF();
    private final PanelBackSwipe backSwipe = new PanelBackSwipe(new PanelBackSwipe.Output() {
        @Override public void touch(int finger, int phase, float x, float y) {
            panelTouch(finger, phase, x, y, backSplit, backTarget != panel);
        }
        @Override public void later(Runnable step, long delay) { panel.postDelayed(step, delay); }
        @Override public boolean current() {
            return resumed && !stopped && hasWindowFocus() && session.get() == NativePanelActivity.this &&
                    panel.powered && !switchingApplication && pendingApplication == null &&
                    panelLink != null && panelLink.isConnected() &&
                    backTarget != null && backTarget.isShown() && backBounds.equals(backRegion(backTarget)) &&
                    backSplit == (RuntimeService.secondaryBundle != null) && backBundle != null &&
                    backGeneration == RuntimeService.processGeneration(backBundle) &&
                    backBundle.equals(backTarget == panel ? RuntimeService.bundleId : RuntimeService.secondaryBundle);
        }
    });

    @android.annotation.TargetApi(34)
    private android.window.OnBackInvokedCallback animatedBack() {
        return new android.window.OnBackAnimationCallback() {
            @Override public void onBackStarted(android.window.BackEvent event) {
                backSwipe.cancel();
                fromRight = event.getSwipeEdge() == android.window.BackEvent.EDGE_RIGHT;
                trackingBack = fromRight || event.getSwipeEdge() == android.window.BackEvent.EDGE_LEFT;
                if (!trackingBack) return;
                Log.d("NativePanel", "Back edge=" + event.getSwipeEdge());
                beginBack(event.getTouchX(), event.getTouchY());
                onBackProgressed(event);
            }
            @Override public void onBackProgressed(android.window.BackEvent event) {
                if (!trackingBack || backBounds.isEmpty()) return;
                backSwipe.move((event.getTouchX() - backBounds.left) / backBounds.width(),
                        (event.getTouchY() - backBounds.top) / backBounds.height(), fromRight);
            }
            @Override public void onBackCancelled() {
                if (trackingBack) backSwipe.end(false, false);
                trackingBack = false;
                Log.d("NativePanel", "Back cancelled");
            }
            @Override public void onBackInvoked() { commitBack(); }
        };
    }

    private RectF backRegion(android.view.View target) {
        RectF bounds = new RectF();
        if (target == null || !target.isShown() || target.getHeight() == 0 || target.getWidth() == 0) return bounds;
        if (target == panel && RuntimeService.bundleId != null) bounds.set(panel.bounds);
        else if (target == secondaryInputView && RuntimeService.secondaryBundle != null && virtualPanel != null) {
            bounds.set(0, 0, target.getWidth(), target.getHeight());
        } else return bounds;
        int[] location = new int[2];
        target.getLocationOnScreen(location);
        bounds.offset(location[0], location[1]);
        return bounds;
    }

    private PanelBackSwipe.Region routeRegion(RectF bounds) {
        return bounds.isEmpty() ? null : new PanelBackSwipe.Region(
                bounds.left, bounds.top, bounds.right, bounds.bottom);
    }

    private void beginBack(float screenX, float screenY) {
        backSwipe.cancel();
        backBounds.setEmpty();
        RectF main = backRegion(panel), secondary = backRegion(secondaryInputView);
        int target = PanelBackSwipe.target(routeRegion(main), routeRegion(secondary), screenX, screenY, backFocus);
        if (target < 0) return;
        backTarget = target == 0 ? panel : secondaryInputView;
        backSplit = RuntimeService.secondaryBundle != null;
        backBundle = target == 0 ? RuntimeService.bundleId : RuntimeService.secondaryBundle;
        backGeneration = RuntimeService.processGeneration(backBundle);
        backBounds.set(target == 0 ? main : secondary);
        float y = Float.isNaN(screenY) ? .5f : (screenY - backBounds.top) / backBounds.height();
        backSwipe.start(occupiedFingers, y);
    }

    private void commitBack() {
        Log.d("NativePanel", "Back commit interactive=" + trackingBack);
        if (!trackingBack) beginBack(Float.NaN, Float.NaN);
        backSwipe.end(true, !trackingBack);
        trackingBack = false;
    }

    private void panelTouch(int finger, int phase, float x, float y, boolean split, boolean secondary) {
        if (split) { x = x * .5f + (secondary ? .5f : 0); y = .25f + y * .5f; }
        touch(finger, phase, x, y);
    }

    private void text(int session, int operation, byte[] data) {
        if (keyboard != null) keyboard.send(PanelCodec.text(session, operation, data));
    }

    private void touch(int finger, int phase, float x, float y) {
        if (phase != 1) Log.d("NativePanel", "Touch finger=" + finger + " phase=" + phase + " at=" + x + "," + y);
        if (digitizer != null) digitizer.send(PanelCodec.touch(finger, phase, x, y));
    }

    private boolean restoreInstallation() {
        android.net.Uri uri = getIntent().getData();
        if (uri == null || !"androidruntime".equals(uri.getScheme())
                || !"application".equals(uri.getAuthority())) return true;
        try {
            org.json.JSONObject app = IpaTaskActivity.resolve(this, getIntent().getData());
            if (app != null) {
                getIntent().putExtra("runtime_bundle_id", app.getString("id"));
                return true;
            }
            android.widget.Toast.makeText(this, "应用已卸载", android.widget.Toast.LENGTH_LONG).show();
        } catch (Exception error) {
            android.widget.Toast.makeText(this, error.toString(), android.widget.Toast.LENGTH_LONG).show();
        }
        finishAndRemoveTask();
        return false;
    }

    @Override protected void onResume() {
        super.onResume();
        if (stopped || !restoreInstallation()) return;
        resumed = true;
        RuntimeControl.observeIdleSleep(idleSleepObserver, true);
        if (promptLink != null) promptLink.setResumed(true);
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
        locationBridge.resume(this);
        updateDisplays();
        if (panel != null && panel.getHolder().getSurface().isValid()) {
            panel.attachOutput(panel.getHolder());
        }
    }

    @Override protected void onPause() {
        backSwipe.cancel();
        resumed = false;
        RuntimeControl.observeIdleSleep(idleSleepObserver, false);
        idleSleepObserver.accept(false);
        if (promptLink != null) promptLink.setResumed(false);
        if (locationBridge != null) locationBridge.pause(this);
        // Keep the last frame attached until Android captures the task snapshot.
        if (virtualPanel != null) virtualPanel.setResumed(false);
        super.onPause();
    }

    @Override public void onRequestPermissionsResult(int code, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(code, permissions, results);
        if (code == AndroidLocationBridge.PERMISSION_REQUEST) locationBridge.permissionResult();
        if (code == BLUETOOTH_PERMISSION_REQUEST) {
            AndroidBluetoothBridge bridge = bluetoothBridge;
            if (bridge != null && bridge.hasConnectPermission() && wirelessDevices != null) wirelessDevices.start(bridge);
        }
    }

    private long preview;

    private void releasePreview() {
        if (preview == 0) return;
        DisplayLink.releasePreview(preview);
        preview = 0;
    }

    @Override protected void onDestroy() {
        releasePreview();
        releasePanel(false);
        super.onDestroy();
    }

    private void releasePanel(boolean switching) {
        if (stopped) return;
        backSwipe.cancel();
        stopped = true;
        RuntimeControl.observeIdleSleep(idleSleepObserver, false);
        idleSleepObserver.accept(false);
        if (session.get() == this) session.clear();
        if (panel != null) panel.removeCallbacks(showProgress);
        if (trustBound) {
            unbindService(trustConnection);
            trustBound = false;
        }
        if (bridgeStop != null) unregisterReceiver(bridgeStop);
        if (textInput != null) textInput.close();
        if (switching && panel != null && !switchingApplication && pendingApplication == null
                && getIntent().getData() != null && panel.getHolder().getSurface().isValid())
            preview = DisplayLink.holdPreview();
        if (virtualPanel != null) virtualPanel.close();
        if (panel != null) {
            DisplayLink.setSplit(false);
            DisplayLink.setSizeListener(null);
            DisplayLink.setSurface(null);
            if (!RuntimeService.running && !switching && !isChangingConfigurations()) DisplayLink.stop();
        }
        if (promptLink != null) promptLink.close();
        if (wirelessDevices != null) wirelessDevices.close();
        locationBridge.unbind(this);
        devices.close();
        wifiBridge = null;
        bluetoothBridge = null;
        if (bridgeLocationBound) {
            unbindService(bridgeLocationConnection);
            bridgeLocationBound = false;
        }
    }

    private boolean dispatchTouch(MotionEvent event, RectF bounds, float scaleX, float scaleY, boolean secondary) {
        if (!panel.powered || bounds.isEmpty()) return false;
        int action = event.getActionMasked(), index = event.getActionIndex();
        if (action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_POINTER_DOWN) backSwipe.cancel();
        if (action == MotionEvent.ACTION_DOWN && !bounds.contains(event.getX() * scaleX, event.getY() * scaleY)) return false;
        if (action == MotionEvent.ACTION_DOWN) backFocus = secondary ? 1 : 0;
        if (action == MotionEvent.ACTION_UP && !getWindow().getDecorView().getRootWindowInsets()
                .isVisible(WindowInsets.Type.ime())) textInput.showIfEditing();
        for (int i = 0; i < event.getPointerCount(); ++i) {
            if (action != MotionEvent.ACTION_MOVE && action != MotionEvent.ACTION_CANCEL && i != index) continue;
            int phase;
            if (action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_POINTER_DOWN) phase = 0;
            else if (action == MotionEvent.ACTION_MOVE) phase = 1;
            else if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_POINTER_UP) phase = 2;
            else if (action == MotionEvent.ACTION_CANCEL) phase = 3;
            else continue;
            float x = Math.max(0, Math.min(1, (event.getX(i) * scaleX - bounds.left) / bounds.width()));
            float y = Math.max(0, Math.min(1, (event.getY(i) * scaleY - bounds.top) / bounds.height()));
            int finger = event.getPointerId(i);
            if (phase == 0) occupiedFingers |= 1 << finger;
            if (phase >= 2) occupiedFingers &= ~(1 << finger);
            panelTouch(finger, phase, x, y, RuntimeService.secondaryBundle != null, secondary);
        }
        return true;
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
            return inputView == this ? textInput.connection(info) : null;
        }

        void updateGeometry() {
            // Android can capture the task after onPause and before surfaceDestroyed.
            // Late size callbacks must preserve the last visible frame during that interval.
            if (stopped || !resumed) return;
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
            float density = getResources().getDisplayMetrics().density;
            int exclusion = Math.min(height, (int)(200 * density));
            int y = top + (height - exclusion) / 2;
            setSystemGestureExclusionRects(java.util.Collections.singletonList(new android.graphics.Rect(
                    left, y, left + Math.min(width / 2, (int)Math.ceil(48 * density)), y + exclusion)));
            DisplayLink.setPanel(left, top, width, height, resumed && powered && !switchingApplication);
        }

        @Override public void surfaceCreated(SurfaceHolder holder) {
            if (resumed && !stopped) attachOutput(holder);
        }

        void attachOutput(SurfaceHolder holder) {
            if (switchingApplication || pendingApplication != null)
                DisplayLink.setPanel(0, 0, 0, 0, false);
            DisplayLink.setSurface(holder.getSurface());
            String id = pendingApplication;
            pendingApplication = null;
            if (id != null) activateApplication(id);
            updateGeometry();
        }

        @Override public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
            updateGeometry();
        }

        @Override public void surfaceDestroyed(SurfaceHolder holder) {
            releasePreview();
            backSwipe.cancel();
            setSystemGestureExclusionRects(java.util.Collections.emptyList());
            if (!stopped) DisplayLink.setSurface(null);
            bounds.setEmpty();
        }

        @Override public boolean onTouchEvent(MotionEvent event) {
            selectInput(this);
            return dispatchTouch(event, bounds, 1, 1, false);
        }

    }
}
