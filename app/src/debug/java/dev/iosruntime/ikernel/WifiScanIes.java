// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.net.wifi.ScanResult;
import java.nio.ByteBuffer;
import java.util.List;

/** Packs complete beacon elements, reserving space for SSID and RSN first. */
final class WifiScanIes {
    final byte[] bytes = new byte[512];
    int length;
    int count;
    boolean rsn;

    static WifiScanIes encode(List<ScanResult.InformationElement> elements) {
        WifiScanIes out = new WifiScanIes();
        if (elements == null) return out;
        int total = 0;
        for (ScanResult.InformationElement ie : elements) {
            int size = ie.getBytes().remaining() + (ie.getId() == 255 ? 1 : 0);
            if (size <= 255) total += size + 2;
        }
        boolean prioritize = total > out.bytes.length;
        for (int pass = 0; pass < (prioritize ? 2 : 1); pass++) {
            for (ScanResult.InformationElement ie : elements) {
                int id = ie.getId();
                boolean key = id == 0 || id == 48;
                if ((prioritize && key != (pass == 0)) || id < 0 || id > 255) continue;
                ByteBuffer data = ie.getBytes().duplicate();
                int size = data.remaining() + (id == 255 ? 1 : 0);
                if (size > 255 || out.length + 2 + size > out.bytes.length) continue;
                int ext = id == 255 ? ie.getIdExt() : 0;
                if (ext < 0 || ext > 255) continue;
                out.bytes[out.length++] = (byte) id;
                out.bytes[out.length++] = (byte) size;
                if (id == 255) out.bytes[out.length++] = (byte) ext;
                int n = data.remaining();
                data.get(out.bytes, out.length, n);
                out.length += n;
                out.count++;
                out.rsn |= id == 48;
            }
        }
        return out;
    }
}
