// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.Manifest;
import android.app.Activity;
import android.content.pm.PackageManager;
import android.app.AlertDialog;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
import android.content.SharedPreferences;
import android.widget.EditText;
import java.util.Locale;
import android.content.Intent;
import android.graphics.Color;
import android.os.Bundle;
import android.view.Gravity;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;

/** One installed runtime, with a choice of foreground workspace. */
public final class RuntimeHomeActivity extends Activity {
    private TextView status;
    private Button runtime, wireless, stop, controller, install;
    private LinearLayout applications;
    private AppManager catalog;
    private java.util.List<org.json.JSONObject> installedApps = new java.util.ArrayList<>();
    private final java.util.List<Button> appButtons = new java.util.ArrayList<>();
    private final java.util.List<Button> displayButtons = new java.util.ArrayList<>();
    private final java.util.List<Button> endButtons = new java.util.ArrayList<>();
    private final java.util.List<Button> removeButtons = new java.util.ArrayList<>();
    private static volatile boolean busy;
    private static volatile String operationStatus = "";
    private static volatile Exception operationError;
    private boolean hadBusy;
    private java.io.File pendingIpa;
    private static final int SELECT_IPA = 1;
    private static final int INSTALL_PERMISSIONS = 2;
    private static String[] pendingPermissions;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        catalog = new AppManager(this);
        LinearLayout page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        page.setGravity(Gravity.TOP);
        int margin = (int)(28 * getResources().getDisplayMetrics().density);
        page.setPadding(margin, margin, margin, margin);
        page.setBackgroundColor(Color.rgb(245, 247, 250));
        TextView title = new TextView(this);
        title.setText("iRAnRuntime");
        title.setTextSize(30);
        title.setTextColor(Color.rgb(17, 36, 62));
        page.addView(title);
        status = new TextView(this);
        status.setTextSize(16);
        status.setPadding(0, margin, 0, margin);
        page.addView(status);
        runtime = button(page, "启动运行环境", () -> RuntimeFirmwareConsent.ensure(this, this::openRuntime));
        runtime.setOnLongClickListener(view -> {
            if (busy || RuntimeService.running || RuntimeService.stopping) return false;
            new AlertDialog.Builder(this).setTitle("修复运行资源")
                    .setMessage("启动时检查并补齐运行资源，保留已安装的应用和数据。")
                    .setNegativeButton("取消", null)
                    .setPositiveButton("修复并启动", (dialog, which) -> {
                        if (!busy && !RuntimeService.running && !RuntimeService.stopping)
                            RuntimeFirmwareConsent.ensure(this, () -> startActivity(new Intent(this, NativePanelActivity.class)
                                    .putExtra("panel_control", true).putExtra("repair_assets", true)));
                    }).show();
            return true;
        });
        wireless = button(page, "无线 CarPlay", () -> RuntimeFirmwareConsent.ensure(this, this::openWireless));
        stop = button(page, "停止运行", () -> {
            RuntimeService.stopWorkspace(this);
            refresh();
        });
        controller = button(page, "本机蓝牙地址", () -> editController(false));
        install = button(page, "安装 IPA", () -> {
            Intent select = new Intent(Intent.ACTION_OPEN_DOCUMENT).setType("*/*")
                    .addCategory(Intent.CATEGORY_OPENABLE);
            startActivityForResult(select, SELECT_IPA);
        });
        applications = new LinearLayout(this);
        applications.setOrientation(LinearLayout.VERTICAL);
        page.addView(applications);
        android.widget.ScrollView scroll = new android.widget.ScrollView(this);
        scroll.setFillViewport(true);
        scroll.addView(page);
        setContentView(scroll);
        reload();
        receive(getIntent());
    }

    private Button button(LinearLayout page, String text, Runnable action) {
        Button button = new Button(this);
        button.setText(text);
        button.setTextSize(17);
        button.setOnClickListener(v -> action.run());
        page.addView(button);
        return button;
    }

    private SharedPreferences settings() {
        return RuntimeStorage.settings(this);
    }

    private static boolean validAddress(String address) {
        return BluetoothAdapter.checkBluetoothAddress(address)
                && !"02:00:00:00:00:00".equals(address) && !"00:00:00:00:00:00".equals(address);
    }

    private void editController(boolean launch) {
        EditText input = new EditText(this);
        input.setSingleLine();
        input.setHint("XX:XX:XX:XX:XX:XX");
        input.setText(settings().getString("bluetooth-address", ""));
        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle("本机蓝牙地址")
                .setMessage("请在手机系统设置中搜索「蓝牙地址」，填写本机地址。保存后可在首页修改。")
                .setView(input).setNegativeButton("取消", null)
                .setPositiveButton(launch ? "保存并启动" : "保存", null).show();
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            String address = input.getText().toString().trim().replace('-', ':').toUpperCase(Locale.ROOT);
            if (!validAddress(address)) {
                input.setError("请输入有效的本机蓝牙地址，格式为 XX:XX:XX:XX:XX:XX");
                return;
            }
            settings().edit().putString("bluetooth-address", address).apply();
            dialog.dismiss();
            if (launch) openWireless();
        });
    }

    private void openRuntime() {
        if (busy || RuntimeService.stopping) return;
        if (RuntimeService.running && RuntimeService.bundleId != null) {
            openApplication(RuntimeService.bundleId);
            return;
        }
        startActivity(new Intent(this, NativePanelActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_REORDER_TO_FRONT).putExtra("panel_control", true));
    }

    private void openWireless() {
        if (busy || RuntimeService.stopping) return;
        if (RuntimeService.running && RuntimeService.wireless) {
            busy = true;
            operationStatus = "正在断开无线连接";
            refresh();
            RuntimeService.setDevice(false, error -> complete(error == null ? null : new java.io.IOException(error)));
            return;
        }
        if (!android.provider.Settings.canDrawOverlays(this)) {
            new android.app.AlertDialog.Builder(this)
                    .setTitle("允许显示车载连接卡片")
                    .setMessage("无线连接需要在桌面上显示配对和连接确认。请在系统设置中允许 iRAnRuntime 显示在其他应用上层，然后返回并启动无线连接。")
                    .setNegativeButton("取消", null)
                    .setPositiveButton("前往设置", (dialog, which) -> startActivity(new Intent(
                            android.provider.Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                            android.net.Uri.parse("package:" + getPackageName()))))
                    .show();
            return;
        }
        if (!settings().contains("bluetooth-address")) {
            BluetoothAdapter adapter = getSystemService(BluetoothManager.class).getAdapter();
            String address = null;
            try {
                if (adapter != null) address = adapter.getAddress();
            } catch (SecurityException ignored) {
                // Nearby device permission may not have been granted on first launch.
            }
            if (!validAddress(address)) {
                editController(true);
                return;
            }
            settings().edit().putString("bluetooth-address", address).apply();
        }
        startActivity(new Intent(this, NativePanelActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
                .setAction(NativePanelActivity.ACTION_CONNECT_DEVICE)
                .putExtra("carplay_viewer", true).putExtra("panel_control", true));
    }

    private void refresh() {
        if (hadBusy && !busy) reload();
        hadBusy = busy;
        if (!busy && pendingPermissions != null && hasWindowFocus()) {
            String[] permissions = pendingPermissions;
            pendingPermissions = null;
            requestPermissions(permissions, INSTALL_PERMISSIONS);
        }
        if (!busy && operationError != null) {
            Exception error = operationError;
            operationError = null;
            showError(error);
        }
        boolean running = RuntimeService.running;
        boolean external = RuntimeService.wireless;
        boolean stopping = RuntimeService.stopping;
        String bundleId = RuntimeService.bundleId;
        boolean applicationRunning = bundleId != null && !bundleId.isEmpty();
        runtime.setText(running ? "返回运行面板" : "启动运行环境");
        runtime.setEnabled(!busy && !stopping);
        wireless.setText(running && external ? "断开无线 CarPlay" : "连接无线 CarPlay");
        java.util.Set<String> activeBundles = RuntimeService.activeBundles;
        boolean canEnd = running;
        wireless.setEnabled(!busy && !stopping);
        stop.setEnabled(running && !stopping);
        controller.setEnabled(!busy && !running && !stopping);
        install.setEnabled(!busy && !stopping);
        for (int i = 0; i < installedApps.size(); i++) {
            org.json.JSONObject info = installedApps.get(i);
            boolean active = running && info.optString("id").equals(bundleId);
            String id = info.optString("id");
            String prefix = active ? "返回 " : running ? "切换到 " : "";
            String suffix = RuntimeService.suspendedBundles.contains(id) ? " · 已挂起" : "";
            appButtons.get(i).setText(prefix + info.optString("name") + " " + info.optString("version") + suffix);
            Button display = displayButtons.get(i);
            display.setVisibility(running ? android.view.View.VISIBLE : android.view.View.GONE);
            display.setEnabled(!busy && !stopping && !activeBundles.isEmpty());
            display.setText(id.equals(RuntimeService.secondaryBundle) ? "关闭副屏" : "在副屏打开");
            removeButtons.get(i).setVisibility(activeBundles.contains(id) ? android.view.View.GONE : android.view.View.VISIBLE);
            appButtons.get(i).setEnabled(!busy && !stopping);
            endButtons.get(i).setVisibility(canEnd && activeBundles.contains(info.optString("id"))
                    ? android.view.View.VISIBLE : android.view.View.GONE);
            endButtons.get(i).setEnabled(!busy && !stopping);
            removeButtons.get(i).setEnabled(!busy && !activeBundles.contains(id) && !stopping);
        }
        String progress = RuntimeService.status;
        if (busy) {
            status.setText(operationStatus);
        } else if (running) {
            String name = external ? "无线 CarPlay" : "运行环境";
            if (applicationRunning) {
                name = bundleId;
                for (org.json.JSONObject info : installedApps)
                    if (bundleId.equals(info.optString("id"))) name = info.optString("name");
            }
            status.setText(name + " · " + progress
                    + "\n可切换应用或接入外设；停止运行会结束全部应用。");
        } else if (!progress.isEmpty()) {
            status.setText(progress);
        } else {
            boolean installed = RuntimeFirmware.isReady(this);
            status.setText((installed ? "运行环境已安装" : "首次启动需同意 Apple 协议并下载准备固件（约 11 GB，至少 25 GiB 可用空间）")
                    + "\n使用无线 CarPlay 时，请开启蓝牙并与接收端连接同一 Wi-Fi。");
        }
    }

    private void openApplication(String id) {
        if (busy || RuntimeService.stopping) return;
        for (org.json.JSONObject info : installedApps) {
            if (id.equals(info.optString("id"))) {
                Intent task = IpaTaskActivity.document(this, info);
                if (RuntimeService.running) task.addFlags(Intent.FLAG_ACTIVITY_NO_ANIMATION);
                startActivity(task);
                return;
            }
        }
    }

    private void changeDisplay(String id) {
        if (busy || RuntimeService.stopping || !RuntimeService.running) return;
        boolean close = id.equals(RuntimeService.secondaryBundle);
        busy = true;
        operationStatus = close ? "正在关闭副屏" : "正在连接副屏";
        refresh();
        RuntimeService.setSecondary(close ? null : id, RuntimeService.secondaryWidth,
                RuntimeService.secondaryHeight, error -> {
            complete(error == null ? null : new java.io.IOException(error));
            if (error == null && !isDestroyed() && !isFinishing() && RuntimeService.bundleId != null)
                openApplication(RuntimeService.bundleId);
        });
    }

    private void endApplication(String id) {
        if (busy || RuntimeService.stopping || !RuntimeService.running
                || !RuntimeService.activeBundles.contains(id)) return;
        requestApplication(id, true, () -> {
            for (org.json.JSONObject info : installedApps)
                if (id.equals(info.optString("id"))) IpaTaskActivity.remove(this, info, false);
        });
    }

    private void requestApplication(String id, boolean terminate, Runnable opened) {
        busy = true;
        operationStatus = terminate ? "正在结束应用" : "正在切换应用";
        refresh();
        RuntimeService.requestApplication(id, terminate, error -> {
            complete(error == null ? null : new java.io.IOException(error));
            if (error == null && opened != null && !isDestroyed() && !isFinishing()) opened.run();
        });
    }

    private void reload() {
        if (busy) return;
        try { installedApps = catalog.list(); }
        catch (Exception error) { showError(error); return; }
        applications.removeAllViews();
        appButtons.clear();
        endButtons.clear();
        displayButtons.clear();
        removeButtons.clear();
        if (installedApps.isEmpty()) {
            TextView empty = new TextView(this);
            empty.setText("尚未安装应用，请选择「安装 IPA」。");
            applications.addView(empty);
        }
        for (org.json.JSONObject info : installedApps) {
            String id = info.optString("id");
            appButtons.add(button(applications, info.optString("name"), () -> openApplication(id)));
            LinearLayout actions = new LinearLayout(this);
            applications.addView(actions);
            button(actions, "添加到桌面", () -> IpaTaskActivity.pin(this, info));
            displayButtons.add(button(actions, "在副屏打开", () -> changeDisplay(id)));
            endButtons.add(button(actions, "结束应用", () -> endApplication(id)));
            for (int i = 0; i < actions.getChildCount(); i++)
                actions.getChildAt(i).setLayoutParams(new LinearLayout.LayoutParams(0,
                        LinearLayout.LayoutParams.WRAP_CONTENT, 1));
            removeButtons.add(button(applications, "卸载", () -> new AlertDialog.Builder(this)
                    .setTitle("卸载 " + info.optString("name"))
                    .setMessage("应用和应用数据将被删除。")
                    .setNegativeButton("取消", null)
                    .setPositiveButton("卸载", (dialog, which) -> {
                        if (!canInstall()) return;
                        busy = true;
                        operationStatus = "正在卸载 " + info.optString("name");
                        refresh();
                        new Thread(() -> {
                            Exception failure = null;
                            try { catalog.uninstall(id); IpaTaskActivity.remove(this, info, true); } catch (Exception error) { failure = error; }
                            Exception result = failure;
                            runOnUiThread(() -> complete(result));
                        }, "Uninstall application").start();
                    }).show()));
        }
    }

    private boolean canInstall() {
        if (RuntimeService.stopping) {
            android.widget.Toast.makeText(this, "运行环境正在停止，请稍后重试。", android.widget.Toast.LENGTH_LONG).show();
            return false;
        }
        return true;
    }

    private void receive(Intent intent) {
        if (intent != null && Intent.ACTION_VIEW.equals(intent.getAction()) && intent.getData() != null) {
            android.net.Uri uri = intent.getData();
            intent.setData(null);
            importIpa(uri);
        }
    }

    @Override protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        receive(intent);
    }

    @Override protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request == SELECT_IPA && result == RESULT_OK && data != null && data.getData() != null)
            importIpa(data.getData());
    }

    private void importIpa(android.net.Uri uri) {
        if (busy || !canInstall()) return;
        if (!"content".equals(uri.getScheme())) {
            showError(new java.io.IOException("请选择文件提供方中的 IPA 文件。"));
            return;
        }
        busy = true;
        operationStatus = "正在读取 IPA";
        refresh();
        new Thread(() -> {
            java.io.File temporary = null;
            try {
                temporary = java.io.File.createTempFile("install-", ".ipa", getCacheDir());
                try (java.io.InputStream input = getContentResolver().openInputStream(uri)) {
                    if (input == null) throw new java.io.IOException("无法读取 IPA 文件");
                    java.nio.file.Files.copy(input, temporary.toPath(), java.nio.file.StandardCopyOption.REPLACE_EXISTING);
                }
                org.json.JSONObject info = catalog.inspect(temporary);
                java.io.File ipa = temporary;
                runOnUiThread(() -> confirmInstall(ipa, info));
            } catch (Exception error) {
                if (temporary != null) temporary.delete();
                runOnUiThread(() -> complete(error));
            }
        }, "Inspect IPA").start();
    }

    private void confirmInstall(java.io.File ipa, org.json.JSONObject info) {
        if (isDestroyed() || isFinishing()) { ipa.delete(); busy = false; operationStatus = ""; return; }
        pendingIpa = ipa;
        if (!canInstall()) { ipa.delete(); complete(null); return; }
        if (RuntimeService.activeBundles.contains(info.optString("id"))) {
            ipa.delete();
            complete(new java.io.IOException("请先结束目标应用，再升级"));
            return;
        }
        String previous = "未安装";
        for (org.json.JSONObject entry : installedApps)
            if (entry.optString("id").equals(info.optString("id"))) previous = entry.optString("version");
        java.util.List<String> permissions = new java.util.ArrayList<>();
        java.util.List<String> labels = new java.util.ArrayList<>();
        if (info.optBoolean("location") &&
                checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
            permissions.add(Manifest.permission.ACCESS_COARSE_LOCATION);
            permissions.add(Manifest.permission.ACCESS_FINE_LOCATION);
            labels.add("使用期间的位置");
        }
        if (info.optBoolean("motion") &&
                checkSelfPermission(Manifest.permission.ACTIVITY_RECOGNITION) != PackageManager.PERMISSION_GRANTED) {
            permissions.add(Manifest.permission.ACTIVITY_RECOGNITION);
            labels.add("身体活动");
        }
        if (info.optBoolean("microphone") &&
                checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            permissions.add(Manifest.permission.RECORD_AUDIO);
            labels.add("麦克风");
        }
        if (info.optBoolean("bluetooth") &&
                checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) != PackageManager.PERMISSION_GRANTED) {
            permissions.add(Manifest.permission.BLUETOOTH_CONNECT);
            labels.add("附近设备（蓝牙连接）");
        }
        String permissionNotice = labels.isEmpty() ? "" : "\n\n安装后将申请" + String.join("、", labels)
                + "。授权由 iRAnRuntime 内的应用共享。";
        operationStatus = "等待安装确认";
        refresh();
        new AlertDialog.Builder(this).setTitle("安装 " + info.optString("name"))
                .setMessage("版本：" + info.optString("version") + "\n已有版本：" + previous + permissionNotice)
                .setNegativeButton("取消", (dialog, which) -> { ipa.delete(); complete(null); })
                .setOnCancelListener(dialog -> { ipa.delete(); complete(null); })
                .setPositiveButton("安装", (dialog, which) -> {
                    pendingIpa = null;
                    if (!canInstall()) { ipa.delete(); complete(null); return; }
                    operationStatus = "正在安装 " + info.optString("name");
                    refresh();
                    new Thread(() -> {
                        Exception failure = null;
                        try {
                            org.json.JSONObject installed = catalog.install(ipa, info);
                            IpaTaskActivity.refreshShortcut(this, installed);
                        } catch (Exception error) { failure = error; }
                        finally { ipa.delete(); }
                        Exception result = failure;
                        runOnUiThread(() -> {
                            if (result == null && !permissions.isEmpty())
                                pendingPermissions = permissions.toArray(new String[0]);
                            complete(result);
                        });
                    }, "Install application").start();
                }).show();
    }

    private void complete(Exception error) {
        pendingIpa = null;
        operationError = error;
        busy = false;
        operationStatus = "";
        RuntimeService.stateChanged();
    }

    private void showError(Exception error) {
        if (!isDestroyed() && !isFinishing()) new AlertDialog.Builder(this)
                .setTitle("应用管理失败").setMessage(error.getMessage()).setPositiveButton("确定", null).show();
    }

    @Override public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        if (focused && pendingPermissions != null) refresh();
    }

    @Override public void onRequestPermissionsResult(int code, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(code, permissions, results);
        if (code != INSTALL_PERMISSIONS || results.length == 0) return;
        for (String permission : permissions) {
            if (Manifest.permission.ACCESS_FINE_LOCATION.equals(permission))
                getSharedPreferences("location", MODE_PRIVATE).edit().putBoolean("requested", true).apply();
        }
    }

    @Override protected void onResume() {
        super.onResume();
        RuntimeService.observe(this::refresh);
        reload();
        refresh();
    }
    @Override protected void onPause() { RuntimeService.observe(null); super.onPause(); }
    @Override protected void onDestroy() {
        if (pendingIpa != null) {
            pendingIpa.delete();
            pendingIpa = null;
            busy = false;
            operationStatus = "";
        }
        super.onDestroy();
    }
}
