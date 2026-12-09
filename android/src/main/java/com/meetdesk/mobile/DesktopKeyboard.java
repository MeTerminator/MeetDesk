package com.meetdesk.mobile;

import android.hardware.input.InputManager;
import android.view.KeyCharacterMap;
import android.view.KeyEvent;
import android.view.View;

import hbb.MessageOuterClass;
import hbb.MessageOuterClass.ControlKey;

import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.function.Consumer;

/** Forwards physical keys while the remote display owns keyboard focus. */
final class DesktopKeyboard implements View.OnKeyListener, InputManager.InputDeviceListener {
    static final int TOOLBAR_MODIFIERS = KeyEvent.META_CTRL_ON | KeyEvent.META_SHIFT_ON;
    private final DesktopSession session;
    private final View surface;
    private final HeldKeys keys;
    private final InputManager inputs;
    private final Runnable focusToolbar;
    private final HashSet<Integer> toolbarKeyDevices = new HashSet<>();
    private final HashMap<Integer, Boolean> releaseCaptureOnEscapeUp = new HashMap<>();

    static final class HeldKeys {
        private final LinkedHashMap<Long, MessageOuterClass.KeyEvent> held = new LinkedHashMap<>();
        private final HashMap<Integer, Integer> accents = new HashMap<>();
        private final HashSet<Long> accentKeys = new HashSet<>();
        private final Consumer<MessageOuterClass.KeyEvent> send;

        HeldKeys(Consumer<MessageOuterClass.KeyEvent> send) {
            this.send = send;
        }

        private static long source(int device, int code) {
            return ((long) device << 32) | (code & 0xffffffffL);
        }

        boolean textDown(int device, int code, int ch, int meta) {
            boolean dead = (ch & KeyCharacterMap.COMBINING_ACCENT) != 0;
            int character = ch & KeyCharacterMap.COMBINING_ACCENT_MASK;
            if (character < 32 || !Character.isValidCodePoint(character)) return false;
            Integer accent = accents.remove(device);
            if (dead) {
                accentKeys.add(source(device, code));
                if (accent != null) sendAccent(accent);
                if (accent == null || accent != character) accents.put(device, character);
                return true;
            }
            if (accent != null) {
                int composed = KeyCharacterMap.getDeadChar(accent, character);
                if (composed == 0) sendAccent(accent);
                else character = composed;
            }
            down(device, code, MessageOuterClass.KeyEvent.newBuilder().setChr(character).build(), meta);
            return true;
        }

        private void sendAccent(int accent) {
            int spacing = KeyCharacterMap.getDeadChar(accent, ' ');
            send.accept(MessageOuterClass.KeyEvent.newBuilder()
                    .setSeq(new String(Character.toChars(spacing == 0 ? accent : spacing))).setPress(true).build());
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
                                        heldModifiers(meta))
                                .build());
        }

        void repeat(int device, int code, int meta) {
            MessageOuterClass.KeyEvent original = held.get(source(device, code));
            if (original != null)
                send.accept(withModifiers(original.toBuilder().setDown(true), heldModifiers(meta)).build());
        }

        boolean up(int device, int code, int meta) {
            long source = source(device, code);
            return accentKeys.remove(source) || up(source, meta);
        }

        private boolean up(long source, int meta) {
            MessageOuterClass.KeyEvent key = held.remove(source);
            if (key == null) return false;
            if (!held.containsValue(key))
                send.accept(withModifiers(key.toBuilder().setDown(false), heldModifiers(meta)).build());
            return true;
        }

        // Android can report meta state for only the device that generated the event.
        private int heldModifiers(int meta) {
            for (MessageOuterClass.KeyEvent key : held.values()) {
                if (!key.hasControlKey()) continue;
                switch (key.getControlKey()) {
                    case Control: meta |= KeyEvent.META_CTRL_LEFT_ON; break;
                    case RControl: meta |= KeyEvent.META_CTRL_RIGHT_ON; break;
                    case Shift: meta |= KeyEvent.META_SHIFT_LEFT_ON; break;
                    case RShift: meta |= KeyEvent.META_SHIFT_RIGHT_ON; break;
                    case Alt: meta |= KeyEvent.META_ALT_LEFT_ON; break;
                    case RAlt: meta |= KeyEvent.META_ALT_RIGHT_ON; break;
                    case Meta: meta |= KeyEvent.META_META_LEFT_ON; break;
                    case RWin: meta |= KeyEvent.META_META_RIGHT_ON; break;
                    default: break;
                }
            }
            return meta;
        }

        void release(Integer device) {
            if (device == null) {
                accents.clear();
                accentKeys.clear();
            } else {
                accents.remove(device);
                accentKeys.removeIf(source -> (int) (source >> 32) == device);
            }
            ArrayList<Long> order = new ArrayList<>(held.keySet());
            Collections.reverse(order);
            for (long source : order)
                if (device == null || (int) (source >> 32) == device) up(source, 0);
        }
    }

    DesktopKeyboard(DesktopSession session, View surface, Runnable focusToolbar) {
        this.session = session;
        this.surface = surface;
        this.focusToolbar = focusToolbar;
        keys = new HeldKeys(session::keyboard);
        inputs = surface.getContext().getSystemService(InputManager.class);
        inputs.registerInputDeviceListener(this, null);
        surface.setFocusableInTouchMode(true);
        surface.setOnKeyListener(this);
        surface.setOnFocusChangeListener(
                (view, focused) -> {
                    if (!focused) release();
                    updatePeripheral();
                });
        surface.requestFocus();
        updatePeripheral();
    }

    boolean acceptsPeripheral() {
        return surface.isAttachedToWindow() && surface.hasWindowFocus() && surface.isFocused()
                && surface.isShown() && session.hostInputEnabled;
    }

    void updatePeripheral() {
        KeyboardPeripheralService.update(this, acceptsPeripheral());
    }

    boolean dispatchPeripheral(KeyEvent event) {
        return onKey(surface, event.getKeyCode(), event);
    }

    void release() {
        toolbarKeyDevices.clear();
        releaseCaptureOnEscapeUp.clear();
        keys.release(null);
    }

    int modifiers(int eventMeta) {
        return KeyEvent.normalizeMetaState(keys.heldModifiers(eventMeta));
    }

    void close() {
        surface.setOnFocusChangeListener(null);
        KeyboardPeripheralService.update(this, false);
        inputs.unregisterInputDeviceListener(this);
        release();
    }

    @Override
    public void onInputDeviceAdded(int device) {}

    @Override
    public void onInputDeviceChanged(int device) {
        releaseDevice(device);
    }

    @Override
    public void onInputDeviceRemoved(int device) {
        releaseDevice(device);
    }

    private void releaseDevice(int device) {
        toolbarKeyDevices.remove(device);
        releaseCaptureOnEscapeUp.remove(device);
        keys.release(device);
    }

    @Override
    public boolean onKey(View v, int code, KeyEvent event) {
        int editLetter = clipboardLetter(code);
        if (editLetter != 0) {
            if (event.getAction() == KeyEvent.ACTION_DOWN && event.getRepeatCount() == 0) {
                keys.accents.remove(event.getDeviceId());
                session.editShortcut(editLetter);
            }
            return true;
        }
        int meta = modifiers(event.getMetaState());
        if (code == KeyEvent.KEYCODE_F6) {
            int device = event.getDeviceId();
            if (event.getAction() == KeyEvent.ACTION_DOWN && event.getRepeatCount() == 0) {
                if (KeyEvent.metaStateHasModifiers(meta, TOOLBAR_MODIFIERS))
                    toolbarKeyDevices.add(device);
                else toolbarKeyDevices.remove(device);
            }
            if (toolbarKeyDevices.contains(device)) {
                if (event.getAction() == KeyEvent.ACTION_UP) {
                    toolbarKeyDevices.remove(device);
                    if (!event.isCanceled()) focusToolbar.run();
                }
                return true;
            }
        }
        if (code == KeyEvent.KEYCODE_ESCAPE && v != null) {
            // Keep both halves of a press with its original destination, even
            // when pointer capture changes while the key is held.
            int device = event.getDeviceId();
            if (event.getAction() == KeyEvent.ACTION_DOWN && event.getRepeatCount() == 0) {
                if (KeyEvent.metaStateHasNoModifiers(meta) && session.isSendingText()) {
                    releaseCaptureOnEscapeUp.put(device, false);
                    session.cancelText();
                } else if (v.hasPointerCapture()) {
                    releaseCaptureOnEscapeUp.put(device, true);
                } else {
                    releaseCaptureOnEscapeUp.remove(device);
                }
            }
            Boolean releaseCapture = releaseCaptureOnEscapeUp.get(device);
            if (releaseCapture != null) {
                if (event.getAction() == KeyEvent.ACTION_UP) {
                    releaseCaptureOnEscapeUp.remove(device);
                    if (releaseCapture && !event.isCanceled() && v.hasPointerCapture()) v.releasePointerCapture();
                }
                return true;
            }
        }
        if (event.getAction() == KeyEvent.ACTION_UP)
            return keys.up(event.getDeviceId(), code, event.getMetaState());
        if (event.getAction() != KeyEvent.ACTION_DOWN) return false;
        if (event.getRepeatCount() > 0) {
            // Only repeat a press that started on this remote surface.
            keys.repeat(event.getDeviceId(), code, event.getMetaState());
            return special(code) != null || event.isPrintingKey();
        }
        ControlKey control = special(code);
        int device = event.getDeviceId();
        if ((meta & (KeyEvent.META_CTRL_ON | KeyEvent.META_ALT_ON | KeyEvent.META_META_ON)) != 0)
            keys.accents.remove(device);
        if (control == null || (control == ControlKey.Space && keys.accents.containsKey(device))) {
            int character = event.getUnicodeChar(meta & (KeyEvent.META_SHIFT_MASK | KeyEvent.META_CAPS_LOCK_ON));
            return keys.textDown(device, code, character, meta);
        }
        if (!KeyEvent.isModifierKey(code)) keys.accents.remove(device);
        keys.down(device, code, MessageOuterClass.KeyEvent.newBuilder().setControlKey(control).build(), meta);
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
        // The host synthesizes and releases modifiers attached to the packet.
        // A modifier transition must keep its own key down until its matching up.
        if (key.getControlKey() != left
                && ((meta & leftBit) != 0 || ((meta & generic) != 0 && (meta & rightBit) == 0)))
            key.addModifiers(left);
        if (key.getControlKey() != right && (meta & rightBit) != 0) key.addModifiers(right);
    }

    private static int clipboardLetter(int code) {
        switch (code) {
            case KeyEvent.KEYCODE_CUT: return 'x';
            case KeyEvent.KEYCODE_COPY: return 'c';
            case KeyEvent.KEYCODE_PASTE: return 'v';
            default: return 0;
        }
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
            case KeyEvent.KEYCODE_MENU:
                return ControlKey.Apps;
            case KeyEvent.KEYCODE_CLEAR:
                return ControlKey.Clear;
            case KeyEvent.KEYCODE_HELP:
                return ControlKey.Help;
            case KeyEvent.KEYCODE_CAPS_LOCK:
                return ControlKey.CapsLock;
            default:
                return null;
        }
    }
}
