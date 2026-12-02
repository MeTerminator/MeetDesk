package com.meetdesk.mobile;

import android.content.Context;
import android.view.MotionEvent;
import android.view.SurfaceView;
import android.widget.FrameLayout;

/** Keeps the picture and its cursor together when zooming a remote desktop. */
final class DesktopViewport extends FrameLayout {
    final FrameLayout picture;
    final SurfaceView video;
    java.util.function.Consumer<Boolean> captureChanged;
    boolean localGestures = true;
    private boolean moving;
    private float focusX, focusY, span, zoom = 1;

    DesktopViewport(Context context) {
        super(context);
        picture = new FrameLayout(context);
        video = new SurfaceView(context) {
            @Override
            public void onPointerCaptureChange(boolean captured) {
                super.onPointerCaptureChange(captured);
                if (captureChanged != null) captureChanged.accept(captured);
            }
        };
        addView(picture, new LayoutParams(-1, -1));
        picture.addView(video, new LayoutParams(-1, -1, android.view.Gravity.CENTER));
    }

    @Override
    public boolean dispatchTouchEvent(MotionEvent event) {
        int action = event.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN) moving = false;
        if (localGestures
                && action == MotionEvent.ACTION_POINTER_DOWN
                && event.getPointerCount() == 2) {
            if (!moving) {
                MotionEvent cancel = MotionEvent.obtain(event);
                cancel.setAction(MotionEvent.ACTION_CANCEL);
                super.dispatchTouchEvent(cancel);
                cancel.recycle();
            }
            moving = true;
            track(event, false);
        } else if (moving) {
            if (action == MotionEvent.ACTION_MOVE && event.getPointerCount() == 2)
                track(event, true);
            if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL)
                moving = false;
        } else {
            return super.dispatchTouchEvent(event) || action == MotionEvent.ACTION_DOWN;
        }
        return true;
    }

    private void track(MotionEvent event, boolean update) {
        float x = (event.getX(0) + event.getX(1)) * .5f;
        float y = (event.getY(0) + event.getY(1)) * .5f;
        float distance =
                (float) Math.hypot(event.getX(0) - event.getX(1), event.getY(0) - event.getY(1));
        if (update && span > 0 && distance > 0) {
            float scale = Math.max(1, Math.min(4, zoom * distance / span));
            float ratio = scale / zoom;
            float tx =
                    x
                            - getWidth() / 2f
                            - (focusX - getWidth() / 2f - picture.getTranslationX()) * ratio;
            float ty =
                    y
                            - getHeight() / 2f
                            - (focusY - getHeight() / 2f - picture.getTranslationY()) * ratio;
            zoom = scale;
            picture.setScaleX(scale);
            picture.setScaleY(scale);
            picture.setTranslationX(clamp(tx, video.getWidth() * scale - getWidth()));
            picture.setTranslationY(clamp(ty, video.getHeight() * scale - getHeight()));
        }
        focusX = x;
        focusY = y;
        span = distance;
    }

    private static float clamp(float coordinate, float overflow) {
        float limit = Math.max(0, overflow / 2);
        return Math.max(-limit, Math.min(limit, coordinate));
    }

    @Override
    protected void onSizeChanged(int w, int h, int oldWidth, int oldHeight) {
        super.onSizeChanged(w, h, oldWidth, oldHeight);
        resetZoom();
    }

    void resetZoom() {
        zoom = 1;
        picture.setScaleX(1);
        picture.setScaleY(1);
        picture.setTranslationX(0);
        picture.setTranslationY(0);
    }
}
