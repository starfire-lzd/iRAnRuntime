// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;
import dev.iosruntime.ipc.LocalSockets;

import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothManager;
import android.bluetooth.BluetoothServerSocket;
import android.bluetooth.BluetoothSocket;
import android.content.Context;
import android.content.pm.PackageManager;
import android.util.Log;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import java.util.Set;
import java.util.UUID;

/** Publishes the real Android Bluetooth iAP2 RFCOMM endpoint for the native guest stack. */
final class AndroidBluetoothBridge implements HostDevice {
    static final String TAG = "iDroidBLE";
    // Apple's wireless iAP2 phone service UUID used by CarPlay.
    private static final UUID IAP2_SERVICE = UUID.fromString("00000000-deca-fade-deca-deafdecacafe");
    private static final String SERVICE_NAME = "iAP2";

    private final Context context;
    private final BluetoothManager manager;
    private final String path;
    private volatile boolean stopped;
    private volatile BluetoothServerSocket server;
    private Thread acceptThread;
    private final SerialConnectionSession sessions = new SerialConnectionSession();

    AndroidBluetoothBridge(Context context, String path) {
        this.context = context.getApplicationContext();
        this.manager = (BluetoothManager) this.context.getSystemService(Context.BLUETOOTH_SERVICE);
        this.path = path;
    }

    boolean hasConnectPermission() {
        return context.checkSelfPermission("android.permission.BLUETOOTH_CONNECT")
                == PackageManager.PERMISSION_GRANTED;
    }

    @Override public void start() {
        if (stopped || acceptThread != null && acceptThread.isAlive() || !hasConnectPermission()) return;
        BluetoothAdapter adapter = manager == null ? null : manager.getAdapter();
        if (adapter == null) {
            Log.w(TAG, "Bluetooth unavailable");
            return;
        }
        if (!adapter.isEnabled()) {
            Log.i(TAG, "Bluetooth disabled; waiting for enable");
        }
        acceptThread = new Thread(() -> acceptLoop(adapter), "iap-accept");
        acceptThread.start();
    }

    @Override public void close() {
        stopped = true;
        BluetoothServerSocket current = server;
        if (current != null) {
            try { current.close(); } catch (IOException | SecurityException ignored) { }
            server = null;
        }
        sessions.close();
        Thread accept = acceptThread;
        if (accept != null) accept.interrupt();
        SerialConnectionSession.await(accept);
        acceptThread = null;
    }

    private void acceptLoop(BluetoothAdapter adapter) {
        while (!stopped) {
            try {
                if (!hasConnectPermission()) {
                    Log.i(TAG, "Incoming RFCOMM waiting for BLUETOOTH_CONNECT");
                    Thread.sleep(2000);
                    continue;
                }
                if (!adapter.isEnabled()) {
                    Log.i(TAG, "Incoming RFCOMM waiting for Bluetooth enable");
                    Thread.sleep(1000);
                    continue;
                }
                BluetoothServerSocket endpoint = adapter.listenUsingRfcommWithServiceRecord(
                        SERVICE_NAME, IAP2_SERVICE);
                server = endpoint;
                if (stopped) {
                    endpoint.close();
                    break;
                }
                Log.i(TAG, "Incoming RFCOMM listening service=" + SERVICE_NAME + " endpoint=" + endpoint);
                logBonded(adapter);
                while (!stopped) {
                    BluetoothSocket socket = endpoint.accept();
                    if (stopped) {
                        closeQuietly(socket);
                        break;
                    }
                    BluetoothDevice peer = socket.getRemoteDevice();
                    boolean bonded;
                    try {
                        bonded = peer != null && peer.getBondState() == BluetoothDevice.BOND_BONDED;
                    } catch (SecurityException denied) {
                        bonded = false;
                    }
                    if (!bonded) {
                        Log.w(TAG, "Incoming RFCOMM rejected unpaired peer");
                        closeQuietly(socket);
                        continue;
                    }
                    String peerName = "";
                    try { peerName = peer.getName(); } catch (SecurityException ignored) { }
                    Log.i(TAG, "Incoming RFCOMM accepted peer=" + peerName);
                    sessions.replace(new RfcommSession(socket));
                }
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
                return;
            } catch (IOException | SecurityException error) {
                Log.w(TAG, "Incoming RFCOMM unavailable: " + error.getMessage());
                try { Thread.sleep(2000); } catch (InterruptedException interrupted) {
                    Thread.currentThread().interrupt();
                    return;
                }
            } finally {
                BluetoothServerSocket current = server;
                server = null;
                if (current != null) {
                    try { current.close(); } catch (IOException | SecurityException ignored) { }
                }
            }
        }
    }

    private void logBonded(BluetoothAdapter adapter) {
        try {
            Set<BluetoothDevice> bonded = adapter.getBondedDevices();
            Log.i(TAG, "Bluetooth bonded devices=" + (bonded == null ? 0 : bonded.size()));
        } catch (SecurityException ignored) { }
    }

    private final class RfcommSession implements SerialConnectionSession.Session {
        private final BluetoothSocket socket;
        private LocalSocket host;
        private volatile boolean closed;
        private Thread upstream;

        RfcommSession(BluetoothSocket socket) {
            this.socket = socket;
        }

        private synchronized boolean own(LocalSocket link) {
            if (closed) {
                LocalSockets.close(link);
                return false;
            }
            host = link;
            return true;
        }

        @Override public synchronized void close() {
            closed = true;
            closeQuietly(socket);
            if (host != null) LocalSockets.close(host);
            if (upstream != null) upstream.interrupt();
        }

        @Override public void run() {
            synchronized (this) {
                upstream = Thread.currentThread();
                if (closed) return;
            }
            sessionLoop(this);
        }
    }

    private static void writePeer(OutputStream hostOut, String address) throws IOException {
        HostLinkProtocol.BluetoothPeer peer = new HostLinkProtocol.BluetoothPeer();
        peer.magic = HostLinkProtocol.BLUETOOTH_MAGIC;
        peer.address = Long.parseLong(address.replace(":", ""), 16);
        hostOut.write(HostLinkProtocol.writeBluetoothPeer(peer));
        hostOut.flush();
    }

    private void sessionLoop(RfcommSession session) {
        BluetoothSocket socket = session.socket;
        long received = 0, sent = 0;
        LocalSocket link = null;
        Thread down = null;
        try (BluetoothSocket closeable = socket) {
            if (path == null || path.isEmpty()) throw new IOException("no path for Bluetooth host link");
            IOException connectError = null;
            for (int attempt = 0; attempt < 50 && !stopped && !session.closed; attempt++) {
                try {
                    LocalSocket candidate = new LocalSocket();
                    if (!session.own(candidate)) break;
                    link = LocalSockets.connect(candidate, path, LocalSocketAddress.Namespace.FILESYSTEM);
                    connectError = null;
                    break;
                } catch (IOException error) {
                    connectError = error;
                    if (attempt + 1 < 50) {
                        try { Thread.sleep(200); } catch (InterruptedException interrupted) {
                            Thread.currentThread().interrupt();
                            throw interrupted;
                        }
                    }
                }
            }
            if (link == null) {
                throw connectError != null ? connectError : new IOException("Bluetooth host link unavailable");
            }
            if (session.closed) return;
            Log.i(TAG, "Bluetooth link connected at " + path);
            InputStream rfcommIn = closeable.getInputStream();
            OutputStream rfcommOut = closeable.getOutputStream();
            InputStream hostIn = link.getInputStream();
            OutputStream hostOut = link.getOutputStream();
            writePeer(hostOut, socket.getRemoteDevice().getAddress());
            down = new Thread(() -> {
                byte[] buffer = new byte[4096];
                long count = 0;
                try {
                    while (!stopped && !session.closed && !Thread.currentThread().isInterrupted()) {
                        int n = hostIn.read(buffer);
                        if (n < 0) break;
                        rfcommOut.write(buffer, 0, n);
                        rfcommOut.flush();
                        count += n;
                    }
                } catch (IOException | SecurityException error) {
                    if (!stopped) Log.i(TAG, "Bluetooth link down stream ended: " + error.getMessage());
                } finally {
                    Log.i(TAG, "Bluetooth link host->guest ended bytes=" + count);
                    session.close();
                }
            }, "iap-host-to-guest");
            down.setDaemon(true);
            down.start();
            byte[] buffer = new byte[4096];
            while (!stopped && !session.closed && !Thread.currentThread().isInterrupted()) {
                int count = rfcommIn.read(buffer);
                if (count < 0) break;
                hostOut.write(buffer, 0, count);
                hostOut.flush();
                received += count;
                sent += count;
            }
            try { link.shutdownOutput(); } catch (IOException ignored) { }
        } catch (IOException | SecurityException | InterruptedException error) {
            if (!stopped) Log.i(TAG, "Incoming RFCOMM disconnected rx=" + received + " error=" + error.getMessage());
        } finally {
            session.close();
            SerialConnectionSession.await(down);
            Log.i(TAG, "Incoming RFCOMM session ended rx=" + received + " forwarded=" + sent);
        }
    }

    private static void closeQuietly(BluetoothSocket socket) {
        try { socket.close(); } catch (IOException | SecurityException ignored) { }
    }
}
