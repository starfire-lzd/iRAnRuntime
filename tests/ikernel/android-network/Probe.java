package dev.iosruntime.ikernel;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import java.io.IOException;
import java.net.DatagramPacket;
import java.net.InetSocketAddress;
import java.net.MulticastSocket;
import java.net.NetworkInterface;
import java.nio.charset.StandardCharsets;

public class Probe extends android.app.Activity {
    private AndroidWifiBridge bridge;
    private HostLinkTcpProxy proxy;
    private NsdManager nsd;
    private final NsdManager.RegistrationListener registration = new NsdManager.RegistrationListener() {
        public void onServiceRegistered(NsdServiceInfo info) { android.util.Log.i("NetworkProbe", "registered"); }
        public void onRegistrationFailed(NsdServiceInfo info, int error) { android.util.Log.w("NetworkProbe", "registration " + error); }
        public void onServiceUnregistered(NsdServiceInfo info) {}
        public void onUnregistrationFailed(NsdServiceInfo info, int error) {}
    };
    // Compare the same multicast group on Android and in the Darwin guest.
    private void receiveControl(String peer) {
        try (MulticastSocket socket = new MulticastSocket(45941)) {
            socket.joinGroup(new InetSocketAddress("239.255.42.20", 45941),
                    NetworkInterface.getByName("wlan0"));
            socket.setSoTimeout(30000);
            android.util.Log.i("NetworkProbe", "host joined");
            byte[] data = new byte[64];
            DatagramPacket pkt = new DatagramPacket(data, data.length);
            for (int i = 0; i < 2; ++i) {
                pkt.setLength(data.length);
                socket.receive(pkt);
                if (peer.equals(pkt.getAddress().getHostAddress())) {
                    String kind = new String(data, 0, pkt.getLength(), StandardCharsets.US_ASCII);
                    if (kind.equals("unicast") || kind.equals("multicast"))
                        android.util.Log.i("NetworkProbe", "host received " + kind);
                }
            }
        } catch (IOException e) {
            android.util.Log.i("NetworkProbe", "host receive " + e.getClass().getSimpleName());
        }
    }

    protected void onCreate(android.os.Bundle state) {
        super.onCreate(state);
        if (getIntent().getBooleanExtra("publish", false)) {
            String peer = getIntent().getStringExtra("peer");
            if (peer != null) new Thread(() -> receiveControl(peer)).start();
            nsd = getSystemService(NsdManager.class);
            NsdServiceInfo info = new NsdServiceInfo();
            info.setServiceName("RuntimeHost");
            info.setServiceType("_rtprobe._tcp");
            info.setPort(45939);
            nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, registration);
        }
        String socketPath = getIntent().getStringExtra("wifi-socket");
        if (socketPath == null || socketPath.isEmpty())
            socketPath = new java.io.File(getFilesDir(), "wifi.sock").getAbsolutePath();
        android.util.Log.i("NetworkProbe", "wifi socket=" + socketPath);
        int tcpPort = getIntent().getIntExtra("wifi-tcp-port", 0);
        if (tcpPort > 0) {
            try { proxy = new HostLinkTcpProxy(socketPath, tcpPort); }
            catch (IOException error) { throw new IllegalStateException("Cannot open WiFi probe adapter", error); }
        }
        bridge = new AndroidWifiBridge(this, socketPath);
        new Thread(bridge::run).start();
        new android.os.Handler(getMainLooper()).postDelayed(this::finish, 180000);
    }
    protected void onDestroy() {
        if (nsd != null) nsd.unregisterService(registration);
        bridge.close();
        if (proxy != null) proxy.close();
        super.onDestroy();
    }
}
