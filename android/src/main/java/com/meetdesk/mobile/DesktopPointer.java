package com.meetdesk.mobile;

import android.hardware.input.InputManager;
import android.util.SparseIntArray;
import android.view.GestureDetector;
import android.view.InputDevice;
import android.view.MotionEvent;
import android.view.View;

final class DesktopPointer implements InputManager.InputDeviceListener {
    private final DesktopSession session;
    private final SparseIntArray deviceButtons = new SparseIntArray();
    private final SparseIntArray suppressedButtons = new SparseIntArray();
    private int padButtons, overlayButtons, pressed;
    private int overlayGeneration;
    private long captureDeadline;
    private final Runnable requestCapture = this::requestCaptureWhenFocused;
    private float relativeX, relativeY;
    private int relativeDevice = Integer.MIN_VALUE;

    DesktopKeyboard keyboard;

    private int modifiers(MotionEvent event) {
        int meta = event.getMetaState();
        return keyboard == null ? meta : keyboard.modifiers(meta);
    }

    boolean supportsCapture() {
        String platform = session.peerInfo.getPlatform();
        return session.control && ("Windows".equalsIgnoreCase(platform) || "Mac OS".equalsIgnoreCase(platform)
                || "macOS".equalsIgnoreCase(platform))
                && DesktopSession.versionAtLeast(session.peerInfo.getVersion(), 1, 4, 5);
    }

    void capture() {
        if (!supportsCapture()) return;
        captureDeadline = android.os.SystemClock.uptimeMillis() + 1500;
        viewport.video.post(requestCapture);
    }

    private void requestCaptureWhenFocused() {
        View view = viewport.video;
        view.removeCallbacks(requestCapture);
        if (android.os.SystemClock.uptimeMillis() >= captureDeadline || view.hasPointerCapture()) return;
        if (view.hasWindowFocus() && view.requestFocus()) view.requestPointerCapture();
        // Android can return dialog focus before InputDispatcher accepts capture.
        view.postDelayed(requestCapture, 80);
    }
    private float wheelX, wheelY;
    private int wheelDevice = Integer.MIN_VALUE, wheelMeta, wheelUnits;
    private final DesktopCursor.Position stroke = new DesktopCursor.Position();

    // Sample once per gesture. Late host positions must not interrupt an active drag.
    private void anchorPointer() {
        if (session.cursor != null) session.cursor.anchor(stroke, buttonHeld());
    }

    private void cancelPendingTap() {
        // A delayed pad click would otherwise land at the new pointer position.
        if (lastTapSource != null && gestureOwner == null) cancelGesture();
    }

    private void prepareOverlayPress() {
        cancelPendingTap();
        anchorPointer();
    }

    boolean trackpad, tablet;
    Runnable modeChanged;
    Runnable captureActivity;

    boolean buttonHeld() { return pressed != 0; }

    String modeName() {
        return tablet ? "多点触控" : trackpad ? "鼠标指针" : "屏幕触控";
    }
    private GestureDetector gestures;
    private View gestureOwner, lastTapSource, pointerView;
    private boolean secondTap, dragging, directPressed, heldButtonStroke;
    private SunshineStream screenContact;
    private int directDevice = Integer.MIN_VALUE, directMeta, touchSlop;
    private float touchX, touchY, downRawX, downRawY;
    private final Runnable holdDirect = this::pressDirect;
    private float dragX, dragY;
    private int firstTapMeta;

    private final DesktopViewport viewport;
    private android.widget.LinearLayout mousePad, padKeys;

    private boolean mousePadLeft;

    void setMousePadLeft(boolean left) {
        mousePadLeft = left;
        if (mousePad != null) mousePad.setLayoutParams(mousePadBounds());
    }

    private android.widget.FrameLayout.LayoutParams mousePadBounds() {
        float density = mousePad.getResources().getDisplayMetrics().density;
        int side = mousePadLeft ? android.view.Gravity.LEFT : android.view.Gravity.RIGHT;
        android.widget.FrameLayout.LayoutParams bounds = new android.widget.FrameLayout.LayoutParams(
                Math.round(100 * density), Math.round(110 * density), side | android.view.Gravity.CENTER_VERTICAL);
        int margin = Math.round(6 * density);
        bounds.setMargins(margin, 0, margin, 0);
        return bounds;
    }

    private boolean inputOverlayAllowed = true;

    void showInputOverlay(boolean show) {
        inputOverlayAllowed = show;
        if (mousePad != null) mousePad.setVisibility(show ? android.view.View.VISIBLE : android.view.View.GONE);
    }

    boolean mousePadVisible() {
        return mousePad != null;
    }

    void toggleMousePad(android.widget.FrameLayout canvas) {
        if (mousePad != null) {
            if (heldButtonStroke || gestureOwner == mousePad.getChildAt(0) || lastTapSource == mousePad.getChildAt(0)) cancelGesture();
            padButtons = 0;
            updateButtons(0);
            canvas.removeView(mousePad);
            mousePad = null;
            padKeys = null;
            return;
        }
        mousePad = new android.widget.LinearLayout(canvas.getContext());
        showInputOverlay(inputOverlayAllowed);
        mousePad.setOrientation(android.widget.LinearLayout.VERTICAL);
        android.graphics.drawable.GradientDrawable shape =
                new android.graphics.drawable.GradientDrawable();
        shape.setColor(0xbb293441);
        float density = canvas.getResources().getDisplayMetrics().density;
        shape.setCornerRadius(12 * density);
        mousePad.setBackground(shape);
        canvas.addView(mousePad, mousePadBounds());
        android.widget.TextView pad = new android.widget.TextView(canvas.getContext());
        pad.setGravity(android.view.Gravity.CENTER);
        pad.setTextColor(android.graphics.Color.WHITE);
        pad.setText("触控板");
        mousePad.addView(pad, new android.widget.LinearLayout.LayoutParams(-1, 0, 1));
        pad.setOnTouchListener(this::trackpadTouch);
        padKeys = new android.widget.LinearLayout(canvas.getContext());
        mousePad.addView(padKeys);
        for (int i = 0; i < 2; i++) {
            final int button = i == 0 ? 1 : 2;
            android.widget.Button key = new android.widget.Button(canvas.getContext());
            key.setText(i == 0 ? "左键" : "右键");
            key.setTextColor(android.graphics.Color.WHITE);
            key.setPadding(0, 0, 0, 0);
            key.setBackgroundTintList(new android.content.res.ColorStateList(
                    new int[][] {{android.R.attr.state_pressed}, {}},
                    new int[] {0xff2165b6, 0xff424e5b}));
            padKeys.addView(key, new android.widget.LinearLayout.LayoutParams(0, Math.round(48 * density), 1));
            key.setOnClickListener(v -> {
                prepareOverlayPress();
                click(button, 0);
            });
            key.setOnTouchListener(new View.OnTouchListener() {
                int finger = -1;

                @Override public boolean onTouch(View v, MotionEvent event) {
                    int action = event.getActionMasked();
                    if (action == MotionEvent.ACTION_DOWN) {
                        finger = event.getPointerId(0);
                        prepareOverlayPress();
                        padButtons |= button;
                        key.setPressed(true);
                    } else if (action == MotionEvent.ACTION_CANCEL || action == MotionEvent.ACTION_UP
                            || (action == MotionEvent.ACTION_POINTER_UP
                            && event.getPointerId(event.getActionIndex()) == finger)) {
                        finger = -1;
                        padButtons &= ~button;
                        key.setPressed(false);
                    }
                    updateButtons(modifiers(event));
                    return true;
                }
            });
        }
    }

    void clearOverlayMouse() {
        overlayGeneration++;
        overlayButtons = 0;
        updateButtons(0);
    }

    // A zero button identifies the two-axis scroll control.
    View.OnTouchListener overlayMouse(int button, java.util.function.IntSupplier modifiers) {
        return new View.OnTouchListener() {
            int finger = -1, generation;
            float lastX, lastY;

            @Override public boolean onTouch(View key, MotionEvent event) {
                int action = event.getActionMasked();
                int meta = modifiers(event) | modifiers.getAsInt();
                if (action == MotionEvent.ACTION_DOWN) {
                    generation = overlayGeneration;
                    finger = event.getPointerId(0);
                    lastX = event.getX();
                    lastY = event.getY();
                    if (button != 0) prepareOverlayPress();
                    overlayButtons |= button;
                    updateButtons(meta);
                    key.setAlpha(.65f);
                    return true;
                }
                if (action == MotionEvent.ACTION_CANCEL || action == MotionEvent.ACTION_UP
                        || (action == MotionEvent.ACTION_POINTER_UP
                        && event.getPointerId(event.getActionIndex()) == finger)) {
                    if (generation == overlayGeneration) {
                        overlayButtons &= ~button;
                        updateButtons(meta);
                    }
                    key.setAlpha(1);
                    finger = -1;
                    return true;
                }
                int index = event.findPointerIndex(finger);
                if (action != MotionEvent.ACTION_MOVE || generation != overlayGeneration || index < 0)
                    return true;
                float x = event.getX(index), y = event.getY(index);
                float dx = x - lastX, dy = y - lastY;
                if (button == 0) {
                    float step = 32 * key.getResources().getDisplayMetrics().density;
                    wheel((windowsHost() ? -dx : dx) / step, -dy / step, event.getDeviceId(), meta);
                } else if (dx != 0 || dy != 0) {
                    moveCursor(viewport.video, dx, dy, meta);
                }
                lastX = x;
                lastY = y;
                return true;
            }
        };
    }

    DesktopPointer(DesktopSession session, DesktopViewport viewport) {
        this.session = session;
        this.viewport = viewport;
    }

    String windowGestureHint() {
        if (tablet) return "多根手指可直接操作远端应用。";
        if (trackpad) return "拖动窗口时，先将指针移到标题栏，轻点一下，紧接着按住第二下并滑动。";
        return session.touchStream() != null ? "单指直接触控远端，滑动可滚动页面。"
                : "当前使用鼠标模拟，轻点左击，按住滑动可拖拽。";
    }

    void trackpad(boolean enabled) {
        release();
        tablet = false;
        trackpad = enabled;
        viewport.localGestures = !enabled;
        if (modeChanged != null) modeChanged.run();
    }

    boolean tablet(boolean enabled) {
        if (enabled && !session.touchRequirement().isEmpty()) return false;
        release();
        trackpad = false;
        tablet = enabled;
        viewport.localGestures = !enabled;
        if (modeChanged != null) modeChanged.run();
        return true;
    }

    private boolean sendTouches(View view, MotionEvent event) {
        int action = event.getActionMasked();
        SunshineStream stream = session.touchStream();
        if (stream == null) {
            // Ignore tails of interrupted gestures. A fresh press exits tablet mode.
            if (action == MotionEvent.ACTION_DOWN) tablet(false);
            return true;
        }
        switch (action) {
            case MotionEvent.ACTION_DOWN:
            case MotionEvent.ACTION_POINTER_DOWN:
                cancelPendingTap();
                session.cancelText();
                break;
            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_POINTER_UP:
            case MotionEvent.ACTION_MOVE:
                break;
            case MotionEvent.ACTION_CANCEL:
                stream.cancelTouches();
                return true;
            default:
                return false;
        }
        boolean canceled = canceledRelease(event);
        for (int i = 0; i < event.getPointerCount(); i++) {
            if (action != MotionEvent.ACTION_MOVE && i != event.getActionIndex()) continue;
            float x = Math.max(0, Math.min(1, event.getX(i) / view.getWidth()));
            float y = Math.max(0, Math.min(1, event.getY(i) / view.getHeight()));
            stream.touch(action, canceled, event.getPointerId(i), x, y, Math.min(1, event.getPressure(i)));
        }
        return true;
    }

    void attach(View view, java.util.function.Consumer<Boolean> showCaptureControl) {
        pointerView = view;
        touchSlop = android.view.ViewConfiguration.get(view.getContext()).getScaledTouchSlop();
        gestures =
                new GestureDetector(
                        view.getContext(),
                        new GestureDetector.SimpleOnGestureListener() {
                            @Override
                            public boolean onDown(MotionEvent event) {
                                return true;
                            }

                            @Override
                            public boolean onSingleTapConfirmed(MotionEvent event) {
                                click(1, modifiers(event));
                                return true;
                            }

                            @Override
                            public void onLongPress(MotionEvent event) {
                                if (secondTap) beginDrag(modifiers(event));
                                else click(2, modifiers(event));
                            }

                            @Override
                            public boolean onDoubleTap(MotionEvent first) {
                                firstTapMeta = modifiers(first);
                                return true;
                            }

                            @Override
                            public boolean onDoubleTapEvent(MotionEvent event) {
                                int action = event.getActionMasked();
                                if (action == MotionEvent.ACTION_DOWN) {
                                    secondTap = true;
                                    dragX = event.getX();
                                    dragY = event.getY();
                                }
                                return true;
                            }

                            @Override
                            public boolean onScroll(
                                    MotionEvent start, MotionEvent end, float dx, float dy) {
                                if (end.getPointerCount() > 1) {
                                    float step =
                                            24 * view.getResources().getDisplayMetrics().density;
                                    wheel(-dx / step, -dy / step, end);
                                } else {
                                    moveCursor(view, -dx, -dy, modifiers(end));
                                }
                                return true;
                            }
                        });
        gestures.setIsLongpressEnabled(true);
        InputManager inputs = view.getContext().getSystemService(InputManager.class);
        android.view.ViewTreeObserver.OnWindowFocusChangeListener windowFocus = focused -> {
            if (!focused) release();
            else view.post(requestCapture);
        };
        View.OnAttachStateChangeListener lifetime = new View.OnAttachStateChangeListener() {
            public void onViewAttachedToWindow(View v) {
                v.getViewTreeObserver().addOnWindowFocusChangeListener(windowFocus);
                inputs.registerInputDeviceListener(DesktopPointer.this, null);
            }
            public void onViewDetachedFromWindow(View v) {
                v.getViewTreeObserver().removeOnWindowFocusChangeListener(windowFocus);
                inputs.unregisterInputDeviceListener(DesktopPointer.this);
                release();
                captureDeadline = 0;
                view.removeCallbacks(requestCapture);
                suppressedButtons.clear();
            }
        };
        view.addOnAttachStateChangeListener(lifetime);
        if (view.isAttachedToWindow()) lifetime.onViewAttachedToWindow(view);
        viewport.captureChanged = captured -> {
            captureDeadline = 0;
            view.removeCallbacks(requestCapture);
            if (!captured) release();
            showCaptureControl.accept(captured);
        };
        view.setOnCapturedPointerListener(this::captured);
        view.setOnGenericMotionListener(this::handle);
        view.setOnTouchListener(this::handle);
        viewport.portraitTrackpad = (source, event) -> {
            if (!relativeTouch(source, event) || !session.hostInputEnabled
                    || view.getWidth() == 0 || view.getHeight() == 0) return false;
            if (event.getActionMasked() == MotionEvent.ACTION_DOWN && !view.hasFocus()) view.requestFocus();
            return trackpadTouch(source, event);
        };
    }

    private void moveCursor(View view, float dx, float dy, int meta) {
        float scale = viewport.picture.getScaleX();
        stroke.x = Math.max(0, Math.min(1, stroke.x + dx / (view.getWidth() * scale)));
        stroke.y = Math.max(0, Math.min(1, stroke.y + dy / (view.getHeight() * scale)));
        session.pointer(0, stroke.x, stroke.y, meta);
    }

    private final android.graphics.Matrix gestureScale = new android.graphics.Matrix();

    private boolean relativeTouch(View source, MotionEvent event) {
        if (tablet) return false;
        if (trackpad) return true;
        // Choose the route on down, even if a virtual button changes mid-stroke.
        return event.getActionMasked() == MotionEvent.ACTION_DOWN
                ? buttonHeld() && !directPressed
                : heldButtonStroke && gestureOwner == source;
    }

    private boolean trackpadTouch(View source, MotionEvent event) {
        // Android delivers video touches in unscaled view coordinates. Gesture thresholds
        // and the separate floating touchpad both use physical screen pixels.
        float scale = viewport.picture.getScaleX();
        if (source != pointerView || scale == 1f) return trackpadMotion(source, event);
        MotionEvent scaled = MotionEvent.obtain(event);
        try {
            gestureScale.setScale(scale, scale);
            scaled.transform(gestureScale);
            return trackpadMotion(source, scaled);
        } finally {
            scaled.recycle();
        }
    }

    private boolean trackpadMotion(View source, MotionEvent event) {
        int action = event.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN) {
            if (buttonHeld() || gestureOwner != null || (lastTapSource != null && lastTapSource != source)) cancelGesture();
            lastTapSource = null;
            anchorPointer();
            gestureOwner = source;
            heldButtonStroke = buttonHeld();
            if (heldButtonStroke) {
                dragX = event.getX();
                dragY = event.getY();
            }
        } else if (source != gestureOwner) {
            return true;
        }
        if (action == MotionEvent.ACTION_CANCEL || canceledRelease(event) || action == MotionEvent.ACTION_POINTER_UP
                || (action == MotionEvent.ACTION_POINTER_DOWN && (dragging || heldButtonStroke))) {
            // Once a finger leaves a scroll, the remaining contact must not move the cursor.
            cancelGesture();
            return true;
        }
        // A separate finger holds the virtual button. Repeated strokes only move
        // the pointer, even if the moving finger pauses before or between strokes.
        if (heldButtonStroke) {
            if (action == MotionEvent.ACTION_MOVE || action == MotionEvent.ACTION_UP) {
                float x = event.getX(), y = event.getY();
                if (x != dragX || y != dragY) moveCursor(pointerView, x - dragX, y - dragY, modifiers(event));
                dragX = x;
                dragY = y;
            }
            if (action == MotionEvent.ACTION_UP) {
                heldButtonStroke = false;
                gestureOwner = null;
            }
            return true;
        }
        // A second finger can turn a pending double tap into a two-finger scroll.
        if (action == MotionEvent.ACTION_POINTER_DOWN) secondTap = false;
        // Windows maximizes a title bar on the second down. Commit the double
        // click only on release, after ruling out both a hold and a drag.
        if (secondTap) {
            if (action == MotionEvent.ACTION_MOVE || action == MotionEvent.ACTION_UP) {
                int meta = modifiers(event);
                // Queued input can reach us before GestureDetector's long-press callback.
                if (!dragging && event.getEventTime() - event.getDownTime()
                        >= android.view.ViewConfiguration.getLongPressTimeout()) {
                    beginDrag(meta);
                }
                for (int i = 0; !dragging && i < event.getHistorySize(); i++)
                    dragTo(event.getHistoricalX(i), event.getHistoricalY(i), meta);
                dragTo(event.getX(), event.getY(), meta);
            }
            if (action == MotionEvent.ACTION_UP) {
                if (!dragging) {
                    click(1, firstTapMeta);
                    click(1, modifiers(event));
                }
                cancelGesture(modifiers(event));
            }
            return true;
        }
        gestures.onTouchEvent(event);
        if (action == MotionEvent.ACTION_UP) {
            gestureOwner = null;
            lastTapSource = source;
        }
        return true;
    }

    private void beginDrag(int meta) {
        if (dragging) return;
        dragging = true;
        session.pointer(0, stroke.x, stroke.y, meta);
        updateButtons(meta);
    }

    private void dragTo(float x, float y, int meta) {
        float dx = x - dragX, dy = y - dragY;
        if (!dragging) {
            if (Math.hypot(dx, dy) <= touchSlop) return;
            beginDrag(meta);
        }
        if (dx != 0 || dy != 0) moveCursor(pointerView, dx, dy, meta);
        dragX = x;
        dragY = y;
    }

    private void cancelGesture() {
        cancelGesture(0);
    }

    private void cancelGesture(int meta) {
        gestureOwner = null;
        lastTapSource = null;
        secondTap = false;
        heldButtonStroke = false;
        dragging = false;
        if (gestures != null) {
            long now = android.os.SystemClock.uptimeMillis();
            MotionEvent cancel = MotionEvent.obtain(now, now, MotionEvent.ACTION_CANCEL, 0, 0, 0);
            gestures.onTouchEvent(cancel);
            cancel.recycle();
        }
        updateButtons(meta);
    }

    private void updateButtons(int meta) {
        int state = padButtons | overlayButtons | (dragging || directPressed ? MotionEvent.BUTTON_PRIMARY : 0);
        for (int i = 0; i < deviceButtons.size(); i++) state |= deviceButtons.valueAt(i);
        for (int bit = 1; bit <= MotionEvent.BUTTON_FORWARD; bit <<= 1) {
            if (((pressed ^ state) & bit) != 0)
                session.pointer((bit << 3) | ((state & bit) != 0 ? 1 : 2), stroke.x, stroke.y, meta);
        }
        pressed = state;
    }

    void suspendInput() {
        captureDeadline = 0;
        pointerView.removeCallbacks(requestCapture);
        if (pointerView.hasPointerCapture()) pointerView.releasePointerCapture();
        release();
    }

    private void release() {
        for (int i = 0; i < deviceButtons.size(); i++) {
            int id = deviceButtons.keyAt(i);
            suppressedButtons.put(id, suppressedButtons.get(id) | deviceButtons.valueAt(i));
        }
        deviceButtons.clear();
        overlayGeneration++;
        overlayButtons = padButtons = 0;
        if (padKeys != null) {
            for (int i = 0; i < padKeys.getChildCount(); i++) padKeys.getChildAt(i).setPressed(false);
        }
        clearDirect();
        cancelGesture();
        wheelX = wheelY = relativeX = relativeY = 0;
        SunshineStream stream = session.sunshine;
        if (stream != null) stream.cancelTouches();
    }

    public void onInputDeviceRemoved(int id) {
        if (id == directDevice) clearDirect();
        deviceButtons.delete(id);
        suppressedButtons.delete(id);
        updateButtons(0);
    }

    public void onInputDeviceAdded(int id) {}
    public void onInputDeviceChanged(int id) {}

    private void click(int bit, int meta) {
        if ((pressed & bit) != 0) return;
        session.pointer(0, stroke.x, stroke.y, meta);
        session.pointer((bit << 3) | 1, stroke.x, stroke.y, meta);
        session.pointer((bit << 3) | 2, stroke.x, stroke.y, meta);
    }

    private boolean windowsHost() {
        return "windows".equalsIgnoreCase(session.peerInfo.getPlatform());
    }

    private void wheel(float x, float y, MotionEvent event) {
        wheel(x, y, event.getDeviceId(), modifiers(event));
    }

    private void wheel(float x, float y, int device, int meta) {
        if (!Float.isFinite(x) || !Float.isFinite(y)) return;
        int units = windowsHost() ? 120 : 1;
        if (device != wheelDevice || meta != wheelMeta || units != wheelUnits) {
            wheelX = wheelY = 0;
            wheelDevice = device;
            wheelMeta = meta;
            wheelUnits = units;
        }
        wheelX += x * units;
        wheelY += y * units;
        int dx = (int) wheelX, dy = (int) wheelY;
        if (dx != 0 || dy != 0) {
            session.scroll(dx, dy, units == 120, meta);
            wheelX -= dx;
            wheelY -= dy;
        }
    }

    private void hardwareWheel(MotionEvent event) {
        cancelPendingTap();
        float horizontal = event.getAxisValue(MotionEvent.AXIS_HSCROLL);
        // The Windows host negates protocol X before sending WM_MOUSEHWHEEL.
        wheel(windowsHost() ? -horizontal : horizontal, event.getAxisValue(MotionEvent.AXIS_VSCROLL), event);
    }

    private boolean captured(View view, MotionEvent event) {
        if (captureActivity != null) captureActivity.run();
        int action = event.getActionMasked();
        if (!event.isFromSource(InputDevice.SOURCE_MOUSE_RELATIVE)) {
            // Touchpads can keep their own source during pointer capture.
            // Their absolute finger coordinates cannot be used as mouse deltas.
            if (action != MotionEvent.ACTION_SCROLL || !event.isFromSource(InputDevice.SOURCE_TOUCHPAD))
                return false;
            hardwareWheel(event);
            return true;
        }
        if (action == MotionEvent.ACTION_CANCEL) {
            cancelMouse(event.getDeviceId());
            return true;
        }
        int id = event.getDeviceId(), meta = modifiers(event);
        if (action == MotionEvent.ACTION_MOVE || action == MotionEvent.ACTION_HOVER_MOVE) {
            if (relativeDevice != id) {
                relativeDevice = id;
                relativeX = relativeY = 0;
            }
            for (int i = 0; i < event.getHistorySize(); i++) {
                relativeX += event.getHistoricalX(i);
                relativeY += event.getHistoricalY(i);
            }
            relativeX += event.getX();
            relativeY += event.getY();
            int dx = (int) relativeX, dy = (int) relativeY;
            if (dx != 0 || dy != 0) {
                cancelPendingTap();
                session.relativeMouse(dx, dy, meta);
            }
            relativeX -= dx;
            relativeY -= dy;
        } else if (action == MotionEvent.ACTION_SCROLL) {
            hardwareWheel(event);
        }
        if (action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_BUTTON_PRESS) cancelPendingTap();
        recordButtons(event, event.getButtonState() & 31);
        return true;
    }

    private void cancelMouse(int id) {
        int held = deviceButtons.get(id);
        if (held != 0) suppressedButtons.put(id, suppressedButtons.get(id) | held);
        deviceButtons.delete(id);
        if (relativeDevice == id) relativeX = relativeY = 0;
        if (wheelDevice == id) wheelX = wheelY = 0;
        updateButtons(0);
    }

    private void recordButtons(MotionEvent event, int state) {
        int action = event.getActionMasked(), id = event.getDeviceId();
        int suppressed = suppressedButtons.get(id) & state;
        if (action == MotionEvent.ACTION_DOWN) suppressed = 0;
        else if (action == MotionEvent.ACTION_BUTTON_PRESS) suppressed &= ~event.getActionButton();
        if (suppressed == 0) suppressedButtons.delete(id);
        else suppressedButtons.put(id, suppressed);
        int held = state & ~suppressed;
        if (held == 0) deviceButtons.delete(id);
        else deviceButtons.put(id, held);
        updateButtons(modifiers(event));
    }

    private void pressDirect() {
        if (directPressed || directDevice == Integer.MIN_VALUE) return;
        stroke.x = touchX;
        stroke.y = touchY;
        session.pointer(0, stroke.x, stroke.y, directMeta);
        directPressed = true;
        updateButtons(directMeta);
    }

    private void clearDirect() {
        if (screenContact != null) {
            screenContact.cancelTouches();
            screenContact = null;
        }
        if (pointerView != null) pointerView.removeCallbacks(holdDirect);
        directDevice = Integer.MIN_VALUE;
        directPressed = false;
    }

    int canceledFinger = -1;

    private boolean canceledRelease(MotionEvent event) {
        int action = event.getActionMasked();
        return (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_POINTER_UP)
                && ((event.getFlags() & MotionEvent.FLAG_CANCELED) != 0
                    || event.getPointerId(event.getActionIndex()) == canceledFinger);
    }

    private boolean directTouch(MotionEvent event, float x, float y) {
        int action = event.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN) {
            cancelPendingTap();
            clearDirect();
            updateButtons(modifiers(event));
            directDevice = event.getDeviceId();
            screenContact = session.touchStream();
            if (screenContact != null) {
                session.cancelText();
                screenContact.touch(action, false, event.getPointerId(0), x, y, Math.min(1, event.getPressure()));
                return true;
            }
            directMeta = modifiers(event);
            touchX = x;
            touchY = y;
            downRawX = event.getRawX();
            downRawY = event.getRawY();
            // Let the viewport claim a pinch before committing a remote mouse press.
            pointerView.postDelayed(holdDirect, android.view.ViewConfiguration.getLongPressTimeout());
            return true;
        }
        if (event.getDeviceId() != directDevice) return true;
        // Keep a stroke on the channel that received DOWN, even across a kernel switch.
        if (screenContact != null) {
            if (action == MotionEvent.ACTION_CANCEL || screenContact != session.touchStream()) {
                clearDirect();
            } else if (action == MotionEvent.ACTION_MOVE || action == MotionEvent.ACTION_UP) {
                screenContact.touch(action, canceledRelease(event), event.getPointerId(0), x, y,
                        Math.min(1, event.getPressure()));
                if (action == MotionEvent.ACTION_UP) {
                    screenContact = null;
                    clearDirect();
                }
            }
            return true;
        }
        directMeta = modifiers(event);
        if (canceledRelease(event)) action = MotionEvent.ACTION_CANCEL;
        if (action == MotionEvent.ACTION_MOVE || action == MotionEvent.ACTION_UP) {
            if (!directPressed) {
                float dx = event.getRawX() - downRawX, dy = event.getRawY() - downRawY;
                if (dx * dx + dy * dy > touchSlop * touchSlop) {
                    pressDirect();
                } else if (action == MotionEvent.ACTION_UP) {
                    touchX = x;
                    touchY = y;
                    pressDirect();
                }
            }
            if (directPressed && (x != stroke.x || y != stroke.y)) {
                stroke.x = x;
                stroke.y = y;
                session.pointer(0, x, y, directMeta);
            }
        }
        if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) {
            clearDirect();
            updateButtons(directMeta);
        }
        return true;
    }

    private boolean handle(View view, MotionEvent event) {
        int action = event.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN && !view.hasFocus()) view.requestFocus();
        float x = Math.max(0, Math.min(1, event.getX() / view.getWidth()));
        float y = Math.max(0, Math.min(1, event.getY() / view.getHeight()));
        boolean mouse = event.isFromSource(InputDevice.SOURCE_MOUSE)
                || event.getToolType(0) == MotionEvent.TOOL_TYPE_MOUSE;
        if (action == MotionEvent.ACTION_SCROLL) {
            if (!mouse && !event.isFromSource(InputDevice.SOURCE_TOUCHPAD)) return false;
            if (mouse) {
                stroke.x = x;
                stroke.y = y;
            }
            session.pointer(0, stroke.x, stroke.y, modifiers(event));
            hardwareWheel(event);
            return true;
        }
        if (!mouse && tablet) return sendTouches(view, event);
        if (!mouse && relativeTouch(view, event))
            return trackpadTouch(view, event);
        if (event.isFromSource(InputDevice.SOURCE_TOUCHSCREEN)
                && (event.getToolType(0) == MotionEvent.TOOL_TYPE_FINGER || event.getToolType(0) == MotionEvent.TOOL_TYPE_UNKNOWN))
            return directTouch(event, x, y);
        if (action == MotionEvent.ACTION_CANCEL) {
            cancelMouse(event.getDeviceId());
            return true;
        }
        stroke.x = x;
        stroke.y = y;
        switch (action) {
            case MotionEvent.ACTION_DOWN:
            case MotionEvent.ACTION_MOVE:
            case MotionEvent.ACTION_HOVER_MOVE:
            case MotionEvent.ACTION_BUTTON_PRESS:
            case MotionEvent.ACTION_BUTTON_RELEASE:
            case MotionEvent.ACTION_UP:
                cancelPendingTap();
                session.pointer(0, x, y, modifiers(event));
                int state = mouse ? event.getButtonState() & 31 : MotionEvent.BUTTON_PRIMARY;
                if (action == MotionEvent.ACTION_UP || (!mouse && action == MotionEvent.ACTION_HOVER_MOVE)) state = 0;
                recordButtons(event, state);
                return true;
            default:
                return false;
        }
    }
}
