// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.view.Surface;

/** Receives GPU buffers and presents them on the native panel's SurfaceView. */
final class DisplayLink {
    static final boolean LOADED = load();

    private static boolean load() {
        try {
            System.loadLibrary("runtime_display");
            return true;
        } catch (Throwable error) {
            return false;
        }
    }

    private static volatile Runnable sizeListener;

    static void setSizeListener(Runnable listener) {
        sizeListener = listener;
    }

    private static void onFrameSize() {
        Runnable listener = sizeListener;
        if (listener != null) listener.run();
    }

    static native boolean supportsSecondary();
    static native void setSplit(boolean split);
    static native boolean setSecondarySurface(Surface surface);
    static native void setSecondaryPanel(int left, int top, int width, int height, boolean visible);
    static native void stop();
    static native long holdPreview();
    static native void releasePreview(long handle);
    static native void beginSceneChange();
    static native void setSurface(Surface surface);
    static native void setPanel(int left, int top, int width, int height, boolean visible);
    static native void setFrameRate(float hz);
    static native long frameSizeNative();
}
