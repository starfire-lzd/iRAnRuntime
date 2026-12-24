// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import android.app.Activity;
import android.app.Presentation;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.Gravity;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.widget.FrameLayout;

/** Independent secondary display; native SurfaceControl crops the shared Guest buffer. */
final class VirtualPanelDisplay implements AutoCloseable, SurfaceHolder.Callback {
    interface Listener { void failed(String error); }
    private final Activity activity;
    private final FrameLayout parent;
    private final SurfaceView output;
    private final Listener listener;
    private VirtualDisplay display;
    private Presentation presentation;
    private SurfaceView secondary;
    private int width, height;
    private boolean closed, resumed;

    VirtualPanelDisplay(Activity activity, FrameLayout parent, SurfaceView output,
                        int width, int height, Listener listener) {
        this.activity = activity;
        this.parent = parent;
        this.output = output;
        this.width = width;
        this.height = height;
        this.listener = listener;
        // The virtual display renders at its logical size. SurfaceView scales
        // that buffer into the smaller preview on the phone.
        output.getHolder().setFixedSize(width, height);
        output.getHolder().addCallback(this);
        parent.addView(output, new FrameLayout.LayoutParams(-1, -1, Gravity.CENTER));
        parent.addOnLayoutChangeListener(layout);
        fitOutput();
    }

    private final View.OnLayoutChangeListener layout = (v, l, t, r, b, ol, ot, or, ob) -> fitOutput();

    void setResumed(boolean resumed) { this.resumed = resumed; updateGeometry(); }

    void resize(int width, int height) {
        if (this.width == width && this.height == height) return;
        this.width = width;
        this.height = height;
        output.getHolder().setFixedSize(width, height);
        fitOutput();
        if (display != null) try {
            display.resize(width, height, activity.getResources().getDisplayMetrics().densityDpi);
            Log.i("RuntimeDisplay", "Secondary resized id=" + display.getDisplay().getDisplayId()
                    + " size=" + width + "x" + height);
        } catch (RuntimeException error) { fail(error.getMessage()); }
    }

    private void fitOutput() {
        int w = parent.getWidth(), h = parent.getHeight();
        if (w == 0 || h == 0) return;
        float scale = Math.min((float)w / width, (float)h / height);
        FrameLayout.LayoutParams params = (FrameLayout.LayoutParams)output.getLayoutParams();
        int fittedWidth = Math.round(width * scale), fittedHeight = Math.round(height * scale);
        if (params.width == fittedWidth && params.height == fittedHeight) return;
        params.width = fittedWidth;
        params.height = fittedHeight;
        output.setLayoutParams(params);
    }

    static android.graphics.RectF bounds(int width, int height) {
        // SceneHost maps the entire secondary viewport into the right crop.
        return new android.graphics.RectF(0, 0, width, height);
    }

    void updateGeometry() {
        if (secondary == null || closed) return;
        android.graphics.RectF bounds = bounds(secondary.getWidth(), secondary.getHeight());
        DisplayLink.setSecondaryPanel((int)bounds.left, (int)bounds.top,
                (int)bounds.width(), (int)bounds.height(), resumed && !bounds.isEmpty());
    }

    @Override public void surfaceCreated(SurfaceHolder holder) {
        if (closed) return;
        try {
            if (display != null) { display.setSurface(holder.getSurface()); return; }
            if (!DisplayLink.supportsSecondary()) throw new IllegalStateException("当前系统不支持独立双屏缓冲区释放");
            display = activity.getSystemService(DisplayManager.class).createVirtualDisplay(
                    "AndroidRuntime secondary", width, height,
                    activity.getResources().getDisplayMetrics().densityDpi, holder.getSurface(),
                    DisplayManager.VIRTUAL_DISPLAY_FLAG_PRESENTATION | DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY,
                    new VirtualDisplay.Callback() {
                        @Override public void onStopped() { if (!closed) fail("虚拟显示已停止"); }
                    }, new Handler(Looper.getMainLooper()));
            if (display == null) throw new IllegalStateException("无法创建虚拟显示");
            presentation = new Presentation(activity, display.getDisplay());
            presentation.getWindow().setBackgroundDrawableResource(android.R.color.black);
            presentation.getWindow().setDecorFitsSystemWindows(false);
            secondary = new SurfaceView(presentation.getContext());
            secondary.getHolder().addCallback(new SurfaceHolder.Callback() {
                @Override public void surfaceCreated(SurfaceHolder surface) {
                    if (!DisplayLink.setSecondarySurface(surface.getSurface())) { fail("副屏图层创建失败"); return; }
                    updateGeometry();
                }
                @Override public void surfaceChanged(SurfaceHolder surface, int format, int w, int h) { updateGeometry(); }
                @Override public void surfaceDestroyed(SurfaceHolder surface) { DisplayLink.setSecondarySurface(null); }
            });
            presentation.setContentView(secondary);
            presentation.show();
            Log.i("RuntimeDisplay", "Secondary attached id=" + display.getDisplay().getDisplayId()
                    + " size=" + width + "x" + height + " route=AHardwareBuffer-crop-Presentation-VirtualDisplay");
        } catch (RuntimeException error) { fail(error.getMessage()); }
    }

    private void fail(String error) { close(); listener.failed(error); }
    @Override public void surfaceChanged(SurfaceHolder holder, int format, int w, int h) {
        if (!closed && display != null) display.setSurface(holder.getSurface());
    }
    @Override public void surfaceDestroyed(SurfaceHolder holder) {
        if (display != null) display.setSurface(null);
    }

    @Override public void close() {
        if (closed) return;
        closed = true;
        parent.removeOnLayoutChangeListener(layout);
        output.getHolder().removeCallback(this);
        DisplayLink.setSecondarySurface(null);
        if (presentation != null) presentation.dismiss();
        if (display != null) {
            Log.i("RuntimeDisplay", "Secondary detached id=" + display.getDisplay().getDisplayId());
            display.release();
            display = null;
        }
        parent.removeView(output);
    }
}
