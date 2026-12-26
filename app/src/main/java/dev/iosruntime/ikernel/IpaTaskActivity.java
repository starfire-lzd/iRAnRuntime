// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.Activity;
import android.app.ActivityManager;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ShortcutInfo;
import android.content.pm.ShortcutManager;
import android.graphics.*;
import android.graphics.drawable.Icon;
import android.net.Uri;
import java.io.IOException;
import java.nio.file.Files;
import android.widget.TextView;
import android.widget.Toast;
import org.json.JSONObject;
import java.io.File;
import java.util.Collections;

/** A document identifies an installation. Only the visible document owns a panel. */
public final class IpaTaskActivity extends Activity {
    private static String key(JSONObject app) {
        return new File(app.optString("container")).getName();
    }

    private static Uri uri(JSONObject app) {
        return new Uri.Builder().scheme("androidruntime").authority("application")
                .appendPath(key(app)).build();
    }

    static JSONObject resolve(Context context, Uri uri) throws Exception {
        if (uri == null) return null;
        for (JSONObject app : new AppManager(context).list()) {
            if (uri(app).equals(uri)) return app;
        }
        return null;
    }

    static Intent document(Context context, JSONObject app) {
        return new Intent(Intent.ACTION_VIEW, uri(app), context, IpaTaskActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_DOCUMENT);
    }

    private static Bitmap decode(File file) {
        try {
            byte[] data = Files.readAllBytes(file.toPath());
            if (data.length < 16 || java.nio.ByteBuffer.wrap(data).getInt(12) != 0x43674249)
                return BitmapFactory.decodeByteArray(data, 0, data.length);
            ApplePng image = new ApplePng(data);
            Bitmap bitmap = Bitmap.createBitmap(image.width, image.height, Bitmap.Config.ARGB_8888);
            bitmap.copyPixelsFromBuffer(image.rgba);
            return bitmap;
        } catch (IOException error) {
            return null;
        }
    }

    private static Bitmap icon(Context context, JSONObject app) {
        File bundle = new File(RuntimeStorage.base(context), "root" + app.optString("path"));
        File[] icons = bundle.listFiles((dir, name) ->
                (name.startsWith("AppIcon") || name.startsWith("Icon")) && name.endsWith(".png"));
        Bitmap best = null;
        if (icons != null) for (File file : icons) {
            Bitmap image = decode(file);
            if (image != null && (best == null || image.getWidth() > best.getWidth())) best = image;
        }
        if (best != null) return Bitmap.createScaledBitmap(best, 144, 144, true);
        Bitmap image = Bitmap.createBitmap(144, 144, Bitmap.Config.ARGB_8888);
        Canvas canvas = new Canvas(image);
        canvas.drawColor(Color.HSVToColor(new float[]{Math.floorMod(app.optString("id").hashCode(), 360), .7f, .72f}));
        Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        paint.setTextAlign(Paint.Align.CENTER);
        paint.setColor(Color.WHITE);
        paint.setTextSize(80);
        String name = app.optString("name");
        if (!name.isEmpty()) canvas.drawText(name.substring(0, name.offsetByCodePoints(0, 1)), 72, 100, paint);
        return image;
    }

    private static ShortcutInfo shortcut(Context context, JSONObject app) {
        return new ShortcutInfo.Builder(context, key(app)).setShortLabel(app.optString("name"))
                .setIcon(Icon.createWithBitmap(icon(context, app)))
                .setIntent(document(context, app)).build();
    }

    static void pin(Context context, JSONObject app) {
        ShortcutManager manager = context.getSystemService(ShortcutManager.class);
        boolean supported = manager.isRequestPinShortcutSupported()
                && manager.requestPinShortcut(shortcut(context, app), null);
        Toast.makeText(context, supported ? "已请求添加，若未显示请检查系统桌面快捷方式权限"
                : "当前桌面不支持固定快捷方式", Toast.LENGTH_LONG).show();
    }

    static void refreshShortcut(Context context, JSONObject app) {
        ShortcutManager manager = context.getSystemService(ShortcutManager.class);
        for (ShortcutInfo pinned : manager.getPinnedShortcuts()) {
            if (key(app).equals(pinned.getId())) {
                manager.updateShortcuts(Collections.singletonList(shortcut(context, app)));
                return;
            }
        }
    }

    static void remove(Context context, JSONObject app, boolean uninstall) {
        for (ActivityManager.AppTask task : context.getSystemService(ActivityManager.class).getAppTasks()) {
            if (uri(app).equals(task.getTaskInfo().baseIntent.getData())) task.finishAndRemoveTask();
        }
        if (uninstall) context.getSystemService(ShortcutManager.class)
                .disableShortcuts(Collections.singletonList(key(app)), "应用已卸载");
    }

    @Override protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
    }

    @Override protected void onResume() {
        super.onResume();
        try {
            JSONObject app = resolve(this, getIntent().getData());
            if (app == null) {
                fail("应用已卸载");
                return;
            }
            String label = app.getString("name");
            setTaskDescription(new ActivityManager.TaskDescription(label, icon(this, app)));
            TextView loading = new TextView(this);
            loading.setGravity(android.view.Gravity.CENTER);
            loading.setText(label);
            setContentView(loading);
            String id = app.getString("id");
            if (RuntimeService.stopping) fail("运行环境正在停止");
            else RuntimeFirmwareConsent.ensure(this, () -> showPanel(id));
        } catch (Exception error) {
            fail(error.toString());
        }
    }

    private void showPanel(String id) {
        startActivity(new Intent(this, NativePanelActivity.class)
                .setData(getIntent().getData())
                .addFlags(Intent.FLAG_ACTIVITY_NO_ANIMATION)
                .putExtra("panel_control", true).putExtra("runtime_bundle_id", id));
    }

    private void fail(String message) {
        Toast.makeText(this, message, Toast.LENGTH_LONG).show();
        finishAndRemoveTask();
    }
}
