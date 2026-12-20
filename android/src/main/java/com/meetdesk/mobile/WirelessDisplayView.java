package com.meetdesk.mobile;

import android.content.res.ColorStateList;
import android.graphics.Color;
import android.graphics.drawable.RippleDrawable;
import android.os.Build;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.WindowInsets;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.TextView;

import hbb.MessageOuterClass.MeetDeskTouch;
import java.util.function.BiConsumer;

/** A separate input surface without the control toolbar, keyboard, clipboard or tool launchers. */
@android.annotation.SuppressLint("ViewConstructor") // A live invitation is required, never inflated.
final class WirelessDisplayView extends FrameLayout implements DesktopSession.Listener, SurfaceHolder.Callback {
    final DesktopSession session;
    private final MainActivity ui;
    private final BiConsumer<DesktopSession, String> finish;
    private final SurfaceView video;
    private final LinearLayout cover;
    private final TextView status;
    private final Button disconnect;
    private final Runnable timeout = () -> disconnect("连接无线副屏超时");
    private int width, height;
    private boolean started, showing, closing;
    private String reason;
    private int finger = -1;
    private float lastX, lastY;

    WirelessDisplayView(MainActivity ui, Account account, WirelessDisplay.Invitation invite,
            BiConsumer<DesktopSession, String> finish) {
        super(ui);
        this.ui = ui;
        this.finish = finish;
        session = new DesktopSession(account, invite, this);
        setBackgroundColor(Color.BLACK);
        video = new SurfaceView(ui);
        video.setKeepScreenOn(true);
        attachTouch();
        addView(video, new LayoutParams(-1, -1, Gravity.CENTER));
        session.cursor = new DesktopCursor(ui, video);
        addView(session.cursor, new LayoutParams(-1, -1));
        cover = new LinearLayout(ui);
        cover.setOrientation(LinearLayout.VERTICAL);
        cover.setGravity(Gravity.CENTER);
        cover.setBackgroundColor(0xff101a2e);
        ProgressBar progress = new ProgressBar(ui);
        progress.setIndeterminateTintList(ColorStateList.valueOf(0xff8fbeff));
        cover.addView(progress, new LinearLayout.LayoutParams(ui.dp(36), ui.dp(36)));
        TextView peer = new TextView(ui);
        peer.setText(ui.getString(R.string.wireless_display_host, invite.name));
        peer.setGravity(Gravity.CENTER);
        peer.setTextColor(Color.WHITE);
        peer.setTextSize(19);
        peer.setPadding(ui.dp(16), ui.dp(16), ui.dp(16), ui.dp(6));
        cover.addView(peer);
        status = new TextView(ui);
        status.setText("正在连接电脑…");
        status.setTextColor(0xffbdccec);
        status.setTextSize(15);
        status.setGravity(Gravity.CENTER);
        status.setAccessibilityLiveRegion(ACCESSIBILITY_LIVE_REGION_POLITE);
        cover.addView(status);
        addView(cover, new LayoutParams(-1, -1));
        disconnect = ui.button("取消连接", () -> disconnect(null));
        disconnect.setTextColor(Color.WHITE);
        disconnect.setBackground(new RippleDrawable(ColorStateList.valueOf(0x44ffffff),
                ui.rounded(0xbd25364e, 24), null));
        disconnect.setPadding(ui.dp(16), 0, ui.dp(16), 0);
        LayoutParams button = new LayoutParams(-2, ui.dp(48), Gravity.TOP | Gravity.END);
        button.setMarginEnd(ui.dp(12));
        button.topMargin = ui.dp(12);
        addView(disconnect, button);
        if (Build.VERSION.SDK_INT >= 30) setOnApplyWindowInsetsListener((v, insets) -> {
            android.graphics.Insets safe = insets.getInsets(WindowInsets.Type.displayCutout()
                    | WindowInsets.Type.systemBars());
            int end = ui.dp(12) + Math.max(safe.left, safe.right);
            int top = ui.dp(12) + safe.top;
            if (end != button.getMarginEnd() || top != button.topMargin) {
                button.setMarginEnd(end);
                button.topMargin = top;
                disconnect.setLayoutParams(button);
            }
            return insets;
        });
        video.getHolder().addCallback(this);
        addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> fit());
        postDelayed(timeout, 50_000);
    }

    // Raw contacts belong to the remote monitor. The local disconnect button is a separate view.
    @android.annotation.SuppressLint("ClickableViewAccessibility")
    private void attachTouch() { video.setOnTouchListener(this::touch); }

    private void fit() {
        if (width == 0 || height == 0 || getWidth() == 0 || getHeight() == 0) return;
        float scale = Math.min((float) getWidth() / width, (float) getHeight() / height);
        int w = Math.max(1, Math.round(width * scale)), h = Math.max(1, Math.round(height * scale));
        if (video.getLayoutParams().width != w || video.getLayoutParams().height != h)
            video.setLayoutParams(new LayoutParams(w, h, Gravity.CENTER));
    }

    boolean started() { return started; }

    @Override public void surfaceCreated(SurfaceHolder holder) {
        if (started || closing) return;
        started = true;
        session.start(holder.getSurface());
    }

    @Override public void surfaceChanged(SurfaceHolder holder, int format, int w, int h) {}

    @Override public void surfaceDestroyed(SurfaceHolder holder) { disconnect(null); }

    @Override public void display(int width, int height) {
        ui.runOnUiThread(() -> {
            if (closing) return;
            this.width = width;
            this.height = height;
            fit();
        });
    }

    @Override public void status(String text) {
        ui.runOnUiThread(() -> { if (!closing && !showing) status.setText(text); });
    }

    @Override public void firstFrame() {
        ui.runOnUiThread(() -> {
            if (closing) return;
            removeCallbacks(timeout);
            showing = true;
            cover.setVisibility(GONE);
            disconnect.setText("断开");
            disconnect.setContentDescription("断开无线副屏");
        });
    }

    void disconnect(String error) {
        if (closing) return;
        closing = true;
        reason = error;
        removeCallbacks(timeout);
        release(true);
        disconnect.setEnabled(false);
        cover.setVisibility(VISIBLE);
        status.setText("正在断开…");
        session.close();
        if (!started) ended("会话已结束");
    }

    @Override public void ended(String result) {
        ui.runOnUiThread(() -> {
            removeCallbacks(timeout);
            closing = true;
            finish.accept(session, reason == null ? result : reason);
        });
    }

    private void release(boolean cancel) {
        if (finger < 0) return;
        finger = -1;
        session.wirelessTouch(cancel ? MeetDeskTouch.Phase.CANCEL : MeetDeskTouch.Phase.UP, lastX, lastY);
    }

    private boolean touch(View view, MotionEvent event) {
        if (!showing || closing || !session.hostInputEnabled || view.getWidth() <= 0 || view.getHeight() <= 0)
            return true;
        int action = event.getActionMasked();
        if (action == MotionEvent.ACTION_CANCEL || event.getPointerCount() != 1
                || (event.getFlags() & (MotionEvent.FLAG_CANCELED | MotionEvent.FLAG_WINDOW_IS_OBSCURED)) != 0) {
            release(true);
            return true;
        }
        if (action == MotionEvent.ACTION_DOWN) {
            release(true);
            finger = event.getPointerId(0);
        }
        if (event.getPointerId(0) != finger) return true;
        // Coordinates are relative to the aspect-fitted SurfaceView, never to the black bars.
        lastX = Math.max(0, Math.min(1, event.getX() / view.getWidth()));
        lastY = Math.max(0, Math.min(1, event.getY() / view.getHeight()));
        if (action == MotionEvent.ACTION_UP) {
            release(false);
        } else if (action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_MOVE) {
            session.wirelessTouch(action == MotionEvent.ACTION_DOWN
                    ? MeetDeskTouch.Phase.DOWN : MeetDeskTouch.Phase.MOVE, lastX, lastY);
        }
        return true;
    }
}
