// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

interface HostDevice extends AutoCloseable {
    void start();
    @Override void close();
}
