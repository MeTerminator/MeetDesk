package com.meetdesk.mobile;

import android.app.AlertDialog;
import android.content.SharedPreferences;
import android.hardware.input.InputManager;
import android.view.InputDevice;
import android.view.KeyEvent;
import android.view.MotionEvent;

import hbb.MessageOuterClass;
import hbb.MessageOuterClass.ControlKey;

import java.util.HashMap;
import java.util.Map;

/** User-selectable keyboard emulation for games that accept keyboard controls. */
final class GamepadMapping implements InputManager.InputDeviceListener {
    private static final int[] BUTTONS = {
        KeyEvent.KEYCODE_BUTTON_A,
        KeyEvent.KEYCODE_BUTTON_B,
        KeyEvent.KEYCODE_BUTTON_X,
        KeyEvent.KEYCODE_BUTTON_Y,
        KeyEvent.KEYCODE_BUTTON_L1,
        KeyEvent.KEYCODE_BUTTON_R1,
        KeyEvent.KEYCODE_BUTTON_START,
        KeyEvent.KEYCODE_BUTTON_SELECT,
        KeyEvent.KEYCODE_DPAD_UP,
        KeyEvent.KEYCODE_DPAD_DOWN,
        KeyEvent.KEYCODE_DPAD_LEFT,
        KeyEvent.KEYCODE_DPAD_RIGHT
    };
    private static final String[] LABELS = {
        "A", "B", "X", "Y", "LB", "RB", "Start", "Select", "方向上", "方向下", "方向左", "方向右", "左摇杆上",
        "左摇杆下", "左摇杆左", "左摇杆右", "LT", "RT", "左摇杆按下", "右摇杆按下", "右摇杆上", "右摇杆下", "右摇杆左", "右摇杆右",
        "Guide"
    };
    private static final String[] KEYS = {
        "空格", "Esc", "回车", "Tab", "Shift", "Ctrl", "↑", "↓", "←", "→", "W", "A", "S", "D", "E", "Q",
        "R", "F"
    };
    // Existing saved mappings index the first 18 entries.
    private static final String[] CHOICES;

    static {
        java.util.ArrayList<String> keys = new java.util.ArrayList<>(java.util.Arrays.asList(KEYS));
        for (char c = 'A'; c <= 'Z'; c++)
            if (!keys.contains(String.valueOf(c))) keys.add(String.valueOf(c));
        for (char c = '0'; c <= '9'; c++) keys.add(String.valueOf(c));
        for (int i = 1; i <= 12; i++) keys.add("F" + i);
        java.util.Collections.addAll(keys, "Alt", "Meta", "退格", "Delete", "不映射");
        CHOICES = keys.toArray(new String[0]);
    }

    private static final ControlKey[] SPECIAL = {
        ControlKey.Space,
        ControlKey.Escape,
        ControlKey.Return,
        ControlKey.Tab,
        ControlKey.Shift,
        ControlKey.Control,
        ControlKey.UpArrow,
        ControlKey.DownArrow,
        ControlKey.LeftArrow,
        ControlKey.RightArrow
    };
    private static final int[] DEFAULTS = {0, 1, 14, 16, 4, 5, 2, 3, 6, 7, 8, 9, 10, 12, 11, 13};
    private final DesktopPointer pointer;
    private final MainActivity ui;
    private final DesktopSession session;
    private final SharedPreferences prefs;
    private final InputManager manager;
    private final Map<Long, Integer> held = new HashMap<>();
    private final int[] targets = new int[LABELS.length];
    private boolean enabled;
    private static final int[] FLAGS = {
        0x1000, 0x2000, 0x4000, 0x8000, 0x100, 0x200, 0x10, 0x20, 1, 2, 4, 8
    };

    private static ControllerSlots.Pad eventController(
            ControllerSlots slots, int id, boolean allowConnect) {
        ControllerSlots.Pad pad = slots.find(id);
        // Android can dispatch queued input after the device removal callback.
        if (pad != null || !allowConnect || (id >= 0 && InputDevice.getDevice(id) == null)) return pad;
        return slots.acquire(id);
    }

    GamepadMapping(MainActivity ui, DesktopSession session, DesktopPointer pointer) {
        this.pointer = pointer;
        this.ui = ui;
        this.session = session;
        prefs = ui.getSharedPreferences("gamepad", 0);
        enabled = prefs.getBoolean("enabled", false);
        for (int i = 0; i < targets.length; i++) {
            int fallback = i < DEFAULTS.length ? DEFAULTS[i] : CHOICES.length - 1;
            int stored = prefs.getInt(LABELS[i], fallback);
            targets[i] = stored >= 0 && stored < CHOICES.length ? stored : fallback;
        }
        manager = ui.getSystemService(InputManager.class);
        manager.registerInputDeviceListener(this, null);
        updateNativeGamepad();
    }

    String status() {
        if (enabled) return "手柄输入将按当前映射发送为键盘按键";
        return session.gamepadStatus();
    }

    static boolean nativeController(int sources, boolean virtual) {
        return !virtual && ((sources & InputDevice.SOURCE_GAMEPAD) == InputDevice.SOURCE_GAMEPAD
                || (sources & InputDevice.SOURCE_JOYSTICK) == InputDevice.SOURCE_JOYSTICK);
    }

    private void updateNativeGamepad() {
        if (!enabled) {
            for (int id : manager.getInputDeviceIds()) {
                InputDevice input = manager.getInputDevice(id);
                if (input != null && nativeController(input.getSources(), input.isVirtual())) {
                    session.setNativeGamepad(true);
                    return;
                }
            }
        }
        session.setNativeGamepad(false);
    }

    String toggleLabel() {
        return enabled ? "关闭手柄键盘映射" : "启用手柄键盘映射";
    }

    void toggleMapping() {
        release();
        enabled = !enabled;
        prefs.edit().putBoolean("enabled", enabled).apply();
        updateNativeGamepad();
        if (!enabled) connectDevices();
    }

    void settings() {
        String[] rows = new String[LABELS.length + 1];
        rows[0] = toggleLabel();
        for (int i = 0; i < LABELS.length; i++)
            rows[i + 1] = LABELS[i] + "  →  " + CHOICES[targets[i]];
        ui.trackDesktopDialog(new AlertDialog.Builder(ui)
                .setTitle("手柄键盘映射")
                .setItems(
                        rows,
                        (dialog, row) -> {
                            if (row == 0) {
                                toggleMapping();
                                settings();
                                return;
                            }
                            release();
                            int slot = row - 1;
                            ui.trackDesktopDialog(new AlertDialog.Builder(ui)
                                    .setTitle(LABELS[slot])
                                    .setSingleChoiceItems(
                                            CHOICES,
                                            targets[slot],
                                            (picker, choice) -> {
                                                targets[slot] = choice;
                                                prefs.edit().putInt(LABELS[slot], choice).apply();
                                                picker.dismiss();
                                                settings();
                                            })
                                    .show());
                        })
                .show());
    }

    private ScreenKeyLayout overlay;
    private static final String DEFAULT_LAYOUT = "默认方案";
    private static final String LAYOUT_NAMES = "screenLayoutNames";
    private static final String CURRENT_LAYOUT = "currentScreenLayout";

    String currentLayout() {
        return prefs.getString(CURRENT_LAYOUT, DEFAULT_LAYOUT);
    }

    private static String layoutPrefix(String name) {
        if (DEFAULT_LAYOUT.equals(name)) return "overlay.";
        String id = java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(
                name.getBytes(java.nio.charset.StandardCharsets.UTF_8));
        return "namedOverlay." + id + ".";
    }

    private void applyLayout(android.widget.FrameLayout canvas, SharedPreferences.Editor editor, String name) {
        if (overlay != null) toggleOverlay(canvas);
        editor.putString(CURRENT_LAYOUT, name).apply();
        toggleOverlay(canvas);
    }

    void selectLayout(android.widget.FrameLayout canvas) {
        java.util.TreeSet<String> names = new java.util.TreeSet<>(
                prefs.getStringSet(LAYOUT_NAMES, java.util.Collections.emptySet()));
        java.util.ArrayList<String> choices = new java.util.ArrayList<>(names);
        choices.add(0, DEFAULT_LAYOUT);
        String current = currentLayout();
        AlertDialog.Builder dialog = new AlertDialog.Builder(ui).setTitle("屏幕按键方案")
                .setSingleChoiceItems(choices.toArray(new String[0]), choices.indexOf(current), (picker, index) -> {
                    picker.dismiss();
                    applyLayout(canvas, prefs.edit(), choices.get(index));
                })
                .setPositiveButton("复制为新方案", (picker, which) -> copyLayout(canvas, current, names))
                .setNegativeButton("关闭", null);
        if (!DEFAULT_LAYOUT.equals(current)) {
            dialog.setNeutralButton("删除当前方案", (picker, which) -> ui.trackDesktopDialog(
                    new AlertDialog.Builder(ui).setMessage("删除「" + current + "」并切换到默认方案？")
                            .setNegativeButton("取消", null).setPositiveButton("删除", (confirm, ignored) -> {
                                names.remove(current);
                                SharedPreferences.Editor editor = prefs.edit().putStringSet(LAYOUT_NAMES, names);
                                String prefix = layoutPrefix(current);
                                for (String key : prefs.getAll().keySet())
                                    if (key.startsWith(prefix)) editor.remove(key);
                                applyLayout(canvas, editor, DEFAULT_LAYOUT);
                            }).show()));
        }
        ui.trackDesktopDialog(dialog.show());
    }

    private void copyLayout(android.widget.FrameLayout canvas, String source, java.util.Set<String> names) {
        android.widget.EditText name = new android.widget.EditText(ui);
        name.setSingleLine();
        name.setHint("方案名称");
        AlertDialog dialog = new AlertDialog.Builder(ui).setTitle("复制「" + source + "」")
                .setView(name).setNegativeButton("取消", null).setPositiveButton("保存", null).create();
        ui.trackDesktopDialog(dialog);
        dialog.show();
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            String target = name.getText().toString().trim();
            if (target.isEmpty() || DEFAULT_LAYOUT.equals(target) || names.contains(target)) {
                name.setError(target.isEmpty() ? "请输入方案名称" : "该名称已使用");
                return;
            }
            String from = layoutPrefix(source), to = layoutPrefix(target);
            SharedPreferences.Editor editor = prefs.edit();
            for (Map.Entry<String, ?> entry : prefs.getAll().entrySet()) {
                if (!entry.getKey().startsWith(from)) continue;
                String key = to + entry.getKey().substring(from.length());
                Object value = entry.getValue();
                if (value instanceof Float) editor.putFloat(key, (Float) value);
                else if (value instanceof Integer) editor.putInt(key, (Integer) value);
                else if (value instanceof Boolean) editor.putBoolean(key, (Boolean) value);
            }
            names.add(target);
            editor.putStringSet(LAYOUT_NAMES, names);
            dialog.dismiss();
            applyLayout(canvas, editor, target);
        });
    }

    private static final int SWIPE_PAD_SLOT = 32;
    private static final int FIRST_SHORTCUT_SLOT = 64;
    private static final String[] SHORTCUTS = {"Alt", "Ctrl", "1", "2", "3", "4", "Esc", "空格", "回车", "左键", "右键", "滚轮"};

    void selectShortcuts(android.widget.FrameLayout canvas) {
        boolean[] selected = new boolean[SHORTCUTS.length];
        for (int i = 0; i < selected.length; i++)
            selected[i] = prefs.getBoolean(layoutPrefix(currentLayout()) + "show." + SHORTCUTS[i], false);
        ui.trackDesktopDialog(new AlertDialog.Builder(ui)
                .setTitle("屏幕快捷键")
                .setMultiChoiceItems(SHORTCUTS, selected, (dialog, index, checked) -> selected[index] = checked)
                .setNegativeButton("取消", null)
                .setPositiveButton("保存", (dialog, which) -> {
                    SharedPreferences.Editor editor = prefs.edit();
                    for (int i = 0; i < selected.length; i++)
                        editor.putBoolean(layoutPrefix(currentLayout()) + "show." + SHORTCUTS[i], selected[i]);
                    editor.apply();
                    if (overlay != null) toggleOverlay(canvas);
                    toggleOverlay(canvas);
                }).show());
    }


    private boolean inputOverlayAllowed = true;

    void showInputOverlay(boolean show) {
        inputOverlayAllowed = show;
        if (overlay != null) overlay.setVisibility(show ? android.view.View.VISIBLE : android.view.View.GONE);
    }

    boolean overlayVisible() {
        return overlay != null;
    }

    void toggleOverlay(android.widget.FrameLayout canvas) {
        if (overlay != null) {
            pointer.clearOverlayMouse();
            canvas.removeView(overlay);
            overlay = null;
            releaseDeviceKeys(-1);
            return;
        }
        overlay = new ScreenKeyLayout(ui, prefs, layoutPrefix(currentLayout()), () -> releaseDeviceKeys(-1));
        showInputOverlay(inputOverlayAllowed);
        overlay.setMotionEventSplittingEnabled(true);
        canvas.addView(overlay, new android.widget.FrameLayout.LayoutParams(-1, -1));
        if (swipePadEnabled()) {
            addSwipePad();
        } else {
            overlayKey(12, "W", false, 1, 1);
            overlayKey(14, "A", false, 0, 0);
            overlayKey(13, "S", false, 1, 0);
            overlayKey(15, "D", false, 2, 0);
        }
        overlayKey(0, "A", true, 1, 0);
        overlayKey(1, "B", true, 0, 1);
        overlayKey(2, "X", true, 2, 1);
        overlayKey(3, "Y", true, 1, 2);
        int visible = 0;
        for (int i = 0; i < SHORTCUTS.length; i++) {
            if (prefs.getBoolean(layoutPrefix(currentLayout()) + "show." + SHORTCUTS[i], false)) {
                overlayKey(FIRST_SHORTCUT_SLOT + i, SHORTCUTS[i], false, visible % 4, visible / 4);
                visible++;
            }
        }
    }

    boolean swipePadEnabled() {
        return prefs.getBoolean(layoutPrefix(currentLayout()) + "swipePad", false);
    }

    void toggleSwipePad(android.widget.FrameLayout canvas) {
        if (overlay != null) toggleOverlay(canvas);
        prefs.edit().putBoolean(layoutPrefix(currentLayout()) + "swipePad", !swipePadEnabled()).apply();
        toggleOverlay(canvas);
    }

    private void addSwipePad() {
        ScreenDirectionPad pad = new ScreenDirectionPad(ui);
        int size = ui.dp(112);
        android.widget.FrameLayout.LayoutParams layout = new android.widget.FrameLayout.LayoutParams(
                size, size, android.view.Gravity.BOTTOM | android.view.Gravity.LEFT);
        layout.leftMargin = layout.bottomMargin = ui.dp(8);
        overlay.addKey(SWIPE_PAD_SLOT, pad, layout);
        pad.setOnTouchListener(new android.view.View.OnTouchListener() {
            private int finger = -1;

            @Override public boolean onTouch(android.view.View view, MotionEvent event) {
                if (overlay != null && overlay.drag(pad, event)) return true;
                int action = event.getActionMasked();
                if (action == MotionEvent.ACTION_DOWN) finger = event.getPointerId(0);
                if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL
                        || (action == MotionEvent.ACTION_POINTER_UP
                        && event.getPointerId(event.getActionIndex()) == finger)) finger = -1;
                int index = event.findPointerIndex(finger);
                float x = index < 0 ? 0 : 2 * event.getX(index) / pad.getWidth() - 1;
                float y = index < 0 ? 0 : 2 * event.getY(index) / pad.getHeight() - 1;
                int mask = directionMask(x, y);
                // Release the previous direction before pressing its opposite.
                for (int bit = 0; bit < 4; bit++)
                    if ((mask & (1 << bit)) == 0) change(-1, 12 + bit, 12 + bit, false);
                for (int bit = 0; bit < 4; bit++)
                    if ((mask & (1 << bit)) != 0) change(-1, 12 + bit, 12 + bit, true);
                pad.moveThumb(mask == 0 ? 0 : x, mask == 0 ? 0 : y);
                return true;
            }
        });
    }

    static int directionMask(float x, float y) {
        if (x * x + y * y < .04f) return 0;
        // tan(22.5°) separates the eight equal angular sectors.
        int vertical = Math.abs(y) > Math.abs(x) * .41421356f ? (y < 0 ? 1 : 2) : 0;
        int horizontal = Math.abs(x) > Math.abs(y) * .41421356f ? (x < 0 ? 4 : 8) : 0;
        return vertical | horizontal;
    }

    boolean editingLayout() { return overlay != null && overlay.editing(); }

    void editOverlay(android.widget.FrameLayout canvas) {
        if (overlay == null) toggleOverlay(canvas);
        releaseDeviceKeys(-1);
        pointer.clearOverlayMouse();
        overlay.beginEdit();
    }

    private void overlayKey(int slot, String label, boolean right, int col, int row) {
        android.widget.TextView key = new android.widget.TextView(ui);
        boolean shortcut = slot >= FIRST_SHORTCUT_SLOT;
        key.setText(!shortcut && slot >= 12 ? new String[] {"↑", "↓", "←", "→"}[slot - 12] : label);
        key.setContentDescription(shortcut ? label : LABELS[slot] + " → " + CHOICES[targets[slot]]);
        key.setGravity(android.view.Gravity.CENTER);
        key.setTextColor(android.graphics.Color.WHITE);
        android.graphics.drawable.GradientDrawable shape =
                new android.graphics.drawable.GradientDrawable();
        shape.setColor(0x99515c6a);
        shape.setShape(android.graphics.drawable.GradientDrawable.OVAL);
        key.setBackground(shape);
        float density = ui.getResources().getDisplayMetrics().density;
        int size = Math.round(40 * density), gap = Math.round(4 * density);
        android.widget.FrameLayout.LayoutParams layout =
                new android.widget.FrameLayout.LayoutParams(
                        size,
                        size,
                        android.view.Gravity.BOTTOM
                                | (right ? android.view.Gravity.RIGHT : android.view.Gravity.LEFT));
        int offset = gap * 2 + (size + gap) * col;
        if (right) layout.rightMargin = offset;
        else layout.leftMargin = offset;
        layout.bottomMargin = gap * 2 + (size + gap) * row;
        if (shortcut) {
            layout.gravity = android.view.Gravity.TOP | android.view.Gravity.LEFT;
            layout.topMargin = ui.dp(52) + (size + gap) * row;
            layout.bottomMargin = 0;
        }
        overlay.addKey(slot, key, layout);
        android.view.View.OnTouchListener mouse = null;
        if (shortcut) {
            switch (label) {
                case "左键": mouse = pointer.overlayMouse(MotionEvent.BUTTON_PRIMARY, this::mappedModifiers); break;
                case "右键": mouse = pointer.overlayMouse(MotionEvent.BUTTON_SECONDARY, this::mappedModifiers); break;
                case "滚轮": mouse = pointer.overlayMouse(0, this::mappedModifiers); break;
            }
        }
        final android.view.View.OnTouchListener mouseAction = mouse;
        if (mouseAction == null) overlay.allowLock(key);
        key.setOnTouchListener(
                (v, event) -> {
                    if (overlay != null && overlay.drag(key, event)) return true;
                    if (mouseAction != null) return mouseAction.onTouch(v, event);
                    int action = event.getActionMasked();
                    if (overlay != null && overlay.locksOnTap(key)) {
                        if (action == MotionEvent.ACTION_DOWN) armedLocks.add(slot);
                        if (action == MotionEvent.ACTION_UP && armedLocks.remove(slot)) {
                            long id = ((long) -1 << 32) | slot;
                            change(-1, slot, slot, !held.containsKey(id));
                            if (held.containsKey(id)) {
                                lockedViews.put(id, key);
                                shape.setColor(0xff1765ac);
                            }
                        } else if (action == MotionEvent.ACTION_CANCEL) {
                            armedLocks.remove(slot);
                            change(-1, slot, slot, false);
                        }
                        return true;
                    }
                    if (action == MotionEvent.ACTION_DOWN) {
                        change(-1, slot, slot, true);
                        key.setAlpha(.6f);
                    } else if (action == MotionEvent.ACTION_CANCEL
                            || action == MotionEvent.ACTION_UP) {
                        change(-1, slot, slot, false);
                        key.setAlpha(1f);
                    }
                    return true;
                });
    }

    static boolean controllerButton(int code, int sources) {
        return nativeController(sources, false) && mappedButton(code) >= 0;
    }

    boolean button(KeyEvent event) {
        InputDevice device = event.getDevice();
        int sources = event.getSource() | (device == null ? 0 : device.getSources());
        if (!controllerButton(event.getKeyCode(), sources)) return false;
        if (!enabled) {
            int code = event.getKeyCode();
            boolean down = event.getAction() == KeyEvent.ACTION_DOWN;
            int flag = 0;
            for (int i = 0; i < BUTTONS.length; i++) if (BUTTONS[i] == code) flag = FLAGS[i];
            switch (code) {
                case KeyEvent.KEYCODE_BUTTON_THUMBL:
                    flag = 0x40;
                    break;
                case KeyEvent.KEYCODE_BUTTON_THUMBR:
                    flag = 0x80;
                    break;
                case KeyEvent.KEYCODE_BUTTON_MODE:
                    flag = 0x400;
                    break;
            }
            if (flag == 0
                    && code != KeyEvent.KEYCODE_BUTTON_L2
                    && code != KeyEvent.KEYCODE_BUTTON_R2) return false;
            SunshineStream stream = session.sunshine;
            if (stream == null || !stream.supportsGamepad()) return false;
            ControllerSlots.Pad pad = eventController(stream.controllers, event.getDeviceId(), down);
            if (pad == null) return !down;
            if (code == KeyEvent.KEYCODE_BUTTON_L2) {
                if (!hasTrigger(device, MotionEvent.AXIS_LTRIGGER, MotionEvent.AXIS_BRAKE))
                    pad.lt = down ? 255 : 0;
            } else if (code == KeyEvent.KEYCODE_BUTTON_R2) {
                if (!hasTrigger(device, MotionEvent.AXIS_RTRIGGER, MotionEvent.AXIS_GAS))
                    pad.rt = down ? 255 : 0;
            } else pad.buttons = down ? pad.buttons | flag : pad.buttons & ~flag;
            return stream.controllers.update(pad);
        }
        int code = event.getKeyCode();
        int slot = mappedButton(code);
        if (slot < 0 || targets[slot] == CHOICES.length - 1) return false;
        change(event.getDeviceId(), 100 + code, slot, event.getAction() == KeyEvent.ACTION_DOWN);
        return true;
    }

    static int mappedButton(int code) {
        for (int i = 0; i < BUTTONS.length; i++) if (BUTTONS[i] == code) return i;
        switch (code) {
            case KeyEvent.KEYCODE_BUTTON_L2:
                return 16;
            case KeyEvent.KEYCODE_BUTTON_R2:
                return 17;
            case KeyEvent.KEYCODE_BUTTON_THUMBL:
                return 18;
            case KeyEvent.KEYCODE_BUTTON_THUMBR:
                return 19;
            case KeyEvent.KEYCODE_BUTTON_MODE:
                return 24;
            default:
                return -1;
        }
    }

    boolean motion(MotionEvent event) {
        if (!event.isFromSource(InputDevice.SOURCE_JOYSTICK)) return false;
        float x = event.getAxisValue(MotionEvent.AXIS_X),
                y = event.getAxisValue(MotionEvent.AXIS_Y);
        float hx = event.getAxisValue(MotionEvent.AXIS_HAT_X),
                hy = event.getAxisValue(MotionEvent.AXIS_HAT_Y);
        int id = event.getDeviceId();
        float rightX = stick(event, MotionEvent.AXIS_Z, MotionEvent.AXIS_RX);
        float rightY = stick(event, MotionEvent.AXIS_RZ, MotionEvent.AXIS_RY);
        if (!enabled) {
            SunshineStream stream = session.sunshine;
            if (stream == null || !stream.supportsGamepad()) return false;
            ControllerSlots.Pad pad = eventController(stream.controllers, id, true);
            if (pad == null) return false;
            pad.lx = axis(x);
            pad.ly = axis(-y);
            pad.rx = axis(rightX);
            pad.ry = axis(-rightY);
            pad.lt = trigger(event, MotionEvent.AXIS_LTRIGGER, MotionEvent.AXIS_BRAKE, pad.lt);
            pad.rt = trigger(event, MotionEvent.AXIS_RTRIGGER, MotionEvent.AXIS_GAS, pad.rt);
            pad.hat =
                    (hy < -.5f ? 1 : 0)
                            | (hy > .5f ? 2 : 0)
                            | (hx < -.5f ? 4 : 0)
                            | (hx > .5f ? 8 : 0);
            return stream.controllers.update(pad);
        }
        change(id, 12, 12, y < -.45f);
        change(id, 13, 13, y > .45f);
        change(id, 14, 14, x < -.45f);
        change(id, 15, 15, x > .45f);
        change(id, 16, 8, hy < -.5f);
        change(id, 17, 9, hy > .5f);
        change(id, 18, 10, hx < -.5f);
        change(id, 19, 11, hx > .5f);
        change(id, 20, 20, rightY < -.45f);
        change(id, 21, 21, rightY > .45f);
        change(id, 22, 22, rightX < -.45f);
        change(id, 23, 23, rightX > .45f);
        change(
                id,
                24,
                16,
                trigger(event, MotionEvent.AXIS_LTRIGGER, MotionEvent.AXIS_BRAKE, 0) > 127);
        change(
                id,
                25,
                17,
                trigger(event, MotionEvent.AXIS_RTRIGGER, MotionEvent.AXIS_GAS, 0) > 127);
        return true;
    }

    private static float stick(MotionEvent event, int primary, int alternative) {
        InputDevice device = event.getDevice();
        return event.getAxisValue(
                device == null || device.getMotionRange(primary) != null ? primary : alternative);
    }

    private static int axis(float value) {
        return Math.round(Math.max(-1f, Math.min(1f, value)) * 32767);
    }

    private static boolean hasTrigger(InputDevice device, int primary, int alternative) {
        return device != null
                && (device.getMotionRange(primary) != null
                        || device.getMotionRange(alternative) != null);
    }

    private static int trigger(MotionEvent event, int primary, int alternative, int current) {
        InputDevice device = event.getDevice();
        if (device == null) return current;
        int axis = device.getMotionRange(primary) != null ? primary : alternative;
        InputDevice.MotionRange range = device.getMotionRange(axis);
        if (range == null || range.getRange() <= 0) return current;
        float value = (event.getAxisValue(axis) - range.getMin()) / range.getRange();
        return Math.round(255 * Math.min(1f, Math.max(0f, value)));
    }

    private void change(int device, int source, int slot, boolean down) {
        long id = ((long) device << 32) | source;
        if (down && !held.containsKey(id)) {
            int target = slot >= FIRST_SHORTCUT_SLOT ? java.util.Arrays.asList(CHOICES).indexOf(SHORTCUTS[slot - FIRST_SHORTCUT_SLOT]) : targets[slot];
            if (target == CHOICES.length - 1) return;
            if (!held.containsValue(target)) send(target, true);
            held.put(id, target);
        } else if (!down) release(id);
    }

    private final java.util.Set<Integer> armedLocks = new java.util.HashSet<>();
    private final java.util.Map<Long, android.widget.TextView> lockedViews = new java.util.HashMap<>();

    private void release(long id) {
        android.widget.TextView key = lockedViews.remove(id);
        if (key != null)
            ((android.graphics.drawable.GradientDrawable) key.getBackground()).setColor(0x99515c6a);
        Integer target = held.remove(id);
        if (target != null && !held.containsValue(target)) send(target, false);
    }

    private int mappedModifiers() {
        int meta = 0;
        for (int target : held.values()) {
            switch (CHOICES[target]) {
                case "Ctrl": meta |= KeyEvent.META_CTRL_ON; break;
                case "Shift": meta |= KeyEvent.META_SHIFT_ON; break;
                case "Alt": meta |= KeyEvent.META_ALT_ON; break;
                case "Meta": meta |= KeyEvent.META_META_ON; break;
            }
        }
        return meta;
    }

    private void send(int target, boolean down) {
        MessageOuterClass.KeyEvent.Builder key =
                MessageOuterClass.KeyEvent.newBuilder().setDown(down);
        if (target < SPECIAL.length) key.setControlKey(SPECIAL[target]);
        else {
            String name = CHOICES[target];
            if (name.length() == 1) key.setChr(Character.toLowerCase(name.charAt(0)));
            else
                key.setControlKey(
                        name.equals("退格") ? ControlKey.Backspace : ControlKey.valueOf(name));
        }
        // The host reconciles modifier state on every event, including ordinary keys.
        session.keyboard(DesktopKeyboard.withModifiers(key, mappedModifiers()).build());
    }

    void focusLost() {
        pointer.clearOverlayMouse();
        SunshineStream stream = session.sunshine;
        if (stream != null) stream.controllers.neutralize();
        releaseMappedKeys();
    }

    private void releaseMappedKeys() {
        armedLocks.clear();
        for (long id : new java.util.ArrayList<>(held.keySet())) release(id);
    }

    void release() {
        pointer.clearOverlayMouse();
        SunshineStream stream = session.sunshine;
        if (stream != null) stream.controllers.clear();
        releaseMappedKeys();
    }

    @Override
    public void onInputDeviceRemoved(int device) {
        updateNativeGamepad();
        SunshineStream stream = session.sunshine;
        if (stream != null) stream.controllers.remove(device);
        if (!enabled && device >= 0 && stream != null && stream.supportsGamepad()) {
            for (int other : manager.getInputDeviceIds())
                if (other != device) onInputDeviceAdded(other);
        }
        releaseDeviceKeys(device);
    }

    private void releaseDeviceKeys(int device) {
        if (device == -1) armedLocks.clear();
        for (long id : new java.util.ArrayList<>(held.keySet()))
            if ((int) (id >> 32) == device) release(id);
    }

    @Override
    public void onInputDeviceAdded(int device) {
        InputDevice input = manager.getInputDevice(device);
        if (input == null || !nativeController(input.getSources(), input.isVirtual())) return;
        if (!enabled) session.setNativeGamepad(true);
        connectController(device);
    }

    void connectDevices() {
        for (int id : manager.getInputDeviceIds()) onInputDeviceAdded(id);
    }

    void connectController(int device) {
        if (enabled) return;
        SunshineStream stream = session.sunshine;
        if (stream == null || !stream.supportsGamepad()) return;
        ControllerSlots.Pad pad = stream.controllers.acquire(device);
        if (pad != null) stream.controllers.update(pad);
    }

    @Override
    public void onInputDeviceChanged(int device) {
        InputDevice input = manager.getInputDevice(device);
        if (input == null || !nativeController(input.getSources(), input.isVirtual())) {
            onInputDeviceRemoved(device);
        } else {
            releaseDeviceKeys(device);
            onInputDeviceAdded(device);
        }
    }

    void close() {
        release();
        manager.unregisterInputDeviceListener(this);
    }
}
