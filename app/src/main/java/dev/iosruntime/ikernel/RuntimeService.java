// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.*;
import android.content.Intent;
import android.os.IBinder;
import java.io.*;
import java.nio.file.Files;
import java.util.*;

/** Owns the guest and GPU independently of the viewer lifecycle. */
public final class RuntimeService extends Service {
    static volatile boolean running, wireless, stopping;
    static volatile String bundleId, secondaryBundle;
    static volatile int secondaryWidth = 1170, secondaryHeight = 2532;
    static volatile Set<String> suspendedBundles = Collections.emptySet();
    static volatile String status = "";
    static volatile Set<String> activeBundles = Collections.emptySet();
    private static volatile RuntimeService session;
    private static Runnable homeObserver;
    private static AndroidLocationBridge workspaceLocation;

    static synchronized AndroidLocationBridge locationBridge(android.content.Context context) {
        if (workspaceLocation == null) {
            workspaceLocation = new AndroidLocationBridge(context);
            workspaceLocation.start();
        }
        return workspaceLocation;
    }

    private static synchronized void closeLocationBridge() {
        if (workspaceLocation != null) {
            workspaceLocation.close();
            workspaceLocation = null;
        }
    }

    static void observe(Runnable observer) { homeObserver = observer; }

    static void stateChanged() {
        if (homeObserver != null) homeObserver.run();
    }

    private void progress(String message) {
        status = message;
        getMainExecutor().execute(RuntimeService::stateChanged);
    }

    static RuntimeControl catalogControl(String id) throws java.io.IOException {
        RuntimeService owner = session;
        if (stopping || (running && owner == null)) throw new java.io.IOException("运行环境正在切换，请稍后重试");
        if (activeBundles.contains(id)) throw new java.io.IOException("请先结束目标应用，再升级或卸载");
        return owner == null ? null : owner.control;
    }

    private Notification runtimeNotification;
    private boolean locationForeground, microphoneForeground;

    private synchronized boolean setLocationForeground(boolean enabled) {
        return updateForeground(enabled, microphoneForeground) && enabled;
    }

    synchronized boolean setMicrophoneForeground(boolean enabled) {
        return updateForeground(locationForeground, enabled) && enabled;
    }

    private boolean updateForeground(boolean location, boolean microphone) {
        if (runtimeNotification == null || stopping) return false;
        if (locationForeground == location && microphoneForeground == microphone) return true;
        int types = android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE;
        if (location) types |= android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION;
        if (microphone) types |= android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE;
        try {
            startForeground(1, runtimeNotification, types);
            locationForeground = location;
            microphoneForeground = microphone;
            return true;
        } catch (SecurityException | IllegalStateException error) {
            android.util.Log.w("AndroidRuntime", "Hardware foreground unavailable", error);
            return false;
        }
    }

    private boolean initialLaunch = true;
    private String initialBundle;
    private RuntimeControl control;
    private final android.os.Handler mainHandler = new android.os.Handler(android.os.Looper.getMainLooper());
    private PromptLink promptLink;

    private synchronized void startPromptLink() {
        if (stopping || promptLink != null) return;
        promptLink = new PromptLink(this, mainHandler);
        promptLink.start();
    }

    private synchronized void closePromptLink() {
        if (promptLink == null) return;
        promptLink.close();
        promptLink = null;
    }

    static boolean promptAvailable() {
        RuntimeService owner = session;
        if (owner == null) return false;
        synchronized (owner) { return owner.promptLink != null && owner.promptLink.isAvailable(); }
    }
    private final GpuHost gpu = new GpuHost();
    private volatile Process guest;
    private Thread worker;
    private volatile File groupFile;
    private volatile VideoDecoderLink video;
    @Override public IBinder onBind(Intent intent) { return null; }
    @Override public int onStartCommand(Intent intent, int flags, int id) {
        if (running || stopping) return START_NOT_STICKY;
        stopping = false;
        status = "正在准备运行环境";
        wireless = intent != null && intent.getBooleanExtra("carplay_viewer", false);
        bundleId = wireless || intent == null ? null : intent.getStringExtra("runtime_bundle_id");
        initialBundle = bundleId;
        running = true;
        locationBridge(this).setWorkspaceActive(true);
        stateChanged();
        String title = wireless ? "无线 CarPlay" : bundleId == null ? "AndroidRuntime" : bundleId;
        NotificationManager manager = getSystemService(NotificationManager.class);
        String channel = "runtime";
        manager.createNotificationChannel(new NotificationChannel(channel, "AndroidRuntime", NotificationManager.IMPORTANCE_LOW));
        PendingIntent open = PendingIntent.getActivity(this, 0,
                new Intent(this, RuntimeHomeActivity.class), PendingIntent.FLAG_IMMUTABLE);
        runtimeNotification = new Notification.Builder(this, channel)
                .setSmallIcon(android.R.drawable.ic_media_play).setContentTitle(title)
                .setContentText("iOS 运行环境运行中").setContentIntent(open).build();
        startForeground(1, runtimeNotification, android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
        locationBridge(this).setBackgroundForeground(this::setLocationForeground);
        RuntimeStorage.settings(this).edit().putBoolean("running", true).putBoolean("wireless", wireless)
                .putString("bundleId", bundleId).apply();
        if (worker == null) {
            boolean repair = intent != null && intent.getBooleanExtra("repair_assets", false);
            worker = new Thread(() -> launch(repair), "Guest runtime");
            worker.start();
        }
        return START_NOT_STICKY;
    }
    private void launch(boolean repair) {
        String failure = null;
        try {
            File base = RuntimeStorage.base(this);
            File root = new File(base, "root");
            long start = android.os.SystemClock.elapsedRealtime();
            java.util.function.Consumer<String> report = message -> { if (!stopping) progress(message); };
            if (!RuntimeFirmware.isReady(this) && !RuntimeStorage.settings(this).getBoolean(RuntimeFirmware.CONSENT, false))
                throw new java.io.IOException("请先确认 Apple 固件下载与使用提示");
            if (repair) RuntimeAssets.repair(this, base, report);
            else RuntimeAssets.install(this, base, report);
            if (RuntimeFirmware.ensure(this, base, report)) RuntimeAssets.repair(this, base, report);
            android.util.Log.i("AndroidRuntime", "Runtime assets ready in "
                    + (android.os.SystemClock.elapsedRealtime() - start) + " ms");
            if (stopping) return;
            if (wireless) startPromptLink();
            HostEndpoints endpoints = new HostEndpoints(base);
            control = new RuntimeControl(root, getMainExecutor(), this::updateProcesses);
            control.observeDisplay(this::updateDisplay);
            control.observeExit(exit -> android.util.Log.i("AndroidRuntime",
                    "Guest exit pid=" + exit.pid + " generation=" + exit.generation + " wait=" + exit.waitStatus));
            boolean initialDevice = wireless;
            session = this;
            AppManager apps = new AppManager(this);
            control.setConnectedListener(() -> {
                if (initialLaunch && initialDevice) getMainExecutor().execute(() -> {
                    if (session == this && !stopping)
                        setDevice(true, result -> { if (result != null) progress(result); });
                });
                apps.restore(control, initialLaunch ? initialBundle : null, error -> getMainExecutor().execute(() -> {
                if (session != this || stopping) return;
                if (error != null) { progress(error); return; }
                progress("运行环境已就绪");
                if (!initialLaunch) return;
                initialLaunch = false;
                if (initialBundle != null) control.request(initialBundle, false, result -> {
                    if (result != null) progress(result);
                });
                }));
            });
            control.start();
            File libs = new File(getApplicationInfo().nativeLibraryDir);
            File scratch = new File(base, "run");
            scratch.mkdirs();
            // AppleKeyStore keeps its installation key alongside the runtime logs.
            Files.deleteIfExists(new File(scratch, "process-group").toPath());
            File controller = new File(scratch, "bluetooth-address");
            String address = RuntimeStorage.settings(this).getString("bluetooth-address", null);
            if (address == null) Files.deleteIfExists(controller.toPath());
            else Files.write(controller.toPath(), address.getBytes(java.nio.charset.StandardCharsets.US_ASCII));
            progress("正在启动 GPU");
            gpu.start(libs, base, scratch, false);
            if (stopping) return;
            progress("正在启动客体");
            groupFile = new File(scratch, "process-group");
            ArrayList<String> decoders = new ArrayList<>(Arrays.asList("--avc-decoder", "--hevc-decoder"));
            video = VideoDecoderLink.forBoot(base, decoders, false);
            ArrayList<String> guestCommand = new ArrayList<>(Arrays.asList(
                    "/system/bin/setsid", "/system/bin/sh", "-c",
                    "echo $$ > \"$1\"; shift; exec \"$@\"", "runtime", groupFile.getPath(),
                    new File(libs, "libikernel.so").getPath(), "--pid", "1",
                    "--root", root.getPath(), "--scratch", scratch.getPath(),
                    "--gpu", GpuHost.ADDRESS,
                    "--panel-socket", endpoints.path("panel"), "--audio-socket", endpoints.path("audio"), "--log", "frames"));
            guestCommand.addAll(Arrays.asList("--wifi-socket", endpoints.path("wifi"),
                    "--bluetooth-socket", endpoints.path("bluetooth")));
            if (AndroidLocationBridge.hasBarometer(this)) guestCommand.add("--barometer");
            if (video != null) guestCommand.addAll(decoders);
            guestCommand.addAll(Arrays.asList(
                    "--guest-env", "OS_ACTIVITY_DT_MODE=1", "--system-env", "IOSRUNTIME_EXTERNAL_SCENE_HOST=1",
                    "--system-env", "CA_DISABLE_PRECOMPILED_PIPELINES=1", "--system-env", "CA_DISABLE_COMPRESSED_CG_IMAGES=1",
                    "--system-env", "RB_DISABLE_GPU=1", "--system-env", "CA_FORCE_FP16_FRAMEBUFFER=1",
                    "--system-env", "CA_DISABLE_COMPUTE_BLUR=1", "--system-env", "CA_DISABLE_BACKDROP_COMPUTE=1",
                    "--system-env", "CA_DISABLE_COMPUTE_COPY_BASE_MIP=1", "--system-env", "CA_DISABLE_COMPUTE_DOWNSAMPLE_BLUR=1",
                    "/usr/local/bin/runtime-manager"));
            guest = new ProcessBuilder(guestCommand)
                    .directory(base).redirectErrorStream(true).redirectOutput(new File(scratch, "guest.log")).start();
            if (stopping) return;
            progress("等待运行环境就绪");
            int result;
            try (HostDevices devices = new HostDevices()) {
                devices.start(new MicrophoneLink(this, base));
                devices.start(new AudioLink(endpoints.path("audio")));
                result = guest.waitFor();
            }
            if (!stopping) throw new IOException("Guest 已退出 " + result + "，日志：" + scratch);
        } catch (InterruptedException interrupted) {
            Thread.currentThread().interrupt();
            if (!stopping) failure = "运行失败：" + interrupted;
        } catch (Exception error) {
            if (stopping) return;
            failure = "运行失败：" + error;
            android.util.Log.e("AndroidRuntime", "Launch failed", error);
            new android.os.Handler(getMainLooper()).post(() ->
                    android.widget.Toast.makeText(this, error.toString(), android.widget.Toast.LENGTH_LONG).show());
        } finally {
            closePromptLink();
            closeLocationBridge();
            session = null;
            if (control != null) control.close();
            if (DisplayLink.LOADED) DisplayLink.stop();
            activeBundles = Collections.emptySet();
            suspendedBundles = Collections.emptySet();
            secondaryBundle = null;
            closeProcesses();
            if (guest != null) {
                HostEndpoints endpoints = new HostEndpoints(RuntimeStorage.base(this));
                for (String name : Arrays.asList("panel", "audio", "wifi", "bluetooth")) {
                    File socket = endpoints.endpoint(name);
                    if (socket.exists() && !socket.delete())
                        android.util.Log.w("AndroidRuntime", "Cannot remove endpoint " + name);
                }
            }
            RuntimeStorage.settings(this).edit().putBoolean("running", false).apply();
            status = failure == null ? "" : failure;
            new android.os.Handler(getMainLooper()).post(() -> {
                NativePanelActivity.finishSession();
                bundleId = null;
                running = false;
                stopping = false;
                stateChanged();
                stopSelf();
            });
        }
    }
    private void updateProcesses(Map<String, RuntimeControlProtocol.ProcessRecord> processes) {
        if (session != this) return;
        Set<String> suspended = new HashSet<>();
        activeBundles = Collections.unmodifiableSet(new HashSet<>(processes.keySet()));
        for (Map.Entry<String, RuntimeControlProtocol.ProcessRecord> entry : processes.entrySet()) {
            RuntimeControlProtocol.ProcessRecord record = entry.getValue();
            android.util.Log.i("AndroidRuntime", "Guest " + entry.getKey() + " pid=" + record.pid
                    + " generation=" + record.generation + " state=" + record.state);
            if (record.state == 4) suspended.add(entry.getKey());
            if (record.state != 2) continue;
            String front = entry.getKey();
            if (!Objects.equals(bundleId, front)) {
                bundleId = front;
                RuntimeStorage.settings(this).edit().putString("bundleId", front).apply();
            }
        }
        suspendedBundles = Collections.unmodifiableSet(suspended);
        if (!processes.containsKey(bundleId)) bundleId = null;
        NativePanelActivity.refreshRuntime();
        stateChanged();
    }

    private void updateDisplay(RuntimeControlProtocol.SecondaryScene display) {
        if (session != this) return;
        String target = display == null ? null : new String(display.bundle, java.nio.charset.StandardCharsets.UTF_8);
        if (Objects.equals(target, secondaryBundle) && (display == null ||
                display.width == secondaryWidth && display.height == secondaryHeight)) return;
        if (display != null) {
            secondaryWidth = display.width;
            secondaryHeight = display.height;
        }
        secondaryBundle = target;
        NativePanelActivity.refreshDisplays();
        stateChanged();
        if (target == null) NativePanelActivity.finishEmptySceneSession();
    }

    static int processGeneration(String id) {
        RuntimeService owner = session;
        return owner == null || id == null ? 0 : owner.control.generation(id);
    }

    @Override public void onTaskRemoved(Intent root) {
        if (stopping || wireless || root == null || root.getComponent() == null ||
                !IpaTaskActivity.class.getName().equals(root.getComponent().getClassName())) return;
        try {
            org.json.JSONObject app = IpaTaskActivity.resolve(this, root.getData());
            if (app == null) return;
            String id = app.getString("id");
            if (initialLaunch) {
                if (Objects.equals(initialBundle, id)) initialBundle = null;
                return;
            }
            if (session != this) return;
            control.removeTask(id, error -> {
                if (error != null) android.util.Log.w("AndroidRuntime", "Remove task " + id + ": " + error);
                else if (session == this && Objects.equals(bundleId, id)) {
                    bundleId = null;
                    NativePanelActivity.refreshRuntime();
                    stateChanged();
                }
            });
        } catch (Exception error) {
            android.util.Log.w("AndroidRuntime", "Cannot resolve removed task", error);
        }
    }

    static void closePrimary(java.util.function.Consumer<String> done) {
        RuntimeService owner = session;
        String id = bundleId;
        if (owner == null || stopping || id == null || secondaryBundle == null) done.accept("双屏场景尚未就绪");
        else owner.control.closePrimary(id, error -> {
            if (error == null && session == owner && Objects.equals(bundleId, id)) {
                bundleId = null;
                stateChanged();
            }
            done.accept(error);
        });
    }

    static void setSecondary(String id, int width, int height, java.util.function.Consumer<String> done) {
        RuntimeService owner = session;
        if (owner == null || stopping) done.accept("工作区尚未就绪");
        else owner.control.setSecondary(id, width, height, done);
    }

    static void setDevice(boolean connected, java.util.function.Consumer<String> done) {
        RuntimeService owner = session;
        if (owner == null || stopping) { done.accept("运行环境尚未就绪"); return; }
        if (connected) owner.startPromptLink();
        owner.control.setDevice(connected, error -> {
            if (error != null && connected) owner.closePromptLink();
            if (error == null && session == owner) {
                wireless = connected;
                if (!connected) owner.closePromptLink();
                RuntimeStorage.settings(owner).edit().putBoolean("wireless", connected).apply();
                NativePanelActivity.refreshDevices();
                stateChanged();
            }
            done.accept(error);
        });
    }

    static void stopWorkspace(android.content.Context context) {
        if (!running || stopping) return;
        RuntimeService owner = session;
        if (owner == null) {
            context.stopService(new Intent(context, RuntimeService.class));
            return;
        }
        stopping = true;
        status = "正在保存并退出应用";
        stateChanged();
        owner.control.shutdown(error -> {
            if (error != null && session == owner)
                android.util.Log.w("AndroidRuntime", "Runtime shutdown: " + error);
        });
        // Bound graceful app exits, then stop PID 1 even when the catalog is empty.
        new android.os.Handler(owner.getMainLooper()).postDelayed(() -> {
            if (session == owner && stopping) owner.stopSelf();
        }, 5500);
    }

    static void requestApplication(String id, boolean terminate, java.util.function.Consumer<String> done) {
        RuntimeService owner = session;
        if (owner == null || stopping) done.accept("工作区尚未就绪");
        else owner.control.request(id, terminate, done);
    }

    private synchronized void closeVideo() {
        if (video != null) {
            video.close();
            video = null;
        }
    }
    private synchronized void closeProcesses() {
        if (guest != null) {
            try {
                int group = Integer.parseInt(new String(Files.readAllBytes(groupFile.toPath()), java.nio.charset.StandardCharsets.US_ASCII).trim());
                android.system.Os.kill(-group, android.system.OsConstants.SIGKILL);
            } catch (Exception ignored) {
                guest.destroyForcibly();
            }
        }
        closeVideo();
        gpu.close();
    }
    @Override public void onDestroy() {
        closePromptLink();
        if (running) {
            stopping = true;
            status = "正在停止";
            stateChanged();
            if (worker != null) worker.interrupt();
            RuntimeFirmware.stop();
            closeProcesses();
        }
        closeLocationBridge();
        super.onDestroy();
    }
}
