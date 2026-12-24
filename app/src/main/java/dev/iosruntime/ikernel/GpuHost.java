// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;
import dev.iosruntime.ipc.LocalSockets;

import java.io.File;
import java.io.IOException;
import java.util.ArrayList;
import java.util.Arrays;

/** Owns the GPU process, driver selection and readiness of its seqpacket endpoint. */
final class GpuHost implements AutoCloseable {
    private static final String SOCKET = "androidruntime-gpu";
    static final String ADDRESS = "@" + SOCKET;
    private volatile boolean closed;
    private Process process;

    void start(File libs, File base, File scratch, boolean wireless) throws IOException, InterruptedException {
        File gpuDir = new File(base, "gpu-cache");
        gpuDir.mkdirs();
        boolean ready = false;
        // Adreno 740's system driver lacks the shader features required by metal2vulkan.
        boolean needsTurnip = wireless || "SM8550".equalsIgnoreCase(android.os.Build.SOC_MODEL);
        for (boolean turnip : needsTurnip ? new boolean[]{true} : new boolean[]{false, true}) {
            if (closed) return;
            ArrayList<String> args = new ArrayList<>(Arrays.asList(new File(libs, "libruntimegpu.so").getPath()));
            if (turnip) args.addAll(Arrays.asList("--env", "TU_DEBUG=",
                    "--env", "FD_DEV_FEATURES=enable_tp_ubwc_flag_hint=1", "--driver", libs.getPath()));
            args.addAll(Arrays.asList("--display", new File(libs, "libdisplayrelay.so").getPath(),
                    "--mode", wireless ? "1280x720" : "1170x2532", ADDRESS));
            ProcessBuilder builder = new ProcessBuilder(args).directory(gpuDir)
                    .redirectErrorStream(true).redirectOutput(new File(scratch, turnip ? "gpu-turnip.log" : "gpu.log"));
            builder.environment().put("LD_LIBRARY_PATH", libs.getPath());
            builder.environment().put("HOME", gpuDir.getPath());
            synchronized (this) {
                if (closed) return;
                process = builder.start();
            }
            for (int attempt = 0; attempt < 100 && process.isAlive(); attempt++) {
                if (closed) return;
                try (android.net.LocalSocket socket = LocalSockets.connect(
                        new android.net.LocalSocket(android.net.LocalSocket.SOCKET_SEQPACKET),
                        SOCKET, android.net.LocalSocketAddress.Namespace.ABSTRACT)) {
                    ready = true;
                    break;
                } catch (IOException pending) { Thread.sleep(100); }
            }
            if (ready) break;
            process.destroyForcibly();
            process.waitFor();
        }
        if (closed) return;
        if (!ready) throw new IOException("GPU host 未就绪，日志：" + scratch);
    }

    @Override public synchronized void close() {
        closed = true;
        if (process != null) process.destroyForcibly();
    }
}
