// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.MacAddress;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkInfo;
import android.net.NetworkRequest;
import android.net.wifi.ScanResult;
import android.net.wifi.WifiConfiguration;
import android.net.wifi.WifiInfo;
import android.net.wifi.WifiManager;
import android.net.wifi.SoftApConfiguration;
import android.net.wifi.WifiNetworkSpecifier;
import android.net.wifi.p2p.WifiP2pConfig;
import android.net.wifi.p2p.WifiP2pDevice;
import android.net.wifi.p2p.WifiP2pDeviceList;
import android.net.wifi.p2p.WifiP2pGroup;
import android.net.wifi.p2p.WifiP2pInfo;
import android.net.wifi.p2p.WifiP2pManager;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Log;

import java.io.IOException;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ScheduledFuture;

/** Reports radio state and IP configuration together and executes Apple80211 requests. */
final class AndroidWifiBridge implements HostDevice {
    private static final int OP_SCAN = 1;
    private static final int OP_JOIN = 2;
    private static final int OP_DISCONNECT = 3;
    private static final int OP_START_AP = 4;
    private static final int OP_STOP_AP = 5;
    private static final int OP_P2P_DISCOVER = 6;
    private static final int OP_P2P_STOP_DISCOVER = 7;
    private static final int OP_P2P_CONNECT = 8;
    private static final int OP_P2P_START_GROUP = 9;
    private static final int OP_P2P_STOP_GROUP = 10;
    private static final int OP_P2P_QUERY = 11;
    private static final int P2P_FLAG_GROUP = 1;
    private static final int P2P_FLAG_GROUP_OWNER = 2;
    private static final int P2P_FLAG_DISCOVERING = 4;
    private static final int OP_BROWSE = 12;
    private static final int SEC_OPEN = 1;
    private static final int SEC_WEP = 2;
    private static final int SEC_WPA2 = 3;
    private static final int SEC_WPA3 = 4;
    private static final int SEC_EAP = 5;

    private final WifiLink link;
    private final String socketPath;
    private WifiSocketBinding socketBinding;
    private final ServiceEndpoint radioEndpoint = new ServiceEndpoint(OP_SCAN, OP_STOP_AP);
    private final ServiceEndpoint p2pEndpoint = new ServiceEndpoint(OP_P2P_DISCOVER, OP_P2P_QUERY);
    private final ServiceEndpoint discoveryEndpoint = new ServiceEndpoint(OP_BROWSE, OP_BROWSE);
    private ScheduledFuture<?> reportTimer, scanTimer;
    private volatile byte[] latestScan, latestJoinResult;
    private boolean scanRegistered;
    private final Context context;
    private final WifiManager wifi;
    private final WifiManager.MulticastLock multicast;
    private WifiNetworks networks;
    private final ConnectivityManager connectivity;
    private final NsdManager nsd;
    private final WifiP2pManager p2p;
    private volatile WifiP2pManager.Channel p2pChannel;
    private final Handler mainHandler;
    private BroadcastReceiver p2pReceiver;
    private final Object routeLock = new Object();
    private Network requestedNetwork;
    private ConnectivityManager.NetworkCallback requestCallback;
    private volatile boolean closed;
    private int scanSeq;
    private final WifiManager.ScanResultsCallback scanCallback = new WifiManager.ScanResultsCallback() {
        @Override public void onScanResultsAvailable() {
            link.execute(radioEndpoint, () -> completeScan(scanSeq));
        }
    };
    private volatile String joinedSsid;
    private volatile int joinedSecurity = SEC_WPA2;
    private volatile byte[] joinedBssid;
    private volatile boolean apActive;
    private volatile boolean apStarting;
    private volatile String apSsid = "";
    private volatile String apPassphrase = "";
    private WifiManager.LocalOnlyHotspotReservation hotspot;
    private WifiManager.LocalOnlyHotspotCallback hotspotCallback;
    private final Map<String, NsdServiceInfo> mdnsServices = new LinkedHashMap<>();
    private final Map<String, NsdManager.DiscoveryListener> discoveryListeners = new LinkedHashMap<>();
    private int discoverySeq;
    private volatile boolean p2pDiscovering;
    private volatile boolean p2pGroupActive;
    private volatile boolean p2pGroupOwner;
    private volatile String p2pSsid = "";
    private volatile String p2pPassphrase = "";
    private volatile String p2pIfname = "";
    private volatile byte[] p2pOwnerMac = new byte[6];
    private volatile byte[] p2pClientMac = new byte[6];
    private volatile byte[] p2pGateway = new byte[4];
    private volatile int p2pFrequency;
    private volatile int p2pPeerCount;

    AndroidWifiBridge(Context context, String path) {
        this.context = context.getApplicationContext();
        this.wifi = (WifiManager) this.context.getSystemService(Context.WIFI_SERVICE);
        multicast = wifi == null ? null : wifi.createMulticastLock("AndroidRuntime:DNS-SD");
        this.connectivity = (ConnectivityManager) this.context.getSystemService(Context.CONNECTIVITY_SERVICE);
        this.nsd = (NsdManager) this.context.getSystemService(Context.NSD_SERVICE);
        this.mainHandler = new Handler(Looper.getMainLooper());
        this.p2p = (WifiP2pManager) this.context.getSystemService(Context.WIFI_P2P_SERVICE);
        socketPath = path;
        link = new WifiLink(path);
    }

    HostDevice radio() { return radioEndpoint; }
    HostDevice p2p() { return p2pEndpoint; }
    HostDevice discovery() { return discoveryEndpoint; }

    private final class ServiceEndpoint implements HostDevice, WifiLink.Endpoint {
        final int firstOperation, lastOperation;
        volatile boolean active;
        ServiceEndpoint(int first, int last) { firstOperation = first; lastOperation = last; }
        @Override public boolean accepts(int operation) { return operation >= firstOperation && operation <= lastOperation; }
        @Override public void start() { startEndpoint(this); }
        @Override public void close() { stopEndpoint(this); }
        @Override public void command(WifiCodec.Command command) throws IOException { handleCommand(command); }
        @Override public void connected() throws IOException {
            if (this == radioEndpoint) {
                if (latestJoinResult != null) link.send(latestJoinResult);
                if (latestScan != null) link.send(latestScan);
                sendNetworkReport();
            } else if (this == p2pEndpoint) {
                refreshP2pState();
                sendP2pReport();
            } else {
                sendDiscovery();
            }
        }
    }

    private synchronized void startEndpoint(ServiceEndpoint endpoint) {
        if (closed || endpoint.active) return;
        endpoint.active = true;
        try {
            if (endpoint == radioEndpoint) {
                networks = new WifiNetworks(connectivity, this::networkChanged);
                try { socketBinding = new WifiSocketBinding(socketPath, networks); }
                catch (IOException error) { throw new IllegalStateException("Cannot start Wi-Fi socket binding", error); }
                if (wifi != null) {
                    wifi.registerScanResultsCallback(context.getMainExecutor(), scanCallback);
                    scanRegistered = true;
                }
            } else if (endpoint == p2pEndpoint && p2p != null) {
                p2pChannel = p2p.initialize(context, mainHandler.getLooper(), null);
                registerP2pReceiver();
            }
            link.register(endpoint);
            if (endpoint == radioEndpoint) reportTimer = link.repeat(endpoint, this::sendNetworkReport, 2000);
        } catch (RuntimeException error) {
            stopEndpoint(endpoint);
            throw error;
        }
    }

    private synchronized void stopEndpoint(ServiceEndpoint endpoint) {
        if (!endpoint.active) return;
        endpoint.active = false;
        link.unregister(endpoint);
        if (endpoint == radioEndpoint) {
            if (reportTimer != null) reportTimer.cancel(false);
            if (scanTimer != null) scanTimer.cancel(false);
            scanSeq = 0;
            latestScan = latestJoinResult = null;
            if (scanRegistered) { wifi.unregisterScanResultsCallback(scanCallback); scanRegistered = false; }
            if (socketBinding != null) { socketBinding.close(); socketBinding = null; }
            if (networks != null) { networks.close(); networks = null; }
            synchronized (routeLock) { releaseRequestLocked(); stopApLocked(); }
        } else if (endpoint == p2pEndpoint) {
            if (p2pReceiver != null) {
                try { context.unregisterReceiver(p2pReceiver); } catch (RuntimeException ignored) { }
                p2pReceiver = null;
            }
            WifiP2pManager.Channel channel = p2pChannel;
            p2pChannel = null;
            if (p2p != null && channel != null) {
                try { p2p.stopPeerDiscovery(channel, null); } catch (RuntimeException ignored) { }
                try { p2p.removeGroup(channel, null); } catch (RuntimeException ignored) { }
                channel.close();
            }
            p2pDiscovering = p2pGroupActive = p2pGroupOwner = false;
            p2pSsid = p2pPassphrase = p2pIfname = "";
            p2pOwnerMac = new byte[6]; p2pClientMac = new byte[6]; p2pGateway = new byte[4];
            p2pFrequency = p2pPeerCount = 0;
            networkChanged();
        } else {
            stopDiscovery();
        }
    }

    @Override public void start() {
        try { radioEndpoint.start(); p2pEndpoint.start(); discoveryEndpoint.start(); }
        catch (RuntimeException error) { close(); throw error; }
    }

    @Override public synchronized void close() {
        if (closed) return;
        closed = true;
        discoveryEndpoint.close();
        p2pEndpoint.close();
        radioEndpoint.close();
        link.close();
    }

    private void networkChanged() { link.execute(radioEndpoint, this::sendNetworkReport); }

    private void sendNetworkReport() throws IOException {
        if (!radioEndpoint.active) return;
        synchronized (routeLock) { link.send(report()); }
    }

    private void completeScan(int sequence) throws IOException {
        if (sequence == 0 || sequence != scanSeq) return;
        if (scanTimer != null) scanTimer.cancel(false);
        scanSeq = 0;
        handleScan(sequence);
    }

    private void handleCommand(WifiCodec.Command command) throws IOException {
        int seq = command.sequence, op = command.operation, arg = command.argument;
        if (op == OP_BROWSE) {
            if (command.browseType != null) browse(command.browseType, arg != 0);
        } else if (op == OP_SCAN) {
            if (scanTimer != null) scanTimer.cancel(false);
            latestScan = null;
            scanSeq = seq;
            boolean started = false;
            try { started = wifi != null && wifi.startScan(); }
            catch (RuntimeException e) { Log.w("NativePanel", "Wifi scan unavailable", e); }
            scanTimer = link.schedule(radioEndpoint, () -> completeScan(seq), started ? 10000 : 0);
            Log.i("NativePanel", "Wifi scan seq=" + seq + " started=" + started);
        } else if (op == OP_START_AP) {
            handleStartAp(seq, arg);
        } else if (op == OP_STOP_AP) {
            handleStopAp();
        } else if (op == OP_JOIN) {
            handleJoin(seq, command.ssid, command.security, command.bssid, command.passphrase, command.argument);
        } else if (op == OP_DISCONNECT) {
            handleDisconnect();
        } else if (op == OP_P2P_DISCOVER) {
            handleP2pDiscover(seq);
        } else if (op == OP_P2P_STOP_DISCOVER) {
            handleP2pStopDiscover();
        } else if (op == OP_P2P_CONNECT) {
            handleP2pConnect(seq, command.bssid, arg, command.ssid);
        } else if (op == OP_P2P_START_GROUP) {
            handleP2pStartGroup(seq, arg, command.ssid, command.passphrase);
        } else if (op == OP_P2P_STOP_GROUP) {
            handleP2pStopGroup();
        } else if (op == OP_P2P_QUERY) {
            refreshP2pState();
        } else {
            Log.w("NativePanel", "Wifi command unknown op=" + op);
        }
    }

    private void handleScan(int seq) throws IOException {
        try {
            if (wifi == null) {
                sendEmptyScan(seq);
                return;
            }
            handleScanResults(seq);
        } catch (RuntimeException e) {
            Log.w("NativePanel", "Wifi scan unavailable; returning empty results");
            sendEmptyScan(seq);
        }
    }

    private void sendEmptyScan(int seq) throws IOException {
        synchronized (routeLock) {
            latestScan = WifiCodec.scan(seq, java.util.Collections.emptyList());
            link.send(latestScan);
        }
    }

    private void handleScanResults(int seq) throws IOException {
        List<ScanResult> results;
        try {
            results = wifi.getScanResults();
        } catch (SecurityException e) {
            Log.w("NativePanel", "Wifi scan results permission denied", e);
            results = null;
        }
        results = results == null ? new ArrayList<>() : new ArrayList<>(results);
        results.sort((a, b) -> Integer.compare(b.level, a.level));
        int count = Math.min(results.size(), WifiCodec.MAX_SCAN_RESULTS);
        List<WifiCodec.ScanEntry> entries = new ArrayList<>();
        WifiInfo current = wifi.getConnectionInfo();
        long sampledBootNs = SystemClock.elapsedRealtimeNanos();
        for (int i = 0; i < count; i++) {
            ScanResult r = results.get(i);
            String ssid = r.SSID == null ? "" : r.SSID;
            if (ssid.startsWith("\"") && ssid.endsWith("\"") && ssid.length() >= 2) {
                ssid = ssid.substring(1, ssid.length() - 1);
            }
            WifiScanIes ies = WifiScanIes.encode(r.getInformationElements());
            WifiCodec.ScanEntry entry = new WifiCodec.ScanEntry();
            entry.ssid = ssid;
            entry.bssid = parseBssid(r.BSSID);
            entry.security = classifyScanSecurity(r);
            entry.rssi = r.level;
            entry.frequency = r.frequency;
            entry.ieLength = ies.length;
            entry.ies = ies.bytes;
            entry.observedMicros = r.timestamp;
            entry.sampledBootNanos = sampledBootNs;
            entries.add(entry);
            if (current != null && r.BSSID != null && r.BSSID.equals(current.getBSSID())) {
                Log.i("NativePanel", "Wifi current scan ie_count=" + ies.count
                        + " ie_bytes=" + ies.length + " rsn=" + ies.rsn);
            }
        }
        synchronized (routeLock) {
            latestScan = WifiCodec.scan(seq, entries);
            link.send(latestScan);
        }
        Log.i("NativePanel", "Wifi scan results count=" + count + " seq=" + seq);
    }

    // The command result precedes the updated network snapshot.
    private void joinResultLocked(int seq, boolean available) {
        latestJoinResult = WifiCodec.joinResult(seq, available);
        try { link.send(latestJoinResult); }
        catch (IOException e) { link.disconnect(); }
    }

    private void handleJoin(int seq, String ssid, int security, byte[] bssid, String passphrase, int frequency) {
        latestJoinResult = null;
        synchronized (routeLock) { releaseRequestLocked(); }
        networkChanged();
        try {
            if (connectivity == null || ssid.isEmpty()) return;
            if (security == SEC_WEP || security == SEC_EAP) return;
            WifiNetworkSpecifier.Builder builder = new WifiNetworkSpecifier.Builder().setSsid(ssid);
            if (passphrase.isEmpty() && (security == 0 || security == SEC_OPEN)) {
                // open network (guest may not have staged an explicit security class)
            } else if (security == SEC_WPA3 && !passphrase.isEmpty()) {
                builder.setWpa3Passphrase(passphrase);
            } else if (!passphrase.isEmpty()) {
                builder.setWpa2Passphrase(passphrase);
            } else {
                Log.w("NativePanel", "Wifi join missing passphrase security=" + security);
                return;
            }
            if (bssid != null && !isZeroMac(bssid)) {
                try { builder.setBssid(MacAddress.fromBytes(bssid)); } catch (RuntimeException ignored) { }
            }
            if (Build.VERSION.SDK_INT >= 34 && frequency > 0) {
                builder.setPreferredChannelsFrequenciesMhz(new int[] {frequency});
            }
            WifiNetworkSpecifier specifier = builder.build();
            NetworkRequest request = new NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                    .setNetworkSpecifier(specifier)
                    .build();
            synchronized (routeLock) {
                if (!radioEndpoint.active) return;
                joinedSsid = ssid;
                joinedSecurity = security;
                joinedBssid = bssid == null ? null : bssid.clone();
                ConnectivityManager.NetworkCallback callback = new ConnectivityManager.NetworkCallback() {
                    @Override
                    public void onAvailable(Network network) {
                        synchronized (routeLock) {
                            if (requestCallback != this) return;
                            requestedNetwork = network;
                            joinResultLocked(seq, true);
                        }
                        networkChanged();
                        Log.i("NativePanel", "Wifi join available route=per-socket");
                    }

                    @Override
                    public void onLost(Network network) {
                        synchronized (routeLock) {
                            if (requestCallback != this || !network.equals(requestedNetwork)) return;
                            requestedNetwork = null;
                        }
                        networkChanged();
                        Log.i("NativePanel", "Wifi join lost");
                    }

                    @Override
                    public void onUnavailable() {
                        synchronized (routeLock) {
                            if (requestCallback != this) return;
                            requestCallback = null;
                            releaseRequestLocked();
                            joinResultLocked(seq, false);
                        }
                        Log.w("NativePanel", "Wifi join unavailable");
                        networkChanged();
                    }
                };
                connectivity.requestNetwork(request, callback, 30000);
                requestCallback = callback;
                Log.i("NativePanel", "Wifi join requested seq=" + seq + " security=" + security);
            }
        } catch (SecurityException e) {
            Log.w("NativePanel", "Wifi join permission denied", e);
        } catch (RuntimeException e) {
            Log.w("NativePanel", "Wifi join failed", e);
        } finally {
            synchronized (routeLock) {
                if (requestCallback == null) {
                    releaseRequestLocked();
                    joinResultLocked(seq, false);
                }
            }
        }
    }

    private void handleDisconnect() {
        latestJoinResult = null;
        synchronized (routeLock) {
            releaseRequestLocked();
        }
        networkChanged();
        Log.i("NativePanel", "Wifi disconnect/unjoin");
    }

    private void handleStartAp(int seq, int mode) {
        if (wifi == null || apActive || apStarting) return;
        apStarting = true;
        try {
            WifiManager.LocalOnlyHotspotCallback callback = new WifiManager.LocalOnlyHotspotCallback() {
                @Override
                public void onStarted(WifiManager.LocalOnlyHotspotReservation reservation) {
                    String ssid = "";
                    String passphrase = "";
                    try {
                        WifiConfiguration config = reservation.getWifiConfiguration();
                        if (config != null) {
                            ssid = stripQuotes(config.SSID);
                            if (config.preSharedKey != null) passphrase = config.preSharedKey;
                        }
                    } catch (RuntimeException ignored) { }
                    if (ssid.isEmpty()) {
                        try {
                            SoftApConfiguration softAp = reservation.getSoftApConfiguration();
                            if (softAp != null) {
                                ssid = stripQuotes(softAp.getSsid());
                                if (softAp.getPassphrase() != null) passphrase = softAp.getPassphrase();
                            }
                        } catch (RuntimeException ignored) { }
                    }
                    synchronized (routeLock) {
                        if (!radioEndpoint.active || hotspotCallback != this) { reservation.close(); return; }
                        hotspot = reservation;
                        apSsid = ssid;
                        apPassphrase = passphrase;
                        apActive = true;
                        apStarting = false;
                    }
                    networkChanged();
                    Log.i("NativePanel", "Wifi AP started ssid=" + ssid + " passphraseLen=" + passphrase.length());
                }

                @Override
                public void onStopped() {
                    synchronized (routeLock) {
                        if (!radioEndpoint.active || hotspotCallback != this) return;
                        hotspotCallback = null;
                        hotspot = null;
                        apActive = false;
                        apStarting = false;
                        apSsid = "";
                        apPassphrase = "";
                    }
                    networkChanged();
                    Log.i("NativePanel", "Wifi AP stopped");
                }

                @Override
                public void onFailed(int reason) {
                    synchronized (routeLock) {
                        if (!radioEndpoint.active || hotspotCallback != this) return;
                        hotspotCallback = null;
                        apActive = false;
                        apStarting = false;
                    }
                    networkChanged();
                    Log.w("NativePanel", "Wifi AP failed reason=" + reason);
                }
            };
            synchronized (routeLock) { hotspotCallback = callback; }
            wifi.startLocalOnlyHotspot(callback, mainHandler);
            Log.i("NativePanel", "Wifi AP start requested seq=" + seq + " mode=" + mode);
        } catch (SecurityException e) {
            apStarting = false;
            Log.w("NativePanel", "Wifi AP permission denied", e);
        } catch (RuntimeException e) {
            apStarting = false;
            Log.w("NativePanel", "Wifi AP start failed", e);
        }
    }

    private void handleStopAp() {
        synchronized (routeLock) {
            apStarting = false;
            hotspotCallback = null;
            WifiManager.LocalOnlyHotspotReservation reservation = hotspot;
            hotspot = null;
            apActive = false;
            apSsid = "";
            apPassphrase = "";
            if (reservation != null) {
                try { reservation.close(); } catch (RuntimeException ignored) { }
            }
        }
        networkChanged();
        Log.i("NativePanel", "Wifi AP stop requested");
    }

    private void stopApLocked() {
        hotspotCallback = null;
        WifiManager.LocalOnlyHotspotReservation reservation = hotspot;
        hotspot = null;
        apActive = false;
        apStarting = false;
        apSsid = "";
        apPassphrase = "";
        if (reservation != null) {
            try { reservation.close(); } catch (RuntimeException ignored) { }
        }
    }

    private static String stripQuotes(String value) {
        if (value == null) return "";
        if (value.length() >= 2 && value.startsWith("\"") && value.endsWith("\"")) {
            return value.substring(1, value.length() - 1);
        }
        return value;
    }

    private void registerP2pReceiver() {
        if (p2p == null || p2pChannel == null || p2pReceiver != null) return;
        IntentFilter filter = new IntentFilter();
        filter.addAction(WifiP2pManager.WIFI_P2P_STATE_CHANGED_ACTION);
        filter.addAction(WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION);
        filter.addAction(WifiP2pManager.WIFI_P2P_PEERS_CHANGED_ACTION);
        filter.addAction(WifiP2pManager.WIFI_P2P_THIS_DEVICE_CHANGED_ACTION);
        p2pReceiver = new BroadcastReceiver() {
            @Override public void onReceive(Context context, Intent intent) {
                if (!p2pEndpoint.active || p2pReceiver != this) return;
                String action = intent == null ? null : intent.getAction();
                if (WifiP2pManager.WIFI_P2P_STATE_CHANGED_ACTION.equals(action)) {
                    int state = intent.getIntExtra(WifiP2pManager.EXTRA_WIFI_STATE, -1);
                    Log.i("NativePanel", "Wifi P2P state=" + state);
                    refreshP2pState();
                } else if (WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION.equals(action)) {
                    NetworkInfo ni = intent.getParcelableExtra(WifiP2pManager.EXTRA_NETWORK_INFO);
                    WifiP2pInfo info = intent.getParcelableExtra(WifiP2pManager.EXTRA_WIFI_P2P_INFO);
                    Log.i("NativePanel", "Wifi P2P connection changed connected=" +
                            (ni != null && ni.isConnected()) + " groupOwner=" +
                            (info != null && info.isGroupOwner));
                    refreshP2pState();
                } else if (WifiP2pManager.WIFI_P2P_PEERS_CHANGED_ACTION.equals(action)) {
                    requestP2pPeers();
                }
            }
        };
        try {
            context.registerReceiver(p2pReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
        } catch (RuntimeException e) {
            p2pReceiver = null;
            Log.w("NativePanel", "Wifi P2P receiver failed", e);
        }
    }

    private void refreshP2pState() {
        final WifiP2pManager.Channel requestedChannel = p2pChannel;
        if (p2p == null || p2pChannel == null) return;
        try {
            p2p.requestGroupInfo(p2pChannel, new WifiP2pManager.GroupInfoListener() {
                @Override public void onGroupInfoAvailable(WifiP2pGroup group) {
                    if (!p2pEndpoint.active || p2pChannel != requestedChannel) return;
                    updateP2pGroup(group);
                }
            });
            p2p.requestConnectionInfo(p2pChannel, new WifiP2pManager.ConnectionInfoListener() {
                @Override public void onConnectionInfoAvailable(WifiP2pInfo info) {
                    if (!p2pEndpoint.active || p2pChannel != requestedChannel) return;
                    if (info != null) {
                        p2pGroupOwner = info.isGroupOwner;
                        if (info.groupOwnerAddress != null) {
                            p2pGateway = info.groupOwnerAddress.getAddress();
                        }
                        if (info.groupFormed) {
                            p2pGroupActive = true;
                            if (info.isGroupOwner) {
                                p2pOwnerMac = ownP2pMac();
                            }
                        }
                    } else {
                        p2pGroupActive = false;
                    }
                    networkChanged();
                    sendP2pReportNow();
                }
            });
            requestP2pPeers();
        } catch (SecurityException e) {
            Log.w("NativePanel", "Wifi P2P query permission denied", e);
        } catch (RuntimeException e) {
            Log.w("NativePanel", "Wifi P2P query failed", e);
        }
    }

    private void requestP2pPeers() {
        final WifiP2pManager.Channel requestedChannel = p2pChannel;
        if (p2p == null || p2pChannel == null) return;
        try {
            p2p.requestPeers(p2pChannel, new WifiP2pManager.PeerListListener() {
                @Override public void onPeersAvailable(WifiP2pDeviceList peers) {
                    if (!p2pEndpoint.active || p2pChannel != requestedChannel) return;
                    int count = peers == null ? 0 : peers.getDeviceList().size();
                    p2pPeerCount = count;
                    sendP2pReportNow();
                    Log.i("NativePanel", "Wifi P2P peers count=" + count);
                }
            });
        } catch (SecurityException e) {
            Log.w("NativePanel", "Wifi P2P peers permission denied", e);
        } catch (RuntimeException e) {
            Log.w("NativePanel", "Wifi P2P peers failed", e);
        }
    }

    private void updateP2pGroup(WifiP2pGroup group) {
        if (group == null) {
            p2pGroupActive = false;
            p2pGroupOwner = false;
            p2pSsid = "";
            p2pPassphrase = "";
            p2pIfname = "";
            p2pOwnerMac = new byte[6];
            p2pClientMac = new byte[6];
            p2pFrequency = 0;
        } else {
            p2pGroupActive = true;
            p2pGroupOwner = group.isGroupOwner();
            p2pSsid = stripQuotes(group.getNetworkName());
            p2pPassphrase = group.getPassphrase() == null ? "" : group.getPassphrase();
            p2pIfname = group.getInterface() == null ? "" : group.getInterface();
            p2pFrequency = group.getFrequency();
            WifiP2pDevice owner = group.getOwner();
            if (owner != null && owner.deviceAddress != null) {
                p2pOwnerMac = parseBssid(owner.deviceAddress);
            }
            if (group.getClientList() != null && !group.getClientList().isEmpty()) {
                WifiP2pDevice client = group.getClientList().iterator().next();
                if (client != null && client.deviceAddress != null) {
                    p2pClientMac = parseBssid(client.deviceAddress);
                }
            }
        }
        networkChanged();
        sendP2pReportNow();
        Log.i("NativePanel", "Wifi P2P group active=" + p2pGroupActive + " owner=" + p2pGroupOwner +
                " ssid=" + p2pSsid + " passLen=" + p2pPassphrase.length() +
                " iface=" + p2pIfname + " freq=" + p2pFrequency);
    }

    private byte[] ownP2pMac() {
        byte[] mac = new byte[6];
        try {
            WifiInfo info = wifi == null ? null : wifi.getConnectionInfo();
            if (info != null && info.getMacAddress() != null) return parseBssid(info.getMacAddress());
        } catch (RuntimeException ignored) { }
        return mac;
    }

    private void handleP2pDiscover(int seq) {
        final WifiP2pManager.Channel requestedChannel = p2pChannel;
        if (p2p == null || p2pChannel == null) {
            Log.w("NativePanel", "Wifi P2P unavailable");
            return;
        }
        try {
            p2pDiscovering = true;
            sendP2pReportNow();
            networkChanged();
            p2p.discoverPeers(p2pChannel, new WifiP2pManager.ActionListener() {
                @Override public void onSuccess() {
                    if (!p2pEndpoint.active || p2pChannel != requestedChannel) return;
                    Log.i("NativePanel", "Wifi P2P discover started seq=" + seq);
                    requestP2pPeers();
                }
                @Override public void onFailure(int reason) {
                    if (!p2pEndpoint.active || p2pChannel != requestedChannel) return;
                    p2pDiscovering = false;
                    Log.w("NativePanel", "Wifi P2P discover failed reason=" + reason);
                    sendP2pReportNow();
                }
            });
        } catch (SecurityException e) {
            p2pDiscovering = false;
            Log.w("NativePanel", "Wifi P2P discover permission denied", e);
        } catch (RuntimeException e) {
            p2pDiscovering = false;
            Log.w("NativePanel", "Wifi P2P discover failed", e);
        }
    }

    private void handleP2pStopDiscover() {
        if (p2p == null || p2pChannel == null) return;
        try {
            p2p.stopPeerDiscovery(p2pChannel, null);
        } catch (RuntimeException ignored) { }
        p2pDiscovering = false;
        networkChanged();
        sendP2pReportNow();
        Log.i("NativePanel", "Wifi P2P discover stopped");
    }

    private void handleP2pStartGroup(int seq, int frequency, String ssid, String passphrase) {
        final WifiP2pManager.Channel requestedChannel = p2pChannel;
        if (p2p == null || p2pChannel == null) return;
        try {
            if (Build.VERSION.SDK_INT >= 30 && !ssid.isEmpty()) {
                // Android requires P2P group names to start with DIRECT-xy. Accept the
                // CarPlay/guest requested name but map it to a valid Android P2P name.
                String networkName = ssid;
                if (!networkName.startsWith("DIRECT-") || networkName.length() < 10) {
                    networkName = "DIRECT-xy" + networkName;
                    if (networkName.length() > 32) networkName = networkName.substring(0, 32);
                }
                final String actualSsid = networkName;
                WifiP2pConfig config = new WifiP2pConfig.Builder()
                        .setNetworkName(actualSsid)
                        .setPassphrase(passphrase)
                        .build();
                p2p.createGroup(p2pChannel, config, new WifiP2pManager.ActionListener() {
                    @Override public void onSuccess() {
                    if (!p2pEndpoint.active || p2pChannel != requestedChannel) return;
                        Log.i("NativePanel", "Wifi P2P group start requested seq=" + seq + " ssid=" + actualSsid);
                        refreshP2pState();
                    }
                    @Override public void onFailure(int reason) {
                    if (!p2pEndpoint.active || p2pChannel != requestedChannel) return;
                        Log.w("NativePanel", "Wifi P2P group start failed reason=" + reason);
                        sendP2pReportNow();
                    }
                });
            } else {
                p2p.createGroup(p2pChannel, new WifiP2pManager.ActionListener() {
                    @Override public void onSuccess() {
                    if (!p2pEndpoint.active || p2pChannel != requestedChannel) return;
                        Log.i("NativePanel", "Wifi P2P group start requested seq=" + seq);
                        refreshP2pState();
                    }
                    @Override public void onFailure(int reason) {
                    if (!p2pEndpoint.active || p2pChannel != requestedChannel) return;
                        Log.w("NativePanel", "Wifi P2P group start failed reason=" + reason);
                        sendP2pReportNow();
                    }
                });
            }
        } catch (SecurityException e) {
            Log.w("NativePanel", "Wifi P2P group start permission denied", e);
        } catch (RuntimeException e) {
            Log.w("NativePanel", "Wifi P2P group start failed", e);
        }
    }

    private void handleP2pStopGroup() {
        final WifiP2pManager.Channel requestedChannel = p2pChannel;
        if (p2p == null || p2pChannel == null) return;
        try {
            p2p.removeGroup(p2pChannel, new WifiP2pManager.ActionListener() {
                @Override public void onSuccess() {
                    if (!p2pEndpoint.active || p2pChannel != requestedChannel) return;
                    Log.i("NativePanel", "Wifi P2P group removed");
                    refreshP2pState();
                }
                @Override public void onFailure(int reason) {
                    if (!p2pEndpoint.active || p2pChannel != requestedChannel) return;
                    Log.w("NativePanel", "Wifi P2P group remove failed reason=" + reason);
                }
            });
        } catch (RuntimeException e) {
            Log.w("NativePanel", "Wifi P2P group remove failed", e);
        }
        p2pGroupActive = false;
        p2pGroupOwner = false;
        p2pDiscovering = false;
        p2pSsid = "";
        p2pPassphrase = "";
        p2pIfname = "";
        networkChanged();
        sendP2pReportNow();
    }

    private void handleP2pConnect(int seq, byte[] bssid, int groupOwnerIntent, String fallbackName) {
        final WifiP2pManager.Channel requestedChannel = p2pChannel;
        if (p2p == null || p2pChannel == null) return;
        if (bssid == null || isZeroMac(bssid)) {
            Log.w("NativePanel", "Wifi P2P connect missing peer address");
            return;
        }
        try {
            WifiP2pConfig config = new WifiP2pConfig();
            config.deviceAddress = macString(bssid);
            config.groupOwnerIntent = Math.max(0, Math.min(15, groupOwnerIntent));
            p2p.connect(p2pChannel, config, new WifiP2pManager.ActionListener() {
                @Override public void onSuccess() {
                    if (!p2pEndpoint.active || p2pChannel != requestedChannel) return;
                    Log.i("NativePanel", "Wifi P2P connect requested seq=" + seq + " peer=" + config.deviceAddress);
                    refreshP2pState();
                }
                @Override public void onFailure(int reason) {
                    if (!p2pEndpoint.active || p2pChannel != requestedChannel) return;
                    Log.w("NativePanel", "Wifi P2P connect failed reason=" + reason);
                    sendP2pReportNow();
                }
            });
        } catch (SecurityException e) {
            Log.w("NativePanel", "Wifi P2P connect permission denied", e);
        } catch (RuntimeException e) {
            Log.w("NativePanel", "Wifi P2P connect failed", e);
        }
    }

    private void sendP2pReportNow() { link.execute(p2pEndpoint, this::sendP2pReport); }

    private void sendP2pReport() {
        if (!p2pEndpoint.active) return;
        int flags = 0;
        if (p2pGroupActive) flags |= P2P_FLAG_GROUP;
        if (p2pGroupOwner) flags |= P2P_FLAG_GROUP_OWNER;
        if (p2pDiscovering) flags |= P2P_FLAG_DISCOVERING;
        WifiCodec.P2pReport report = new WifiCodec.P2pReport();
        report.flags = flags;
        report.ssid = p2pSsid;
        report.passphrase = p2pPassphrase;
        report.ownerMac = p2pOwnerMac;
        report.clientMac = p2pClientMac;
        report.frequency = p2pFrequency;
        report.peerCount = p2pPeerCount;
        report.interfaceName = p2pIfname;
        synchronized (routeLock) {
            try { link.send(WifiCodec.p2p(report)); }
            catch (IOException e) { Log.w("NativePanel", "Wifi P2P report send failed", e); }
        }
        Log.i("NativePanel", "Wifi P2P report flags=" + flags + " ssid=" + p2pSsid +
                " iface=" + p2pIfname + " peers=" + p2pPeerCount);
    }

    private static String macString(byte[] b) {
        return String.format(java.util.Locale.US, "%02x:%02x:%02x:%02x:%02x:%02x",
                b[0] & 0xff, b[1] & 0xff, b[2] & 0xff, b[3] & 0xff, b[4] & 0xff, b[5] & 0xff);
    }

    // Android may filter incoming Wi-Fi multicast while the screen is idle.
    // Hold one lock across the active guest subscriptions.
    private void updateMulticastLock() {
        if (multicast == null) return;
        if (discoveryListeners.isEmpty()) {
            if (multicast.isHeld()) multicast.release();
        } else if (!multicast.isHeld()) {
            multicast.acquire();
        }
    }

    private void browse(String type, boolean enable) {
        if (!discoveryEndpoint.active || nsd == null) return;
        synchronized (discoveryListeners) {
            if (!enable) {
                NsdManager.DiscoveryListener old = discoveryListeners.remove(type);
                updateMulticastLock();
                if (old != null) {
                    try { nsd.stopServiceDiscovery(old); } catch (RuntimeException ignored) { }
                }
                synchronized (mdnsServices) {
                    mdnsServices.entrySet().removeIf(e -> e.getKey().endsWith("|" + type));
                }
                discoveryChanged();
                return;
            }
            if (discoveryListeners.containsKey(type)) return;
            NsdManager.DiscoveryListener listener = new NsdManager.DiscoveryListener() {
                @Override public void onDiscoveryStarted(String serviceType) {
                    Log.i("NativePanel", "Wifi mDNS discovery started type=" + serviceType);
                }
                @Override public void onServiceFound(NsdServiceInfo serviceInfo) {
                    Log.i("NativePanel", "Wifi mDNS found name=" + serviceInfo.getServiceName() +
                            " type=" + serviceInfo.getServiceType());
                    NsdManager.DiscoveryListener owner = this;
                    try {
                        nsd.resolveService(serviceInfo, new NsdManager.ResolveListener() {
                            @Override public void onResolveFailed(NsdServiceInfo info, int errorCode) {
                                Log.w("NativePanel", "Wifi mDNS resolve failed type=" + type + " error=" + errorCode);
                            }
                            @Override public void onServiceResolved(NsdServiceInfo resolved) {
                                Log.i("NativePanel", "Wifi mDNS resolved name=" + resolved.getServiceName() +
                                        " host=" + resolved.getHost() + " port=" + resolved.getPort());
                                synchronized (discoveryListeners) {
                                    if (discoveryListeners.get(type) != owner) return;
                                    synchronized (mdnsServices) {
                                        mdnsServices.put(resolved.getServiceName() + "|" + type, resolved);
                                    }
                                }
                                discoveryChanged();
                            }
                        });
                    } catch (RuntimeException e) {
                        Log.w("NativePanel", "Wifi mDNS resolve request failed", e);
                    }
                }
                @Override public void onServiceLost(NsdServiceInfo serviceInfo) {
                    synchronized (discoveryListeners) {
                        if (discoveryListeners.get(type) != this) return;
                        synchronized (mdnsServices) {
                            mdnsServices.remove(serviceInfo.getServiceName() + "|" + type);
                        }
                    }
                    discoveryChanged();
                }
                @Override public void onDiscoveryStopped(String serviceType) {
                    Log.i("NativePanel", "Wifi mDNS discovery stopped type=" + serviceType);
                }
                @Override public void onStartDiscoveryFailed(String serviceType, int errorCode) {
                    synchronized (discoveryListeners) {
                        discoveryListeners.remove(type, this);
                        updateMulticastLock();
                    }
                    Log.w("NativePanel", "Wifi mDNS start failed type=" + serviceType + " error=" + errorCode);
                }
                @Override public void onStopDiscoveryFailed(String serviceType, int errorCode) {
                    Log.w("NativePanel", "Wifi mDNS stop failed type=" + serviceType + " error=" + errorCode);
                }
            };
            discoveryListeners.put(type, listener);
            try {
                updateMulticastLock();
                nsd.discoverServices(type, NsdManager.PROTOCOL_DNS_SD, listener);
            } catch (RuntimeException e) {
                discoveryListeners.remove(type);
                updateMulticastLock();
                Log.w("NativePanel", "Wifi mDNS discovery start failed type=" + type, e);
            }
        }
    }

    private void stopDiscovery() {
        if (nsd == null) return;
        synchronized (discoveryListeners) {
            for (NsdManager.DiscoveryListener listener : discoveryListeners.values()) {
                try { nsd.stopServiceDiscovery(listener); } catch (RuntimeException ignored) { }
            }
            discoveryListeners.clear();
            updateMulticastLock();
        }
        synchronized (mdnsServices) { mdnsServices.clear(); }
    }

    private void discoveryChanged() { link.execute(discoveryEndpoint, this::sendDiscovery); }

    private void sendDiscovery() {
        if (!discoveryEndpoint.active) return;
        List<NsdServiceInfo> entries = new ArrayList<>();
        synchronized (mdnsServices) {
            entries.addAll(mdnsServices.values());
        }
        int count = Math.min(entries.size(), WifiCodec.MAX_DISCOVERY_RESULTS);
        List<WifiCodec.DiscoveryEntry> reports = new ArrayList<>();
        for (int i = 0; i < entries.size() && reports.size() < count; i++) {
            NsdServiceInfo info = entries.get(i);
            InetAddress addr = pickIpv4(info);
            if (addr == null) continue;
            String host = addr.getHostName();
            if (host == null || host.isEmpty() || host.equals(addr.getHostAddress()))
                host = info.getServiceName() + ".local";
            WifiCodec.DiscoveryEntry entry = new WifiCodec.DiscoveryEntry();
            entry.host = host;
            entry.name = info.getServiceName();
            entry.type = info.getServiceType();
            entry.ipv4 = ipToInt(addr.getAddress());
            entry.port = info.getPort();
            reports.add(entry);
        }
        int sequence = ++discoverySeq;
        synchronized (routeLock) {
            try { link.send(WifiCodec.discovery(sequence, reports)); }
            catch (IOException e) { Log.w("NativePanel", "Wifi mDNS report send failed", e); }
        }
        Log.i("NativePanel", "Wifi mDNS report count=" + reports.size() + " seq=" + sequence);
    }

    private static InetAddress pickIpv4(NsdServiceInfo info) {
        try {
            List<InetAddress> addrs = info.getHostAddresses();
            if (addrs != null) {
                for (InetAddress a : addrs) {
                    if (a instanceof java.net.Inet4Address) return a;
                }
            }
        } catch (RuntimeException ignored) { }
        try {
            InetAddress a = info.getHost();
            if (a instanceof java.net.Inet4Address) return a;
        } catch (RuntimeException ignored) { }
        return null;
    }

    private void releaseRequestLocked() {
        requestedNetwork = null;
        joinedSsid = null;
        joinedSecurity = 0;
        joinedBssid = null;
        if (requestCallback != null && connectivity != null) {
            try { connectivity.unregisterNetworkCallback(requestCallback); } catch (RuntimeException ignored) { }
            requestCallback = null;
        }
    }

    private byte[] report() {
        boolean powered = false;
        boolean associated = false;
        int rssi = 0, frequency = 0, linkSpeed = 0, security = 3;
        byte[] ssid = new byte[32];
        byte[] bssid = new byte[6];
        int interfaceIndex = 0;
        boolean defaultPath = false;
        Network active = connectivity.getActiveNetwork();
        int ipv4 = 0, mask = 0, gw = 0;
        WifiInfo primary = null;
        try {
            powered = wifi != null && wifi.isWifiEnabled();
            if (powered) primary = wifi.getConnectionInfo();
        } catch (SecurityException e) {
            Log.w("NativePanel", "Wifi state permission denied", e);
        }
        Network bound = requestedNetwork;
        Network net = bound != null ? bound : networks.station(primary, active);
        LinkProperties lp = net == null ? null : networks.properties(net);
        WifiInfo actual = net == null ? null : networks.radio(net);
        if (bound == null && primary != null && primary.getNetworkId() >= 0
                && (actual == null || actual.getNetworkId() < 0)) actual = primary;
        if (net != null || (actual != null && actual.getNetworkId() >= 0)) {
            associated = powered = true;
            String name = actual == null ? "" : stripQuotes(actual.getSSID());
            if (name.isEmpty() || WifiManager.UNKNOWN_SSID.equals(name))
                name = bound != null && joinedSsid != null ? joinedSsid : "";
            ssid = java.util.Arrays.copyOf(name.getBytes(StandardCharsets.UTF_8), 32);
            security = bound != null ? joinedSecurity : 0;
            if (actual != null) {
                frequency = actual.getFrequency();
                rssi = actual.getRssi();
                linkSpeed = actual.getLinkSpeed();
                String mac = actual.getBSSID();
                if (!"02:00:00:00:00:00".equals(mac)) bssid = parseBssid(mac);
                switch (actual.getCurrentSecurityType()) {
                    case WifiInfo.SECURITY_TYPE_OPEN: security = SEC_OPEN; break;
                    case WifiInfo.SECURITY_TYPE_WEP: security = SEC_WEP; break;
                    case WifiInfo.SECURITY_TYPE_PSK: security = SEC_WPA2; break;
                    case WifiInfo.SECURITY_TYPE_SAE:
                    case WifiInfo.SECURITY_TYPE_OWE: security = SEC_WPA3; break;
                    case WifiInfo.SECURITY_TYPE_EAP:
                    case WifiInfo.SECURITY_TYPE_EAP_WPA3_ENTERPRISE_192_BIT:
                    case WifiInfo.SECURITY_TYPE_EAP_WPA3_ENTERPRISE: security = SEC_EAP; break;
                }
            }
            if (bound != null && isZeroMac(bssid) && joinedBssid != null) bssid = joinedBssid.clone();
        }
        boolean group = !associated && p2pGroupActive;
        if (!associated && apActive && !apSsid.isEmpty()) {
            byte[] hotspotSsid = apSsid.getBytes(StandardCharsets.UTF_8);
            ssid = new byte[32];
            System.arraycopy(hotspotSsid, 0, ssid, 0, Math.min(hotspotSsid.length, 32));
            associated = true;
            powered = true;
            security = SEC_WPA2;
            bssid = new byte[6];
            rssi = 0;
            frequency = 0;
        }
        if (group) {
            byte[] p2pSsidBytes = p2pSsid.getBytes(StandardCharsets.UTF_8);
            ssid = new byte[32];
            System.arraycopy(p2pSsidBytes, 0, ssid, 0, Math.min(p2pSsidBytes.length, 32));
            associated = true;
            powered = true;
            security = SEC_WPA2;
            frequency = p2pFrequency;
            bssid = p2pOwnerMac.clone();
            try {
                NetworkInterface ni = p2pIfname.isEmpty() ? null : NetworkInterface.getByName(p2pIfname);
                if (ni != null) {
                    interfaceIndex = ni.getIndex();
                    for (InterfaceAddress ia : ni.getInterfaceAddresses()) {
                        InetAddress addr = ia == null ? null : ia.getAddress();
                        if (addr instanceof Inet4Address) {
                            ipv4 = ipToInt(addr.getAddress());
                            mask = prefixToMask(ia.getNetworkPrefixLength());
                            if (p2pGateway != null && p2pGateway.length == 4) gw = ipToInt(p2pGateway);
                            break;
                        }
                    }
                }
            } catch (Exception ignored) { }
        }
        if (lp != null) {
            defaultPath = net.equals(active);
            interfaceIndex = WifiNetworks.index(lp);
            for (android.net.LinkAddress la : lp.getLinkAddresses()) {
                if (!(la.getAddress() instanceof Inet4Address)) continue;
                ipv4 = ipToInt(la.getAddress().getAddress());
                mask = prefixToMask(la.getPrefixLength());
                break;
            }
            for (android.net.RouteInfo route : lp.getRoutes()) {
                if (route.isDefaultRoute() && route.getGateway() instanceof Inet4Address) {
                    gw = ipToInt(route.getGateway().getAddress());
                    break;
                }
            }
        }
        WifiCodec.NetworkReport report = new WifiCodec.NetworkReport();
        report.powered = powered;
        report.associated = associated;
        report.rssi = rssi;
        report.frequency = frequency;
        report.linkSpeed = linkSpeed;
        report.ipv4 = ipv4;
        report.mask = mask;
        report.gateway = gw;
        report.ssid = ssid;
        report.bssid = bssid;
        report.security = security;
        report.interfaceFlags = (apActive ? 1 : 0) | 2 | (defaultPath ? 4 : 0) | (interfaceIndex << 8);
        if (p2pGroupActive) report.p2pFlags |= P2P_FLAG_GROUP;
        if (p2pGroupOwner) report.p2pFlags |= P2P_FLAG_GROUP_OWNER;
        if (p2pDiscovering) report.p2pFlags |= P2P_FLAG_DISCOVERING;
        ByteBuffer defaultRoute = ByteBuffer.allocate(16).order(ByteOrder.LITTLE_ENDIAN);
        networks.putDefaultRoute(defaultRoute, active);
        return WifiCodec.network(report, defaultRoute.array());
    }

    private static byte[] parseBssid(String text) {
        byte[] out = new byte[6];
        if (text == null) return out;
        String[] parts = text.split(":");
        if (parts.length != 6) return out;
        for (int i = 0; i < 6; i++) {
            try { out[i] = (byte) Integer.parseInt(parts[i], 16); }
            catch (NumberFormatException ignored) { return new byte[6]; }
        }
        return out;
    }

    private static boolean isZeroMac(byte[] b) {
        for (byte x : b) if (x != 0) return false;
        return true;
    }

    private static int classifyScanSecurity(ScanResult r) {
        String caps = r.capabilities == null ? "" : r.capabilities;
        if (caps.contains("SAE") || caps.contains("WPA3")) return SEC_WPA3;
        if (caps.contains("WEP")) return SEC_WEP;
        if (caps.contains("EAP") || caps.contains("802.1X") || caps.contains("WPA2-EAP")) return SEC_EAP;
        if (caps.contains("WPA")) return SEC_WPA2;
        return SEC_OPEN;
    }

    static int ipToInt(byte[] bytes) {
        return (bytes[0] & 0xff) | ((bytes[1] & 0xff) << 8)
                | ((bytes[2] & 0xff) << 16) | ((bytes[3] & 0xff) << 24);
    }

    static int prefixToMask(int prefix) {
        if (prefix <= 0) return 0;
        if (prefix >= 32) return 0xffffffff;
        return Integer.reverseBytes(-1 << (32 - prefix));
    }
}
