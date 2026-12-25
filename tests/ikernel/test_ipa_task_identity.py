# SPDX-License-Identifier: GPL-3.0-or-later
"""验证安装身份、旧入口失效与面板重建登记查询。"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
JAVA = ROOT / 'app/src/main/java/dev/iosruntime/ikernel'


def method(source, signature):
    start = source.index(signature)
    brace = source.index('{', start)
    depth = 1
    end = brace + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


@unittest.skipUnless(shutil.which('javac') and shutil.which('java'), '需要 JDK')
class TaskIdentityTest(unittest.TestCase):
    def test_resolver_and_panel_use_current_installation(self):
        task = (JAVA / 'IpaTaskActivity.java').read_text()
        panel = (JAVA / 'NativePanelActivity.java').read_text()
        install = (JAVA / 'AppManager.java').read_text()
        data_uuid = next(line.strip() for line in install.splitlines() if 'String dataUuid =' in line)
        harness = r'''
import java.io.File;
import java.util.*;
class Check {
    static class Context {}
    static class JSONObject {
        final Map<String, String> values = new HashMap<>();
        JSONObject(String id, String container) { values.put("id", id); values.put("container", container); }
        String optString(String key) { return values.getOrDefault(key, ""); }
        String getString(String key) { return values.get(key); }
    }
    static class Uri {
        String scheme, authority, path;
        String getScheme() { return scheme; }
        String getAuthority() { return authority; }
        public boolean equals(Object other) {
            if (!(other instanceof Uri)) return false;
            Uri u = (Uri) other;
            return Objects.equals(scheme, u.scheme) && Objects.equals(authority, u.authority) && Objects.equals(path, u.path);
        }
        static class Builder {
            Uri uri = new Uri();
            Builder scheme(String s) { uri.scheme = s; return this; }
            Builder authority(String s) { uri.authority = s; return this; }
            Builder appendPath(String s) { uri.path = s; return this; }
            Uri build() { return uri; }
        }
    }
    static class AppManager {
        static List<JSONObject> entries = new ArrayList<>();
        AppManager(Context context) {}
        List<JSONObject> list() { return entries; }
    }
KEY
URI
RESOLVE
    static String uuid() { return "NEW"; }
    static String installation(JSONObject previous) {
DATA_UUID
        return dataUuid;
    }
    static class Intent {
        Uri uri;
        String bundle = "stale.bundle";
        Uri getData() { return uri; }
        Class<?> component = IpaTaskActivity.class;
        Intent getComponent() { return this; }
        String getClassName() { return component.getName(); }
        void putExtra(String key, String value) { bundle = value; }
    }
    static class android {
        static class util {
            static class Log { static void w(String tag, String message, Object... args) { throw new AssertionError(message); } }
        }
        static class widget {
            static class Toast {
                static int LENGTH_LONG;
                static Toast makeText(Object c, String s, int n) { return new Toast(); }
                void show() {}
            }
        }
    }
    static class IpaTaskActivity {
        static JSONObject resolve(Context c, Uri uri) throws Exception { return Check.resolve(c, uri); }
    }
    static class NativePanelActivity { static void refreshRuntime() {} }
    static class Service extends Context {
        boolean stopping, wireless, initialLaunch = true;
        String initialBundle = "A", bundleId, removed;
        Service session = this, control = this;
        void stateChanged() {}
        void removeTask(String id, java.util.function.Consumer<String> done) {
            removed = id;
            done.accept(null);
        }
REMOVAL
    }
    static class Panel extends Context {
        Intent intent = new Intent();
        boolean removed;
        Intent getIntent() { return intent; }
        void finishAndRemoveTask() { removed = true; }
RESTORE
    }
    static void require(boolean ok) { if (!ok) throw new AssertionError(); }
    public static void main(String[] args) throws Exception {
        Context context = new Context();
        JSONObject original = new JSONObject("A", "/data/OLD");
        AppManager.entries.add(original);
        Uri entry = uri(original);
        require(resolve(context, entry) == original);
        require(installation(original).equals("OLD"));
        JSONObject upgraded = new JSONObject("A", "/data/" + installation(original));
        AppManager.entries.set(0, upgraded);
        require(resolve(context, entry) == upgraded);
        Panel panel = new Panel(); panel.intent.uri = entry;
        require(panel.restoreInstallation() && panel.intent.bundle.equals("A"));
        Service service = new Service();
        service.onTaskRemoved(panel.intent);
        require(service.initialBundle == null && service.removed == null);
        service.initialLaunch = false;
        service.bundleId = "B";
        panel.intent.component = Panel.class;
        service.onTaskRemoved(panel.intent);
        require(service.removed == null);
        panel.intent.component = IpaTaskActivity.class;
        service.onTaskRemoved(panel.intent);
        require("A".equals(service.removed) && "B".equals(service.bundleId));
        service.removed = null;
        AppManager.entries.clear();
        require(resolve(context, entry) == null);
        require(!panel.restoreInstallation() && panel.removed);
        JSONObject reinstalled = new JSONObject("A", "/data/" + installation(null));
        AppManager.entries.add(reinstalled);
        require(resolve(context, entry) == null);
        require(resolve(context, uri(reinstalled)) == reinstalled);
        service.onTaskRemoved(panel.intent);
        require(service.removed == null);
        require(resolve(context, null) == null);
        Panel diagnostic = new Panel();
        require(diagnostic.restoreInstallation() && diagnostic.intent.bundle.equals("stale.bundle"));
        diagnostic.intent.uri = new Uri.Builder().scheme("content").authority("file").appendPath("probe").build();
        require(diagnostic.restoreInstallation() && !diagnostic.removed);
    }
}
'''
        for token, signature in [('KEY', 'private static String key('),
                                 ('URI', 'private static Uri uri('),
                                 ('RESOLVE', 'static JSONObject resolve(')]:
            harness = harness.replace(token, method(task, signature))
        removal = method((JAVA / 'RuntimeService.java').read_text(), 'public void onTaskRemoved(')
        harness = harness.replace('REMOVAL', removal.replace('org.json.JSONObject', 'JSONObject'))
        restore = method(panel, 'private boolean restoreInstallation(')
        harness = harness.replace('RESTORE', restore.replace('android.net.Uri', 'Uri').replace('org.json.JSONObject', 'JSONObject'))
        harness = harness.replace('DATA_UUID', data_uuid)
        directory = ROOT / 'build/display-task'
        directory.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=directory) as folder:
            source = Path(folder) / 'Check.java'
            source.write_text(harness)
            subprocess.run(['javac', '-d', folder, source], check=True)
            subprocess.run(['java', '-cp', folder, 'Check'], check=True, timeout=10)

    def test_document_uri_survives_panel_handoff_and_recreation_activates_target(self):
        task = (JAVA / 'IpaTaskActivity.java').read_text()
        panel = (JAVA / 'NativePanelActivity.java').read_text()
        self.assertIn('.setData(getIntent().getData())', method(task, 'private void showPanel('))
        create = method(panel, 'public void onCreate(')
        self.assertLess(create.index('restoreInstallation()'), create.index('NativePanelActivity previous'))
        self.assertIn('if (bundled && existingRuntime) {', create)
        self.assertNotIn('bundled && existingRuntime && state == null', create)
        self.assertIn('restoreInstallation()', method(panel, '@Override protected void onResume('))
