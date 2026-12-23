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
import java.io.InputStream;
import java.io.OutputStream;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** Reports radio state and IP configuration together and executes Apple80211 requests. */
final class AndroidWifiBridge {
    private static final int REPORT_MAGIC = 0x4e574449; // 'IDWN'
    private static final int SCAN_MAGIC = 0x54574449;   // 'IDWT': timed scans
    private static final int COMMAND_MAGIC = 0x43574449; // 'IDWC'
    private static final int REPORT_SIZE = 104;
    private static final int SCAN_ENTRY_SIZE = 580;
    private static final int MAX_SCAN_RESULTS = 64;
    private static final int COMMAND_SIZE = 124;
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
    private static final int P2P_MAGIC = 0x50574449; // 'IDWP'
    private static final int P2P_INFO_SIZE = 140;
    private static final int P2P_FLAG_GROUP = 1;
    private static final int P2P_FLAG_GROUP_OWNER = 2;
    private static final int P2P_FLAG_DISCOVERING = 4;
    private static final int DISCOVERY_MAGIC = 0x44574449; // 'IDWD'
    private static final int DISCOVERY_ENTRY_SIZE = 248;
    private static final int MAX_DISCOVERY_RESULTS = 16;
    private static final int OP_BROWSE = 12;
    private static final int SEC_OPEN = 1;
    private static final int SEC_WEP = 2;
    private static final int SEC_WPA2 = 3;
    private static final int SEC_WPA3 = 4;
    private static final int SEC_EAP = 5;

    private volatile Socket connection;
    private final Context context;
    private final WifiManager wifi;
    private final WifiManager.MulticastLock multicast;
    private final WifiNetworks networks;
    private final ConnectivityManager connectivity;
    private final NsdManager nsd;
    private final WifiP2pManager p2p;
    private final WifiP2pManager.Channel p2pChannel;
    private final Handler mainHandler;
    private BroadcastReceiver p2pReceiver;
    private final int port;
    private final Object routeLock = new Object();
    private Network requestedNetwork;
    private ConnectivityManager.NetworkCallback requestCallback;
    private volatile boolean closed;
    private volatile boolean reportDirty = true;
    private int scanSeq;
    private long scanDeadline;
    private volatile boolean scanReady;
    private final WifiManager.ScanResultsCallback scanCallback = new WifiManager.ScanResultsCallback() {
        @Override public void onScanResultsAvailable() { scanReady = true; }
    };
    private volatile String joinedSsid;
    private volatile int joinedSecurity = SEC_WPA2;
    private volatile byte[] joinedBssid;
    private volatile boolean apActive;
    private volatile boolean apStarting;
    private volatile String apSsid = "";
    private volatile String apPassphrase = "";
    private WifiManager.LocalOnlyHotspotReservation hotspot;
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
    private volatile boolean p2pDirty = true;

    AndroidWifiBridge(Context context, int panelPort) {
        this.context = context.getApplicationContext();
        this.wifi = (WifiManager) this.context.getSystemService(Context.WIFI_SERVICE);
        multicast = wifi == null ? null : wifi.createMulticastLock("AndroidRuntime:DNS-SD");
        this.connectivity = (ConnectivityManager) this.context.getSystemService(Context.CONNECTIVITY_SERVICE);
        networks = new WifiNetworks(connectivity, () -> reportDirty = true);
        this.nsd = (NsdManager) this.context.getSystemService(Context.NSD_SERVICE);
        this.mainHandler = new Handler(Looper.getMainLooper());
        this.p2p = (WifiP2pManager) this.context.getSystemService(Context.WIFI_P2P_SERVICE);
        WifiP2pManager.Channel channel = null;
        if (this.p2p != null) {
            try {
                channel = this.p2p.initialize(this.context, this.mainHandler.getLooper(), null);
            } catch (RuntimeException e) {
                Log.w("NativePanel", "Wifi P2P init failed", e);
            }
        }
        this.p2pChannel = channel;
        registerP2pReceiver();
        this.port = panelPort + 2;
    }

    synchronized void close() {
        if (closed) return;
        closed = true;
        networks.close();
        synchronized (routeLock) {
            releaseRequestLocked();
        }
        stopDiscovery();
        stopApLocked();
        if (p2pReceiver != null) {
            try { context.unregisterReceiver(p2pReceiver); } catch (RuntimeException ignored) { }
            p2pReceiver = null;
        }
        if (p2p != null && p2pChannel != null) {
            try { p2p.stopPeerDiscovery(p2pChannel, null); } catch (RuntimeException ignored) { }
            try { p2p.removeGroup(p2pChannel, null); } catch (RuntimeException ignored) { }
        }
        Socket socket = connection;
        if (socket != null) {
            try { socket.close(); } catch (IOException ignored) { }
            connection = null;
        }
    }

    void run() {
        if (wifi != null) wifi.registerScanResultsCallback(context.getMainExecutor(), scanCallback);
        while (!closed && !Thread.currentThread().isInterrupted()) {
            Socket socket = null;
            try {
                socket = new Socket();
                socket.connect(new InetSocketAddress("127.0.0.1", port), 1000);
                socket.setTcpNoDelay(true);
                connection = socket;
                Log.i("NativePanel", "Wifi link connected on port " + port);
                OutputStream out = socket.getOutputStream();
                synchronized (routeLock) { currentOut = out; }
                boolean discoverySentOnConnection = false;
                boolean p2pSentOnConnection = false;
                InputStream in = socket.getInputStream();
                byte[] cmd = new byte[COMMAND_SIZE];
                int have = 0;
                long nextReport = 0;
                while (!closed && !Thread.currentThread().isInterrupted()) {
                    while (in.available() > 0 && have < COMMAND_SIZE) {
                        int n = in.read(cmd, have, COMMAND_SIZE - have);
                        if (n < 0) throw new IOException("wifi bridge closed");
                        have += n;
                    }
                    if (have == COMMAND_SIZE) {
                        handleCommand(cmd);
                        have = 0;
                    }
                    if (scanSeq != 0 && (scanReady || SystemClock.elapsedRealtime() >= scanDeadline)) {
                        Log.i("NativePanel", "Wifi scan seq=" + scanSeq + " updated=" + scanReady);
                        handleScan(scanSeq);
                        scanSeq = 0;
                    }
                    long now = System.currentTimeMillis();
                    if (now >= nextReport || reportDirty) {
                        reportDirty = false;
                        synchronized (routeLock) {
                            out.write(report());
                            out.flush();
                        }
                        nextReport = now + 2000;
                    }
                    if (!discoverySentOnConnection) {
                        boolean haveServices;
                        synchronized (mdnsServices) { haveServices = !mdnsServices.isEmpty(); }
                        if (haveServices) {
                            sendDiscovery();
                            discoverySentOnConnection = true;
                        }
                    }
                    if (!p2pSentOnConnection || p2pDirty) {
                        sendP2pReport();
                        p2pDirty = false;
                        p2pSentOnConnection = true;
                    }
                    Thread.sleep(50);
                }
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
            } catch (IOException e) {
                if (socket != null) {
                    try { socket.close(); } catch (IOException ignored) { }
                }
                stopDiscovery();
                scanSeq = 0;
                synchronized (routeLock) {
                    currentOut = null;
                    releaseRequestLocked();
                }
                if (connection == socket) connection = null;
                try { Thread.sleep(500); } catch (InterruptedException interrupted) {
                    Thread.currentThread().interrupt();
                }
            }
        }
        if (wifi != null) wifi.unregisterScanResultsCallback(scanCallback);
        close();
    }

    private void handleCommand(byte[] raw) throws IOException {
        ByteBuffer buf = ByteBuffer.wrap(raw).order(ByteOrder.LITTLE_ENDIAN);
        int magic = buf.getInt();
        int seq = buf.getInt();
        int op = buf.getInt();
        int arg = buf.getInt();
        if (magic != COMMAND_MAGIC) {
            Log.w("NativePanel", "Wifi command bad magic=0x" + Integer.toHexString(magic));
            return;
        }
        if (op == OP_BROWSE) {
            int length = Byte.toUnsignedInt(raw[16]);
            if (length > 0 && length <= 32)
                browse(new String(raw, 28, length, StandardCharsets.US_ASCII), arg != 0);
        } else if (op == OP_SCAN) {
            scanReady = false;
            scanSeq = seq;
            boolean started = false;
            try { started = wifi != null && wifi.startScan(); }
            catch (RuntimeException e) { Log.w("NativePanel", "Wifi scan unavailable", e); }
            scanDeadline = SystemClock.elapsedRealtime() + (started ? 10000 : 0);
            Log.i("NativePanel", "Wifi scan seq=" + seq + " started=" + started);
        } else if (op == OP_START_AP) {
            handleStartAp(seq, arg);
        } else if (op == OP_STOP_AP) {
            handleStopAp();
        } else if (op == OP_JOIN) {
            int ssidLen = buf.get() & 0xff;
            int security = buf.get() & 0xff;
            byte[] bssid = new byte[6];
            buf.get(bssid);
            int passLen = buf.get() & 0xff;
            buf.get(); buf.get(); buf.get();
            byte[] ssidBytes = new byte[32];
            buf.get(ssidBytes);
            byte[] passBytes = new byte[64];
            buf.get(passBytes);
            String ssid = new String(ssidBytes, 0, Math.min(ssidLen, 32), StandardCharsets.UTF_8);
            String pass = new String(passBytes, 0, Math.min(passLen, 64), StandardCharsets.UTF_8);
            handleJoin(seq, ssid, security, bssid, pass);
        } else if (op == OP_DISCONNECT) {
            handleDisconnect();
        } else if (op == OP_P2P_DISCOVER) {
            handleP2pDiscover(seq);
        } else if (op == OP_P2P_STOP_DISCOVER) {
            handleP2pStopDiscover();
        } else if (op == OP_P2P_CONNECT || op == OP_P2P_START_GROUP) {
            int ssidLen = buf.get() & 0xff;
            buf.get(); // security
            byte[] bssid = new byte[6];
            buf.get(bssid);
            int passLen = buf.get() & 0xff;
            buf.get(); buf.get(); buf.get();
            byte[] ssidBytes = new byte[32];
            buf.get(ssidBytes);
            byte[] passBytes = new byte[64];
            buf.get(passBytes);
            String ssid = new String(ssidBytes, 0, Math.min(ssidLen, 32), StandardCharsets.UTF_8);
            String pass = new String(passBytes, 0, Math.min(passLen, 64), StandardCharsets.UTF_8);
            if (op == OP_P2P_CONNECT) handleP2pConnect(seq, bssid, arg, ssid);
            else handleP2pStartGroup(seq, arg, ssid, pass);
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
        ByteBuffer payload = ByteBuffer.allocate(12).order(ByteOrder.LITTLE_ENDIAN);
        payload.putInt(SCAN_MAGIC).putInt(seq).putInt(0);
        synchronized (routeLock) {
            if (currentOut == null) throw new IOException("wifi scan link unavailable");
            currentOut.write(payload.array());
            currentOut.flush();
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
        int count = Math.min(results.size(), MAX_SCAN_RESULTS);
        ByteBuffer payload = ByteBuffer.allocate(12 + count * SCAN_ENTRY_SIZE)
                .order(ByteOrder.LITTLE_ENDIAN);
        payload.putInt(SCAN_MAGIC);
        payload.putInt(seq);
        payload.putInt(count);
        WifiInfo current = wifi.getConnectionInfo();
        long sampledBootNs = SystemClock.elapsedRealtimeNanos();
        for (int i = 0; i < count; i++) {
            ScanResult r = results.get(i);
            String ssid = r.SSID == null ? "" : r.SSID;
            if (ssid.startsWith("\"") && ssid.endsWith("\"") && ssid.length() >= 2) {
                ssid = ssid.substring(1, ssid.length() - 1);
            }
            byte[] ssidBytes = ssid.getBytes(StandardCharsets.UTF_8);
            int ssidLen = Math.min(ssidBytes.length, 32);
            byte[] bssid = parseBssid(r.BSSID);
            int security = classifyScanSecurity(r);
            payload.putInt(r.level);
            payload.putInt(r.frequency);
            payload.putShort((short) 0); // capability synthesized by kernel
            payload.put((byte) security);
            payload.put((byte) ssidLen);
            byte[] ssidField = new byte[32];
            System.arraycopy(ssidBytes, 0, ssidField, 0, ssidLen);
            payload.put(ssidField);
            payload.put(bssid);
            WifiScanIes ies = WifiScanIes.encode(r.getInformationElements());
            payload.putShort((short) ies.length);
            payload.put(ies.bytes);
            payload.putLong(r.timestamp); // Android boot microseconds
            payload.putLong(sampledBootNs);
            if (current != null && r.BSSID != null && r.BSSID.equals(current.getBSSID())) {
                Log.i("NativePanel", "Wifi current scan ie_count=" + ies.count
                        + " ie_bytes=" + ies.length + " rsn=" + ies.rsn);
            }
        }
        synchronized (routeLock) {
            OutputStream out = currentOut;
            if (out != null) {
                out.write(payload.array());
                out.flush();
            } else {
                throw new IOException("wifi scan link unavailable");
            }
        }
        Log.i("NativePanel", "Wifi scan results count=" + count + " seq=" + seq);
    }

    private volatile OutputStream currentOut;

    // IDWJ carries the command sequence and Android request outcome. Link data follows via IDWN.
    private void joinResultLocked(int seq, boolean available) {
        if (currentOut == null) return;
        try {
            currentOut.write(ByteBuffer.allocate(12).order(ByteOrder.LITTLE_ENDIAN)
                    .putInt(0x4a574449).putInt(seq).putInt(available ? 1 : 2).array());
            currentOut.flush();
        } catch (IOException e) {
            try { currentOut.close(); } catch (IOException ignored) { }
        }
    }

    private void handleJoin(int seq, String ssid, int security, byte[] bssid, String passphrase) {
        synchronized (routeLock) { releaseRequestLocked(); }
        reportDirty = true;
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
            WifiNetworkSpecifier specifier = builder.build();
            NetworkRequest request = new NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                    .setNetworkSpecifier(specifier)
                    .build();
            synchronized (routeLock) {
                if (closed) return;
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
                        reportDirty = true;
                        Log.i("NativePanel", "Wifi join available route=per-socket");
                    }

                    @Override
                    public void onLost(Network network) {
                        synchronized (routeLock) {
                            if (requestCallback != this || !network.equals(requestedNetwork)) return;
                            requestedNetwork = null;
                        }
                        reportDirty = true;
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
                        reportDirty = true;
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
        synchronized (routeLock) {
            releaseRequestLocked();
        }
        reportDirty = true;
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
                        hotspot = reservation;
                        apSsid = ssid;
                        apPassphrase = passphrase;
                        apActive = true;
                        apStarting = false;
                    }
                    reportDirty = true;
                    Log.i("NativePanel", "Wifi AP started ssid=" + ssid + " passphraseLen=" + passphrase.length());
                }

                @Override
                public void onStopped() {
                    synchronized (routeLock) {
                        hotspot = null;
                        apActive = false;
                        apStarting = false;
                        apSsid = "";
                        apPassphrase = "";
                    }
                    reportDirty = true;
                    Log.i("NativePanel", "Wifi AP stopped");
                }

                @Override
                public void onFailed(int reason) {
                    synchronized (routeLock) {
                        apActive = false;
                        apStarting = false;
                    }
                    reportDirty = true;
                    Log.w("NativePanel", "Wifi AP failed reason=" + reason);
                }
            };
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
            WifiManager.LocalOnlyHotspotReservation reservation = hotspot;
            hotspot = null;
            apActive = false;
            apSsid = "";
            apPassphrase = "";
            if (reservation != null) {
                try { reservation.close(); } catch (RuntimeException ignored) { }
            }
        }
        reportDirty = true;
        Log.i("NativePanel", "Wifi AP stop requested");
    }

    private void stopApLocked() {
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
        if (p2p == null || p2pChannel == null) return;
        try {
            p2p.requestGroupInfo(p2pChannel, new WifiP2pManager.GroupInfoListener() {
                @Override public void onGroupInfoAvailable(WifiP2pGroup group) {
                    updateP2pGroup(group);
                }
            });
            p2p.requestConnectionInfo(p2pChannel, new WifiP2pManager.ConnectionInfoListener() {
                @Override public void onConnectionInfoAvailable(WifiP2pInfo info) {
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
                    p2pDirty = true;
                    reportDirty = true;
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
        if (p2p == null || p2pChannel == null) return;
        try {
            p2p.requestPeers(p2pChannel, new WifiP2pManager.PeerListListener() {
                @Override public void onPeersAvailable(WifiP2pDeviceList peers) {
                    int count = peers == null ? 0 : peers.getDeviceList().size();
                    p2pPeerCount = count;
                    p2pDirty = true;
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
        p2pDirty = true;
        reportDirty = true;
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
        if (p2p == null || p2pChannel == null) {
            Log.w("NativePanel", "Wifi P2P unavailable");
            return;
        }
        try {
            p2pDiscovering = true;
            p2pDirty = true;
            reportDirty = true;
            p2p.discoverPeers(p2pChannel, new WifiP2pManager.ActionListener() {
                @Override public void onSuccess() {
                    Log.i("NativePanel", "Wifi P2P discover started seq=" + seq);
                    requestP2pPeers();
                }
                @Override public void onFailure(int reason) {
                    p2pDiscovering = false;
                    p2pDirty = true;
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
        p2pDirty = true;
        reportDirty = true;
        sendP2pReportNow();
        Log.i("NativePanel", "Wifi P2P discover stopped");
    }

    private void handleP2pStartGroup(int seq, int frequency, String ssid, String passphrase) {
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
                        Log.i("NativePanel", "Wifi P2P group start requested seq=" + seq + " ssid=" + actualSsid);
                        refreshP2pState();
                    }
                    @Override public void onFailure(int reason) {
                        Log.w("NativePanel", "Wifi P2P group start failed reason=" + reason);
                        p2pDirty = true;
                        sendP2pReportNow();
                    }
                });
            } else {
                p2p.createGroup(p2pChannel, new WifiP2pManager.ActionListener() {
                    @Override public void onSuccess() {
                        Log.i("NativePanel", "Wifi P2P group start requested seq=" + seq);
                        refreshP2pState();
                    }
                    @Override public void onFailure(int reason) {
                        Log.w("NativePanel", "Wifi P2P group start failed reason=" + reason);
                        p2pDirty = true;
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
        if (p2p == null || p2pChannel == null) return;
        try {
            p2p.removeGroup(p2pChannel, new WifiP2pManager.ActionListener() {
                @Override public void onSuccess() {
                    Log.i("NativePanel", "Wifi P2P group removed");
                    refreshP2pState();
                }
                @Override public void onFailure(int reason) {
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
        p2pDirty = true;
        reportDirty = true;
        sendP2pReportNow();
    }

    private void handleP2pConnect(int seq, byte[] bssid, int groupOwnerIntent, String fallbackName) {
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
                    Log.i("NativePanel", "Wifi P2P connect requested seq=" + seq + " peer=" + config.deviceAddress);
                    refreshP2pState();
                }
                @Override public void onFailure(int reason) {
                    Log.w("NativePanel", "Wifi P2P connect failed reason=" + reason);
                    p2pDirty = true;
                    sendP2pReportNow();
                }
            });
        } catch (SecurityException e) {
            Log.w("NativePanel", "Wifi P2P connect permission denied", e);
        } catch (RuntimeException e) {
            Log.w("NativePanel", "Wifi P2P connect failed", e);
        }
    }

    private void sendP2pReportNow() {
        // Callbacks arrive on the Android main thread; never touch the socket there.
        // The bridge thread picks up p2pDirty and performs the actual write.
        p2pDirty = true;
    }

    private void sendP2pReport() {
        int flags = 0;
        if (p2pGroupActive) flags |= P2P_FLAG_GROUP;
        if (p2pGroupOwner) flags |= P2P_FLAG_GROUP_OWNER;
        if (p2pDiscovering) flags |= P2P_FLAG_DISCOVERING;
        ByteBuffer out = ByteBuffer.allocate(4 + P2P_INFO_SIZE).order(ByteOrder.LITTLE_ENDIAN);
        out.putInt(P2P_MAGIC);
        out.putInt(flags);
        byte[] ssidBytes = p2pSsid.getBytes(StandardCharsets.UTF_8);
        int ssidLen = Math.min(ssidBytes.length, 32);
        out.putInt(ssidLen);
        byte[] ssidField = new byte[32];
        System.arraycopy(ssidBytes, 0, ssidField, 0, ssidLen);
        out.put(ssidField);
        byte[] passBytes = p2pPassphrase.getBytes(StandardCharsets.UTF_8);
        int passLen = Math.min(passBytes.length, 64);
        byte[] passField = new byte[64];
        System.arraycopy(passBytes, 0, passField, 0, passLen);
        out.put(passField);
        out.put(p2pOwnerMac == null ? new byte[6] : p2pOwnerMac);
        out.put(p2pClientMac == null ? new byte[6] : p2pClientMac);
        out.putInt(p2pFrequency);
        out.putInt(p2pPeerCount);
        out.put(fixedUtf8(p2pIfname, 16));
        synchronized (routeLock) {
            OutputStream stream = currentOut;
            if (stream != null) {
                try {
                    stream.write(out.array());
                    stream.flush();
                } catch (IOException e) {
                    Log.w("NativePanel", "Wifi P2P report send failed", e);
                }
            }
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
        if (nsd == null) return;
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
                sendDiscovery();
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
                                sendDiscovery();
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
                    sendDiscovery();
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

    private void sendDiscovery() {
        List<NsdServiceInfo> entries = new ArrayList<>();
        synchronized (mdnsServices) {
            entries.addAll(mdnsServices.values());
        }
        int count = Math.min(entries.size(), MAX_DISCOVERY_RESULTS);
        ByteBuffer payload = ByteBuffer.allocate(12 + count * DISCOVERY_ENTRY_SIZE)
                .order(ByteOrder.LITTLE_ENDIAN);
        payload.putInt(DISCOVERY_MAGIC);
        payload.putInt(++discoverySeq);
        payload.putInt(count);
        int written = 0;
        for (int i = 0; i < entries.size() && written < count; i++) {
            NsdServiceInfo info = entries.get(i);
            InetAddress addr = pickIpv4(info);
            if (addr == null) continue;
            String host = addr.getHostName();
            if (host == null || host.isEmpty() || host.equals(addr.getHostAddress())) {
                host = info.getServiceName() + ".local";
            }
            String name = info.getServiceName() == null ? "" : info.getServiceName();
            String type = info.getServiceType() == null ? "" : info.getServiceType();
            payload.put(fixedUtf8(host, 128));
            payload.put(fixedUtf8(name, 64));
            payload.put(fixedUtf8(type, 48));
            payload.putInt(ipToInt(addr.getAddress()));
            payload.putShort((short) info.getPort());
            payload.putShort((short) 0);
            written++;
        }
        byte[] bytes = payload.array();
        if (written != count) {
            ByteBuffer fixed = ByteBuffer.allocate(12 + written * DISCOVERY_ENTRY_SIZE).order(ByteOrder.LITTLE_ENDIAN);
            fixed.putInt(DISCOVERY_MAGIC);
            fixed.putInt(discoverySeq);
            fixed.putInt(written);
            fixed.put(bytes, 12, written * DISCOVERY_ENTRY_SIZE);
            bytes = fixed.array();
        }
        synchronized (routeLock) {
            OutputStream out = currentOut;
            if (out != null) {
                try {
                    out.write(bytes);
                    out.flush();
                } catch (IOException e) {
                    Log.w("NativePanel", "Wifi mDNS report send failed", e);
                }
            }
        }
        Log.i("NativePanel", "Wifi mDNS report count=" + written + " seq=" + discoverySeq);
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

    private static byte[] fixedUtf8(String value, int size) {
        byte[] field = new byte[size];
        if (value == null) return field;
        byte[] raw = value.getBytes(StandardCharsets.UTF_8);
        System.arraycopy(raw, 0, field, 0, Math.min(raw.length, size - 1));
        return field;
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
        ByteBuffer out = ByteBuffer.allocate(REPORT_SIZE).order(ByteOrder.LITTLE_ENDIAN);
        out.putInt(REPORT_MAGIC);
        out.putInt(powered ? 1 : 0);
        out.putInt(associated ? 1 : 0);
        out.putInt(rssi);
        out.putInt(frequency);
        out.putInt(linkSpeed);
        out.putInt(ipv4);
        out.putInt(mask);
        out.putInt(gw);
        int ssidLen = 0;
        while (ssidLen < ssid.length && ssid[ssidLen] != 0) ssidLen++;
        out.putInt(ssidLen);
        out.put(ssid);
        out.put(bssid);
        out.put((byte) security);
        out.put((byte) 0);
        // IDWF word 0: AP, explicit interface snapshot, default path, host ifindex.
        out.putInt((apActive ? 1 : 0) | 2 | (defaultPath ? 4 : 0) | (interfaceIndex << 8));
        int p2pFlags = 0;
        if (p2pGroupActive) p2pFlags |= P2P_FLAG_GROUP;
        if (p2pGroupOwner) p2pFlags |= P2P_FLAG_GROUP_OWNER;
        if (p2pDiscovering) p2pFlags |= P2P_FLAG_DISCOVERING;
        out.putInt(p2pFlags);
        networks.putDefaultRoute(out, active);
        return out.array();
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
