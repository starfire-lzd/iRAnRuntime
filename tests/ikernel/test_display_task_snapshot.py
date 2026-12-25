# SPDX-License-Identifier: GPL-3.0-or-later
"""任务暂停后保留最后一帧，恢复时更新显示几何。"""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


def function(source, signature):
    start = source.index(signature)
    brace = source.index('{', start)
    end, depth = brace + 1, 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


class TaskSnapshotTest(unittest.TestCase):
    def test_paused_geometry_callbacks_preserve_last_frame(self):
        source = (ROOT / 'app/src/main/java/dev/iosruntime/ikernel/NativePanelActivity.java').read_text()
        method = function(source, '        void updateGeometry() {')
        harness = r'''
import java.util.List;
public class TaskSnapshotHarness {
    boolean stopped, resumed = true, powered = true, switchingApplication;
    Bounds bounds = new Bounds();
    static class Bounds {
        boolean empty;
        void setEmpty() { empty = true; }
        void set(int left, int top, int right, int bottom) { empty = false; }
    }
    static class android { static class graphics { static class Rect {
        Rect(int left, int top, int right, int bottom) {}
    } } }
    static class Metrics { float density = 1; }
    static class Resources { Metrics getDisplayMetrics() { return new Metrics(); } }
    Resources getResources() { return new Resources(); }
    int getWidth() { return 100; }
    int getHeight() { return 200; }
    void setSystemGestureExclusionRects(List<android.graphics.Rect> rects) {}
    static class DisplayLink {
        static long size = (100L << 32) | 200L;
        static int changes;
        static boolean visible;
        static long frameSizeNative() { return size; }
        static void setPanel(int left, int top, int width, int height, boolean on) {
            ++changes;
            visible = on;
        }
    }
METHOD
    public static void main(String[] args) {
        TaskSnapshotHarness panel = new TaskSnapshotHarness();
        panel.updateGeometry();
        assert DisplayLink.changes == 1 && DisplayLink.visible;
        panel.resumed = false;
        DisplayLink.size = 0;
        panel.updateGeometry();
        assert DisplayLink.changes == 1 && DisplayLink.visible && !panel.bounds.empty;
        DisplayLink.size = (200L << 32) | 400L;
        panel.updateGeometry();
        assert DisplayLink.changes == 1 && DisplayLink.visible;
        panel.resumed = true;
        panel.updateGeometry();
        assert DisplayLink.changes == 2 && DisplayLink.visible;
        panel.powered = false;
        panel.updateGeometry();
        assert DisplayLink.changes == 3 && !DisplayLink.visible;
        panel.stopped = true;
        panel.updateGeometry();
        assert DisplayLink.changes == 3;
    }
}
'''.replace('METHOD', method)
        build = ROOT / 'build/display-task'
        build.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=build) as directory:
            work = Path(directory)
            path = work / 'TaskSnapshotHarness.java'
            path.write_text(harness)
            subprocess.run([shutil.which('javac'), str(path)], check=True)
            subprocess.run([shutil.which('java'), '-ea', '-cp', str(work),
                            'TaskSnapshotHarness'], check=True, timeout=10)


if __name__ == '__main__':
    unittest.main()
