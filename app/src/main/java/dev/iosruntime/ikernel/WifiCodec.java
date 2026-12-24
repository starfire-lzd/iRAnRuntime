// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.List;

/** Wi-Fi host-link message layout, independent of Android radio APIs. */
final class WifiCodec {
    static final int COMMAND_SIZE = HostLinkProtocol.WIFI_COMMAND_MIN_BYTES;
    static final int MAX_SCAN_RESULTS = 64;
    static final int MAX_DISCOVERY_RESULTS = 16;

    static final class Command {
        int sequence, operation, argument, security;
        byte[] bssid;
        String ssid, passphrase, browseType;
    }

    static Command command(byte[] raw) {
        HostLinkProtocol.WifiCommand input;
        try { input = HostLinkProtocol.readWifiCommand(raw, 0, raw.length); }
        catch (IllegalArgumentException invalid) { return null; }
        Command result = new Command();
        result.sequence = input.sequence;
        result.operation = input.operation;
        result.argument = input.argument;
        result.security = input.security;
        result.bssid = input.bssid;
        result.ssid = new String(input.ssid, 0, Math.min(input.ssidLength, 32), StandardCharsets.UTF_8);
        result.passphrase = new String(input.passphrase, 0, Math.min(input.passphraseLength, 64), StandardCharsets.UTF_8);
        if (input.ssidLength > 0 && input.ssidLength <= 32)
            result.browseType = new String(input.ssid, 0, input.ssidLength, StandardCharsets.US_ASCII);
        return result;
    }

    static final class NetworkReport {
        boolean powered, associated;
        int rssi, frequency, linkSpeed, ipv4, mask, gateway, security, interfaceFlags, p2pFlags;
        byte[] ssid, bssid;
    }

    static byte[] network(NetworkReport report, byte[] defaultRoute) {
        HostLinkProtocol.WifiNetwork out = new HostLinkProtocol.WifiNetwork();
        out.magic = HostLinkProtocol.WIFI_NETWORK_MAGIC;
        out.powered = report.powered ? 1 : 0;
        out.associated = report.associated ? 1 : 0;
        out.rssi = report.rssi;
        out.frequency = report.frequency;
        out.linkSpeed = report.linkSpeed;
        out.ipv4 = report.ipv4;
        out.mask = report.mask;
        out.gateway = report.gateway;
        while (out.ssidLength < report.ssid.length && report.ssid[out.ssidLength] != 0) out.ssidLength++;
        out.ssid = report.ssid;
        out.bssid = report.bssid;
        out.security = report.security;
        out.interfaceFlags = report.interfaceFlags;
        out.p2pFlags = report.p2pFlags;
        ByteBuffer route = ByteBuffer.wrap(defaultRoute).order(ByteOrder.LITTLE_ENDIAN);
        out.defaultIpv4 = route.getInt();
        out.defaultMask = route.getInt();
        out.defaultGateway = route.getInt();
        out.defaultFlags = route.getInt();
        return HostLinkProtocol.writeWifiNetwork(out);
    }

    static final class ScanEntry {
        int rssi, frequency, security, ieLength;
        String ssid;
        byte[] bssid, ies;
        long observedMicros, sampledBootNanos;
    }

    static byte[] scan(int sequence, List<ScanEntry> entries) {
        int count = Math.min(entries.size(), MAX_SCAN_RESULTS);
        HostLinkProtocol.WifiTimedScanHeader header = new HostLinkProtocol.WifiTimedScanHeader();
        header.magic = HostLinkProtocol.WIFI_TIMED_SCAN_MAGIC;
        header.sequence = sequence;
        header.count = count;
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        append(output, HostLinkProtocol.writeWifiTimedScanHeader(header));
        for (int i = 0; i < count; i++) {
            ScanEntry entry = entries.get(i);
            HostLinkProtocol.WifiScanEntry out = new HostLinkProtocol.WifiScanEntry();
            byte[] ssid = entry.ssid.getBytes(StandardCharsets.UTF_8);
            out.rssi = entry.rssi;
            out.frequency = entry.frequency;
            out.security = entry.security;
            out.ssidLength = Math.min(ssid.length, 32);
            out.ssid = java.util.Arrays.copyOf(ssid, 32);
            out.bssid = entry.bssid;
            out.ieLength = entry.ieLength;
            out.ies = entry.ies;
            out.observedMicros = entry.observedMicros;
            out.sampledBootNanos = entry.sampledBootNanos;
            append(output, HostLinkProtocol.writeWifiScanEntry(out));
        }
        return output.toByteArray();
    }

    static byte[] joinResult(int sequence, boolean available) {
        HostLinkProtocol.WifiJoinResult result = new HostLinkProtocol.WifiJoinResult();
        result.magic = HostLinkProtocol.WIFI_JOIN_RESULT_MAGIC;
        result.sequence = sequence;
        result.result = available ? 1 : 2;
        return HostLinkProtocol.writeWifiJoinResult(result);
    }

    static final class P2pReport {
        int flags, frequency, peerCount;
        String ssid, passphrase, interfaceName;
        byte[] ownerMac, clientMac;
    }

    static byte[] p2p(P2pReport report) {
        HostLinkProtocol.WifiP2p out = new HostLinkProtocol.WifiP2p();
        out.magic = HostLinkProtocol.WIFI_P2P_MAGIC;
        out.flags = report.flags;
        byte[] ssid = report.ssid.getBytes(StandardCharsets.UTF_8);
        out.ssidLength = Math.min(ssid.length, 32);
        out.ssid = java.util.Arrays.copyOf(ssid, 32);
        out.passphrase = java.util.Arrays.copyOf(report.passphrase.getBytes(StandardCharsets.UTF_8), 64);
        out.ownerMac = report.ownerMac == null ? new byte[6] : report.ownerMac;
        out.clientMac = report.clientMac == null ? new byte[6] : report.clientMac;
        out.frequency = report.frequency;
        out.peerCount = report.peerCount;
        out.interfaceName = fixedUtf8(report.interfaceName, 16);
        return HostLinkProtocol.writeWifiP2p(out);
    }

    static final class DiscoveryEntry {
        String host, name, type;
        int ipv4, port;
    }

    static byte[] discovery(int sequence, List<DiscoveryEntry> entries) {
        int count = Math.min(entries.size(), MAX_DISCOVERY_RESULTS);
        HostLinkProtocol.WifiDiscoveryHeader header = new HostLinkProtocol.WifiDiscoveryHeader();
        header.magic = HostLinkProtocol.WIFI_DISCOVERY_MAGIC;
        header.sequence = sequence;
        header.count = count;
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        append(output, HostLinkProtocol.writeWifiDiscoveryHeader(header));
        for (int i = 0; i < count; i++) {
            DiscoveryEntry entry = entries.get(i);
            HostLinkProtocol.WifiDiscoveryEntry out = new HostLinkProtocol.WifiDiscoveryEntry();
            out.host = fixedUtf8(entry.host, 128);
            out.name = fixedUtf8(entry.name, 64);
            out.type = fixedUtf8(entry.type, 48);
            out.ipv4 = entry.ipv4;
            out.port = entry.port;
            append(output, HostLinkProtocol.writeWifiDiscoveryEntry(out));
        }
        return output.toByteArray();
    }

    private static void append(ByteArrayOutputStream output, byte[] bytes) {
        output.write(bytes, 0, bytes.length);
    }

    private static byte[] fixedUtf8(String value, int size) {
        byte[] field = new byte[size];
        if (value != null) {
            byte[] raw = value.getBytes(StandardCharsets.UTF_8);
            System.arraycopy(raw, 0, field, 0, Math.min(raw.length, size - 1));
        }
        return field;
    }
}
