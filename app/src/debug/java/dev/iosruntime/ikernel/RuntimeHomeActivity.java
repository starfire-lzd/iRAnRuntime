// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.Activity;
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
    private Button maps, wireless, stop, controller;
    private final Runnable refresh = this::refresh;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        LinearLayout page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        page.setGravity(Gravity.CENTER_VERTICAL);
        int margin = (int)(28 * getResources().getDisplayMetrics().density);
        page.setPadding(margin, margin, margin, margin);
        page.setBackgroundColor(Color.rgb(245, 247, 250));
        TextView title = new TextView(this);
        title.setText("AndroidRuntime");
        title.setTextSize(30);
        title.setTextColor(Color.rgb(17, 36, 62));
        page.addView(title);
        status = new TextView(this);
        status.setTextSize(16);
        status.setPadding(0, margin, 0, margin);
        page.addView(status);
        maps = button(page, "高德地图", () -> open(false));
        wireless = button(page, "无线桌面", () -> open(true));
        stop = button(page, "停止运行", () -> {
            stopService(new Intent(this, AmapRuntimeService.class));
            refresh();
        });
        controller = button(page, "本机蓝牙地址", () -> editController(false));
        setContentView(page);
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
        return getSharedPreferences("amap-runtime", MODE_PRIVATE);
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
            if (launch) open(true);
        });
    }

    private void open(boolean external) {
        if (external && !AmapRuntimeService.running && !settings().contains("bluetooth-address")) {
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
                .putExtra("carplay_viewer", external).putExtra("panel_control", true));
    }

    private void refresh() {
        status.removeCallbacks(refresh);
        boolean running = AmapRuntimeService.running;
        boolean external = AmapRuntimeService.wireless;
        maps.setEnabled(!running || !external);
        wireless.setEnabled(!running || external);
        stop.setEnabled(running);
        controller.setEnabled(!running);
        status.setText(!running ? "首次启动需要解压资源。无线测试请开启蓝牙并连接与接收端相同的 Wi-Fi。"
                : (external ? "无线桌面" : "高德地图") + "正在运行。切换测试前请先停止运行。");
        if (running) status.postDelayed(refresh, 1000);
    }

    @Override protected void onResume() { super.onResume(); refresh(); }
    @Override protected void onPause() { status.removeCallbacks(refresh); super.onPause(); }
}
