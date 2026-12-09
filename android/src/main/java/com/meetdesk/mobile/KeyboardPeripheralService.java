package com.meetdesk.mobile;

import android.accessibilityservice.AccessibilityService;
import android.accessibilityservice.AccessibilityServiceInfo;
import android.os.Build;
import android.view.InputDevice;
import android.view.KeyEvent;
import android.view.accessibility.AccessibilityEvent;

import java.lang.ref.WeakReference;

/** Routes external keyboard events while a controllable remote display owns focus. */
public final class KeyboardPeripheralService extends AccessibilityService {
    private static WeakReference<DesktopKeyboard> target = new WeakReference<>(null);
    private static KeyboardPeripheralService connected;

    static void update(DesktopKeyboard keyboard, boolean focused) {
        if (focused) target = new WeakReference<>(keyboard);
        else if (target.get() == keyboard) target.clear();
        if (connected != null) connected.updateFilter();
    }

    private void updateFilter() {
        AccessibilityServiceInfo info = getServiceInfo();
        if (info == null) return;
        int flag = AccessibilityServiceInfo.FLAG_REQUEST_FILTER_KEY_EVENTS;
        boolean enabled = target.get() != null;
        if (enabled == ((info.flags & flag) != 0)) return;
        if (enabled) info.flags |= flag;
        else info.flags &= ~flag;
        setServiceInfo(info);
    }

    @Override protected void onServiceConnected() {
        connected = this;
        updateFilter();
    }

    @Override protected boolean onKeyEvent(KeyEvent event) {
        DesktopKeyboard keyboard = target.get();
        if (keyboard == null || !keyboard.acceptsPeripheral()) return false;
        InputDevice device = event.getDevice();
        if (device == null || device.isVirtual() || !event.isFromSource(InputDevice.SOURCE_KEYBOARD)
                || device.getKeyboardType() != InputDevice.KEYBOARD_TYPE_ALPHABETIC
                || (Build.VERSION.SDK_INT >= 29 && !device.isExternal())) return false;
        // A combined controller and keyboard can report its D-pad as keyboard input.
        // Let the normal activity path apply the user's gamepad mapping first.
        if (GamepadMapping.controllerButton(event.getKeyCode(), device.getSources() | event.getSource()))
            return false;
        return keyboard.dispatchPeripheral(event);
    }

    @Override public void onDestroy() {
        if (connected == this) {
            connected = null;
            DesktopKeyboard keyboard = target.get();
            if (keyboard != null) keyboard.release();
        }
        super.onDestroy();
    }

    @Override public void onAccessibilityEvent(AccessibilityEvent event) {}
    @Override public void onInterrupt() {
        DesktopKeyboard keyboard = target.get();
        if (keyboard != null) keyboard.release();
    }
}
