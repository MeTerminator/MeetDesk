package com.meetdesk.mobile;

import android.content.Context;
import android.os.Bundle;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityNodeInfo.AccessibilityAction;
import android.view.InputDevice;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.PointerIcon;
import android.view.SurfaceView;
import android.view.ViewConfiguration;
import android.widget.FrameLayout;

/** Keeps the picture and its cursor together when zooming a remote desktop. */
final class DesktopViewport extends FrameLayout {
    final FrameLayout picture;
    final SurfaceView video;
    java.util.function.Consumer<Boolean> captureChanged;
    java.util.function.DoubleConsumer zoomChanged;
    OnTouchListener portraitTrackpad;
    boolean localGestures = true;
    private boolean watchMode;
    private int accessibleZoomPercent, accessibleActions;
    Runnable focusToolbar;
    private Integer dragMouse;
    private float mouseX, mouseY;
    private boolean moving, ignoreGestureUntilDown;
    private int panFinger = MotionEvent.INVALID_POINTER_ID;
    private float panFractionX, panFractionY;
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

    void enableWatchNavigation() {
        setWatchNavigation(true);
        requestFocus();
    }

    void setWatchNavigation(boolean enabled) {
        if (watchMode == enabled) return;
        boolean restoreFocus = hasFocus();
        watchMode = enabled;
        endLocalGesture();
        setFocusableInTouchMode(enabled);
        setFocusable(enabled);
        if (enabled) {
            updateAccessibleView();
            if (restoreFocus) requestFocus();
        } else {
            accessibleZoomPercent = accessibleActions = 0;
            setContentDescription(null);
            if (restoreFocus) video.requestFocus();
        }
    }

    @Override
    public void onInitializeAccessibilityNodeInfo(AccessibilityNodeInfo info) {
        super.onInitializeAccessibilityNodeInfo(info);
        if (!watchMode) return;
        if (zoom < 4) info.addAction(new AccessibilityAction(R.id.zoom_in, "放大画面"));
        if (zoom > 1) info.addAction(new AccessibilityAction(R.id.zoom_out, "缩小画面"));
        for (AccessibilityAction action : PAN_ACTIONS) {
            if (canPan(action)) {
                info.setScrollable(true);
                info.addAction(action);
            }
        }
    }

    private static final AccessibilityAction[] PAN_ACTIONS = {
            AccessibilityAction.ACTION_SCROLL_LEFT, AccessibilityAction.ACTION_SCROLL_RIGHT,
            AccessibilityAction.ACTION_SCROLL_UP, AccessibilityAction.ACTION_SCROLL_DOWN
    };

    private void updateAccessibleView() {
        if (!watchMode) return;
        // Keep the node cached by accessibility services in sync with all input
        // methods. A pan inside the same bounds leaves its action list unchanged.
        int actions = (zoom < 4 ? 1 : 0) | (zoom > 1 ? 2 : 0);
        for (int i = 0; i < PAN_ACTIONS.length; i++) {
            if (canPan(PAN_ACTIONS[i])) actions |= 1 << (i + 2);
        }
        int percent = Math.round(zoom * 100);
        if (accessibleZoomPercent != percent) {
            accessibleZoomPercent = percent;
            setContentDescription("远端画面，" + percent + "%");
        } else if (accessibleActions != actions) {
            sendAccessibilityEvent(AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED);
        }
        accessibleActions = actions;
    }

    private boolean canPan(AccessibilityAction action) {
        boolean horizontal = action == AccessibilityAction.ACTION_SCROLL_LEFT
                || action == AccessibilityAction.ACTION_SCROLL_RIGHT;
        float position = horizontal ? picture.getTranslationX() : picture.getTranslationY();
        float overflow = horizontal ? video.getWidth() * zoom - getWidth()
                : video.getHeight() * zoom - getHeight();
        float limit = Math.max(0, overflow / 2);
        return action == AccessibilityAction.ACTION_SCROLL_LEFT || action == AccessibilityAction.ACTION_SCROLL_UP
                ? position < limit : position > -limit;
    }

    @Override
    public boolean performAccessibilityAction(int id, Bundle args) {
        if (!watchMode) return super.performAccessibilityAction(id, args);
        if ((id == R.id.zoom_in && zoom < 4) || (id == R.id.zoom_out && zoom > 1)) {
            float cx = getWidth() / 2f, cy = getHeight() / 2f;
            transform(id == R.id.zoom_in ? zoom * 1.25f : zoom / 1.25f, cx, cy, cx, cy);
        } else {
            for (AccessibilityAction action : PAN_ACTIONS) {
                if (action.getId() != id || !canPan(action)) continue;
                float dx = action == AccessibilityAction.ACTION_SCROLL_LEFT ? getWidth() / 2f
                        : action == AccessibilityAction.ACTION_SCROLL_RIGHT ? -getWidth() / 2f : 0;
                float dy = action == AccessibilityAction.ACTION_SCROLL_UP ? getHeight() / 2f
                        : action == AccessibilityAction.ACTION_SCROLL_DOWN ? -getHeight() / 2f : 0;
                transform(zoom, 0, 0, dx, dy);
                return true;
            }
            return super.performAccessibilityAction(id, args);
        }
        return true;
    }

    @Override
    public boolean onKeyDown(int code, KeyEvent event) {
        if (!watchMode || (!event.hasNoModifiers()
                && !(code == KeyEvent.KEYCODE_EQUALS && event.hasModifiers(KeyEvent.META_SHIFT_ON))))
            return super.onKeyDown(code, event);
        float cx = getWidth() / 2f, cy = getHeight() / 2f;
        switch (code) {
            case KeyEvent.KEYCODE_F6:
                if (focusToolbar == null) return super.onKeyDown(code, event);
                if (event.getRepeatCount() == 0) event.startTracking();
                return true;
            case KeyEvent.KEYCODE_PLUS:
            case KeyEvent.KEYCODE_EQUALS:
            case KeyEvent.KEYCODE_NUMPAD_ADD:
                transform(zoom * 1.25f, cx, cy, cx, cy);
                return true;
            case KeyEvent.KEYCODE_MINUS:
            case KeyEvent.KEYCODE_NUMPAD_SUBTRACT:
                transform(zoom / 1.25f, cx, cy, cx, cy);
                return true;
            case KeyEvent.KEYCODE_0:
            case KeyEvent.KEYCODE_NUMPAD_0:
                resetZoom();
                return true;
        }
        if (zoom > 1) {
            float step = 48 * getResources().getDisplayMetrics().density;
            switch (code) {
                case KeyEvent.KEYCODE_DPAD_LEFT:  transform(zoom, cx, cy, cx + step, cy); return true;
                case KeyEvent.KEYCODE_DPAD_RIGHT: transform(zoom, cx, cy, cx - step, cy); return true;
                case KeyEvent.KEYCODE_DPAD_UP:    transform(zoom, cx, cy, cx, cy + step); return true;
                case KeyEvent.KEYCODE_DPAD_DOWN:  transform(zoom, cx, cy, cx, cy - step); return true;
            }
        }
        return super.onKeyDown(code, event);
    }

    @Override
    public boolean onKeyUp(int code, KeyEvent event) {
        if (code == KeyEvent.KEYCODE_F6 && focusToolbar != null && event.isTracking()) {
            if (!event.isCanceled()) focusToolbar.run();
            return true;
        }
        return super.onKeyUp(code, event);
    }

    @Override
    public PointerIcon onResolvePointerIcon(MotionEvent event, int pointerIndex) {
        if (watchMode && zoom > 1 && event.isFromSource(InputDevice.SOURCE_MOUSE)) {
            int type = (event.getButtonState() & MotionEvent.BUTTON_PRIMARY) == 0
                    ? PointerIcon.TYPE_GRAB : PointerIcon.TYPE_GRABBING;
            return PointerIcon.getSystemIcon(getContext(), type);
        }
        return super.onResolvePointerIcon(event, pointerIndex);
    }

    @Override
    public boolean dispatchGenericMotionEvent(MotionEvent event) {
        if (watchMode && event.getActionMasked() == MotionEvent.ACTION_SCROLL) {
            boolean mouse = event.isFromSource(InputDevice.SOURCE_MOUSE);
            boolean pad = event.isFromSource(InputDevice.SOURCE_TOUCHPAD)
                    || (mouse && event.getToolType(0) == MotionEvent.TOOL_TYPE_FINGER);
            float x = event.getAxisValue(MotionEvent.AXIS_HSCROLL);
            float y = event.getAxisValue(MotionEvent.AXIS_VSCROLL);
            if ((pad || mouse) && Float.isFinite(x) && Float.isFinite(y)) {
                if (mouse && !pad && y != 0) {
                    float scale = zoom * (float) Math.pow(1.25, y);
                    transform(scale, event.getX(), event.getY(), event.getX(), event.getY());
                    return true;
                }
                if (zoom > 1 && (x != 0 || y != 0)) {
                    ViewConfiguration config = ViewConfiguration.get(getContext());
                    transform(zoom, 0, 0, -x * config.getScaledHorizontalScrollFactor(),
                            y * config.getScaledVerticalScrollFactor());
                    return true;
                }
            }
        }
        return watchMode || super.dispatchGenericMotionEvent(event);
    }

    @Override
    public boolean dispatchTouchEvent(MotionEvent event) {
        int action = event.getActionMasked();
        if (ignoreGestureUntilDown) {
            if (action != MotionEvent.ACTION_DOWN) return true;
            ignoreGestureUntilDown = false;
        }
        if (!watchMode && portraitTrackpad != null
                && getResources().getConfiguration().orientation == android.content.res.Configuration.ORIENTATION_PORTRAIT
                && event.isFromSource(InputDevice.SOURCE_TOUCHSCREEN)
                && event.getToolType(0) == MotionEvent.TOOL_TYPE_FINGER
                && portraitTrackpad.onTouch(this, event)) {
            return true;
        }
        if (watchMode && action == MotionEvent.ACTION_DOWN && !hasFocus()) requestFocus();
        if (watchMode && event.isFromSource(InputDevice.SOURCE_MOUSE)) {
            if (action == MotionEvent.ACTION_DOWN && zoom > 1
                    && (event.getButtonState() & MotionEvent.BUTTON_PRIMARY) != 0) {
                dragMouse = event.getDeviceId();
                mouseX = event.getX();
                mouseY = event.getY();
            }
            if (dragMouse != null && dragMouse == event.getDeviceId()) {
                if (action == MotionEvent.ACTION_MOVE && (event.getButtonState() & MotionEvent.BUTTON_PRIMARY) != 0) {
                    transform(zoom, mouseX, mouseY, event.getX(), event.getY());
                    mouseX = event.getX();
                    mouseY = event.getY();
                } else if (action != MotionEvent.ACTION_DOWN) {
                    dragMouse = null;
                }
                return true;
            }
        }
        if (action == MotionEvent.ACTION_DOWN) moving = false;
        if (watchMode && event.isFromSource(InputDevice.SOURCE_TOUCHSCREEN)) {
            if ((action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL)
                    && panFinger != MotionEvent.INVALID_POINTER_ID) {
                panFinger = MotionEvent.INVALID_POINTER_ID;
                return true;
            }
            if (action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_POINTER_DOWN)
                panFinger = MotionEvent.INVALID_POINTER_ID;
            if (zoom > 1 && (action == MotionEvent.ACTION_DOWN
                    || (moving && action == MotionEvent.ACTION_POINTER_UP && event.getPointerCount() == 2))) {
                int index = action == MotionEvent.ACTION_DOWN ? 0 : 1 - event.getActionIndex();
                if (event.getToolType(index) == MotionEvent.TOOL_TYPE_FINGER) {
                    panFinger = event.getPointerId(index);
                    focusX = event.getX(index);
                    focusY = event.getY(index);
                    moving = false;
                    return true;
                }
            }
            if (action == MotionEvent.ACTION_MOVE && event.getPointerCount() == 1
                    && event.getPointerId(0) == panFinger) {
                transform(zoom, focusX, focusY, event.getX(), event.getY());
                focusX = event.getX();
                focusY = event.getY();
                return true;
            }
        }
        if ((watchMode || localGestures)
                && action == MotionEvent.ACTION_POINTER_DOWN
                && event.getPointerCount() == 2) {
            if (!moving && !watchMode) {
                MotionEvent cancel = MotionEvent.obtain(event);
                cancel.setAction(MotionEvent.ACTION_CANCEL);
                super.dispatchTouchEvent(cancel);
                cancel.recycle();
            }
            moving = true;
            track(event, 0, 1, false);
        } else if (moving) {
            if (action == MotionEvent.ACTION_MOVE && event.getPointerCount() == 2)
                track(event, 0, 1, true);
            // Resume from the two remaining fingers after an extra contact lifts.
            // Their midpoint and spacing can differ from the original pair.
            if (action == MotionEvent.ACTION_POINTER_UP && event.getPointerCount() == 3) {
                int lifted = event.getActionIndex();
                track(event, lifted == 0 ? 1 : 0, lifted == 2 ? 1 : 2, false);
            }
            if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL)
                moving = false;
        } else {
            return watchMode || super.dispatchTouchEvent(event) || action == MotionEvent.ACTION_DOWN;
        }
        return true;
    }

    private void track(MotionEvent event, int first, int second, boolean update) {
        float x = (event.getX(first) + event.getX(second)) * .5f;
        float y = (event.getY(first) + event.getY(second)) * .5f;
        float distance =
                (float) Math.hypot(event.getX(first) - event.getX(second), event.getY(first) - event.getY(second));
        if (update && span > 0 && distance > 0)
            transform(zoom * distance / span, focusX, focusY, x, y);
        focusX = x;
        focusY = y;
        span = distance;
    }

    private void transform(float desiredZoom, float fromX, float fromY, float toX, float toY) {
        float scale = Math.max(1, Math.min(4, desiredZoom));
        float ratio = scale / zoom;
        float cx = getWidth() / 2f, cy = getHeight() / 2f;
        float tx = toX - cx - (fromX - cx - picture.getTranslationX()) * ratio;
        float ty = toY - cy - (fromY - cy - picture.getTranslationY()) * ratio;
        setZoom(scale);
        picture.setTranslationX(clamp(tx, video.getWidth() * scale - getWidth()));
        picture.setTranslationY(clamp(ty, video.getHeight() * scale - getHeight()));
        panFractionX = video.getWidth() > 0 ? picture.getTranslationX() / (video.getWidth() * scale) : 0;
        panFractionY = video.getHeight() > 0 ? picture.getTranslationY() / (video.getHeight() * scale) : 0;
        updateAccessibleView();
    }

    private static float clamp(float coordinate, float overflow) {
        float limit = Math.max(0, overflow / 2);
        return Math.max(-limit, Math.min(limit, coordinate));
    }

    @Override
    protected void onLayout(boolean changed, int left, int top, int right, int bottom) {
        super.onLayout(changed, left, top, right, bottom);
        // Video fitting can take another layout pass after a rotation. Keep the
        // user's anchor even if an intermediate layout has no room to pan.
        float width = video.getWidth() * zoom, height = video.getHeight() * zoom;
        picture.setTranslationX(clamp(panFractionX * width, width - getWidth()));
        picture.setTranslationY(clamp(panFractionY * height, height - getHeight()));
        updateAccessibleView();
    }

    private void setZoom(float scale) {
        float previous = zoom;
        zoom = scale;
        picture.setScaleX(scale);
        picture.setScaleY(scale);
        if (zoomChanged != null && ((previous > 1) != (scale > 1)
                || Math.round(previous * 100) != Math.round(scale * 100))) {
            zoomChanged.accept(scale);
        }
    }

    static final class Position {
        final int display;
        final String name;
        final float scale, x, y;

        Position(int display, String name, float scale, float x, float y) {
            this.display = display;
            this.name = name;
            this.scale = scale;
            this.x = x;
            this.y = y;
        }
    }

    Position position(DesktopSession session) {
        int index = session.currentDisplay;
        hbb.MessageOuterClass.PeerInfo peer = session.peerInfo;
        if (zoom <= 1 || index < 0 || index >= peer.getDisplaysCount()) return null;
        return new Position(index, peer.getDisplays(index).getName(), zoom, panFractionX, panFractionY);
    }

    void restorePosition(Position position, DesktopSession session) {
        int index = session.currentDisplay;
        hbb.MessageOuterClass.PeerInfo peer = session.peerInfo;
        if (index != position.display || index < 0 || index >= peer.getDisplaysCount()
                || !position.name.equals(peer.getDisplays(index).getName())) return;
        panFractionX = position.x;
        panFractionY = position.y;
        setZoom(position.scale);
        requestLayout();
    }

    private void endLocalGesture() {
        // Remaining contacts belong to the previous picture or navigation mode.
        if (moving || panFinger != MotionEvent.INVALID_POINTER_ID || dragMouse != null)
            ignoreGestureUntilDown = true;
        moving = false;
        panFinger = MotionEvent.INVALID_POINTER_ID;
        dragMouse = null;
    }

    void resetZoom() {
        endLocalGesture();
        panFractionX = panFractionY = 0;
        setZoom(1);
        picture.setTranslationX(0);
        picture.setTranslationY(0);
        updateAccessibleView();
    }
}
