# SPDX-License-Identifier: GPL-3.0-or-later
"""检查首个应用与重连目录同步的先后关系。"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

JAVA = Path(__file__).resolve().parents[2] / 'app/src/main/java/dev/iosruntime/ikernel'


@unittest.skipUnless(shutil.which('javac') and shutil.which('java'), '需要 JDK')
class CatalogRestoreTest(unittest.TestCase):
    def test_initial_target_precedes_other_apps_and_reconnect_checks_all(self):
        source = (JAVA / 'AppManager.java').read_text()
        restore = source[source.index('    void restore('):source.index('    private void synchronize(')]
        test = r'''
import java.util.*;
import java.util.concurrent.*;
public class Check {
    static final Object LOCK = new Object();
    static class RuntimeControl {}
    static class android {
        static class util {
            static class Log {
                static void w(String name, String detail, Exception e) { throw new AssertionError(e); }
            }
        }
    }
    final List<String> events = new ArrayList<>();
    final CountDownLatch finished = new CountDownLatch(1);
    boolean fail;
    void synchronize(RuntimeControl control, String id) throws Exception {
        events.add(id.isEmpty() ? "all" : id);
        if (fail) throw new Exception("failed");
        if (id.isEmpty()) finished.countDown();
    }
RESTORE
    void check(String id, boolean failure, String... expected) throws Exception {
        fail = failure;
        restore(new RuntimeControl(), id, error -> {
            events.add(error == null ? "ready" : "failed");
            if (error != null) finished.countDown();
        });
        if (!finished.await(3, TimeUnit.SECONDS)) throw new AssertionError("no completion");
        synchronized (LOCK) {
            if (!events.equals(Arrays.asList(expected))) throw new AssertionError(events);
        }
    }
    public static void main(String[] args) throws Exception {
        new Check().check("A", false, "A", "ready", "all");
        new Check().check(null, false, "all", "ready");
        new Check().check("A", true, "A", "failed");
    }
}
'''.replace('RESTORE', restore)
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder) / 'Check.java'
            file.write_text(test)
            subprocess.run(['javac', '-d', folder, str(file)], check=True)
            subprocess.run(['java', '-cp', folder, 'Check'], check=True, timeout=10)
