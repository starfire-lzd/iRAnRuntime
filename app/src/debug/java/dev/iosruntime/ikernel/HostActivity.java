// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.Activity;
import android.content.Intent;
import android.content.ServiceConnection;
import android.content.ComponentName;
import android.os.IBinder;
import android.graphics.Rect;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.util.DisplayMetrics;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.io.RandomAccessFile;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.StandardCopyOption;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.TimeUnit;

public final class HostActivity extends Activity {
    private static final String MANAGER = "/usr/local/bin/runtime-manager";
    private static final String NATIVE_LOCATION = "/usr/local/bin/native-location";
    private static final String NATIVE_MOTION = "/usr/local/bin/native-motion";
    private static final String SERVICES = "/usr/local/bin/runtime-services";
    private static final String RENDER = "/usr/local/bin/RuntimeRender";
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Runnable refresh = this::refreshLog;
    private volatile Process child;
    private volatile Thread worker;
    private volatile boolean stopping, destroyed;
    private boolean preparing, resumed, trustBound;
    private File logFile;
    private File groupFile;
    private TextView status;
    private TextView output;
    private ScrollView scroll;
    private Button bootstrapProbe;
    private Button renderProbe;
    private Button nativeLocationProbe;
    private Button nativeMotionProbe;
    private Button launchApp;
    private Button stop;

    private AndroidLocationBridge locationBridge;
    private VideoDecoderLink video;
    private volatile GpuHost gpu;

    private final ServiceConnection trustConnection = new ServiceConnection() {
        @Override public void onServiceConnected(ComponentName name, IBinder binder) { }
        @Override public void onServiceDisconnected(ComponentName name) { }
    };

    @Override
    public void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        LinearLayout content = new LinearLayout(this);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setPadding(20, 20, 20, 20);
        status = new TextView(this);
        status.setText("运行资源：" + new File(RuntimeStorage.base(this), "root"));
        content.addView(status);

        bootstrapProbe = addButton(content, "运行 Bootstrap 探针", () -> launch(null, false, null));
        renderProbe = addButton(content, "运行渲染探针", () -> launch(null, true, null));
        nativeLocationProbe = addButton(content, "运行原生定位验收", () -> launch(null, false, "native-location"));
        nativeMotionProbe = addButton(content, "运行原生运动验收", () -> launch(null, false, "native-motion"));
        EditText app = new EditText(this);
        app.setHint("已安装应用的 Bundle ID");
        app.setSingleLine();
        content.addView(app);
        launchApp = addButton(content, "运行已安装应用", () -> {
            String bundle = app.getText().toString().trim();
            if (bundle.isEmpty() || bundle.startsWith("/")) {
                app.setError("请输入已安装应用的 Bundle ID");
                return;
            }
            launch(bundle, false, null);
        });
        stop = addButton(content, "停止", this::stopGuest);
        stop.setEnabled(false);

        output = new TextView(this);
        output.setTextIsSelectable(true);
        scroll = new ScrollView(this);
        scroll.addView(output);
        content.addView(scroll, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, 0, 1));
        setContentView(content);
        if (savedInstanceState == null) receiveProbe(getIntent());
    }

    @Override protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        receiveProbe(intent);
    }

    private void receiveProbe(Intent intent) {
        if (intent == null) return;
        String probe = intent.getStringExtra("probe");
        if (!"native-location".equals(probe) && !"native-motion".equals(probe)) return;
        intent.removeExtra("probe");
        handler.post(() -> { if (!destroyed) launch(null, false, probe); });
    }

    private Button addButton(LinearLayout parent, String label, Runnable action) {
        Button button = new Button(this);
        button.setText(label);
        button.setOnClickListener(view -> action.run());
        parent.addView(button);
        return button;
    }

    private void installGuestAsset(File root, String guestPath, String asset) throws IOException {
        File target = new File(root, guestPath.substring(1));
        Files.createDirectories(target.getParentFile().toPath());
        try (InputStream binary = getAssets().open(asset)) {
            Files.copy(binary, target.toPath(), StandardCopyOption.REPLACE_EXISTING);
        }
        if (!target.setExecutable(true, true)) {
            throw new IOException("Cannot mark " + guestPath + " executable");
        }
    }

    static List<String> managerArguments(String bundle, boolean render, String nativeProbe) {
        if (nativeProbe != null) return Arrays.asList(MANAGER, "--probe-exec",
                "native-motion".equals(nativeProbe) ? NATIVE_MOTION : NATIVE_LOCATION);
        if (render) return Arrays.asList(MANAGER, "--probe-exec", RENDER, "--require-pixels");
        if (bundle == null) return Arrays.asList(MANAGER, "--probe-exec", MANAGER, "--bootstrap-probe");
        return Arrays.asList(MANAGER, "--probe-app", bundle);
    }

    static List<String> linkArguments(File base, String nativeProbe) {
        if ("native-motion".equals(nativeProbe)) return Arrays.asList(
                "--panel-socket", new HostEndpoints(base).path("panel"),
                "--panel", "1170x2532", "--panel-scale", "3");
        return Arrays.asList("--panel-port", "0");
    }

    private void requireStoppedRuntime(File base) throws IOException {
        File group = new File(base, "run/process-group");
        if (!group.isFile()) return;
        int pid;
        try {
            pid = Integer.parseInt(new String(Files.readAllBytes(group.toPath()), java.nio.charset.StandardCharsets.UTF_8).trim());
        } catch (NumberFormatException error) {
            throw new IOException("无法读取正式运行环境的进程组", error);
        }
        if (pid <= 0) throw new IOException("正式运行环境的进程组无效");
        try {
            Os.kill(-pid, 0);
        } catch (ErrnoException error) {
            if (error.errno == OsConstants.ESRCH) return;
            throw new IOException("无法查询正式运行环境", error);
        }
        throw new IOException("请先在首页停止运行环境，再执行独立探针");
    }

    private void launch(String bundle, boolean render, String nativeProbe) {
        if (child != null || preparing) return;
        File base = RuntimeStorage.base(this);
        try {
            requireStoppedRuntime(base);
        } catch (IOException error) {
            status.setText(error.getMessage());
            return;
        }
        stopping = false;
        preparing = true;
        updateButtons();
        trustBound = bindService(new Intent(this, AndroidTrustService.class), trustConnection, BIND_AUTO_CREATE);
        if (bundle != null || nativeProbe != null) {
            locationBridge = new AndroidLocationBridge(this);
            locationBridge.bind(this);
            locationBridge.start();
            if (resumed) locationBridge.resume(this);
        }
        Rect bounds = getWindowManager().getCurrentWindowMetrics().getBounds();
        float scale = getResources().getConfiguration().densityDpi / (float) DisplayMetrics.DENSITY_DEFAULT;
        worker = new Thread(() -> prepareAndLaunch(base, bundle, render, nativeProbe, bounds, scale), "Debug guest preparation");
        worker.start();
    }

    private void prepareAndLaunch(File base, String bundle, boolean render, String nativeProbe, Rect bounds, float scale) {
        File root = new File(base, "root");
        File scratch = new File(base, "debug-host");
        try {
            RuntimeAssets.install(this, base, message -> handler.post(() -> {
                if (!destroyed && !stopping) status.setText(message);
            }));
            if (stopping) return;
            Files.createDirectories(scratch.toPath());
            installGuestAsset(root, MANAGER, "RuntimeManager");
            installGuestAsset(root, SERVICES, "RuntimeServices");
            if (render) installGuestAsset(root, RENDER, "RuntimeRender");
            if (nativeProbe != null) {
                if ("native-motion".equals(nativeProbe)) installGuestAsset(root, NATIVE_MOTION, "NativeMotion");
                else installGuestAsset(root, NATIVE_LOCATION, "NativeLocation");
            }
            if (stopping) return;

            File libs = new File(getApplicationInfo().nativeLibraryDir);
            File ikernel = new File(libs, "libikernel.so");
            boolean graphics = bundle != null || render || "native-motion".equals(nativeProbe);
            if (graphics) {
                gpu = new GpuHost();
                if (stopping) { gpu.close(); return; }
                gpu.start(libs, base, scratch, false);
                if (stopping) return;
            }
            groupFile = new File(scratch, "process-group");
            Files.deleteIfExists(groupFile.toPath());
            List<String> decoders = new ArrayList<>(Arrays.asList("--avc-decoder", "--hevc-decoder"));
            if (graphics) video = VideoDecoderLink.forBoot(base, decoders, false);
            List<String> command = new ArrayList<>(Arrays.asList("/system/bin/setsid",
                    "/system/bin/sh", "-c",
                    "printf '%s\\n' \"$$\" > \"$1\" || exit 1; shift; exec \"$@\"",
                    "ikernel-host", groupFile.getPath(), ikernel.getPath(), "--pid", "1",
                    "--root", root.getPath(), "--scratch", scratch.getPath(),
                    "--log", "trap",
                    "--guest-env", "IOSRUNTIME_DISPLAY_WIDTH=" + bounds.width(),
                    "--guest-env", "IOSRUNTIME_DISPLAY_HEIGHT=" + bounds.height(),
                    "--guest-env", "IOSRUNTIME_DISPLAY_SCALE=" + scale,
                    "--guest-env", "OS_ACTIVITY_DT_MODE=1"));
            command.addAll(linkArguments(base, nativeProbe));
            boolean barometer = AndroidLocationBridge.hasBarometer(this);
            if (barometer) command.add("--barometer");
            if ("native-motion".equals(nativeProbe))
                command.addAll(Arrays.asList("--guest-env", "PROBE_BAROMETER=" + (barometer ? "1" : "0")));
            if (video != null) command.addAll(decoders);
            if (graphics) {
                command.addAll(Arrays.asList("--gpu", GpuHost.ADDRESS,
                        "--system-env", "CA_DISABLE_PRECOMPILED_PIPELINES=1",
                        "--system-env", "CA_DISABLE_COMPRESSED_CG_IMAGES=1",
                        "--system-env", "RB_DISABLE_GPU=1",
                        "--system-env", "CA_FORCE_FP16_FRAMEBUFFER=1",
                        "--system-env", "CA_DISABLE_COMPUTE_BLUR=1",
                        "--system-env", "CA_DISABLE_BACKDROP_COMPUTE=1",
                        "--system-env", "CA_DISABLE_COMPUTE_COPY_BASE_MIP=1",
                        "--system-env", "CA_DISABLE_COMPUTE_DOWNSAMPLE_BLUR=1"));
            }
            command.addAll(managerArguments(bundle, render, nativeProbe));
            logFile = new File(scratch, "ikernel.log");
            child = new ProcessBuilder(command).directory(base)
                    .redirectErrorStream(true).redirectOutput(logFile).start();
            child.getOutputStream().close();
            handler.post(() -> {
                if (destroyed || stopping) { stopGuest(); return; }
                status.setText(nativeProbe != null ? "native-motion".equals(nativeProbe) ? "正在验收原生运动（最长约 40 秒）" : "正在验收原生定位（最长约 60 秒，不输出坐标）" : render ? "正在运行渲染探针" : bundle == null ? "正在运行 Bootstrap 探针" : "正在运行 " + bundle);
                refreshLog();
            });
        } catch (IOException | org.json.JSONException | ErrnoException | InterruptedException error) {
            if (error instanceof InterruptedException) Thread.currentThread().interrupt();
            handler.post(() -> {
                if (destroyed || stopping) return;
                stopGuest();
                status.setText(error.toString());
            });
        } finally {
            handler.post(() -> {
                preparing = false;
                worker = null;
                if (!destroyed) updateButtons();
            });
        }
    }

    private void refreshLog() {
        try (RandomAccessFile log = new RandomAccessFile(logFile, "r")) {
            int bytes = (int) Math.min(log.length(), 32 * 1024);
            log.seek(log.length() - bytes);
            byte[] tail = new byte[bytes];
            log.readFully(tail);
            String text = new String(tail, StandardCharsets.UTF_8);
            if (!text.contentEquals(output.getText())) {
                output.setText(text);
                scroll.post(() -> scroll.fullScroll(ScrollView.FOCUS_DOWN));
            }
        } catch (IOException error) {
            output.setText(error.toString());
        }
        if (child.isAlive()) {
            handler.postDelayed(refresh, 400);
        } else {
            int exit = child.exitValue();
            stopGuest();
            status.setText("ikernel exited with status " + exit);
        }
    }

    private void closeVideo() {
        if (video != null) {
            video.close();
            video = null;
        }
    }

    private void stopGuest() {
        stopping = true;
        Thread preparingWorker = worker;
        if (preparingWorker != null) preparingWorker.interrupt();
        if (locationBridge != null) { locationBridge.close(); locationBridge = null; }
        if (trustBound) { unbindService(trustConnection); trustBound = false; }
        handler.removeCallbacks(refresh);
        status.setText("已停止");
        closeVideo();
        if (child != null) {
            child.destroyForcibly();
            try {
                // The launcher writes its group before it can start any guest processes.
                child.waitFor(100, TimeUnit.MILLISECONDS);
                if (groupFile.isFile()) {
                    String group = new String(Files.readAllBytes(groupFile.toPath()),
                            StandardCharsets.UTF_8).trim();
                    if (!group.isEmpty()) {
                        Os.kill(-Integer.parseInt(group), OsConstants.SIGKILL);
                    }
                }
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
            } catch (ErrnoException error) {
                if (error.errno != OsConstants.ESRCH) {
                    android.util.Log.w("IKernelHost", "Could not stop guest process group", error);
                }
            } catch (IOException | NumberFormatException error) {
                android.util.Log.w("IKernelHost", "Could not read guest process group", error);
            }
            child = null;
            updateButtons();
        }
        GpuHost activeGpu = gpu;
        gpu = null;
        if (activeGpu != null) activeGpu.close();
    }

    private void updateButtons() {
        bootstrapProbe.setEnabled(child == null && !preparing);
        renderProbe.setEnabled(child == null && !preparing);
        nativeLocationProbe.setEnabled(child == null && !preparing);
        nativeMotionProbe.setEnabled(child == null && !preparing);
        launchApp.setEnabled(child == null && !preparing);
        stop.setEnabled(child != null || preparing);
    }

    @Override protected void onResume() {
        super.onResume();
        resumed = true;
        if (locationBridge != null) locationBridge.resume(this);
    }
    @Override protected void onPause() {
        resumed = false;
        if (locationBridge != null) locationBridge.pause(this);
        super.onPause();
    }
    @Override public void onRequestPermissionsResult(int code, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(code, permissions, results);
        if (code == AndroidLocationBridge.PERMISSION_REQUEST && locationBridge != null) locationBridge.permissionResult();
    }

    @Override
    protected void onDestroy() {
        destroyed = true;
        stopGuest();
        super.onDestroy();
    }
}
