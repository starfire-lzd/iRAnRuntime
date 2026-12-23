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
import android.location.GnssClock;
import android.location.GnssMeasurement;
import android.location.GnssMeasurementsEvent;
import android.location.GnssStatus;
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
    private final Sensor accelerometer, gyroscope, gravity, linearAcceleration, pressure, light;
    private final Set<Peer> peers = ConcurrentHashMap.newKeySet();
    private final ExecutorService output = Executors.newSingleThreadExecutor();
    private volatile ServerSocket server;
    private volatile boolean closed;
    private boolean foreground, permissionPending, updating, heading, motion, altimeter;
    private double declination = Double.NaN;
    private volatile int gnssVisible, gnssUsed, gnssConstellations;
    private volatile double gnssMaxCn0, gnssMeanCn0;
    private volatile JSONArray gnssSatellites = new JSONArray();
    private volatile JSONArray gnssMeasurements;
    private volatile JSONObject gnssClock;
    private boolean gnssRegistered, gnssMeasurementsRegistered;
    private final GnssStatus.Callback gnssCallback = new GnssStatus.Callback() {
        @Override public void onSatelliteStatusChanged(GnssStatus status) {
            int visible = status.getSatelliteCount(), used = 0, mask = 0;
            double max = 0, sum = 0;
            JSONArray satellites = new JSONArray();
            for (int index = 0; index < visible; index++) {
                int constellation = status.getConstellationType(index);
                int bit = constellation == GnssStatus.CONSTELLATION_GPS ? 1 :
                        constellation == GnssStatus.CONSTELLATION_SBAS ? 2 :
                        constellation == GnssStatus.CONSTELLATION_GLONASS ? 4 :
                        constellation == GnssStatus.CONSTELLATION_QZSS ? 8 :
                        constellation == GnssStatus.CONSTELLATION_BEIDOU ? 16 :
                        constellation == GnssStatus.CONSTELLATION_GALILEO ? 32 :
                        constellation == GnssStatus.CONSTELLATION_IRNSS ? 64 : 128;
                mask |= bit;
                boolean usedInFix = status.usedInFix(index);
                double cn0 = status.getCn0DbHz(index);
                if (usedInFix) { used++; sum += cn0; if (cn0 > max) max = cn0; }
                try {
                    satellites.put(new JSONObject()
                            .put("svid", status.getSvid(index))
                            .put("constellationType", constellation)
                            .put("azimuthDegrees", status.getAzimuthDegrees(index))
                            .put("elevationDegrees", status.getElevationDegrees(index))
                            .put("cn0DbHz", cn0)
                            .put("usedInFix", usedInFix)
                            .put("hasAlmanac", status.hasAlmanacData(index))
                            .put("hasEphemeris", status.hasEphemerisData(index))
                            .put("hasCarrierFrequency", status.hasCarrierFrequencyHz(index))
                            .put("carrierFrequencyHz", status.hasCarrierFrequencyHz(index) ? status.getCarrierFrequencyHz(index) : 0));
                } catch (Exception ignored) { }
            }
            gnssVisible = visible; gnssUsed = used; gnssConstellations = mask;
            gnssMaxCn0 = max; gnssMeanCn0 = used == 0 ? 0 : sum / used;
            gnssSatellites = satellites;
        }
    };
    private final GnssMeasurementsEvent.Callback measurementsCallback = new GnssMeasurementsEvent.Callback() {
        @Override public void onGnssMeasurementsReceived(GnssMeasurementsEvent event) {
            try {
                JSONObject clockJson = new JSONObject();
                GnssClock clock = event.getClock();
                clockJson.put("timeNanos", clock.getTimeNanos())
                        .put("timeUncertaintyNanos", clock.getTimeUncertaintyNanos())
                        .put("fullBiasNanos", clock.getFullBiasNanos())
                        .put("biasNanos", clock.hasBiasNanos() ? clock.getBiasNanos() : 0)
                        .put("biasUncertaintyNanos", clock.hasBiasUncertaintyNanos() ? clock.getBiasUncertaintyNanos() : 0)
                        .put("driftNanosPerSecond", clock.hasDriftNanosPerSecond() ? clock.getDriftNanosPerSecond() : 0)
                        .put("driftUncertaintyNanosPerSecond", clock.hasDriftUncertaintyNanosPerSecond() ? clock.getDriftUncertaintyNanosPerSecond() : 0)
                        .put("hardwareClockDiscontinuityCount", clock.getHardwareClockDiscontinuityCount())
                        .put("leapSecond", clock.getLeapSecond());
                JSONArray measurements = new JSONArray();
                for (GnssMeasurement measurement : event.getMeasurements()) {
                    JSONObject item = new JSONObject()
                            .put("svid", measurement.getSvid())
                            .put("constellationType", measurement.getConstellationType())
                            .put("state", measurement.getState())
                            .put("receivedSvTimeNanos", measurement.getReceivedSvTimeNanos())
                            .put("receivedSvTimeUncertaintyNanos", measurement.getReceivedSvTimeUncertaintyNanos())
                            .put("cn0DbHz", measurement.getCn0DbHz())
                            .put("pseudorangeRateMetersPerSecond", measurement.getPseudorangeRateMetersPerSecond())
                            .put("pseudorangeRateUncertaintyMetersPerSecond", measurement.getPseudorangeRateUncertaintyMetersPerSecond())
                            .put("accumulatedDeltaRangeState", measurement.getAccumulatedDeltaRangeState())
                            .put("accumulatedDeltaRangeMeters", measurement.getAccumulatedDeltaRangeMeters())
                            .put("accumulatedDeltaRangeUncertaintyMeters", measurement.getAccumulatedDeltaRangeUncertaintyMeters())
                            .put("multipathIndicator", measurement.getMultipathIndicator())
                            .put("hasCarrierFrequency", measurement.hasCarrierFrequencyHz())
                            .put("carrierFrequencyHz", measurement.hasCarrierFrequencyHz() ? measurement.getCarrierFrequencyHz() : 0);
                    measurements.put(item);
                }
                gnssClock = clockJson;
                gnssMeasurements = measurements;
            } catch (Exception ignored) { }
        }
    };

    public AndroidLocationBridge(Activity owner) {
        activity = owner;
        locations = owner.getSystemService(LocationManager.class);
        sensors = owner.getSystemService(SensorManager.class);
        rotation = sensors.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR);
        field = sensors.getDefaultSensor(Sensor.TYPE_MAGNETIC_FIELD);
        accelerometer = sensors.getDefaultSensor(Sensor.TYPE_ACCELEROMETER);
        gyroscope = sensors.getDefaultSensor(Sensor.TYPE_GYROSCOPE);
        gravity = sensors.getDefaultSensor(Sensor.TYPE_GRAVITY);
        linearAcceleration = sensors.getDefaultSensor(Sensor.TYPE_LINEAR_ACCELERATION);
        pressure = sensors.getDefaultSensor(Sensor.TYPE_PRESSURE);
        light = sensors.getDefaultSensor(Sensor.TYPE_LIGHT);
        try {
            locations.registerGnssStatusCallback(activity.getMainExecutor(), gnssCallback);
            gnssRegistered = true;
        } catch (SecurityException | IllegalArgumentException unavailable) { }
        try {
            locations.registerGnssMeasurementsCallback(activity.getMainExecutor(), measurementsCallback);
            gnssMeasurementsRegistered = true;
        } catch (SecurityException | IllegalArgumentException | UnsupportedOperationException unavailable) { }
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
                .put("compass", rotation != null && field != null)
                .put("motion", accelerometer != null || gyroscope != null || rotation != null)
                .put("altimeter", pressure != null)
                .put("light", light != null);
    }
    private void listen() {
        try (ServerSocket listener = new ServerSocket(37979, 16, InetAddress.getByName("127.0.0.1"))) {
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
        boolean location, compass, motion, altimeter;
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
                    if (action == 10 || action == 11) peer.motion = action == 10;
                    if (action == 12 || action == 13) peer.altimeter = action == 12;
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
            if (kind == 2 && !peer.location || kind == 4 && !peer.compass ||
                    kind == 5 && !peer.motion || kind == 6 && !peer.altimeter ||
                    kind == 7 && !peer.altimeter) continue;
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
    private static boolean accessorySource(Location value) {
        Bundle extras = value.getExtras();
        if (extras != null && extras.containsKey("isExternalAccessory"))
            return extras.getBoolean("isExternalAccessory", false);
        return !value.isMock();
    }
    private static int sourceCode(Location value) {
        String provider = value.getProvider();
        if (LocationManager.GPS_PROVIDER.equals(provider)) return 1;
        if (LocationManager.NETWORK_PROVIDER.equals(provider)) return 2;
        if (LocationManager.FUSED_PROVIDER.equals(provider)) return 3;
        if (LocationManager.PASSIVE_PROVIDER.equals(provider)) return 4;
        if (accessorySource(value)) return 5;
        return 0;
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
                value.getTime() / 1000.0, value.isMock() ? 1 : 0,
                accessorySource(value) ? 1 : 0, sourceCode(value)});
    }
    private JSONObject meta(Location value) throws Exception {
        JSONObject meta = new JSONObject();
        Bundle extras = value.getExtras();
        int used = gnssUsed, visible = gnssVisible, mask = gnssConstellations;
        double maxCn0 = gnssMaxCn0, meanCn0 = gnssMeanCn0;
        if (extras != null) {
            if (used == 0 && extras.containsKey("usedInFix")) used = extras.getInt("usedInFix", 0);
            if (visible == 0 && extras.containsKey("satellites")) visible = extras.getInt("satellites", 0);
            if (maxCn0 == 0 && extras.containsKey("maxCn0")) maxCn0 = extras.getDouble("maxCn0", 0);
            if (meanCn0 == 0 && extras.containsKey("meanCn0")) meanCn0 = extras.getDouble("meanCn0", 0);
        }
        meta.put("provider", value.getProvider() == null ? "" : value.getProvider());
        meta.put("source", sourceCode(value));
        meta.put("accessory", accessorySource(value) ? 1 : 0);
        meta.put("gnssVisible", visible);
        meta.put("gnssUsed", used);
        meta.put("gnssMaxCn0", maxCn0);
        meta.put("gnssMeanCn0", meanCn0);
        meta.put("gnssMask", mask);
        JSONArray satellites = gnssSatellites;
        if (satellites.length() > 0) meta.put("gnssSatellites", satellites);
        JSONArray measurements = gnssMeasurements;
        if (measurements != null) meta.put("gnssMeasurements", measurements);
        JSONObject clock = gnssClock;
        if (clock != null) meta.put("gnssClock", clock);
        return meta;
    }
    private void sendFix(Peer peer, Location value) {
        if (!foreground || authorization() != 4) return;
        try {
            JSONObject message = new JSONObject().put("kind", 2).put("fix", fix(value));
            message.put("meta", meta(value));
            peer.send(message);
        } catch (Exception error) { Log.i("AndroidLocation", "Fix delivery: " + error); }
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
    private final SensorEventListener motionListener = new SensorEventListener() {
        final float[] accel = new float[3], gyro = new float[3], mag = new float[3];
        final float[] grav = new float[3], linear = new float[3], quat = new float[4];
        final float[] matrix = new float[9], angles = new float[3];
        boolean haveAccel, haveGyro, haveMag, haveGrav, haveLinear, haveQuat;
        long lastEmit;
        @Override public void onSensorChanged(SensorEvent event) {
            if (!foreground || !motion) return;
            Sensor sensor = event.sensor;
            if (sensor == accelerometer) {
                for (int i = 0; i < 3; i++) accel[i] = (float)(event.values[i] / 9.80665);
                haveAccel = true;
            } else if (sensor == gyroscope) {
                for (int i = 0; i < 3; i++) gyro[i] = event.values[i];
                haveGyro = true;
            } else if (sensor == field) {
                for (int i = 0; i < 3; i++) mag[i] = event.values[i];
                haveMag = true;
            } else if (sensor == gravity) {
                for (int i = 0; i < 3; i++) grav[i] = (float)(event.values[i] / 9.80665);
                haveGrav = true;
            } else if (sensor == linearAcceleration) {
                for (int i = 0; i < 3; i++) linear[i] = (float)(event.values[i] / 9.80665);
                haveLinear = true;
            } else if (sensor == rotation) {
                int n = Math.min(4, event.values.length);
                for (int i = 0; i < n; i++) quat[i] = event.values[i];
                if (event.values.length == 3) { // rotation vector without w
                    float qx = event.values[0], qy = event.values[1], qz = event.values[2];
                    double qw = Math.sqrt(Math.max(0.0, 1.0 - qx * qx - qy * qy - qz * qz));
                    quat[0] = qx; quat[1] = qy; quat[2] = qz; quat[3] = (float)qw;
                }
                haveQuat = true;
            } else return;
            if (event.timestamp - lastEmit < 20_000_000L) return;
            lastEmit = event.timestamp;
            double gx = haveGrav ? grav[0] : 0, gy = haveGrav ? grav[1] : 0, gz = haveGrav ? grav[2] : 1;
            double lx = haveLinear ? linear[0] : (haveAccel ? accel[0] - gx : 0);
            double ly = haveLinear ? linear[1] : (haveAccel ? accel[1] - gy : 0);
            double lz = haveLinear ? linear[2] : (haveAccel ? accel[2] - gz : 0);
            double roll = 0, pitch = 0, yaw = 0;
            if (haveQuat) {
                SensorManager.getRotationMatrixFromVector(matrix, quat);
                SensorManager.getOrientation(matrix, angles);
                yaw = Math.toDegrees(angles[0]);
                pitch = Math.toDegrees(angles[1]);
                roll = Math.toDegrees(angles[2]);
            }
            double time = (System.currentTimeMillis() +
                    (event.timestamp - SystemClock.elapsedRealtimeNanos()) / 1_000_000.0) / 1000.0;
            double[] values = new double[] {
                    accel[0], accel[1], accel[2], gyro[0], gyro[1], gyro[2],
                    mag[0], mag[1], mag[2], gx, gy, gz, lx, ly, lz,
                    quat[0], quat[1], quat[2], haveQuat ? quat[3] : 1.0,
                    roll, pitch, yaw, time
            };
            try {
                JSONArray array = new JSONArray();
                for (double value : values) array.put(value);
                broadcast(new JSONObject().put("kind", 5).put("motion", array), 5);
            } catch (Exception error) { Log.i("AndroidLocation", "Motion: " + error); }
        }
        @Override public void onAccuracyChanged(Sensor sensor, int accuracy) { }
    };
    private final SensorEventListener altimeterListener = new SensorEventListener() {
        float baselinePressure = Float.NaN;
        long lastEmit;
        @Override public void onSensorChanged(SensorEvent event) {
            if (!foreground || !altimeter) return;
            if (event.timestamp - lastEmit < 100_000_000L) return;
            lastEmit = event.timestamp;
            double time = (System.currentTimeMillis() +
                    (event.timestamp - SystemClock.elapsedRealtimeNanos()) / 1_000_000.0) / 1000.0;
            try {
                if (event.sensor == pressure) {
                    float hPa = event.values[0];
                    if (Float.isNaN(baselinePressure)) baselinePressure = hPa;
                    double relative = 44330.0 * (1.0 - Math.pow(Math.max(0.01, hPa / baselinePressure), 1.0 / 5.25588));
                    JSONArray values = new JSONArray();
                    values.put(relative); values.put(hPa / 10.0); values.put(time);
                    broadcast(new JSONObject().put("kind", 6).put("altimeter", values), 6);
                } else if (event.sensor == light) {
                    JSONArray values = new JSONArray();
                    values.put((double)event.values[0]); values.put(time);
                    broadcast(new JSONObject().put("kind", 7).put("light", values), 7);
                }
            } catch (Exception error) { Log.i("AndroidLocation", "Altimeter: " + error); }
        }
        @Override public void onAccuracyChanged(Sensor sensor, int accuracy) { }
    };
    private void refresh() {
        if (closed) return;
        locations.removeUpdates(listener);
        sensors.unregisterListener(compass);
        sensors.unregisterListener(motionListener);
        sensors.unregisterListener(altimeterListener);
        updating = foreground && peers.stream().anyMatch(peer -> peer.location);
        heading = foreground && peers.stream().anyMatch(peer -> peer.compass);
        motion = foreground && peers.stream().anyMatch(peer -> peer.motion);
        altimeter = foreground && peers.stream().anyMatch(peer -> peer.altimeter);
        if (updating && authorization() == 4 && !permissionPending) {
            for (String provider : locations.getProviders(true)) {
                if (LocationManager.PASSIVE_PROVIDER.equals(provider)) continue;
                long interval = LocationManager.GPS_PROVIDER.equals(provider) ? 200 : 1000;
                try { locations.requestLocationUpdates(provider, interval, 0, listener); }
                catch (SecurityException | IllegalArgumentException unavailable) { }
            }
        }
        if (heading && rotation != null && field != null) {
            sensors.registerListener(compass, field, SensorManager.SENSOR_DELAY_UI);
            sensors.registerListener(compass, rotation, SensorManager.SENSOR_DELAY_UI);
        }
        if (motion) {
            if (accelerometer != null) sensors.registerListener(motionListener, accelerometer, SensorManager.SENSOR_DELAY_GAME);
            if (gyroscope != null) sensors.registerListener(motionListener, gyroscope, SensorManager.SENSOR_DELAY_GAME);
            if (field != null) sensors.registerListener(motionListener, field, SensorManager.SENSOR_DELAY_GAME);
            if (gravity != null) sensors.registerListener(motionListener, gravity, SensorManager.SENSOR_DELAY_GAME);
            if (linearAcceleration != null) sensors.registerListener(motionListener, linearAcceleration, SensorManager.SENSOR_DELAY_GAME);
            if (rotation != null) sensors.registerListener(motionListener, rotation, SensorManager.SENSOR_DELAY_GAME);
        }
        if (altimeter) {
            if (pressure != null) sensors.registerListener(altimeterListener, pressure, SensorManager.SENSOR_DELAY_NORMAL);
            if (light != null) sensors.registerListener(altimeterListener, light, SensorManager.SENSOR_DELAY_NORMAL);
        }
    }
    @Override public void close() {
        closed = true; locations.removeUpdates(listener);
        if (gnssRegistered) {
            try { locations.unregisterGnssStatusCallback(gnssCallback); } catch (Exception ignored) { }
            gnssRegistered = false;
        }
        sensors.unregisterListener(compass);
        sensors.unregisterListener(motionListener); sensors.unregisterListener(altimeterListener);
        try { if (server != null) server.close(); } catch (Exception ignored) { }
        for (Peer peer : peers) try { peer.socket.close(); } catch (Exception ignored) { }
        peers.clear();
        output.shutdownNow();
    }
}
