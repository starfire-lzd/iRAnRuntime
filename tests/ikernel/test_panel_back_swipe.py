# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
JAVA = ROOT / 'app/src/main/java/dev/iosruntime/ikernel'


@unittest.skipUnless(shutil.which('javac') and shutil.which('java'), '需要 JDK')
class PanelBackSwipeTest(unittest.TestCase):
    def test_edges_interpolation_and_target_loss(self):
        source = """
package dev.iosruntime.ikernel;
import java.util.*;

public class SwipeTest implements PanelBackSwipe.Output {
    final List<Runnable> frames = new ArrayList<>();
    final List<Integer> phases = new ArrayList<>();
    final PanelBackSwipe swipe = new PanelBackSwipe(this);
    boolean current = true;
    float x, y;
    int finger;
    public void touch(int finger, int phase, float x, float y) {
        this.finger = finger; this.x = x; this.y = y;
        phases.add(phase);
    }
    public boolean current() { return current; }
    public void later(Runnable frame, long ms) {
        frames.add(frame);
        assert ms == frames.size() * 12;
    }
    void flush() {
        frames.forEach(Runnable::run);
        frames.clear();
    }
    void run() {
        swipe.start(31, .5f);
        assert phases.isEmpty();
        for (boolean right : new boolean[]{false, true}) {
            phases.clear();
            swipe.start(3, .25f);
            assert finger == 2 && x == 0 && y == .25f;
            swipe.move(right ? .75f : .25f, .4f, right);
            assert x == .25f && y == .4f;
            swipe.end(true, false);
            swipe.end(true, false);
            assert frames.size() == 4;
            flush();
            assert x == .6f && phases.equals(List.of(0,1,1,1,1,1,2));
        }
        swipe.start(0, .5f);
        swipe.move(.8f,.5f,false);
        swipe.end(true,false);
        flush();
        assert x == .8f;
        swipe.start(0,.5f);
        swipe.move(.2f,.5f,false);
        swipe.end(false,false);
        flush();
        assert x == 0 && phases.get(phases.size()-1) == 2;
        swipe.start(0,.5f);
        swipe.end(true,true);
        assert frames.size() == 20;
        current = false;
        flush();
        assert phases.get(phases.size()-1) == 3;
        current = true;
        swipe.start(0,.5f);
        swipe.end(true,false);
        swipe.reset();
        swipe.start(0,.3f);
        flush();
        assert x == 0 && y == .3f;
        swipe.cancel();
        phases.clear();
        swipe.start(0,.5f);
        swipe.end(true,true);
        flush();
        assert phases.size() == 22 && phases.get(21) == 2 && x == .6f;
    }
    public static void main(String[] args) { new SwipeTest().run(); }
}
"""
        with tempfile.TemporaryDirectory() as directory:
            test = Path(directory) / 'SwipeTest.java'
            test.write_text(source)
            subprocess.run(['javac', '-d', directory, JAVA / 'PanelBackSwipe.java', test], check=True)
            subprocess.run(['java', '-ea', '-cp', directory, 'dev.iosruntime.ikernel.SwipeTest'], check=True)
