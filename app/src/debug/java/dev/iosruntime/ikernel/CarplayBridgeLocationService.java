// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.os.Binder;
import android.os.IBinder;
import android.util.Log;

/** Keeps the user-started CarPlay host bridge eligible for location while bound. */
public final class CarplayBridgeLocationService extends Service {
    private boolean ready;

    final class LocalBinder extends Binder {
        boolean isReady() { return ready; }
    }

    @Override public IBinder onBind(Intent intent) {
        NotificationManager manager = getSystemService(NotificationManager.class);
        manager.createNotificationChannel(new NotificationChannel("carplay-bridges",
                "CarPlay 宿主桥", NotificationManager.IMPORTANCE_LOW));
        try {
            startForeground(2, new Notification.Builder(this, "carplay-bridges")
                    .setSmallIcon(android.R.drawable.ic_menu_mylocation)
                    .setContentTitle("CarPlay 宿主桥")
                    .setContentText("正在为本轮 CarPlay 服务提供 Wi-Fi 与蓝牙桥接")
                    .setOngoing(true).build(), ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION);
            ready = true;
        } catch (SecurityException | IllegalStateException error) {
            Log.e("CarplayBridges", "Cannot enter location foreground service", error);
        }
        return new LocalBinder();
    }

    @Override public void onDestroy() {
        ready = false;
        stopForeground(STOP_FOREGROUND_REMOVE);
        super.onDestroy();
    }
}
