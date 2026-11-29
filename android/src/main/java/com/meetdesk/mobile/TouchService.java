package com.meetdesk.mobile;

import android.accessibilityservice.AccessibilityService;
import android.accessibilityservice.GestureDescription;
import android.graphics.Path;
import android.view.accessibility.AccessibilityEvent;

public final class TouchService extends AccessibilityService {
    static volatile TouchService active;

    @Override
    protected void onServiceConnected() {
        active = this;
    }

    @Override
    public void onDestroy() {
        if (active == this) active = null;
        super.onDestroy();
    }

    @Override
    public void onAccessibilityEvent(AccessibilityEvent ignored) {}

    @Override
    public void onInterrupt() {}

    void key(hbb.MessageOuterClass.KeyEvent event) {
        if (!event.hasSeq() && !event.getPress() && !event.getDown()) return;
        if (event.hasControlKey()
                && event.getControlKey() == hbb.MessageOuterClass.ControlKey.Escape) {
            performGlobalAction(GLOBAL_ACTION_BACK);
            return;
        }
        if (android.os.Build.VERSION.SDK_INT < 33 || getInputMethod() == null) return;
        android.accessibilityservice.InputMethod.AccessibilityInputConnection editor =
                getInputMethod().getCurrentInputConnection();
        if (editor == null) return;
        if (event.hasSeq()) editor.commitText(event.getSeq(), 1, null);
        else if (event.hasUnicode() && Character.isValidCodePoint(event.getUnicode()))
            editor.commitText(new String(Character.toChars(event.getUnicode())), 1, null);
        else if (event.hasControlKey()) {
            int key;
            switch (event.getControlKey()) {
                case Backspace:
                    key = android.view.KeyEvent.KEYCODE_DEL;
                    break;
                case Return:
                    key = android.view.KeyEvent.KEYCODE_ENTER;
                    break;
                case Tab:
                    key = android.view.KeyEvent.KEYCODE_TAB;
                    break;
                case LeftArrow:
                    key = android.view.KeyEvent.KEYCODE_DPAD_LEFT;
                    break;
                case RightArrow:
                    key = android.view.KeyEvent.KEYCODE_DPAD_RIGHT;
                    break;
                case UpArrow:
                    key = android.view.KeyEvent.KEYCODE_DPAD_UP;
                    break;
                case DownArrow:
                    key = android.view.KeyEvent.KEYCODE_DPAD_DOWN;
                    break;
                default:
                    return;
            }
            editor.sendKeyEvent(new android.view.KeyEvent(android.view.KeyEvent.ACTION_DOWN, key));
            editor.sendKeyEvent(new android.view.KeyEvent(android.view.KeyEvent.ACTION_UP, key));
        }
    }

    void gesture(float fromX, float fromY, float toX, float toY, long elapsed) {
        Path path = new Path();
        path.moveTo(fromX, fromY);
        if (fromX != toX || fromY != toY) path.lineTo(toX, toY);
        dispatchGesture(
                new GestureDescription.Builder()
                        .addStroke(
                                new GestureDescription.StrokeDescription(
                                        path, 0, Math.max(40, Math.min(2000, elapsed))))
                        .build(),
                null,
                null);
    }
}
