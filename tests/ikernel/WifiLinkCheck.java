// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.net.LocalSocket;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Collections;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

public final class WifiLinkCheck {
    private static void check(boolean value) { if (!value) throw new AssertionError(); }
    private static ByteBuffer wire(byte[] value) { return ByteBuffer.wrap(value).order(ByteOrder.LITTLE_ENDIAN); }
    private static byte[] command(int seq) {
        ByteBuffer out = ByteBuffer.allocate(124).order(ByteOrder.LITTLE_ENDIAN);
        out.putInt(0x43574449).putInt(seq).putInt(2).putInt(11);
        out.put((byte) 5).put((byte) 3).put(new byte[]{1, 2, 3, 4, 5, 6});
        out.put((byte) 11).put(new byte[3]);
        out.put(Arrays.copyOf("CarAP".getBytes(StandardCharsets.UTF_8), 32));
        out.put(Arrays.copyOf("password123".getBytes(StandardCharsets.UTF_8), 64));
        return out.array();
    }

    private static void codecs() {
        WifiCodec.Command command = WifiCodec.command(command(7));
        check(command.sequence == 7 && command.operation == 2 && command.argument == 11);
        check(command.ssid.equals("CarAP") && command.passphrase.equals("password123") && command.security == 3);
        check(Arrays.equals(command.bssid, new byte[]{1, 2, 3, 4, 5, 6}));
        byte[] invalid = command(8);
        invalid[0] = 0;
        check(WifiCodec.command(invalid) == null);
        invalid = command(8);
        invalid[16] = (byte) 255;
        invalid[24] = (byte) 255;
        command = WifiCodec.command(invalid);
        check(command.ssid.length() == 32 && command.passphrase.length() == 64 && command.browseType == null);

        WifiCodec.NetworkReport network = new WifiCodec.NetworkReport();
        network.powered = network.associated = true;
        network.rssi = -62;
        network.frequency = 5620;
        network.linkSpeed = 573;
        network.ipv4 = 0x1403a8c0;
        network.mask = 0x00ffffff;
        network.gateway = 0x0103a8c0;
        network.ssid = Arrays.copyOf("CarAP".getBytes(StandardCharsets.UTF_8), 32);
        network.bssid = new byte[]{1, 2, 3, 4, 5, 6};
        network.security = 3;
        network.interfaceFlags = (17 << 8) | 2;
        network.p2pFlags = 5;
        byte[] route = wire(new byte[16]).putInt(1).putInt(2).putInt(3).putInt(4).array();
        byte[] report = WifiCodec.network(network, route);
        check(report.length == 104 && wire(report).getInt() == 0x4e574449);
        check(wire(report).getInt(12) == -62 && wire(report).getInt(36) == 5);
        check(wire(report).getInt(80) == ((17 << 8) | 2) && wire(report).getInt(84) == 5);
        check(Arrays.equals(Arrays.copyOfRange(report, 88, 104), route));

        WifiCodec.ScanEntry scan = new WifiCodec.ScanEntry();
        scan.ssid = "扫描";
        scan.bssid = network.bssid;
        scan.ies = new byte[512];
        scan.ies[0] = 48;
        scan.ieLength = 4;
        scan.rssi = -50;
        scan.frequency = 2437;
        scan.security = 3;
        scan.observedMicros = 10000000;
        scan.sampledBootNanos = 12000000000L;
        byte[] scans = WifiCodec.scan(9, Arrays.asList(scan, scan));
        check(scans.length == 12 + 2 * 580 && wire(scans).getInt() == 0x54574449);
        check(wire(scans).getInt(4) == 9 && wire(scans).getInt(8) == 2);
        check(scans[23] == 6 && wire(scans).getShort(62) == 4 && scans[64] == 48);
        check(wire(scans).getLong(576) == 10000000 && wire(scans).getLong(584) == 12000000000L);
        check(wire(scans).getInt(592) == -50);
        check(WifiCodec.scan(3, Collections.emptyList()).length == 12);
        check(wire(WifiCodec.joinResult(7, true)).getInt(8) == 1);
        check(wire(WifiCodec.joinResult(7, false)).getInt(8) == 2);

        WifiCodec.P2pReport p2p = new WifiCodec.P2pReport();
        p2p.flags = 3;
        p2p.ssid = "DIRECT-Car";
        p2p.passphrase = "password";
        p2p.interfaceName = "p2p-wlan0-0";
        p2p.frequency = 5180;
        p2p.peerCount = 2;
        byte[] group = WifiCodec.p2p(p2p);
        check(group.length == 144 && wire(group).getInt() == 0x50574449);
        check(wire(group).getInt(120) == 5180 && wire(group).getInt(124) == 2 && group[143] == 0);
        WifiCodec.DiscoveryEntry discovery = new WifiCodec.DiscoveryEntry();
        discovery.host = "Apple-TV.local";
        discovery.name = "Apple TV";
        discovery.type = "_airplay._tcp";
        discovery.ipv4 = 0x0100007f;
        discovery.port = 7000;
        byte[] services = WifiCodec.discovery(6, Collections.singletonList(discovery));
        check(services.length == 260 && wire(services).getInt() == 0x44574449);
        check(wire(services).getInt(252) == 0x0100007f && wire(services).getShort(256) == 7000);
    }

    private static void await(java.util.function.BooleanSupplier ready) throws Exception {
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(3);
        while (!ready.getAsBoolean() && System.nanoTime() < deadline) Thread.sleep(5);
        check(ready.getAsBoolean());
    }

    private static final class Endpoint implements WifiLink.Endpoint {
        final WifiLink link;
        final int operation;
        final java.util.List<Integer> sequences = new java.util.concurrent.CopyOnWriteArrayList<>();
        final AtomicInteger connections = new AtomicInteger();
        Endpoint(WifiLink link, int operation) { this.link = link; this.operation = operation; }
        public boolean accepts(int operation) { return this.operation == operation; }
        public void connected() throws IOException {
            connections.incrementAndGet();
            link.send(WifiCodec.joinResult(operation, true));
        }
        public void command(WifiCodec.Command command) { sequences.add(command.sequence); }
    }

    private static byte[] command(int sequence, int operation) {
        byte[] message = command(sequence);
        wire(message).putInt(8, operation);
        return message;
    }

    private static void reconnect() throws Exception {
        LocalSocket.path = "/private/runtime/wifi.sock";
        LocalSocket.input.add(new byte[0]);
        LocalSocket.input.add(new byte[0]);
        WifiLink link = new WifiLink(LocalSocket.path);
        Endpoint radio = new Endpoint(link, 1), p2p = new Endpoint(link, 6), discovery = new Endpoint(link, 12);
        try {
            link.register(radio);
            link.register(p2p);
            link.register(discovery);
            link.register(radio);
            await(() -> radio.connections.get() == 1 && p2p.connections.get() == 1 && discovery.connections.get() == 1);
            check(LocalSocket.sessions.size() == 1);
            LocalSocket first = LocalSocket.sessions.get(0);
            byte[] joined = new byte[3 * 124];
            System.arraycopy(command(5, 1), 0, joined, 0, 124);
            System.arraycopy(command(6, 6), 0, joined, 124, 124);
            System.arraycopy(command(7, 12), 0, joined, 248, 124);
            first.feed(joined);
            await(() -> radio.sequences.size() == 1 && p2p.sequences.size() == 1 && discovery.sequences.size() == 1);
            check(radio.sequences.get(0) == 5 && p2p.sequences.get(0) == 6 && discovery.sequences.get(0) == 7);
            CountDownLatch timer = new CountDownLatch(1);
            link.schedule(radio, timer::countDown, 10);
            check(timer.await(1, TimeUnit.SECONDS));

            AtomicInteger staleTimer = new AtomicInteger();
            link.schedule(p2p, staleTimer::incrementAndGet, 80);
            link.unregister(p2p);
            check(!first.closed);
            first.feed(command(8, 6));
            first.feed(command(9, 12));
            await(() -> discovery.sequences.size() == 2);
            check(p2p.sequences.size() == 1);
            link.register(p2p);
            await(() -> p2p.connections.get() == 2);
            CountDownLatch afterOldTimer = new CountDownLatch(1);
            link.schedule(discovery, afterOldTimer::countDown, 100);
            check(afterOldTimer.await(1, TimeUnit.SECONDS) && staleTimer.get() == 0);
            check(LocalSocket.sessions.size() == 1);

            first.feed(Arrays.copyOf(command(99, 1), 20));
            first.end();
            await(() -> LocalSocket.sessions.size() == 2 && radio.connections.get() == 2 && discovery.connections.get() == 2 && p2p.connections.get() == 3);
            LocalSocket second = LocalSocket.sessions.get(1);
            second.feed(command(10, 1));
            second.feed(command(11, 12));
            await(() -> radio.sequences.size() == 2 && discovery.sequences.size() == 3);
            check(radio.sequences.get(1) == 10 && discovery.sequences.get(2) == 11);
            link.unregister(radio);
            link.unregister(p2p);
            check(!second.closed);
            second.feed(command(12, 12));
            await(() -> discovery.sequences.size() == 4);
            link.unregister(discovery);
            await(() -> second.closed && second.shutdown);
            check(!link.send(new byte[12]));
            for (LocalSocket socket : LocalSocket.sessions) check(socket.closed && socket.output.size() % 12 == 0);
        } finally { link.close(); }
    }

    public static void main(String[] args) throws Exception {
        codecs();
        reconnect();
    }
}
