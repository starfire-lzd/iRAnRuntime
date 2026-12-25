// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.wifi.WifiInfo;

import java.net.Inet4Address;
import java.net.NetworkInterface;
import java.net.SocketException;
import java.nio.ByteBuffer;
import java.util.HashMap;
import java.util.Map;

/** Wi-Fi links visible to this process, including local-only networks. */
final class WifiNetworks extends ConnectivityManager.NetworkCallback {
    private final Map<Network, LinkProperties> links = new HashMap<>();
    private final Map<Network, WifiInfo> radios = new HashMap<>();
    private final Runnable changed;
    private final ConnectivityManager manager;
    private final ConnectivityManager.NetworkCallback defaults = new ConnectivityManager.NetworkCallback() {
        @Override public void onAvailable(Network network) { changed.run(); }
        @Override public void onLost(Network network) { changed.run(); }
        @Override public void onLinkPropertiesChanged(Network network, LinkProperties lp) { changed.run(); }
        @Override public void onCapabilitiesChanged(Network network, NetworkCapabilities caps) { changed.run(); }
    };

    WifiNetworks(ConnectivityManager manager, Runnable changed) {
        super(FLAG_INCLUDE_LOCATION_INFO);
        this.manager = manager;
        this.changed = changed;
        manager.registerNetworkCallback(new NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build(), this);
        manager.registerDefaultNetworkCallback(defaults);
    }

    void close() {
        manager.unregisterNetworkCallback(defaults);
        manager.unregisterNetworkCallback(this);
    }

    @Override public synchronized void onCapabilitiesChanged(Network network, NetworkCapabilities caps) {
        if (caps.getTransportInfo() instanceof WifiInfo) {
            radios.put(network, (WifiInfo) caps.getTransportInfo());
        } else {
            radios.remove(network);
        }
        changed.run();
    }

    @Override public synchronized void onLinkPropertiesChanged(Network network, LinkProperties lp) {
        links.put(network, lp);
        changed.run();
    }

    @Override public synchronized void onLost(Network network) {
        links.remove(network);
        radios.remove(network);
        changed.run();
    }

    static int index(LinkProperties lp) {
        if (lp.getInterfaceName() == null) return 0;
        try {
            NetworkInterface iface = NetworkInterface.getByName(lp.getInterfaceName());
            return iface == null ? 0 : iface.getIndex();
        } catch (SocketException ignored) {
            return 0;
        }
    }

    // Same four words as network-v4. Only the active network owns the default path.
    void putDefaultRoute(ByteBuffer out, Network active) {
        LinkProperties lp = active == null ? null : manager.getLinkProperties(active);
        NetworkCapabilities caps = active == null ? null : manager.getNetworkCapabilities(active);
        int addr = 0, mask = 0, gateway = 0, flags = 0;
        if (lp != null && caps != null) {
            flags = 4 | 32;
            if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)) flags |= 64;
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) flags |= 128;
            else if (caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) flags |= 8;
            else if (caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) flags |= 16;
            else if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) flags |= 2;
            flags |= index(lp) << 8;
            for (android.net.LinkAddress la : lp.getLinkAddresses()) {
                if (!(la.getAddress() instanceof Inet4Address)) continue;
                addr = AndroidWifiBridge.ipToInt(la.getAddress().getAddress());
                mask = AndroidWifiBridge.prefixToMask(la.getPrefixLength());
                break;
            }
            for (android.net.RouteInfo route : lp.getRoutes()) {
                if (!route.isDefaultRoute() || !(route.getDestination().getAddress() instanceof Inet4Address)) continue;
                flags |= 1;
                if (route.getGateway() instanceof Inet4Address)
                    gateway = AndroidWifiBridge.ipToInt(route.getGateway().getAddress());
                break;
            }
        }
        out.putInt(addr).putInt(mask).putInt(gateway).putInt(flags);
    }

    synchronized WifiInfo radio(Network network) {
        return radios.get(network);
    }

    synchronized Network station(WifiInfo primary, Network active) {
        if (links.containsKey(active)) return active;
        if (primary == null) return null;
        int ip = primary.getIpAddress(), networkId = primary.getNetworkId();
        for (Map.Entry<Network, LinkProperties> entry : links.entrySet()) {
            WifiInfo info = radios.get(entry.getKey());
            if (networkId >= 0 && info != null && info.getNetworkId() == networkId) return entry.getKey();
            if (ip == 0) continue;
            for (android.net.LinkAddress link : entry.getValue().getLinkAddresses()) {
                if (link.getAddress() instanceof Inet4Address
                        && AndroidWifiBridge.ipToInt(link.getAddress().getAddress()) == ip) return entry.getKey();
            }
        }
        return null;
    }

    synchronized Network networkForIndex(int index) {
        for (Map.Entry<Network, LinkProperties> entry : links.entrySet())
            if (index(entry.getValue()) == index) return entry.getKey();
        Network active = manager.getActiveNetwork();
        return active != null && index(manager.getLinkProperties(active)) == index ? active : null;
    }

    synchronized LinkProperties properties(Network network) {
        return links.get(network);
    }
}
