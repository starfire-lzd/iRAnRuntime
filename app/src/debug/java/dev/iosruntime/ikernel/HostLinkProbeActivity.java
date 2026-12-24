// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;

/** Opens the normal viewer against a separate shell-owned diagnostic kernel. */
public final class HostLinkProbeActivity extends Activity {
    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        int port = getIntent().getIntExtra("tcp_port", 0);
        if (port < 1 || port > 65532) { finish(); return; }
        startService(new Intent(this, HostLinkProbeService.class).putExtra("tcp_port", port));
        Intent viewer = new Intent(this, NativePanelActivity.class);
        if (getIntent().getExtras() != null) viewer.putExtras(getIntent().getExtras());
        viewer.removeExtra("tcp_port");
        viewer.putExtra("panel_socket", new HostEndpoints(getFilesDir()).path("panel"));
        startActivity(viewer);
        finish();
    }
}
