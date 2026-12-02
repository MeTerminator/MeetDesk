package com.meetdesk.mobile;

import android.app.Activity;
import android.app.AlertDialog;
import android.hardware.input.InputManager;
import android.os.Build;
import android.os.Handler;
import android.view.InputDevice;
import android.view.View;

final class PeripheralDialog {
    private PeripheralDialog() {}

    static void show(Activity activity, View owner, Handler main, GamepadMapping mapping, Runnable openSettings) {
        InputManager manager = activity.getSystemService(InputManager.class);
        AlertDialog dialog = new AlertDialog.Builder(activity)
                .setTitle("外设")
                .setMessage("")
                .setPositiveButton("手柄键盘映射", (d, w) -> openSettings.run())
                .setNegativeButton("关闭", null)
                .create();
        Runnable update = () -> dialog.setMessage(peripheralSummary(manager) + "\n\n" + mapping.status());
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
        dialog.show();
        owner.addOnAttachStateChangeListener(lifetime);
        manager.registerInputDeviceListener(devices, main);
        update.run();
    }

    private static String peripheralSummary(InputManager manager) {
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
        String summary = peripheralLine("手柄", pads) + "\n" + peripheralLine("键盘", keyboards)
                + "\n" + peripheralLine("鼠标", mice);
        return others.isEmpty() ? summary : summary + "\n" + peripheralLine("其他", others);
    }

    private static String peripheralLine(String label, java.util.List<String> names) {
        return label + " · " + (names.isEmpty() ? "未连接" : String.join("、", names));
    }
}
