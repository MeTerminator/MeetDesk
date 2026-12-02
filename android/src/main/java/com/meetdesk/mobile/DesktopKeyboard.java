package com.meetdesk.mobile;

import android.hardware.input.InputManager;
import android.view.KeyEvent;
import android.view.View;

import hbb.MessageOuterClass;
import hbb.MessageOuterClass.ControlKey;

import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.function.Consumer;

/** Forwards physical keys while the remote display owns keyboard focus. */
final class DesktopKeyboard implements View.OnKeyListener, InputManager.InputDeviceListener {
    private final HeldKeys keys;
    private final InputManager inputs;

    static final class HeldKeys {
        private final LinkedHashMap<Long, MessageOuterClass.KeyEvent> held = new LinkedHashMap<>();
        private final Consumer<MessageOuterClass.KeyEvent> send;

        HeldKeys(Consumer<MessageOuterClass.KeyEvent> send) {
            this.send = send;
        }

        private static long source(int device, int code) {
            return ((long) device << 32) | (code & 0xffffffffL);
        }

        void down(int device, int code, MessageOuterClass.KeyEvent key, int meta) {
            long source = source(device, code);
            boolean occupied = held.containsValue(key);
            MessageOuterClass.KeyEvent previous = held.putIfAbsent(source, key);
            if (previous != null || !occupied)
                send.accept(
                        withModifiers(
                                        (previous != null ? previous : key)
                                                .toBuilder().setDown(true),
                                        meta)
                                .build());
        }

        boolean up(int device, int code, int meta) {
            return up(source(device, code), meta);
        }

        private boolean up(long source, int meta) {
            MessageOuterClass.KeyEvent key = held.remove(source);
            if (key == null) return false;
            if (!held.containsValue(key))
                send.accept(withModifiers(key.toBuilder().setDown(false), meta).build());
            return true;
        }

        void release(Integer device) {
            ArrayList<Long> order = new ArrayList<>(held.keySet());
            Collections.reverse(order);
            for (long source : order)
                if (device == null || (int) (source >> 32) == device) up(source, 0);
        }
    }

    DesktopKeyboard(DesktopSession session, View surface) {
        keys = new HeldKeys(session::keyboard);
        inputs = surface.getContext().getSystemService(InputManager.class);
        inputs.registerInputDeviceListener(this, null);
        surface.setFocusableInTouchMode(true);
        surface.setOnKeyListener(this);
        surface.setOnFocusChangeListener(
                (view, focused) -> {
                    if (!focused) release();
                });
        surface.requestFocus();
    }

    void release() {
        keys.release(null);
    }

    void close() {
        inputs.unregisterInputDeviceListener(this);
        release();
    }

    @Override
    public void onInputDeviceAdded(int device) {}

    @Override
    public void onInputDeviceChanged(int device) {
        keys.release(device);
    }

    @Override
    public void onInputDeviceRemoved(int device) {
        keys.release(device);
    }

    @Override
    public boolean onKey(View v, int code, KeyEvent event) {
        if (v != null && v.hasPointerCapture() && code == KeyEvent.KEYCODE_ESCAPE) {
            if (event.getAction() == KeyEvent.ACTION_UP) v.releasePointerCapture();
            return true;
        }
        if (event.getAction() == KeyEvent.ACTION_UP)
            return keys.up(event.getDeviceId(), code, event.getMetaState());
        if (event.getAction() != KeyEvent.ACTION_DOWN) return false;
        ControlKey control = special(code);
        MessageOuterClass.KeyEvent.Builder message = MessageOuterClass.KeyEvent.newBuilder();
        if (control != null) message.setControlKey(control);
        else {
            int ch =
                    event.getUnicodeChar(
                            event.getMetaState()
                                    & (KeyEvent.META_SHIFT_MASK | KeyEvent.META_CAPS_LOCK_ON));
            if (ch < 32 || !Character.isValidCodePoint(ch)) return false;
            message.setChr(ch);
        }
        keys.down(event.getDeviceId(), code, message.build(), event.getMetaState());
        return true;
    }

    static MessageOuterClass.KeyEvent.Builder withModifiers(
            MessageOuterClass.KeyEvent.Builder key, int meta) {
        key.clearModifiers();
        addSides(
                key,
                meta,
                KeyEvent.META_CTRL_ON,
                KeyEvent.META_CTRL_LEFT_ON,
                KeyEvent.META_CTRL_RIGHT_ON,
                ControlKey.Control,
                ControlKey.RControl);
        addSides(
                key,
                meta,
                KeyEvent.META_ALT_ON,
                KeyEvent.META_ALT_LEFT_ON,
                KeyEvent.META_ALT_RIGHT_ON,
                ControlKey.Alt,
                ControlKey.RAlt);
        addSides(
                key,
                meta,
                KeyEvent.META_META_ON,
                KeyEvent.META_META_LEFT_ON,
                KeyEvent.META_META_RIGHT_ON,
                ControlKey.Meta,
                ControlKey.RWin);
        addSides(
                key,
                meta,
                KeyEvent.META_SHIFT_ON,
                KeyEvent.META_SHIFT_LEFT_ON,
                KeyEvent.META_SHIFT_RIGHT_ON,
                ControlKey.Shift,
                ControlKey.RShift);
        if ((meta & KeyEvent.META_CAPS_LOCK_ON) != 0) key.addModifiers(ControlKey.CapsLock);
        if ((meta & KeyEvent.META_NUM_LOCK_ON) != 0) key.addModifiers(ControlKey.NumLock);
        return key;
    }

    private static void addSides(
            MessageOuterClass.KeyEvent.Builder key,
            int meta,
            int generic,
            int leftBit,
            int rightBit,
            ControlKey left,
            ControlKey right) {
        if ((meta & leftBit) != 0 || ((meta & generic) != 0 && (meta & rightBit) == 0))
            key.addModifiers(left);
        if ((meta & rightBit) != 0) key.addModifiers(right);
    }

    static ControlKey special(int code) {
        if (code >= KeyEvent.KEYCODE_NUMPAD_0 && code <= KeyEvent.KEYCODE_NUMPAD_9)
            return ControlKey.forNumber(
                    ControlKey.Numpad0_VALUE + code - KeyEvent.KEYCODE_NUMPAD_0);
        if (code >= KeyEvent.KEYCODE_F1 && code <= KeyEvent.KEYCODE_F12)
            return ControlKey.valueOf("F" + (1 + code - KeyEvent.KEYCODE_F1));
        switch (code) {
            case KeyEvent.KEYCODE_CTRL_LEFT:
                return ControlKey.Control;
            case KeyEvent.KEYCODE_CTRL_RIGHT:
                return ControlKey.RControl;
            case KeyEvent.KEYCODE_ALT_LEFT:
                return ControlKey.Alt;
            case KeyEvent.KEYCODE_ALT_RIGHT:
                return ControlKey.RAlt;
            case KeyEvent.KEYCODE_META_LEFT:
                return ControlKey.Meta;
            case KeyEvent.KEYCODE_META_RIGHT:
                return ControlKey.RWin;
            case KeyEvent.KEYCODE_SHIFT_LEFT:
                return ControlKey.Shift;
            case KeyEvent.KEYCODE_SHIFT_RIGHT:
                return ControlKey.RShift;
            case KeyEvent.KEYCODE_ENTER:
                return ControlKey.Return;
            case KeyEvent.KEYCODE_NUM_LOCK:
                return ControlKey.NumLock;
            case KeyEvent.KEYCODE_NUMPAD_ADD:
                return ControlKey.Add;
            case KeyEvent.KEYCODE_NUMPAD_SUBTRACT:
                return ControlKey.Subtract;
            case KeyEvent.KEYCODE_NUMPAD_MULTIPLY:
                return ControlKey.Multiply;
            case KeyEvent.KEYCODE_NUMPAD_DIVIDE:
                return ControlKey.Divide;
            case KeyEvent.KEYCODE_NUMPAD_DOT:
                return ControlKey.Decimal;
            case KeyEvent.KEYCODE_NUMPAD_COMMA:
                return ControlKey.Separator;
            case KeyEvent.KEYCODE_NUMPAD_EQUALS:
                return ControlKey.Equals;
            case KeyEvent.KEYCODE_SCROLL_LOCK:
                return ControlKey.Scroll;
            case KeyEvent.KEYCODE_BREAK:
                return ControlKey.Pause;
            case KeyEvent.KEYCODE_SYSRQ:
                return ControlKey.Snapshot;
            case KeyEvent.KEYCODE_NUMPAD_ENTER:
                return ControlKey.NumpadEnter;
            case KeyEvent.KEYCODE_SPACE:
                return ControlKey.Space;
            case KeyEvent.KEYCODE_TAB:
                return ControlKey.Tab;
            case KeyEvent.KEYCODE_ESCAPE:
                return ControlKey.Escape;
            case KeyEvent.KEYCODE_DEL:
                return ControlKey.Backspace;
            case KeyEvent.KEYCODE_FORWARD_DEL:
                return ControlKey.Delete;
            case KeyEvent.KEYCODE_DPAD_UP:
                return ControlKey.UpArrow;
            case KeyEvent.KEYCODE_DPAD_DOWN:
                return ControlKey.DownArrow;
            case KeyEvent.KEYCODE_DPAD_LEFT:
                return ControlKey.LeftArrow;
            case KeyEvent.KEYCODE_DPAD_RIGHT:
                return ControlKey.RightArrow;
            case KeyEvent.KEYCODE_MOVE_HOME:
                return ControlKey.Home;
            case KeyEvent.KEYCODE_MOVE_END:
                return ControlKey.End;
            case KeyEvent.KEYCODE_PAGE_UP:
                return ControlKey.PageUp;
            case KeyEvent.KEYCODE_PAGE_DOWN:
                return ControlKey.PageDown;
            case KeyEvent.KEYCODE_INSERT:
                return ControlKey.Insert;
            case KeyEvent.KEYCODE_CAPS_LOCK:
                return ControlKey.CapsLock;
            default:
                return null;
        }
    }
}
