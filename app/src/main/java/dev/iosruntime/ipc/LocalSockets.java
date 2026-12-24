// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ipc;

import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import java.io.IOException;

/** Returns a connected socket to its owner, closing unsuccessful attempts. */
public final class LocalSockets {
    private LocalSockets() { }

    public static LocalSocket connect(LocalSocket socket, String name, LocalSocketAddress.Namespace namespace)
            throws IOException {
        try {
            socket.connect(new LocalSocketAddress(name, namespace));
            return socket;
        } catch (IOException | RuntimeException error) {
            try { socket.close(); } catch (IOException ignored) { }
            throw error;
        }
    }

    public static void close(LocalSocket socket) {
        try { socket.shutdownInput(); } catch (IOException ignored) { }
        try { socket.close(); } catch (IOException ignored) { }
    }
}
