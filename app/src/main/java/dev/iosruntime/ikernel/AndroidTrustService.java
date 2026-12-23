// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.Service;
import android.content.Intent;
import android.os.IBinder;
import android.util.Base64;
import android.util.Log;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Android certificate verification for the guest's native trustd XPC receiver. */
public final class AndroidTrustService extends Service {
    private final ExecutorService requests = Executors.newCachedThreadPool();
    private final IBinder binder = new android.os.Binder();
    private volatile ServerSocket listener;
    private boolean destroyed;
    @Override public void onCreate() {
        super.onCreate();
        new Thread(() -> {
            try (ServerSocket server = new ServerSocket(37978, 16, InetAddress.getByName("127.0.0.1"))) {
                synchronized (this) {
                    if (destroyed) return;
                    listener = server;
                }
                Log.i("AndroidTrust", "Listening on 127.0.0.1:37978");
                while (!server.isClosed()) {
                    Socket peer = server.accept();
                    requests.execute(() -> evaluate(peer));
                }
            } catch (IOException error) { Log.i("AndroidTrust", "Listener: " + error); }
        }, "Android certificate trust").start();
    }
    private static byte[][] certificates(JSONArray array) throws Exception {
        byte[][] result = new byte[array.length()][];
        for (int i = 0; i < result.length; ++i) result[i] = Base64.decode(array.getString(i), Base64.DEFAULT);
        return result;
    }
    private static void evaluate(Socket peer) {
        try (Socket socket = peer) {
            socket.setSoTimeout(15000);
            DataInputStream input = new DataInputStream(socket.getInputStream());
            int length = input.readInt();
            if (length < 1 || length > 4 * 1024 * 1024) throw new IOException("invalid trust request length");
            byte[] bytes = new byte[length];
            input.readFully(bytes);
            JSONObject request = new JSONObject(new String(bytes, StandardCharsets.UTF_8));
            String host = request.getString("hostname");
            byte[][] chain = ServerTrust.evaluate(host, certificates(request.getJSONArray("certificates")),
                    certificates(request.getJSONArray("anchors")), request.getBoolean("anchorsOnly"),
                    request.getLong("dateMillis"));
            JSONArray verified = new JSONArray();
            if (chain != null) for (byte[] der : chain) verified.put(Base64.encodeToString(der, Base64.NO_WRAP));
            JSONObject reply = new JSONObject().put("accepted", chain != null).put("chain", verified);
            byte[] body = reply.toString().getBytes(StandardCharsets.UTF_8);
            DataOutputStream output = new DataOutputStream(socket.getOutputStream());
            output.writeInt(body.length); output.write(body); output.flush();
            Log.i("AndroidTrust", "host=" + host + " accepted=" + (chain != null));
        } catch (Exception error) { Log.i("AndroidTrust", "Request rejected: " + error); }
    }
    @Override public int onStartCommand(Intent intent, int flags, int id) { return START_NOT_STICKY; }
    @Override public IBinder onBind(Intent intent) { return binder; }
    @Override public synchronized void onDestroy() {
        destroyed = true;
        ServerSocket server = listener;
        if (server != null) try { server.close(); } catch (IOException ignored) { }
        requests.shutdownNow();
        super.onDestroy();
    }
}
