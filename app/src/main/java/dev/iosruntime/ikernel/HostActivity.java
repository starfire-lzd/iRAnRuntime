// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.Activity;
import android.content.Intent;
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
    private static final String MANAGER = "/usr/local/bin/RuntimeManager";
    private static final String LOCATION = "/usr/local/lib/libRuntimeLocation.dylib";
    private static final String TRUST = "/usr/local/bin/RuntimeTrust";
    private static final String DISPLAY = "/usr/local/bin/RuntimeDisplay";
    private static final String RENDER = "/usr/local/bin/RuntimeRender";
    private static final String RENDER_SERVICE = "com.apple.CARenderServer";
    private static final String DISPLAY_SERVICE = "com.apple.backboard.display.services";
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Runnable refresh = this::refreshLog;
    private Process child;
    private File logFile;
    private File groupFile;
    private TextView status;
    private TextView output;
    private ScrollView scroll;
    private Button selfTest;
    private Button launchApp;
    private Button stop;

    private AndroidLocationBridge locationBridge;
    private VideoDecoderLink video;

    @Override
    public void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        startService(new Intent(this, AndroidTrustService.class));
        locationBridge = new AndroidLocationBridge(this);
        LinearLayout content = new LinearLayout(this);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setPadding(20, 20, 20, 20);
        status = new TextView(this);
        status.setText("Firmware root: " + new File(getFilesDir(), "iosruntime-ikernel/root"));
        content.addView(status);

        selfTest = addButton(content, "Run self-test", () -> launch(null, ""));
        EditText app = new EditText(this);
        app.setHint("Absolute guest executable path");
        app.setSingleLine();
        content.addView(app);
        EditText home = new EditText(this);
        home.setHint("Absolute guest home path (optional)");
        home.setSingleLine();
        content.addView(home);
        launchApp = addButton(content, "Run guest app", () -> {
            String path = app.getText().toString().trim();
            if (!path.startsWith("/")) {
                app.setError("Enter an absolute guest executable path");
                return;
            }
            String homePath = home.getText().toString().trim();
            if (!homePath.isEmpty() && !homePath.startsWith("/")) {
                home.setError("Enter an absolute guest home path");
                return;
            }
            launch(path, homePath);
        });
        stop = addButton(content, "Stop", this::stopGuest);
        stop.setEnabled(false);

        output = new TextView(this);
        output.setTextIsSelectable(true);
        scroll = new ScrollView(this);
        scroll.addView(output);
        content.addView(scroll, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, 0, 1));
        setContentView(content);
    }

    private Button addButton(LinearLayout parent, String label, Runnable action) {
        Button button = new Button(this);
        button.setText(label);
        button.setOnClickListener(view -> action.run());
        parent.addView(button);
        return button;
    }

    private void installGuestAsset(File root, String guestPath) throws IOException {
        File target = new File(root, guestPath.substring(1));
        Files.createDirectories(target.getParentFile().toPath());
        try (InputStream binary = getAssets().open(target.getName())) {
            Files.copy(binary, target.toPath(), StandardCopyOption.REPLACE_EXISTING);
        }
        if (!target.setExecutable(true, true)) {
            throw new IOException("Cannot mark " + guestPath + " executable");
        }
    }

    private void launch(String app, String home) {
        if (child != null) {
            return;
        }
        File root = new File(getFilesDir(), "iosruntime-ikernel/root");
        File scratch = new File(getFilesDir(), "iosruntime-ikernel/run");
        if (!root.isDirectory()) {
            status.setText("Stage a prepared firmware root at " + root);
            return;
        }
        try {
            Files.createDirectories(scratch.toPath());
            installGuestAsset(root, MANAGER);
            if (app != null) {
                installGuestAsset(root, TRUST);
                installGuestAsset(root, LOCATION);
                installGuestAsset(root, DISPLAY);
                installGuestAsset(root, RENDER);
            }

            File ikernel = new File(getApplicationInfo().nativeLibraryDir, "libikernel.so");
            groupFile = new File(scratch, "process-group");
            Files.deleteIfExists(groupFile.toPath());
            List<String> decoders = new ArrayList<>(Arrays.asList("--avc-decoder", "--hevc-decoder"));
            if (app != null) {
                video = VideoDecoderLink.forBoot(root.getParentFile(), decoders, false);
            }
            List<String> command = new ArrayList<>(Arrays.asList("/system/bin/setsid",
                    "/system/bin/sh", "-c",
                    "printf '%s\\n' \"$$\" > \"$1\" || exit 1; shift; exec \"$@\"",
                    "ikernel-host", groupFile.getPath(), ikernel.getPath(),
                    "--root", root.getPath(), "--scratch", scratch.getPath(),
                    "--panel-port", "0", "--log", "trap"));
            if (video != null) {
                command.addAll(decoders);
            }
            if (app == null) {
                command.addAll(Arrays.asList("--only", "RuntimeManager", MANAGER, "--self-test"));
            } else {
                String guest = new File(app).getName();
                Rect bounds = getWindowManager().getCurrentWindowMetrics().getBounds();
                float scale = getResources().getConfiguration().densityDpi /
                        (float) DisplayMetrics.DENSITY_DEFAULT;
                command.addAll(Arrays.asList("--pid", "1", "--only",
                        "RuntimeManager,RuntimeDisplay,RuntimeRender,RuntimeTrust," + guest,
                        "--guest-env", "IOSRUNTIME_DISPLAY_WIDTH=" + bounds.width(),
                        "--guest-env", "IOSRUNTIME_DISPLAY_HEIGHT=" + bounds.height(),
                        "--guest-env", "IOSRUNTIME_DISPLAY_SCALE=" + scale,
                        "--guest-env", "OS_ACTIVITY_DT_MODE=1",
                        MANAGER, "--provider", DISPLAY_SERVICE, DISPLAY,
                        "--provider", RENDER_SERVICE, RENDER,
                        "--provider-no-args", "com.apple.trustd", TRUST));
                if (!home.isEmpty()) {
                    command.addAll(Arrays.asList("--home", home));
                }
                command.addAll(Arrays.asList("--app-env", "DYLD_INSERT_LIBRARIES=" + LOCATION, "--app", app));
            }

            logFile = new File(scratch, "ikernel.log");
            child = new ProcessBuilder(command)
                    .redirectErrorStream(true)
                    .redirectOutput(logFile)
                    .start();
            child.getOutputStream().close();
            status.setText(app == null ? "Running self-test" : "Running " + app);
            updateButtons();
            refreshLog();
        } catch (IOException error) {
            stopGuest();
            status.setText(error.toString());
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
        handler.removeCallbacks(refresh);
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
            status.setText("Stopped");
            updateButtons();
        }
    }

    private void updateButtons() {
        selfTest.setEnabled(child == null);
        launchApp.setEnabled(child == null);
        stop.setEnabled(child != null);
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
        stopGuest();
        super.onDestroy();
    }
}
