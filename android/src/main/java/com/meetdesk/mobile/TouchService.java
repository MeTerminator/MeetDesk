package com.meetdesk.mobile;

import android.accessibilityservice.AccessibilityService;
import android.accessibilityservice.GestureDescription;
import android.graphics.Path;
import android.os.SystemClock;
import android.view.KeyEvent;
import android.view.accessibility.AccessibilityEvent;

import hbb.MessageOuterClass.ControlKey;
import hbb.MessageOuterClass.KeyboardMode;

public final class TouchService extends AccessibilityService {
    static volatile TouchService active;
    volatile Object connectionToken;

    @Override
    protected void onServiceConnected() {
        connectionToken = new Object();
        active = this;
    }

    @Override
    public boolean onUnbind(android.content.Intent intent) {
        if (active == this) active = null;
        return super.onUnbind(intent);
    }

    @Override
    public void onDestroy() {
        if (active == this) active = null;
        super.onDestroy();
    }

    @Override
    public void onAccessibilityEvent(AccessibilityEvent event) {
        if (event.getEventType() == AccessibilityEvent.TYPE_VIEW_SCROLLED)
            lastViewScroll = event.getEventTime();
    }

    private volatile long lastViewScroll = -1;

    boolean isViewScrolling() {
        long last = lastViewScroll;
        return last >= 0 && SystemClock.uptimeMillis() - last < 200;
    }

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
        String text = editorText(event);
        if (text != null) {
            editor.commitText(text, 1, null);
            return;
        }
        int key = editorKey(event);
        if (key == KeyEvent.KEYCODE_UNKNOWN) return;
        long now = SystemClock.uptimeMillis();
        int meta = editorModifiers(event);
        KeyEvent down = new KeyEvent(now, now, KeyEvent.ACTION_DOWN, key, 0, meta);
        // TextView tracks selection extension from Shift key transitions in its editable buffer.
        KeyEvent shift = (meta & KeyEvent.META_SHIFT_ON) == 0 ? null :
                new KeyEvent(now, now, KeyEvent.ACTION_DOWN, KeyEvent.KEYCODE_SHIFT_LEFT, 0, meta);
        if (shift != null) editor.sendKeyEvent(shift);
        editor.sendKeyEvent(down);
        editor.sendKeyEvent(KeyEvent.changeAction(down, KeyEvent.ACTION_UP));
        if (shift != null) editor.sendKeyEvent(KeyEvent.changeAction(shift, KeyEvent.ACTION_UP));
    }

    static String editorText(hbb.MessageOuterClass.KeyEvent event) {
        if (event.hasSeq()) return event.getSeq();
        int code;
        if (event.hasUnicode()) {
            code = event.getUnicode();
        } else if (event.hasChr() && event.getMode() == KeyboardMode.Legacy
                && (editorModifiers(event) & ~(KeyEvent.META_SHIFT_ON | KeyEvent.META_NUM_LOCK_ON)) == 0) {
            code = event.getChr();
            if (Character.isISOControl(code)) return null;
        } else {
            return null;
        }
        if (!Character.isValidCodePoint(code)
                || (code >= Character.MIN_SURROGATE && code <= Character.MAX_SURROGATE)) return null;
        return new String(Character.toChars(code));
    }

    static int editorModifiers(hbb.MessageOuterClass.KeyEvent event) {
        int meta = 0;
        for (ControlKey modifier : event.getModifiersList()) {
            switch (modifier) {
                case Shift: case RShift: meta |= KeyEvent.META_SHIFT_ON; break;
                case Control: case RControl: meta |= KeyEvent.META_CTRL_ON; break;
                case Alt: case RAlt: meta |= KeyEvent.META_ALT_ON; break;
                case NumLock: meta |= KeyEvent.META_NUM_LOCK_ON; break;
                case Meta: case RWin: meta |= KeyEvent.META_META_ON; break;
                default: break;
            }
        }
        return meta;
    }

    // Navigation legends on a standard numeric keypad, indexed by digit.
    private static final int[] KEYPAD_NAVIGATION = {
        KeyEvent.KEYCODE_INSERT, KeyEvent.KEYCODE_MOVE_END, KeyEvent.KEYCODE_DPAD_DOWN,
        KeyEvent.KEYCODE_PAGE_DOWN, KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_UNKNOWN,
        KeyEvent.KEYCODE_DPAD_RIGHT, KeyEvent.KEYCODE_MOVE_HOME, KeyEvent.KEYCODE_DPAD_UP,
        KeyEvent.KEYCODE_PAGE_UP
    };

    static int editorKey(hbb.MessageOuterClass.KeyEvent event) {
        if (event.hasChr() && event.getMode() == KeyboardMode.Legacy) {
            int ch = event.getChr();
            if (ch >= 'a' && ch <= 'z') return KeyEvent.KEYCODE_A + ch - 'a';
            if (ch >= 'A' && ch <= 'Z') return KeyEvent.KEYCODE_A + ch - 'A';
            if (ch >= '0' && ch <= '9') return KeyEvent.KEYCODE_0 + ch - '0';
            // Legacy peers can send the shifted US-layout symbol along with the modifiers.
            if ((editorModifiers(event) & KeyEvent.META_SHIFT_ON) != 0) {
                int digit = ")!@#$%^&*(".indexOf(ch);
                if (digit >= 0) return KeyEvent.KEYCODE_0 + digit;
            }
            switch (ch) {
                case '/': case '?': return KeyEvent.KEYCODE_SLASH;
                case '.': case '>': return KeyEvent.KEYCODE_PERIOD;
                case ',': case '<': return KeyEvent.KEYCODE_COMMA;
                case '-': case '_': return KeyEvent.KEYCODE_MINUS;
                case '=': case '+': return KeyEvent.KEYCODE_EQUALS;
                case '[': case '{': return KeyEvent.KEYCODE_LEFT_BRACKET;
                case ']': case '}': return KeyEvent.KEYCODE_RIGHT_BRACKET;
                case ';': case ':': return KeyEvent.KEYCODE_SEMICOLON;
                case '\'': case '"': return KeyEvent.KEYCODE_APOSTROPHE;
                case '\\': case '|': return KeyEvent.KEYCODE_BACKSLASH;
                case '`': case '~': return KeyEvent.KEYCODE_GRAVE;
                case ' ': return KeyEvent.KEYCODE_SPACE;
            }
        }
        if (!event.hasControlKey()) return KeyEvent.KEYCODE_UNKNOWN;
        int value = event.getControlKeyValue();
        if (value >= ControlKey.Numpad0_VALUE && value <= ControlKey.Numpad9_VALUE) {
            int digit = value - ControlKey.Numpad0_VALUE;
            return event.getModifiersList().contains(ControlKey.NumLock)
                    ? KeyEvent.KEYCODE_NUMPAD_0 + digit : KEYPAD_NAVIGATION[digit];
        }
        switch (event.getControlKey()) {
            case F1: return KeyEvent.KEYCODE_F1;
            case F2: return KeyEvent.KEYCODE_F2;
            case F3: return KeyEvent.KEYCODE_F3;
            case F4: return KeyEvent.KEYCODE_F4;
            case F5: return KeyEvent.KEYCODE_F5;
            case F6: return KeyEvent.KEYCODE_F6;
            case F7: return KeyEvent.KEYCODE_F7;
            case F8: return KeyEvent.KEYCODE_F8;
            case F9: return KeyEvent.KEYCODE_F9;
            case F10: return KeyEvent.KEYCODE_F10;
            case F11: return KeyEvent.KEYCODE_F11;
            case F12: return KeyEvent.KEYCODE_F12;
            case Insert: return KeyEvent.KEYCODE_INSERT;
            case Add: return KeyEvent.KEYCODE_NUMPAD_ADD;
            case Subtract: return KeyEvent.KEYCODE_NUMPAD_SUBTRACT;
            case Multiply: return KeyEvent.KEYCODE_NUMPAD_MULTIPLY;
            case Divide: return KeyEvent.KEYCODE_NUMPAD_DIVIDE;
            case Decimal: return event.getModifiersList().contains(ControlKey.NumLock)
                    ? KeyEvent.KEYCODE_NUMPAD_DOT : KeyEvent.KEYCODE_FORWARD_DEL;
            case Separator: return KeyEvent.KEYCODE_NUMPAD_COMMA;
            case Equals: return KeyEvent.KEYCODE_NUMPAD_EQUALS;
            case Space: return KeyEvent.KEYCODE_SPACE;
            case Backspace: return KeyEvent.KEYCODE_DEL;
            case Delete: return KeyEvent.KEYCODE_FORWARD_DEL;
            case Return: return KeyEvent.KEYCODE_ENTER;
            case NumpadEnter: return KeyEvent.KEYCODE_NUMPAD_ENTER;
            case Tab: return KeyEvent.KEYCODE_TAB;
            case LeftArrow: return KeyEvent.KEYCODE_DPAD_LEFT;
            case RightArrow: return KeyEvent.KEYCODE_DPAD_RIGHT;
            case UpArrow: return KeyEvent.KEYCODE_DPAD_UP;
            case DownArrow: return KeyEvent.KEYCODE_DPAD_DOWN;
            case Home: return KeyEvent.KEYCODE_MOVE_HOME;
            case End: return KeyEvent.KEYCODE_MOVE_END;
            case PageUp: return KeyEvent.KEYCODE_PAGE_UP;
            case PageDown: return KeyEvent.KEYCODE_PAGE_DOWN;
            default: return KeyEvent.KEYCODE_UNKNOWN;
        }
    }

    GestureDescription.StrokeDescription scrollSegment(
            GestureDescription.StrokeDescription previous, float x, float y, float toX, float toY,
            boolean finish, GestureResultCallback callback) {
        Path path = new Path();
        path.moveTo(x, y);
        if (x != toX || y != toY) path.lineTo(toX, toY);
        GestureDescription.StrokeDescription stroke = previous == null
                ? new GestureDescription.StrokeDescription(path, 0, 16, !finish)
                : previous.continueStroke(path, 0, finish ? 48 : 16, !finish);
        return dispatchGesture(new GestureDescription.Builder().addStroke(stroke).build(), callback, null)
                ? stroke : null;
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
