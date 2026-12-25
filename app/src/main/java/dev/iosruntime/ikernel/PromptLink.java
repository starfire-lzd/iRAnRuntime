// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;
import dev.iosruntime.ipc.FilesystemLocalServer;

import android.content.Context;
import android.os.Handler;
import android.provider.Settings;
import android.graphics.Color;
import android.graphics.PixelFormat;
import android.graphics.drawable.GradientDrawable;
import android.view.Gravity;
import android.view.View;
import android.view.WindowManager;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.net.LocalSocket;
import android.util.Log;
import java.io.DataInputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Map;

/** Owns setup confirmation sessions and desktop overlay cards. */
final class PromptLink implements AutoCloseable {
    private final Context context;
    private final Handler mainHandler;
    private final WindowManager windows;
    private final android.graphics.Typeface font;
    private final Map<Integer, String> requests = new LinkedHashMap<>();
    private FilesystemLocalServer server;
    private LocalSocket presenter;
    private boolean connectPending;
    private volatile boolean stopped;
    private View card;
    private int displayed;
    private int alertToken;
    private final android.content.ComponentCallbacks configuration = new android.content.ComponentCallbacks() {
        @Override public void onConfigurationChanged(android.content.res.Configuration value) {
            mainHandler.post(() -> { dismiss(); showNext(); });
        }
        @Override public void onLowMemory() { }
    };

    PromptLink(Context context, Handler mainHandler) {
        this.context = context;
        this.mainHandler = mainHandler;
        windows = context.getSystemService(WindowManager.class);
        java.io.File root = new java.io.File(RuntimeStorage.base(context), "root");
        java.io.File pingFang = new java.io.File(root,
                "System/Library/PrivateFrameworks/FontServices.framework/CorePrivate/PingFangUI.ttc");
        java.io.File sfui = new java.io.File(root, "System/Library/Fonts/Core/SFUI.ttf");
        android.graphics.Typeface selected = android.graphics.Typeface.create("sans-serif", android.graphics.Typeface.NORMAL);
        java.io.File bundled = pingFang.isFile() ? pingFang : sfui;
        if (bundled.isFile()) {
            try { selected = android.graphics.Typeface.createFromFile(bundled); }
            catch (RuntimeException error) { Log.w("PromptLink", "Setup font unavailable"); }
        }
        font = selected;
    }

    boolean isAvailable() {
        boolean ready = !stopped && server != null && Settings.canDrawOverlays(context);
        if (!ready && !stopped) mainHandler.post(() -> {
            if (card != null) closeAlert();
            send(CarPlayPromptProtocol.PROMPT_STATE, 0, false);
        });
        return ready;
    }

    void start() {
        context.registerComponentCallbacks(configuration);
        try {
            server = new FilesystemLocalServer(new java.io.File(RuntimeStorage.base(context), "root/private/var/tmp/carplay-prompt.sock"));
        } catch (IOException error) {
            Log.e("PromptLink", "Cannot start setup confirmation", error);
            return;
        }
        new Thread(() -> {
            while (!stopped) {
                try {
                    LocalSocket peer = server.accept();
                    new Thread(() -> read(peer), "RuntimePromptPeer").start();
                } catch (IOException error) {
                    if (!stopped) Log.w("PromptLink", "Setup listener disconnected", error);
                    return;
                }
            }
        }, "RuntimePrompt").start();
    }

    private void read(LocalSocket peer) {
        try (LocalSocket socket = peer) {
            DataInputStream input = new DataInputStream(socket.getInputStream());
            byte[] header = new byte[CarPlayPromptProtocol.PROMPT_HEADER_MIN_BYTES];
            while (!stopped) {
                input.readFully(header);
                CarPlayPromptProtocol.PromptHeader fields = CarPlayPromptProtocol.readPromptHeader(header, 0, header.length);
                byte[] packet = java.util.Arrays.copyOf(header, header.length + fields.length);
                input.readFully(packet, header.length, fields.length);
                CarPlayPromptProtocol.PromptMessage message = CarPlayPromptProtocol.readPromptMessage(packet, 0, packet.length);
                mainHandler.post(() -> received(socket, message));
            }
        } catch (IOException | IllegalArgumentException error) {
            if (!stopped) Log.d("PromptLink", "Setup peer disconnected: " + error.getMessage());
        } finally {
            server.release(peer);
            mainHandler.post(() -> {
                if (presenter == peer) {
                    presenter = null;
                    alertToken = 0;
                    requests.clear();
                    dismiss();
                }
            });
        }
    }

    private void received(LocalSocket peer, CarPlayPromptProtocol.PromptMessage message) {
        if (stopped) return;
        switch (message.command) {
            case CarPlayPromptProtocol.PROMPT_HELLO:
                if (presenter != null && presenter != peer) {
                    try { presenter.close(); } catch (IOException ignored) { }
                    requests.clear();
                    alertToken = 0;
                    dismiss();
                }
                presenter = peer;
                send(CarPlayPromptProtocol.PROMPT_STATE, 0, isAvailable());
                if (connectPending && send(CarPlayPromptProtocol.PROMPT_CONNECT, 0, false)) connectPending = false;
                break;
            case CarPlayPromptProtocol.PROMPT_CONNECT:
                connectPending = !send(CarPlayPromptProtocol.PROMPT_CONNECT, 0, false);
                break;
            case CarPlayPromptProtocol.PROMPT_PRESENT:
                if (peer != presenter) return;
                requests.clear();
                dismiss();
                alertToken = message.requestId;
                showNext();
                send(CarPlayPromptProtocol.PROMPT_PRESENTED, alertToken, card != null);
                break;
            case CarPlayPromptProtocol.PROMPT_DISMISS:
                if (peer != presenter || alertToken != message.requestId) return;
                alertToken = 0;
                requests.clear();
                dismiss();
                break;
            case CarPlayPromptProtocol.PROMPT_REQUEST:
                if (peer != presenter) return;
                requests.put(message.requestId, new String(message.payload, StandardCharsets.UTF_8));
                if (displayed == 0) dismiss();
                showNext();
                break;
            case CarPlayPromptProtocol.PROMPT_CANCEL:
                if (peer != presenter) return;
                requests.remove(message.requestId);
                if (displayed == message.requestId) dismiss();
                showNext();
                break;
            default:
                break;
        }
    }

    private int dp(int value) { return Math.round(value * context.getResources().getDisplayMetrics().density); }

    private String[] wording(String kind) {
        switch (kind) {
            case "bluetoothConfirmation": return new String[]{"蓝牙配对请求", "请核对接收端的配对信息，确认后允许配对。"};
            case "bluetoothContactsSync": return new String[]{"同步通讯录", "允许车载接收端访问通讯录吗？"};
            case "allowWhileLocked": return new String[]{"锁定时使用 CarPlay", "允许设备锁定时继续使用车载连接吗？"};
            case "routeSharingInfo": return new String[]{"车载路线共享", "接收端请求使用路线共享功能，是否继续？"};
            case "routeSharingPermission": return new String[]{"允许路线共享", "允许向车载接收端共享路线信息吗？"};
            case "useWireless": case "assetUseWireless": return new String[]{"使用无线 CarPlay", "允许此接收端通过无线网络连接吗？"};
            case "connect": case "assetConnect": return new String[]{"无线连接请求", "允许当前接收端连接到此设备吗？"};
            case "enhancedIntegration": return new String[]{"车载增强功能", "允许接收端使用增强集成功能吗？"};
            case "assetUnavailable": return new String[]{"车载资源不可用", "当前所需资源尚不可用，是否继续？"};
            case "onboarding": return new String[]{"设置 CarPlay", "是否继续当前接收端的 CarPlay 设置？"};
            case "assetReadySoon": return new String[]{"车载资源即将就绪", "是否继续等待车载资源准备完成？"};
            case "checkForSoftwareUpdates": return new String[]{"检查软件更新", "允许检查车载连接所需的软件更新吗？"};
            case "carplaySetup": return new String[]{"正在准备连接…", "请等待接收端完成准备。"};
            case "waitingOnMessaging": return new String[]{"正在准备连接", "正在等待接收端响应，请稍候。"};
            case "waitingOnStartSession": return new String[]{"正在启动 CarPlay", "正在等待接收端启动会话，请稍候。"};
            case "assetProgress": return new String[]{"正在准备车载资源", "资源准备完成后将继续连接。"};
            case "setupCarKeys": return new String[]{"设置车钥匙", "请在接收端继续设置车钥匙。"};
            default: return null;
        }
    }

    private boolean waiting(String kind) {
        return kind.equals("carplaySetup") || kind.equals("waitingOnMessaging") || kind.equals("waitingOnStartSession") ||
                kind.equals("assetProgress") || kind.equals("setupCarKeys");
    }

    private TextView text(String value, int size) {
        TextView view = new TextView(context);
        view.setText(value);
        view.setTextSize(size);
        view.setTypeface(font);
        view.setTextColor(Color.rgb(60, 60, 67));
        view.setGravity(Gravity.CENTER);
        return view;
    }

    private Button actionButton(String label, boolean primary) {
        Button button = new Button(context);
        button.setText(label);
        button.setContentDescription(label);
        button.setAllCaps(false);
        button.setTextSize(17);
        button.setTypeface(android.graphics.Typeface.create(font, android.graphics.Typeface.BOLD));
        button.setTextColor(primary ? Color.WHITE : Color.rgb(0, 122, 255));
        GradientDrawable background = new GradientDrawable();
        background.setColor(primary ? Color.rgb(0, 122, 255) : Color.TRANSPARENT);
        background.setCornerRadius(dp(14));
        button.setBackground(background);
        button.setStateListAnimator(null);
        button.setMinimumHeight(dp(48));
        return button;
    }

    private void showNext() {
        if (!isAvailable() || card != null) return;
        Map<Integer, String> visible = requests;
        if (requests.isEmpty() && alertToken != 0) {
            visible = java.util.Collections.singletonMap(0, "carplaySetup");
        }
        for (Map.Entry<Integer, String> request : visible.entrySet()) {
            String kind = request.getValue();
            String[] words = wording(kind);
            if (words == null) continue;
            final int identifier = request.getKey();
            LinearLayout content = new LinearLayout(context);
            content.setOrientation(LinearLayout.VERTICAL);
            content.setPadding(dp(24), dp(24), dp(24), dp(16));
            GradientDrawable background = new GradientDrawable();
            background.setColor(Color.rgb(242, 242, 247));
            background.setCornerRadius(dp(28));
            content.setBackground(background);
            content.setElevation(dp(12));
            if (alertToken != 0) {
                Button close = actionButton("关闭", false);
                close.setOnClickListener(view -> closeAlert());
                LinearLayout.LayoutParams closeParams = new LinearLayout.LayoutParams(dp(64), dp(48));
                closeParams.gravity = Gravity.END;
                content.addView(close, closeParams);
            }
            View icon = new View(context) {
                @Override protected void onDraw(android.graphics.Canvas canvas) {
                    super.onDraw(canvas);
                    android.graphics.Paint paint = new android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG);
                    paint.setColor(Color.rgb(0, 122, 255));
                    float scale = Math.min(getWidth(), getHeight()) / 64f;
                    canvas.save();
                    canvas.translate((getWidth() - 64 * scale) / 2, 0);
                    canvas.scale(scale, scale);
                    canvas.drawRoundRect(6, 24, 58, 48, 9, 9, paint);
                    paint.setStyle(android.graphics.Paint.Style.STROKE);
                    paint.setStrokeWidth(5);
                    android.graphics.Path roof = new android.graphics.Path();
                    roof.moveTo(14, 26); roof.lineTo(21, 13); roof.lineTo(43, 13); roof.lineTo(50, 26);
                    canvas.drawPath(roof, paint);
                    paint.setStyle(android.graphics.Paint.Style.FILL);
                    canvas.drawRoundRect(12, 43, 21, 56, 3, 3, paint);
                    canvas.drawRoundRect(43, 43, 52, 56, 3, 3, paint);
                    paint.setColor(Color.WHITE);
                    canvas.drawCircle(17, 34, 4, paint);
                    canvas.drawCircle(47, 34, 4, paint);
                    canvas.restore();
                }
            };
            icon.setContentDescription("CarPlay 车载连接");
            content.addView(icon, new LinearLayout.LayoutParams(-1, dp(64)));
            TextView title = text("CarPlay", 24);
            title.setTypeface(android.graphics.Typeface.create(font, android.graphics.Typeface.BOLD));
            LinearLayout.LayoutParams titleParams = new LinearLayout.LayoutParams(-1, -2);
            titleParams.topMargin = dp(16);
            content.addView(title, titleParams);
            TextView body = text(words[0] + "\n" + words[1], 17);
            LinearLayout.LayoutParams bodyParams = new LinearLayout.LayoutParams(-1, -2);
            bodyParams.topMargin = dp(12);
            content.addView(body, bodyParams);
            LinearLayout actions = new LinearLayout(context);
            actions.setOrientation(LinearLayout.VERTICAL);
            if (!waiting(kind)) {
                boolean carplay = kind.equals("connect") || kind.equals("assetConnect") ||
                        kind.equals("useWireless") || kind.equals("assetUseWireless");
                Button allow = actionButton(carplay ? "使用 CarPlay" : "允许", true);
                allow.setOnClickListener(view -> respond(identifier, true));
                actions.addView(allow, new LinearLayout.LayoutParams(-1, dp(50)));
            }
            Button deny = actionButton(waiting(kind) ? "取消" : "拒绝", false);
            deny.setOnClickListener(view -> { if (identifier == 0) closeAlert(); else respond(identifier, false); });
            LinearLayout.LayoutParams denyParams = new LinearLayout.LayoutParams(-1, dp(48));
            denyParams.topMargin = dp(8);
            actions.addView(deny, denyParams);
            LinearLayout.LayoutParams actionParams = new LinearLayout.LayoutParams(-1, -2);
            actionParams.topMargin = dp(20);
            content.addView(actions, actionParams);
            android.graphics.Rect bounds = windows.getCurrentWindowMetrics().getBounds();
            android.graphics.Insets safe = windows.getCurrentWindowMetrics().getWindowInsets()
                    .getInsetsIgnoringVisibility(android.view.WindowInsets.Type.systemBars() | android.view.WindowInsets.Type.displayCutout());
            WindowManager.LayoutParams params = new WindowManager.LayoutParams(
                    Math.min(bounds.width() - safe.left - safe.right - dp(24), dp(430)), -2,
                    WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
                    WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE | WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL,
                    PixelFormat.TRANSLUCENT);
            params.gravity = Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL;
            params.y = safe.bottom + dp(12);
            android.widget.ScrollView scroll = new android.widget.ScrollView(context);
            scroll.addOnAttachStateChangeListener(new View.OnAttachStateChangeListener() {
                @Override public void onViewAttachedToWindow(View view) { }
                @Override public void onViewDetachedFromWindow(View view) {
                    if (card != view) return;
                    card = null;
                    displayed = 0;
                    if (alertToken != 0) closeAlert();
                }
            });
            scroll.setFillViewport(true);
            scroll.setBackground(background);
            scroll.setClipToOutline(true);
            scroll.addView(content);
            scroll.measure(View.MeasureSpec.makeMeasureSpec(params.width, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(bounds.height() - safe.top - safe.bottom - dp(24), View.MeasureSpec.AT_MOST));
            params.height = scroll.getMeasuredHeight();
            try {
                windows.addView(scroll, params);
                card = scroll;
                displayed = identifier;
            } catch (SecurityException | WindowManager.BadTokenException error) {
                Log.w("PromptLink", "Setup overlay unavailable");
            }
            return;
        }
    }

    private void closeAlert() {
        if (alertToken != 0) send(CarPlayPromptProtocol.PROMPT_DISMISSED, alertToken, false);
        alertToken = 0;
        requests.clear();
        dismiss();
    }

    private void respond(int identifier, boolean accepted) {
        if (requests.remove(identifier) != null) send(CarPlayPromptProtocol.PROMPT_RESPONSE, identifier, accepted);
        if (displayed == identifier) dismiss();
        showNext();
    }

    private boolean send(int command, int identifier, boolean accepted) {
        if (presenter == null) return false;
        CarPlayPromptProtocol.PromptMessage message = new CarPlayPromptProtocol.PromptMessage();
        message.magic = CarPlayPromptProtocol.PROMPT_MAGIC;
        message.command = command;
        message.requestId = identifier;
        message.value = accepted ? 1 : 0;
        try {
            presenter.getOutputStream().write(CarPlayPromptProtocol.writePromptMessage(message));
            return true;
        } catch (IOException error) {
            Log.w("PromptLink", "Cannot answer setup request", error);
            return false;
        }
    }

    private void dismiss() {
        View previous = card;
        card = null;
        displayed = 0;
        if (previous != null) windows.removeView(previous);
    }

    @Override public void close() {
        stopped = true;
        context.unregisterComponentCallbacks(configuration);
        mainHandler.post(() -> { requests.clear(); dismiss(); presenter = null; alertToken = 0; });
        if (server != null) {
            try { server.close(); } catch (IOException error) { Log.w("PromptLink", "Cannot close setup listener", error); }
        }
    }
}
