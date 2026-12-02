package com.meetdesk.mobile;

import android.graphics.Color;
import android.view.Gravity;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.widget.FrameLayout;
import android.widget.TextView;

/** A silent view grant owned by the visible device details surface. */
final class DesktopPreview extends FrameLayout implements SurfaceHolder.Callback {
    private final Account account;
    private final String device;
    private final SurfaceView video;
    private final java.util.function.Consumer<android.graphics.Bitmap> thumbnail;
    private final TextView state;
    private final android.widget.Button retry;
    private DesktopSession session;
    private boolean dismissed, retryRequired;
    private final android.graphics.Rect visible = new android.graphics.Rect();
    private final Runnable releaseOffscreen = () -> {
        if (!canPreview()) stop();
    };
    private int generation;
    private int remoteWidth, remoteHeight;

    DesktopPreview(MainActivity activity, Account account, String device, java.util.function.Consumer<android.graphics.Bitmap> thumbnail, Runnable enter) {
        super(activity);
        this.account = account;
        this.device = device;
        this.thumbnail = thumbnail;
        setBackgroundColor(0xff17212e);
        video = new SurfaceView(activity);
        addView(video, new LayoutParams(-1, -1, Gravity.CENTER));
        state = new TextView(activity);
        state.setTextColor(Color.WHITE);
        state.setBackgroundColor(0xff17212e);
        state.setGravity(Gravity.CENTER);
        addView(state, new LayoutParams(-1, -1));
        TextView action = new TextView(activity);
        action.setTextColor(Color.WHITE);
        action.setText("进入桌面");
        action.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        action.setGravity(Gravity.CENTER);
        action.setBackground(activity.rounded(0xd92a405d, 22));
        int height = (int) (44 * getResources().getDisplayMetrics().density);
        LayoutParams enterButton = new LayoutParams(height * 3, height, Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL);
        enterButton.bottomMargin = activity.dp(12);
        addView(action, enterButton);
        retry = activity.button("重试预览", () -> {
            retryRequired = false;
            viewportChanged();
        });
        retry.setVisibility(View.GONE);
        addView(retry, new LayoutParams(-2, -2, Gravity.BOTTOM | Gravity.START));
        setFocusable(true);
        setContentDescription("进入桌面");
        setOnClickListener(v -> enter.run());
        video.getHolder().addCallback(this);
    }

    @Override
    public void surfaceCreated(SurfaceHolder holder) {
        viewportChanged();
    }

    @Override
    public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        viewportChanged();
    }

    private boolean canPreview() {
        return hasWindowFocus() && getLocalVisibleRect(visible);
    }

    void viewportChanged() {
        if (dismissed) return;
        removeCallbacks(releaseOffscreen);
        if (canPreview()) {
            if (!retryRequired) start(video.getHolder());
        } else if (session != null) {
            // Avoid reconnecting after a brief scroll or window focus transition.
            postDelayed(releaseOffscreen, 400);
        }
    }

    private void start(SurfaceHolder holder) {
        if (dismissed || session != null || !holder.getSurface().isValid()) return;
        retry.setVisibility(View.GONE);
        state.setVisibility(View.VISIBLE);
        state.setText("正在获取桌面预览…");
        int attempt = ++generation;
        DesktopSession.Listener listener =
                new DesktopSession.Listener() {
                    private boolean current() {
                        return session != null && generation == attempt;
                    }

                    public void display(int width, int height) {
                        post(
                                () -> {
                                    if (!current()) return;
                                    remoteWidth = width;
                                    remoteHeight = height;
                                    fit();
                                });
                    }

                    public void status(String ignored) {}

                    public void firstFrame() {
                        if (!current()) return;
                        state.setVisibility(View.GONE);
                        captureThumbnail(attempt);
                    }

                    public void ended(String reason) {
                        post(
                                () -> {
                                    if (!current()) return;
                                    session = null;
                                    retryRequired = true;
                                    retry.setVisibility(View.VISIBLE);
                                    state.setText("预览已结束 · " + reason);
                                    state.setVisibility(View.VISIBLE);
                                });
                    }
                };
        session = new DesktopSession(account, device, "view", null, listener);
        session.startPreview(holder.getSurface());
    }

    private void captureThumbnail(int attempt) {
        if (!video.getHolder().getSurface().isValid() || video.getWidth() <= 0 || video.getHeight() <= 0) return;
        float scale = 256f / Math.max(video.getWidth(), video.getHeight());
        android.graphics.Bitmap bitmap = android.graphics.Bitmap.createBitmap(
                Math.max(1, Math.round(video.getWidth() * scale)), Math.max(1, Math.round(video.getHeight() * scale)),
                android.graphics.Bitmap.Config.ARGB_8888);
        try {
            android.view.PixelCopy.request(video, bitmap, result -> {
                if (result == android.view.PixelCopy.SUCCESS && session != null && generation == attempt)
                    thumbnail.accept(bitmap);
            }, new android.os.Handler(android.os.Looper.getMainLooper()));
        } catch (IllegalArgumentException ignored) {
            // The Surface may have been destroyed between the frame callback and the copy.
        }
    }

    private void fit() {
        if (remoteWidth <= 0 || remoteHeight <= 0 || getWidth() == 0 || getHeight() == 0) return;
        float scale =
                Math.min((float) getWidth() / remoteWidth, (float) getHeight() / remoteHeight);
        video.setLayoutParams(
                new LayoutParams(
                        Math.max(1, Math.round(remoteWidth * scale)),
                        Math.max(1, Math.round(remoteHeight * scale)),
                        Gravity.CENTER));
    }

    @Override
    protected void onMeasure(int widthSpec, int heightSpec) {
        int windowHeight = Math.round(getResources().getConfiguration().screenHeightDp
                * getResources().getDisplayMetrics().density);
        if (windowHeight <= 0) windowHeight = getResources().getDisplayMetrics().heightPixels;
        int width = MeasureSpec.getSize(widthSpec);
        int height = Math.min(Math.round(width * 9f / 16), windowHeight / 2);
        super.onMeasure(widthSpec, MeasureSpec.makeMeasureSpec(resolveSize(height, heightSpec), MeasureSpec.EXACTLY));
    }

    @Override
    protected void onSizeChanged(int w, int h, int oldW, int oldH) {
        super.onSizeChanged(w, h, oldW, oldH);
        fit();
    }

    private void stop() {
        DesktopSession old = session;
        session = null;
        if (old != null) old.close();
    }

    void dismiss() {
        dismissed = true;
        removeCallbacks(releaseOffscreen);
        stop();
    }

    @Override
    public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {}

    @Override
    public void surfaceDestroyed(SurfaceHolder holder) {
        removeCallbacks(releaseOffscreen);
        stop();
    }
}
