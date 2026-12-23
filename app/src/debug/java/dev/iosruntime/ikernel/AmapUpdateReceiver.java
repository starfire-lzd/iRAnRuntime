// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** Restarts an active runtime with the newly installed package. */
public final class AmapUpdateReceiver extends BroadcastReceiver {
    @Override public void onReceive(Context context, Intent intent) {
        if (Intent.ACTION_MY_PACKAGE_REPLACED.equals(intent.getAction())
                && context.getSharedPreferences("amap-runtime", Context.MODE_PRIVATE).getBoolean("running", false)) {
            context.startForegroundService(new Intent(context, AmapRuntimeService.class)
                    .putExtra("carplay_viewer", context.getSharedPreferences("amap-runtime", Context.MODE_PRIVATE)
                            .getBoolean("wireless", false)));
        }
    }
}
