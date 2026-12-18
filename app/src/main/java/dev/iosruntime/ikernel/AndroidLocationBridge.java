// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.Manifest;
import android.app.Activity;
import android.content.pm.PackageManager;
import android.hardware.GeomagneticField;
import android.hardware.Sensor;
import android.hardware.SensorEvent;
import android.hardware.SensorEventListener;
import android.hardware.SensorManager;
import android.location.Location;
import android.location.LocationListener;
import android.location.LocationManager;
import android.os.Bundle;
import android.os.SystemClock;
import android.util.Log;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Foreground Android location and compass delivery for independent guest processes. */
public final class AndroidLocationBridge implements AutoCloseable {
    public static final int PERMISSION_REQUEST = 47;
    private final Activity activity;
    private final LocationManager locations;
    private final SensorManager sensors;
    private final Sensor rotation, field;
    private final Set<Peer> peers = ConcurrentHashMap.newKeySet();
    private final ExecutorService output = Executors.newSingleThreadExecutor();
    private volatile ServerSocket server;
    private volatile boolean closed;
    private boolean foreground, permissionPending, updating, heading;
    private double declination = Double.NaN;

    public AndroidLocationBridge(Activity owner) {
        activity = owner;
        locations = owner.getSystemService(LocationManager.class);
        sensors = owner.getSystemService(SensorManager.class);
        rotation = sensors.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR);
        field = sensors.getDefaultSensor(Sensor.TYPE_MAGNETIC_FIELD);
        new Thread(this::listen, "Guest location listener").start();
    }
    private boolean granted(String name) {
        return activity.checkSelfPermission(name) == PackageManager.PERMISSION_GRANTED;
    }
    private int authorization() {
        if (!locations.isLocationEnabled()) return 2;
        if (granted(Manifest.permission.ACCESS_FINE_LOCATION) ||
                granted(Manifest.permission.ACCESS_COARSE_LOCATION)) return 4;
        return activity.getSharedPreferences("location", 0).getBoolean("requested", false)
                && !permissionPending ? 2 : 0;
    }
    private JSONObject state() throws Exception {
        return new JSONObject().put("kind", 1).put("authorization", authorization())
                .put("enabled", locations.isLocationEnabled())
                .put("precise", granted(Manifest.permission.ACCESS_FINE_LOCATION))
                .put("compass", rotation != null && field != null);
    }
    private void listen() {
        try (ServerSocket listener = new ServerSocket(37879, 16, InetAddress.getByName("127.0.0.1"))) {
            server = listener;
            while (!closed) {
                Socket socket = listener.accept();
                Peer peer = new Peer(socket);
                peers.add(peer);
                new Thread(() -> receive(peer), "Guest location client").start();
            }
        } catch (Exception error) {
            if (!closed) Log.e("AndroidLocation", "Listener", error);
        }
    }
    private final class Peer {
        final Socket socket;
        boolean location, compass;
        Peer(Socket value) { socket = value; }
        void send(JSONObject value) throws Exception {
            byte[] bytes = (value.toString() + "\n").getBytes(StandardCharsets.UTF_8);
            output.execute(() -> {
                try {
                    socket.getOutputStream().write(bytes);
                    socket.getOutputStream().flush();
                } catch (Exception error) {
                    try { socket.close(); } catch (Exception ignored) { }
                }
            });
        }
    }
    private void receive(Peer peer) {
        try (Socket socket = peer.socket) {
            socket.setTcpNoDelay(true);
            peer.send(state());
            BufferedReader input = new BufferedReader(new InputStreamReader(
                    socket.getInputStream(), StandardCharsets.UTF_8));
            String line;
            while ((line = input.readLine()) != null) {
                int action = new JSONObject(line).getInt("action");
                activity.runOnUiThread(() -> {
                    if (closed) return;
                    if (action == 3 && authorization() == 0 && !permissionPending) {
                        permissionPending = true;
                        activity.requestPermissions(new String[]{Manifest.permission.ACCESS_FINE_LOCATION,
                                Manifest.permission.ACCESS_COARSE_LOCATION}, PERMISSION_REQUEST);
                    }
                    if (action == 4 || action == 5) peer.location = action == 4;
                    if (action == 7 || action == 8) peer.compass = action == 7;
                    refresh();
                    if (action == 4) {
                        Location cached = newest();
                        if (cached != null) sendFix(peer, cached);
                    }
                    broadcastState();
                });
            }
        } catch (Exception error) {
            if (!closed) Log.i("AndroidLocation", "Client closed: " + error);
        } finally {
            peers.remove(peer);
            activity.runOnUiThread(this::refresh);
        }
    }
    private void broadcast(JSONObject message, int kind) {
        for (Peer peer : peers) {
            if (kind == 2 && !peer.location || kind == 4 && !peer.compass) continue;
            try { peer.send(message); }
            catch (Exception error) { try { peer.socket.close(); } catch (Exception ignored) { } }
        }
    }
    private void broadcastState() {
        try { broadcast(state(), 1); }
        catch (Exception error) { Log.e("AndroidLocation", "State", error); }
    }
    public void permissionResult() {
        permissionPending = false;
        activity.getSharedPreferences("location", 0).edit().putBoolean("requested", true).apply();
        refresh(); broadcastState();
    }
    public void resume() { foreground = true; refresh(); broadcastState(); }
    public void pause() { foreground = false; refresh(); broadcastState(); }
    private Location newest() {
        if (!foreground || authorization() != 4) return null;
        Location newest = null;
        for (String name : locations.getProviders(true)) {
            try {
                Location value = locations.getLastKnownLocation(name);
                if (value != null && SystemClock.elapsedRealtimeNanos() - value.getElapsedRealtimeNanos()
                        <= 120_000_000_000L && (newest == null ||
                        value.getElapsedRealtimeNanos() > newest.getElapsedRealtimeNanos())) newest = value;
            } catch (SecurityException | IllegalArgumentException unavailable) { }
        }
        return newest;
    }
    private static JSONArray fix(Location value) throws Exception {
        return new JSONArray(new double[]{value.getLatitude(), value.getLongitude(),
                value.hasAltitude() ? value.getAltitude() : 0,
                value.hasAccuracy() ? value.getAccuracy() : -1,
                value.hasVerticalAccuracy() ? value.getVerticalAccuracyMeters() : -1,
                value.hasBearing() ? value.getBearing() : -1,
                value.hasBearingAccuracy() ? value.getBearingAccuracyDegrees() : -1,
                value.hasSpeed() ? value.getSpeed() : -1,
                value.hasSpeedAccuracy() ? value.getSpeedAccuracyMetersPerSecond() : -1,
                value.getTime() / 1000.0, value.isMock() ? 1 : 0});
    }
    private void sendFix(Peer peer, Location value) {
        if (!foreground || authorization() != 4) return;
        try { peer.send(new JSONObject().put("kind", 2).put("fix", fix(value))); }
        catch (Exception error) { Log.i("AndroidLocation", "Fix delivery: " + error); }
    }
    private final LocationListener listener = new LocationListener() {
        @Override public void onLocationChanged(Location value) {
            if (!foreground || !updating || authorization() != 4) return;
            declination = new GeomagneticField((float)value.getLatitude(), (float)value.getLongitude(),
                    (float)value.getAltitude(), value.getTime()).getDeclination();
            for (Peer peer : peers) if (peer.location) sendFix(peer, value);
            Log.i("AndroidLocation", "Fix provider=" + value.getProvider() + " accuracy=" + value.getAccuracy()
                    + " ageMs=" + (SystemClock.elapsedRealtimeNanos()-value.getElapsedRealtimeNanos())/1_000_000);
        }
        @Override public void onProviderEnabled(String provider) { refresh(); broadcastState(); }
        @Override public void onProviderDisabled(String provider) { refresh(); broadcastState(); }
        @Override public void onStatusChanged(String provider, int status, Bundle extras) { }
    };
    private final SensorEventListener compass = new SensorEventListener() {
        final float[] matrix = new float[9], angles = new float[3], magnetic = new float[3];
        boolean haveField;
        @Override public void onSensorChanged(SensorEvent event) {
            if (!foreground || !heading) return;
            if (event.sensor == field) {
                System.arraycopy(event.values, 0, magnetic, 0, 3); haveField = true; return;
            }
            if (!haveField) return;
            SensorManager.getRotationMatrixFromVector(matrix, event.values);
            SensorManager.getOrientation(matrix, angles);
            double north = (Math.toDegrees(angles[0]) + 360) % 360;
            double accuracy = event.values.length > 4 && event.values[4] >= 0
                    ? Math.toDegrees(event.values[4]) : -1;
            double time = (System.currentTimeMillis() +
                    (event.timestamp - SystemClock.elapsedRealtimeNanos()) / 1_000_000.0) / 1000.0;
            try { broadcast(new JSONObject().put("kind", 4).put("fix", new JSONArray(new double[]{north,
                    Double.isNaN(declination) ? -1 : (north + declination + 360) % 360,
                    accuracy, magnetic[0], magnetic[1], magnetic[2], time, 0, 0, 0, 0})), 4); }
            catch (Exception error) { Log.i("AndroidLocation", "Heading: " + error); }
        }
        @Override public void onAccuracyChanged(Sensor sensor, int accuracy) { }
    };
    private void refresh() {
        if (closed) return;
        locations.removeUpdates(listener);
        sensors.unregisterListener(compass);
        updating = foreground && peers.stream().anyMatch(peer -> peer.location);
        heading = foreground && peers.stream().anyMatch(peer -> peer.compass);
        if (updating && authorization() == 4 && !permissionPending) {
            for (String provider : locations.getProviders(true)) {
                if (LocationManager.PASSIVE_PROVIDER.equals(provider)) continue;
                try { locations.requestLocationUpdates(provider, 1000, 0, listener); }
                catch (SecurityException | IllegalArgumentException unavailable) { }
            }
        }
        if (heading && rotation != null && field != null) {
            sensors.registerListener(compass, field, SensorManager.SENSOR_DELAY_UI);
            sensors.registerListener(compass, rotation, SensorManager.SENSOR_DELAY_UI);
        }
    }
    @Override public void close() {
        closed = true; locations.removeUpdates(listener); sensors.unregisterListener(compass);
        try { if (server != null) server.close(); } catch (Exception ignored) { }
        for (Peer peer : peers) try { peer.socket.close(); } catch (Exception ignored) { }
        peers.clear();
        output.shutdownNow();
    }
}
