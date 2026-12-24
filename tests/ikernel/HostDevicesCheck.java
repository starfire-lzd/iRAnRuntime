// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

public final class HostDevicesCheck {
    private static final List<String> events = new ArrayList<>();

    private static final class Device implements HostDevice {
        final String name;
        RuntimeException startError, closeError;
        int starts, closes;
        Device(String name) { this.name = name; }
        @Override public void start() {
            starts++;
            events.add("start:" + name);
            if (startError != null) throw startError;
        }
        @Override public void close() {
            closes++;
            events.add("close:" + name);
            if (closeError != null) throw closeError;
        }
    }

    private static void check(boolean value) { if (!value) throw new AssertionError(events.toString()); }
    private static void order(String... expected) { check(events.equals(Arrays.asList(expected))); events.clear(); }

    private static void idempotentAndLateGrant() {
        HostDevices session = new HostDevices();
        Device panel = new Device("panel"), wifi = new Device("wifi"), bluetooth = new Device("bluetooth");
        session.start(panel);
        session.start(panel);
        session.start(wifi);
        Runnable grant = () -> session.start(bluetooth);
        grant.run();
        grant.run();
        session.close();
        session.close();
        grant.run();
        session.start(panel);
        check(panel.starts == 1 && panel.closes == 1 && wifi.closes == 1 && bluetooth.starts == 1 && bluetooth.closes == 1);
        order("start:panel", "start:wifi", "start:bluetooth", "close:bluetooth", "close:wifi", "close:panel");
    }

    private static void failedStart() {
        HostDevices session = new HostDevices();
        Device panel = new Device("panel"), wifi = new Device("wifi");
        RuntimeException failure = new IllegalStateException("wifi initialization failed after registration");
        wifi.startError = failure;
        session.start(panel);
        RuntimeException reported = null;
        try { session.start(wifi); } catch (RuntimeException error) { reported = error; }
        check(reported == failure && wifi.closes == 1 && panel.closes == 1);
        session.close();
        session.start(new Device("late"));
        order("start:panel", "start:wifi", "close:wifi", "close:panel");
    }

    private static void cleanupFailures() {
        HostDevices session = new HostDevices();
        Device panel = new Device("panel"), wifi = new Device("wifi"), bluetooth = new Device("bluetooth");
        RuntimeException launch = new IllegalStateException("bluetooth start");
        RuntimeException cleanup = new IllegalStateException("bluetooth close");
        bluetooth.startError = launch;
        bluetooth.closeError = cleanup;
        session.start(panel);
        session.start(wifi);
        RuntimeException reported = null;
        try { session.start(bluetooth); } catch (RuntimeException error) { reported = error; }
        check(reported == launch && Arrays.asList(reported.getSuppressed()).contains(cleanup));
        check(panel.closes == 1 && wifi.closes == 1 && bluetooth.closes == 1);
        session.close();
        order("start:panel", "start:wifi", "start:bluetooth", "close:bluetooth", "close:wifi", "close:panel");

        session = new HostDevices();
        panel = new Device("panel");
        wifi = new Device("wifi");
        wifi.closeError = cleanup;
        session.start(panel);
        session.start(wifi);
        reported = null;
        try { session.close(); } catch (RuntimeException error) { reported = error; }
        check(reported == cleanup && panel.closes == 1 && wifi.closes == 1);
        session.close();
        order("start:panel", "start:wifi", "close:wifi", "close:panel");
    }

    private static void recreate() {
        HostDevices oldSession = new HostDevices();
        Device oldPanel = new Device("old-panel"), oldWifi = new Device("old-wifi");
        Device delayedBluetooth = new Device("old-bluetooth");
        oldSession.start(oldPanel);
        oldSession.start(oldWifi);
        Runnable delayedGrant = () -> oldSession.start(delayedBluetooth);
        oldSession.close();
        HostDevices replacement = new HostDevices();
        Device newPanel = new Device("new-panel"), newWifi = new Device("new-wifi");
        replacement.start(newPanel);
        delayedGrant.run();
        replacement.start(newWifi);
        replacement.start(newWifi);
        replacement.close();
        check(delayedBluetooth.starts == 0 && oldPanel.closes == 1 && oldWifi.closes == 1);
        check(newPanel.starts == 1 && newWifi.starts == 1);
        order("start:old-panel", "start:old-wifi", "close:old-wifi", "close:old-panel",
                "start:new-panel", "start:new-wifi", "close:new-wifi", "close:new-panel");
    }

    public static void main(String[] args) {
        idempotentAndLateGrant();
        failedStart();
        cleanupFailures();
        recreate();
    }
}
