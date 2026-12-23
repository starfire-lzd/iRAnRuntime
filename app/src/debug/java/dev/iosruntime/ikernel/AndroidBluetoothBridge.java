// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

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
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.util.Set;
import java.util.UUID;

/** Publishes the real Android Bluetooth iAP2 RFCOMM endpoint for the native guest stack. */
final class AndroidBluetoothBridge {
    static final String TAG = "iDroidBLE";
    // Apple's wireless iAP2 phone service UUID used by CarPlay.
    private static final UUID IAP2_SERVICE = UUID.fromString("00000000-deca-fade-deca-deafdecacafe");
    private static final String SERVICE_NAME = "iAP2";

    private final Context context;
    private final BluetoothManager manager;
    private final int panelPort;
    private volatile boolean stopped;
    private volatile BluetoothServerSocket server;
    private Thread acceptThread;
    private Thread sessionThread;
    private volatile Socket linkSocket;

    AndroidBluetoothBridge(Context context, int panelPort) {
        this.context = context.getApplicationContext();
        this.manager = (BluetoothManager) this.context.getSystemService(Context.BLUETOOTH_SERVICE);
        this.panelPort = panelPort;
    }

    boolean hasConnectPermission() {
        return context.checkSelfPermission("android.permission.BLUETOOTH_CONNECT")
                == PackageManager.PERMISSION_GRANTED;
    }

    void start() {
        if (acceptThread != null && acceptThread.isAlive() || !hasConnectPermission()) return;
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

    void close() {
        stopped = true;
        BluetoothServerSocket current = server;
        if (current != null) {
            try { current.close(); } catch (IOException | SecurityException ignored) { }
            server = null;
        }
        Socket link = linkSocket;
        if (link != null) {
            try { link.close(); } catch (IOException ignored) { }
            linkSocket = null;
        }
        Thread session = sessionThread;
        if (session != null) session.interrupt();
        Thread accept = acceptThread;
        if (accept != null) accept.interrupt();
        acceptThread = null;
        sessionThread = null;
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
                Log.i(TAG, "Incoming RFCOMM listening service=" + SERVICE_NAME);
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
                    Thread previous = sessionThread;
                    if (previous != null) previous.interrupt();
                    sessionThread = new Thread(() -> sessionLoop(socket), "iap-session");
                    sessionThread.start();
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

    private void sessionLoop(BluetoothSocket socket) {
        long received = 0, sent = 0;
        Socket link = null;
        try (BluetoothSocket closeable = socket) {
            if (panelPort <= 0) throw new IOException("no panel port for Bluetooth host link");
            InetAddress loopback = InetAddress.getByName("127.0.0.1");
            IOException connectError = null;
            for (int attempt = 0; attempt < 50 && !stopped; attempt++) {
                Socket candidate = new Socket();
                try {
                    candidate.connect(new InetSocketAddress(loopback, panelPort + 3), 500);
                    link = candidate;
                    connectError = null;
                    break;
                } catch (IOException error) {
                    connectError = error;
                    try { candidate.close(); } catch (IOException ignored) { }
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
            link.setTcpNoDelay(true);
            linkSocket = link;
            Log.i(TAG, "Bluetooth link connected on port " + (panelPort + 3));
            InputStream rfcommIn = closeable.getInputStream();
            OutputStream rfcommOut = closeable.getOutputStream();
            InputStream hostIn = link.getInputStream();
            OutputStream hostOut = link.getOutputStream();
            final Socket activeLink = link;
            final BluetoothSocket activeRfcomm = closeable;
            Thread down = new Thread(() -> {
                byte[] buffer = new byte[4096];
                long count = 0;
                try {
                    while (!stopped && !Thread.currentThread().isInterrupted()) {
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
                    closeQuietly(activeRfcomm);
                    try { activeLink.close(); } catch (IOException ignored) { }
                }
            }, "iap-host-to-guest");
            down.setDaemon(true);
            down.start();
            byte[] buffer = new byte[4096];
            while (!stopped && !Thread.currentThread().isInterrupted()) {
                int count = rfcommIn.read(buffer);
                if (count < 0) break;
                hostOut.write(buffer, 0, count);
                hostOut.flush();
                received += count;
                sent += count;
            }
            try { link.shutdownOutput(); } catch (IOException ignored) { }
            down.join(1000);
        } catch (IOException | SecurityException | InterruptedException error) {
            if (!stopped) Log.i(TAG, "Incoming RFCOMM disconnected rx=" + received + " error=" + error.getMessage());
        } finally {
            Socket current = link;
            if (current != null) {
                try { current.close(); } catch (IOException ignored) { }
            }
            if (linkSocket == current) linkSocket = null;
            Log.i(TAG, "Incoming RFCOMM session ended rx=" + received + " forwarded=" + sent);
        }
    }

    private static void closeQuietly(BluetoothSocket socket) {
        try { socket.close(); } catch (IOException | SecurityException ignored) { }
    }
}
