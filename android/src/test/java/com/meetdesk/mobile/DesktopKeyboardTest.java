package com.meetdesk.mobile;

import static org.junit.Assert.*;

import android.view.KeyEvent;
import android.view.InputDevice;

import hbb.MessageOuterClass;
import hbb.MessageOuterClass.ControlKey;

import org.junit.Test;

import java.util.Arrays;

public class DesktopKeyboardTest {
    @Test
    public void onlyPhysicalControllersRequireNativeGamepadStartup() {
        assertFalse(GamepadMapping.nativeController(InputDevice.SOURCE_KEYBOARD, false));
        assertFalse(GamepadMapping.nativeController(InputDevice.SOURCE_MOUSE, false));
        assertFalse(GamepadMapping.nativeController(InputDevice.SOURCE_GAMEPAD, true));
        assertTrue(GamepadMapping.nativeController(InputDevice.SOURCE_GAMEPAD, false));
        assertTrue(GamepadMapping.nativeController(
                InputDevice.SOURCE_JOYSTICK | InputDevice.SOURCE_KEYBOARD, false));
    }

    @Test
    public void unplugAndFocusLossReleaseOnlyOutstandingHostKeys() {
        java.util.List<MessageOuterClass.KeyEvent> sent = new java.util.ArrayList<>();
        DesktopKeyboard.HeldKeys held = new DesktopKeyboard.HeldKeys(sent::add);
        MessageOuterClass.KeyEvent ctrl =
                MessageOuterClass.KeyEvent.newBuilder().setControlKey(ControlKey.RControl).build();
        MessageOuterClass.KeyEvent letter =
                MessageOuterClass.KeyEvent.newBuilder().setChr('f').build();
        held.down(1, 114, ctrl, KeyEvent.META_CTRL_RIGHT_ON);
        held.down(2, 114, ctrl, KeyEvent.META_CTRL_RIGHT_ON);
        held.release(1);
        assertEquals(1, sent.size());
        held.down(2, 34, letter, KeyEvent.META_CTRL_RIGHT_ON);
        held.release(null);
        assertEquals(4, sent.size());
        assertEquals(letter.toBuilder().addModifiers(ControlKey.RControl).build(), sent.get(2));
        assertEquals(ctrl, sent.get(3));
        assertFalse(held.up(2, 114, 0));
    }

    @Test
    public void modifierOnOneKeyboardSurvivesReleaseOfAnotherKeyboard() {
        java.util.List<MessageOuterClass.KeyEvent> sent = new java.util.ArrayList<>();
        DesktopKeyboard.HeldKeys held = new DesktopKeyboard.HeldKeys(sent::add);
        MessageOuterClass.KeyEvent alt =
                MessageOuterClass.KeyEvent.newBuilder().setControlKey(ControlKey.RAlt).build();
        MessageOuterClass.KeyEvent tab =
                MessageOuterClass.KeyEvent.newBuilder().setControlKey(ControlKey.Tab).build();
        held.down(1, KeyEvent.KEYCODE_ALT_RIGHT, alt, KeyEvent.META_ALT_RIGHT_ON);
        held.down(2, KeyEvent.KEYCODE_TAB, tab, 0);
        held.repeat(2, KeyEvent.KEYCODE_TAB, 0);
        held.release(2);
        for (int i = 1; i <= 3; i++)
            assertEquals(Arrays.asList(ControlKey.RAlt), sent.get(i).getModifiersList());
        held.up(1, KeyEvent.KEYCODE_ALT_RIGHT, 0);
        assertEquals(alt, sent.get(4));
        held.down(2, KeyEvent.KEYCODE_TAB, tab, 0);
        assertTrue(sent.get(5).getModifiersList().isEmpty());
    }

    @Test
    public void staleRepeatCannotReviveAReleasedKeyOrBorrowAnotherDevicesPress() {
        java.util.List<MessageOuterClass.KeyEvent> sent = new java.util.ArrayList<>();
        DesktopKeyboard.HeldKeys held = new DesktopKeyboard.HeldKeys(sent::add);
        MessageOuterClass.KeyEvent key = MessageOuterClass.KeyEvent.newBuilder().setChr('a').build();
        int code = KeyEvent.KEYCODE_A;
        held.down(1, code, key, 0);
        held.down(2, code, key, 0);
        held.release(1);
        held.repeat(1, code, 0);
        assertEquals(1, sent.size());
        held.repeat(2, code, KeyEvent.META_SHIFT_ON);
        assertEquals(Arrays.asList(ControlKey.Shift), sent.get(1).getModifiersList());
        assertEquals('a', sent.get(1).getChr());
        held.release(null);
        held.repeat(2, code, 0);
        assertEquals(3, sent.size());
        assertFalse(held.up(2, code, 0));
        held.down(2, code, key, 0);
        assertTrue(held.up(2, code, 0));
        assertEquals(5, sent.size());
    }

    @Test
    public void physicalAndScreenKeypadsUseTheSameProtocolKeys() {
        for (int i = 0; i <= 9; i++) {
            assertEquals(
                    ControlKey.forNumber(ControlKey.Numpad0_VALUE + i),
                    DesktopKeyboard.special(KeyEvent.KEYCODE_NUMPAD_0 + i));
            assertEquals(
                    DesktopKeyboard.special(KeyEvent.KEYCODE_NUMPAD_0 + i),
                    ScreenKeyboard.numpad(Integer.toString(i)));
        }
        assertEquals(ControlKey.Add, ScreenKeyboard.numpad("+"));
        assertEquals(ControlKey.Decimal, DesktopKeyboard.special(KeyEvent.KEYCODE_NUMPAD_DOT));
        assertEquals(ControlKey.Return, DesktopKeyboard.special(KeyEvent.KEYCODE_ENTER));
        assertEquals(ControlKey.NumpadEnter, ScreenKeyboard.numpad("回车"));
    }

    @Test
    public void compositeControllerKeepsDpadWhileKeyboardRetainsLetters() {
        int keyboard = android.view.InputDevice.SOURCE_KEYBOARD;
        int composite = keyboard | android.view.InputDevice.SOURCE_GAMEPAD;
        assertTrue(GamepadMapping.controllerButton(KeyEvent.KEYCODE_DPAD_LEFT, composite));
        assertFalse(GamepadMapping.controllerButton(KeyEvent.KEYCODE_DPAD_LEFT, keyboard));
        assertFalse(GamepadMapping.controllerButton(KeyEvent.KEYCODE_R, composite));
        assertFalse(GamepadMapping.controllerButton(KeyEvent.KEYCODE_BACK, android.view.InputDevice.SOURCE_MOUSE));
    }

    @Test
    public void windowsKeyIsNotSynthesizedTwiceDuringAChord() {
        java.util.List<MessageOuterClass.KeyEvent> sent = new java.util.ArrayList<>();
        DesktopKeyboard.HeldKeys held = new DesktopKeyboard.HeldKeys(sent::add);
        held.down(1, KeyEvent.KEYCODE_META_LEFT, MessageOuterClass.KeyEvent.newBuilder()
                .setControlKey(ControlKey.Meta).build(), KeyEvent.META_META_LEFT_ON);
        held.textDown(1, KeyEvent.KEYCODE_R, 'r', KeyEvent.META_META_LEFT_ON);
        assertTrue(sent.get(0).getModifiersList().isEmpty());
        assertEquals(Arrays.asList(ControlKey.Meta), sent.get(1).getModifiersList());
    }

    @Test
    public void chordsPreserveModifierSidesAndLockState() {
        MessageOuterClass.KeyEvent.Builder packet = MessageOuterClass.KeyEvent.newBuilder();
        int meta =
                KeyEvent.META_CTRL_ON
                        | KeyEvent.META_CTRL_RIGHT_ON
                        | KeyEvent.META_SHIFT_LEFT_ON
                        | KeyEvent.META_SHIFT_RIGHT_ON
                        | KeyEvent.META_NUM_LOCK_ON;
        assertEquals(
                Arrays.asList(
                        ControlKey.RControl,
                        ControlKey.Shift,
                        ControlKey.RShift,
                        ControlKey.NumLock),
                DesktopKeyboard.withModifiers(packet, meta).getModifiersList());
        assertEquals(
                Arrays.asList(ControlKey.Alt),
                DesktopKeyboard.withModifiers(packet, KeyEvent.META_ALT_ON).getModifiersList());
        assertTrue(DesktopKeyboard.withModifiers(packet, 0).getModifiersList().isEmpty());
    }
}
