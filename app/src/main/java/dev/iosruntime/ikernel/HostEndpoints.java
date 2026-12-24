// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import java.io.File;

final class HostEndpoints {
    private final File directory;

    HostEndpoints(File base) {
        directory = new File(base, "root/private/var/tmp");
    }

    File endpoint(String name) {
        return new File(directory, "hl-" + name);
    }

    String path(String name) {
        return endpoint(name).getPath();
    }
}
