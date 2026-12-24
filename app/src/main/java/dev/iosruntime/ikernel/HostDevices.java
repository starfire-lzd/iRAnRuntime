// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import java.util.ArrayList;

// Activity callbacks register devices on the main thread, including late permission grants.
final class HostDevices implements AutoCloseable {
    private final ArrayList<HostDevice> started = new ArrayList<>();
    private boolean closed;

    void start(HostDevice device) {
        if (closed || started.contains(device)) return;
        started.add(device);
        try {
            device.start();
        } catch (RuntimeException error) {
            stopAll(error);
            throw error;
        }
    }

    @Override public void close() {
        RuntimeException failure = stopAll(null);
        if (failure != null) throw failure;
    }

    private RuntimeException stopAll(RuntimeException failure) {
        closed = true;
        while (!started.isEmpty()) {
            try {
                started.remove(started.size() - 1).close();
            } catch (RuntimeException error) {
                if (failure == null) failure = error;
                else failure.addSuppressed(error);
            }
        }
        return failure;
    }
}
