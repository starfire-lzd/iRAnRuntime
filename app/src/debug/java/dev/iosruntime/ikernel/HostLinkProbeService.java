// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.Service;
import android.content.Intent;
import android.os.IBinder;
import android.util.Log;
import java.io.IOException;
import java.util.ArrayList;

/** Owns the independent shell probe's TCP adapters while its viewer is open. */
public final class HostLinkProbeService extends Service {
    private final ArrayList<HostLinkTcpProxy> proxies = new ArrayList<>();
    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        closeProxies();
        int port = intent == null ? 0 : intent.getIntExtra("tcp_port", 0);
        if (port < 1 || port > 65532) { stopSelf(); return START_NOT_STICKY; }
        HostEndpoints endpoints = new HostEndpoints(getFilesDir());
        try {
            proxies.add(new HostLinkTcpProxy(endpoints.path("panel"), port));
            proxies.add(new HostLinkTcpProxy(endpoints.path("audio"), port + HostLinkProtocol.AUDIO_PORT_OFFSET));
            proxies.add(new HostLinkTcpProxy(endpoints.path("wifi"), port + HostLinkProtocol.WIFI_PORT_OFFSET));
            proxies.add(new HostLinkTcpProxy(endpoints.path("bluetooth"), port + HostLinkProtocol.IAP2_PORT_OFFSET));
        } catch (IOException error) {
            Log.e("HostLinkProbe", "Cannot open probe adapters", error);
            closeProxies();
            stopSelf();
        }
        return START_NOT_STICKY;
    }
    private void closeProxies() {
        for (HostLinkTcpProxy proxy : proxies) proxy.close();
        proxies.clear();
    }
    @Override public void onDestroy() { closeProxies(); super.onDestroy(); }
    @Override public IBinder onBind(Intent intent) { return null; }
}
