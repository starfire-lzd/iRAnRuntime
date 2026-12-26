// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.net.Uri;

final class RuntimeFirmwareConsent {
    private static final java.util.Map<Activity, AlertDialog> dialogs = new java.util.WeakHashMap<>();

    private RuntimeFirmwareConsent() {}

    static void ensure(Activity activity, Runnable action) {
        if (RuntimeFirmware.isReady(activity)
                || RuntimeStorage.settings(activity).getBoolean("apple-firmware-consent", false)) {
            action.run();
            return;
        }
        if (dialogs.containsKey(activity)) return;
        AlertDialog dialog = new AlertDialog.Builder(activity)
                .setTitle("Apple 软件许可")
                .setMessage("iRAnRuntime 是独立实验项目，未经 Apple 或 Google 认可，也不隶属于它们。"
                        + "APK 不包含 Apple 固件。Apple 固件属于 Apple，首次运行将从 Apple 服务器下载并准备。"
                        + "下载、安装和使用均受适用的 Apple 软件许可协议约束，请阅读并遵守。"
                        + "\n\n约需 11 GB 网络传输，设备至少需要 25 GiB 可用空间；中断后可继续上次下载。"
                        + "实验功能可能不稳定，请保留重要数据的备份。")
                .setNegativeButton("取消", null)
                .setNeutralButton("阅读 Apple 协议", null)
                .setPositiveButton("我已阅读并同意，开始下载", (d, which) -> {
                    RuntimeStorage.settings(activity).edit().putBoolean("apple-firmware-consent", true).apply();
                    action.run();
                }).create();
        dialogs.put(activity, dialog);
        dialog.setOnDismissListener(d -> dialogs.remove(activity));
        dialog.show();
        dialog.getButton(AlertDialog.BUTTON_NEUTRAL).setOnClickListener(view ->
                activity.startActivity(new Intent(Intent.ACTION_VIEW,
                        Uri.parse("https://www.apple.com/legal/sla/"))));
    }
}
