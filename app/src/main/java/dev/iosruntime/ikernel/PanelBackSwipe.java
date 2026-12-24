// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from iDroid 6a6b761, MainActivity.followBackGestures and PanelView.backStart/backMove/backEnd.
package dev.iosruntime.ikernel;

final class PanelBackSwipe {
    interface Output {
        void touch(int finger, int phase, float x, float y);
        void later(Runnable step, long delay);
        boolean current();
    }

    private static final int END_STEPS = 4;
    private static final int BUTTON_STEPS = 20;
    private static final long STEP_MS = 12;
    private static final float COMMIT_X = .6f;
    private final Output output;
    private int finger = -1;
    private int sequence;
    private boolean ending;
    private float x, y;

    PanelBackSwipe(Output output) { this.output = output; }

    void start(int occupied, float startY) {
        if (finger >= 0 || !output.current()) return;
        int free = Integer.numberOfTrailingZeros(~occupied);
        if (free >= 5) return;
        finger = free;
        ending = false;
        x = 0;
        y = clamp(startY);
        output.touch(finger, 0, x, y);
    }

    private static float clamp(float value) { return Math.max(0, Math.min(1, value)); }

    void move(float panelX, float panelY, boolean right) {
        if (finger < 0 || ending) return;
        if (!output.current()) { cancel(); return; }
        x = clamp(right ? 1 - panelX : panelX);
        y = clamp(panelY);
        output.touch(finger, 1, x, y);
    }

    void end(boolean commit, boolean button) {
        if (finger < 0 || ending) return;
        ending = true;
        int steps = button ? BUTTON_STEPS : END_STEPS;
        int token = sequence;
        float from = x, to = commit ? Math.max(x, COMMIT_X) : 0;
        for (int s = 1; s <= steps; s++) {
            int step = s;
            output.later(() -> {
                if (finger < 0 || token != sequence) return;
                if (!output.current()) { cancel(); return; }
                x = from + (to - from) * step / steps;
                output.touch(finger, 1, x, y);
                if (step == steps) {
                    output.touch(finger, 2, x, y);
                    reset();
                }
            }, s * STEP_MS);
        }
    }

    void cancel() {
        if (finger >= 0) output.touch(finger, 3, x, y);
        reset();
    }

    void reset() {
        sequence++;
        finger = -1;
        ending = false;
    }
}
