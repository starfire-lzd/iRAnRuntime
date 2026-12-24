# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import json
import os
import shutil
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
SOURCE = REPO / "app/src/debug/java/dev/iosruntime/ikernel/HostActivity.java"
SDK = Path(os.environ.get("ANDROID_HOME", Path.home() / "Library/Android/sdk"))
ANDROID_JARS = sorted(SDK.glob("platforms/*/android.jar"))


class DebugHostActivity(unittest.TestCase):
    @unittest.skipUnless(ANDROID_JARS and shutil.which("javac") and shutil.which("java"),
                         "requires Android SDK and JDK")
    def test_current_manager_probe_arguments(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            package = directory / "dev/iosruntime/ikernel"
            package.mkdir(parents=True)
            dependencies = package / "DebugHostDependencies.java"
            dependencies.write_text('''package dev.iosruntime.ikernel;
import android.content.Context;
import android.app.Activity;
import java.io.*;
import java.util.List;
class RuntimeStorage { static File base(Context context) { return context.getFilesDir(); } }
class RuntimeAssets {
    static void install(Context context, File base, java.util.function.Consumer<String> progress)
        throws IOException, org.json.JSONException, android.system.ErrnoException { }
}
abstract class AndroidTrustService extends android.app.Service { }
class AndroidLocationBridge {
    static final int PERMISSION_REQUEST = 47;
    AndroidLocationBridge(Activity activity) { }
    static boolean hasBarometer(Activity activity) { return false; }
    void start() { } void close() { } void bind(Activity a) { } void resume(Activity a) { } void pause(Activity a) { } void permissionResult() { }
}
class VideoDecoderLink {
    static VideoDecoderLink forBoot(File base, List<String> args, boolean wireless) throws IOException { return null; }
    void close() { }
}
class GpuHost {
    static final String ADDRESS = "@debug-gpu";
    void start(File libs, File base, File scratch, boolean wireless) throws IOException, InterruptedException { }
    void close() { }
}
''')
            harness = package / "DebugHostArguments.java"
            harness.write_text('''package dev.iosruntime.ikernel;
import java.util.Arrays;
import java.io.File;
public class DebugHostArguments {
    public static void main(String[] args) {
        String manager = "/usr/local/bin/runtime-manager";
        if (!HostActivity.managerArguments(null, false, null).equals(Arrays.asList(
                manager, "--probe-exec", manager, "--bootstrap-probe"))) throw new AssertionError("bootstrap");
        if (!HostActivity.managerArguments(null, true, null).equals(Arrays.asList(
                manager, "--probe-exec", "/usr/local/bin/RuntimeRender", "--require-pixels"))) throw new AssertionError("render");
        if (!HostActivity.managerArguments("dev.iosruntime.probe.multi", false, null).equals(Arrays.asList(
                manager, "--probe-app", "dev.iosruntime.probe.multi"))) throw new AssertionError("application");
        if (!HostActivity.managerArguments(null, false, "native-location").equals(Arrays.asList(
                manager, "--probe-exec", "/usr/local/bin/native-location"))) throw new AssertionError("native location");
        if (!HostActivity.managerArguments(null, false, "native-motion").equals(Arrays.asList(
                manager, "--probe-exec", "/usr/local/bin/native-motion"))) throw new AssertionError("native motion");
        if (!HostActivity.linkArguments(new File("/runtime"), "native-motion").equals(Arrays.asList(
                "--panel-socket", "/runtime/root/private/var/tmp/hl-panel", "--panel", "1170x2532", "--panel-scale", "3")))
            throw new AssertionError("native HID panel");
        if (!HostActivity.linkArguments(new File("/runtime"), "native-location").equals(Arrays.asList("--panel-port", "0")))
            throw new AssertionError("location does not require HID display");
    }
}
''')
            jar = ANDROID_JARS[-1]
            subprocess.run(["javac", "-encoding", "UTF-8", "-classpath", str(jar), "-d", str(directory),
                            str(SOURCE), str(REPO / "app/src/main/java/dev/iosruntime/ikernel/HostEndpoints.java"), str(dependencies), str(harness)], check=True, capture_output=True, text=True)
            subprocess.run(["java", "-classpath", os.pathsep.join((str(directory), str(jar))),
                            "dev.iosruntime.ikernel.DebugHostArguments"], check=True, capture_output=True, text=True)

    def test_launcher_records_group_and_executes_arguments(self):
        source = SOURCE.read_text()
        literal = next(line.strip().removesuffix(",") for line in source.splitlines() if '"printf' in line)
        script = json.loads(literal)
        with tempfile.TemporaryDirectory() as temporary:
            group = Path(temporary) / "process group"
            result = subprocess.run(["/bin/sh", "-c", script, "host", str(group),
                                     "/bin/sh", "-c", "printf '%s' \"$1\"", "probe", "two words"],
                                    check=True, capture_output=True, text=True)
            self.assertEqual(result.stdout, "two words")
            self.assertTrue(group.read_text().strip().isdigit())

    def test_reuses_bundled_runtime_and_debug_assets(self):
        source = SOURCE.read_text()
        self.assertNotIn("libRuntimeApplication.dylib", source)
        self.assertIn("RuntimeAssets.install(this, base", source)
        self.assertIn("RuntimeStorage.base(this)", source)
        self.assertIn('installGuestAsset(root, MANAGER, "RuntimeManager")', source)
        self.assertIn('installGuestAsset(root, SERVICES, "RuntimeServices")', source)
        self.assertIn('installGuestAsset(root, RENDER, "RuntimeRender")', source)
        self.assertIn('installGuestAsset(root, NATIVE_LOCATION, "NativeLocation")', source)
        self.assertIn('if (bundle != null || nativeProbe != null) {', source)
        self.assertIn('String probe = intent.getStringExtra("probe")', source)
        self.assertIn('!"native-location".equals(probe) && !"native-motion".equals(probe)', source)
        self.assertIn('installGuestAsset(root, NATIVE_MOTION, "NativeMotion")', source)
        self.assertIn('boolean graphics = bundle != null || render || "native-motion".equals(nativeProbe)', source)
        self.assertIn('command.addAll(linkArguments(base, nativeProbe))', source)
        self.assertIn('intent.removeExtra("probe")', source)
        self.assertIn('locationBridge.start()', source)
        self.assertIn('locationBridge.resume(this)', source)
        self.assertIn('locationBridge.pause(this)', source)
        self.assertIn('locationBridge.close()', source)
        for obsolete in ('"--provider"', '"--provider-no-args"', '"--app-env"', '"--app"',
                         '"--self-test"', 'RuntimeTrust', 'iosruntime-ikernel/root'):
            self.assertNotIn(obsolete, source)
