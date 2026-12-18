// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.*;
import android.content.Intent;
import android.os.IBinder;
import java.io.*;
import java.nio.file.Files;
import java.util.*;

/** Owns the deployed AMap guest and GPU independently of the viewer lifecycle. */
public final class AmapRuntimeService extends Service {
    private Process gpu, guest;
    private Thread worker;
    private volatile File groupFile;
    private volatile VideoDecoderLink video;
    @Override public IBinder onBind(Intent intent) { return null; }
    @Override public int onStartCommand(Intent intent, int flags, int id) {
        NotificationManager manager = getSystemService(NotificationManager.class);
        manager.createNotificationChannel(new NotificationChannel("amap", "高德地图运行", NotificationManager.IMPORTANCE_LOW));
        PendingIntent open = PendingIntent.getActivity(this, 0,
                new Intent(this, NativePanelActivity.class), PendingIntent.FLAG_IMMUTABLE);
        startForeground(1, new Notification.Builder(this, "amap")
                .setSmallIcon(android.R.drawable.ic_menu_mylocation).setContentTitle("高德地图")
                .setContentText("iOS 应用运行中").setContentIntent(open).build());
        getSharedPreferences("amap-runtime", MODE_PRIVATE).edit().putBoolean("running", true).apply();
        if (worker == null) {
            worker = new Thread(this::launch, "AMap runtime");
            worker.start();
        }
        return START_NOT_STICKY;
    }
    private void launch() {
        File base = new File(getFilesDir(), "amap");
        try {
            File root = new File(base, "root");
            RuntimeAssets.install(this, base);
            File libs = new File(getApplicationInfo().nativeLibraryDir);
            File gpuDir = new File(base, "gpu-cache");
            gpuDir.mkdirs();
            File scratch = new File(base, "run");
            deleteTree(scratch);
            scratch.mkdirs();
            boolean ready = false;
            // Adreno 740's system driver lacks the shader features required by metal2vulkan.
            boolean needsTurnip = "SM8550".equalsIgnoreCase(android.os.Build.SOC_MODEL);
            for (boolean turnip : needsTurnip ? new boolean[]{true} : new boolean[]{false, true}) {
                ArrayList<String> args = new ArrayList<>(Arrays.asList(new File(libs, "libamapgpu.so").getPath()));
                if (turnip) args.addAll(Arrays.asList("--env", "TU_DEBUG=",
                        "--env", "FD_DEV_FEATURES=enable_tp_ubwc_flag_hint=1", "--driver", libs.getPath()));
                args.addAll(Arrays.asList("--display", new File(libs, "libdisplayrelay.so").getPath(),
                        "--mode", "1170x2532", "@androidruntime-desktop-amap"));
                ProcessBuilder builder = new ProcessBuilder(args).directory(gpuDir)
                        .redirectErrorStream(true).redirectOutput(new File(scratch, turnip ? "gpu-turnip.log" : "gpu.log"));
                builder.environment().put("LD_LIBRARY_PATH", libs.getPath());
                builder.environment().put("HOME", gpuDir.getPath());
                gpu = builder.start();
                for (int attempt = 0; attempt < 100 && gpu.isAlive(); attempt++) {
                    try (android.net.LocalSocket socket = new android.net.LocalSocket(android.net.LocalSocket.SOCKET_SEQPACKET)) {
                        socket.connect(new android.net.LocalSocketAddress("androidruntime-desktop-amap"));
                        ready = true;
                        break;
                    } catch (IOException pending) { Thread.sleep(100); }
                }
                if (ready) break;
                gpu.destroyForcibly();
                gpu.waitFor();
            }
            if (!ready) throw new IOException("GPU host 未就绪，日志：" + scratch);
            groupFile = new File(scratch, "process-group");
            ArrayList<String> decoders = new ArrayList<>(Arrays.asList("--avc-decoder", "--hevc-decoder"));
            video = VideoDecoderLink.forBoot(base, decoders, false);
            ArrayList<String> guestCommand = new ArrayList<>(Arrays.asList(
                    "/system/bin/setsid", "/system/bin/sh", "-c",
                    "echo $$ > \"$1\"; shift; exec \"$@\"", "amap", groupFile.getPath(),
                    new File(libs, "libikernel.so").getPath(), "--pid", "1",
                    "--root", root.getPath(), "--scratch", scratch.getPath(),
                    "--gpu", "@androidruntime-desktop-amap", "--gpu-only", "AMapiPhone", "--gpu-only", "backboardd",
                    "--panel-port", "39784", "--log", "frames"));
            if (video != null) guestCommand.addAll(decoders);
            guestCommand.addAll(Arrays.asList(
                    "--only", "backboardd,runtime-scene-host,AMapiPhone,runtime-trustd",
                    "--guest-env", "OS_ACTIVITY_DT_MODE=1", "--system-env", "IOSRUNTIME_EXTERNAL_SCENE_HOST=1",
                    "--system-env", "CA_DISABLE_PRECOMPILED_PIPELINES=1", "--system-env", "CA_DISABLE_COMPRESSED_CG_IMAGES=1",
                    "--system-env", "RB_DISABLE_GPU=1", "--system-env", "CA_FORCE_FP16_FRAMEBUFFER=1",
                    "--system-env", "CA_DISABLE_COMPUTE_BLUR=1", "--system-env", "CA_DISABLE_BACKDROP_COMPUTE=1",
                    "--system-env", "CA_DISABLE_COMPUTE_COPY_BASE_MIP=1", "--system-env", "CA_DISABLE_COMPUTE_DOWNSAMPLE_BLUR=1",
                    "/usr/local/bin/launch-backboard"));
            guest = new ProcessBuilder(guestCommand)
                    .directory(base).redirectErrorStream(true).redirectOutput(new File(scratch, "guest.log")).start();
            int result = guest.waitFor();
            if (result != 0) throw new IOException("高德启动退出 " + result + "，日志：" + scratch);
        } catch (Exception error) {
            android.util.Log.e("AmapRuntime", "Launch failed", error);
            new android.os.Handler(getMainLooper()).post(() ->
                    android.widget.Toast.makeText(this, error.getMessage(), android.widget.Toast.LENGTH_LONG).show());
        } finally {
            closeVideo();
            if (gpu != null) gpu.destroy();
            getSharedPreferences("amap-runtime", MODE_PRIVATE).edit().putBoolean("running", false).apply();
            stopSelf();
        }
    }
    private synchronized void closeVideo() {
        if (video != null) {
            video.close();
            video = null;
        }
    }
    private static void deleteTree(File file) throws IOException {
        File[] children = file.listFiles();
        if (children != null) for (File child : children) deleteTree(child);
        Files.deleteIfExists(file.toPath());
    }
    @Override public void onDestroy() {
        closeVideo();
        if (guest != null) {
            try {
                int group = Integer.parseInt(new String(Files.readAllBytes(groupFile.toPath()), java.nio.charset.StandardCharsets.US_ASCII).trim());
                android.system.Os.kill(-group, android.system.OsConstants.SIGKILL);
            } catch (Exception ignored) { guest.destroy(); }
        }
        if (gpu != null) gpu.destroy();
        if (worker != null) worker.interrupt();
        super.onDestroy();
    }
}
