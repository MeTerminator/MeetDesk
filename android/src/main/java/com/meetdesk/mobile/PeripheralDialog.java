package com.meetdesk.mobile;

import android.app.AlertDialog;
import android.hardware.input.InputManager;
import android.os.Build;
import android.os.Handler;
import android.view.InputDevice;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

final class PeripheralDialog {
    private PeripheralDialog() {}

    static void show(MainActivity ui, View owner, Handler main, GamepadMapping mapping,
            DesktopPointer pointer, Runnable microphone, Runnable back) {
        InputManager manager = ui.getSystemService(InputManager.class);
        ScrollView scroll = new ScrollView(ui);
        LinearLayout panel = new LinearLayout(ui);
        panel.setOrientation(LinearLayout.VERTICAL);
        panel.setPadding(ui.dp(20), ui.dp(12), ui.dp(20), ui.dp(4));
        scroll.addView(panel);
        LinearLayout devicesPanel = new LinearLayout(ui);
        devicesPanel.setOrientation(LinearLayout.VERTICAL);
        devicesPanel.setPadding(ui.dp(14), ui.dp(4), ui.dp(14), ui.dp(4));
        devicesPanel.setBackground(ui.rounded(0xfff1f5fa, 12));
        panel.addView(devicesPanel);
        String[] categories = {"键盘", "鼠标 / 触控板", "手柄", "其他"};
        TextView[] statuses = new TextView[categories.length];
        for (int i = 0; i < categories.length; i++) {
            LinearLayout row = new LinearLayout(ui);
            row.setGravity(android.view.Gravity.CENTER_VERTICAL);
            row.setMinimumHeight(ui.dp(40));
            devicesPanel.addView(row);
            TextView label = new TextView(ui);
            label.setText(categories[i]);
            label.setTextColor(0xff233244);
            label.setTextSize(15);
            row.addView(label);
            TextView status = new TextView(ui);
            status.setGravity(android.view.Gravity.END);
            status.setPadding(ui.dp(12), 0, 0, 0);
            status.setTextSize(14);
            status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
            row.addView(status, new LinearLayout.LayoutParams(0, -2, 1));
            statuses[i] = status;
        }
        AlertDialog dialog = new AlertDialog.Builder(ui)
                .setTitle("外设")
                .setView(scroll)
                .setNegativeButton("返回", (d, w) -> back.run())
                .setOnCancelListener(d -> back.run())
                .create();
        addAction(ui, panel, dialog, "键盘外设设置", ui::keyboardPeripheralSettings);
        if (pointer.supportsCapture()) {
            addAction(ui, panel, dialog, "捕获鼠标 · Esc 释放", pointer::capture);
        }
        addAction(ui, panel, dialog, "手柄键盘映射", mapping::settings);
        addAction(ui, panel, dialog, "麦克风", microphone);
        TextView hints = new TextView(ui);
        hints.setTextSize(14);
        hints.setTextColor(0xff40526a);
        hints.setPadding(ui.dp(8), ui.dp(12), ui.dp(8), ui.dp(8));
        hints.setLineSpacing(ui.dp(3), 1);
        panel.addView(hints);
        Runnable update = () -> {
            java.util.List<java.util.List<String>> names = peripheralNames(manager);
            for (int i = 0; i < statuses.length; i++) {
                TextView status = statuses[i];
                boolean connected = !names.get(i).isEmpty();
                devicesPanel.getChildAt(i).setVisibility(i == 3 && !connected ? View.GONE : View.VISIBLE);
                String value = connected ? String.join("、", names.get(i)) : "未连接";
                status.setTextColor(connected ? 0xff17684c : 0xff526479);
                if (!value.contentEquals(status.getText())) status.setText(value);
            }
            String help = "Ctrl + Shift + F6 进入工具栏，Esc 返回远控画面。\n\n" + mapping.status();
            if (!help.contentEquals(hints.getText())) hints.setText(help);
        };
        InputManager.InputDeviceListener devices =
                new InputManager.InputDeviceListener() {
                    public void onInputDeviceAdded(int id) { update.run(); }
                    public void onInputDeviceRemoved(int id) { update.run(); }
                    public void onInputDeviceChanged(int id) { update.run(); }
                };
        View.OnAttachStateChangeListener lifetime = new View.OnAttachStateChangeListener() {
            public void onViewAttachedToWindow(View v) {}
            public void onViewDetachedFromWindow(View v) { dialog.dismiss(); }
        };
        dialog.setOnDismissListener(d -> {
            manager.unregisterInputDeviceListener(devices);
            owner.removeOnAttachStateChangeListener(lifetime);
        });
        ui.showSessionMenu(dialog);
        ui.trackDesktopDialog(dialog);
        owner.addOnAttachStateChangeListener(lifetime);
        manager.registerInputDeviceListener(devices, main);
        update.run();
    }

    private static void addAction(MainActivity ui, LinearLayout panel, AlertDialog dialog,
            String label, Runnable action) {
        Button button = ui.button(label, () -> {
            dialog.dismiss();
            action.run();
        });
        LinearLayout.LayoutParams bounds = new LinearLayout.LayoutParams(-1, -2);
        bounds.topMargin = ui.dp(4);
        panel.addView(button, bounds);
    }

    private static java.util.List<java.util.List<String>> peripheralNames(InputManager manager) {
        java.util.List<String> pads = new java.util.ArrayList<>();
        java.util.List<String> keyboards = new java.util.ArrayList<>();
        java.util.List<String> mice = new java.util.ArrayList<>();
        java.util.List<String> others = new java.util.ArrayList<>();
        for (int id : manager.getInputDeviceIds()) {
            InputDevice dev = manager.getInputDevice(id);
            if (dev == null || dev.isVirtual() || (Build.VERSION.SDK_INT >= 29 && !dev.isExternal()))
                continue;
            boolean pad = dev.supportsSource(InputDevice.SOURCE_GAMEPAD)
                    || dev.supportsSource(InputDevice.SOURCE_JOYSTICK);
            boolean keyboard = dev.getKeyboardType() == InputDevice.KEYBOARD_TYPE_ALPHABETIC;
            boolean mouse = dev.supportsSource(InputDevice.SOURCE_MOUSE)
                    || dev.supportsSource(InputDevice.SOURCE_TOUCHPAD);
            if (pad) pads.add(dev.getName());
            if (keyboard) keyboards.add(dev.getName());
            if (mouse) mice.add(dev.getName());
            if (!pad && !keyboard && !mouse) others.add(dev.getName());
        }
        return java.util.Arrays.asList(keyboards, mice, pads, others);
    }
}
