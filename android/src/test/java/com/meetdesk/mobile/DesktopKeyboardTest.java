package com.meetdesk.mobile;

import static org.junit.Assert.*;

import android.view.KeyEvent;

import hbb.MessageOuterClass;
import hbb.MessageOuterClass.ControlKey;

import org.junit.Test;

import java.util.Arrays;

public class DesktopKeyboardTest {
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
        assertEquals(letter, sent.get(2));
        assertEquals(ctrl, sent.get(3));
        assertFalse(held.up(2, 114, 0));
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
