// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** Restarts an active runtime with the newly installed package. */
public final class RuntimeUpdateReceiver extends BroadcastReceiver {
    @Override public void onReceive(Context context, Intent intent) {
        if (!Intent.ACTION_MY_PACKAGE_REPLACED.equals(intent.getAction())) return;
        android.content.SharedPreferences settings = RuntimeStorage.settings(context);
        if (settings.getBoolean("running", false)) {
            context.startForegroundService(new Intent(context, RuntimeService.class)
                    .putExtra("runtime_bundle_id", settings.getString("bundleId", null))
                    .putExtra("carplay_viewer", settings.getBoolean("wireless", false)));
        }
    }
}
