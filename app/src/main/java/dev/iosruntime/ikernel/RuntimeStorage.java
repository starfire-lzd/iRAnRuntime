// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.content.Context;
import android.content.SharedPreferences;
import java.io.File;

final class RuntimeStorage {
    private RuntimeStorage() {}

    static File base(Context context) {
        return new File(context.getFilesDir(), "runtime");
    }

    static SharedPreferences settings(Context context) {
        return context.getSharedPreferences("runtime", Context.MODE_PRIVATE);
    }
}
