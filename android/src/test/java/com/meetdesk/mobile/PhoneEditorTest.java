package com.meetdesk.mobile;

import android.view.KeyEvent;
import hbb.MessageOuterClass;
import hbb.MessageOuterClass.ControlKey;
import hbb.MessageOuterClass.KeyboardMode;
import org.junit.Test;
import static org.junit.Assert.*;

public class PhoneEditorTest {
    @Test public void printableKeysAndScancodesAreDistinct() {
        MessageOuterClass.KeyEvent.Builder key = MessageOuterClass.KeyEvent.newBuilder();
        assertEquals("A", TouchService.editorText(key.setChr('A').addModifiers(ControlKey.Shift).build()));
        assertNull(TouchService.editorText(key.setMode(KeyboardMode.Map).build()));
        assertEquals(KeyEvent.KEYCODE_UNKNOWN, TouchService.editorKey(key.build()));
        assertEquals("😀", TouchService.editorText(key.setUnicode(0x1f600).build()));
        assertNull(TouchService.editorText(key.setUnicode(0xd800).build()));
    }

    @Test public void numericKeypadRoundTripsWithNumLock() {
        for (int code = KeyEvent.KEYCODE_NUMPAD_0; code <= KeyEvent.KEYCODE_NUMPAD_9; code++) {
            MessageOuterClass.KeyEvent event = MessageOuterClass.KeyEvent.newBuilder()
                    .setControlKey(DesktopKeyboard.special(code)).addModifiers(ControlKey.NumLock).build();
            assertNull(TouchService.editorText(event));
            assertEquals(code, TouchService.editorKey(event));
            assertEquals(KeyEvent.META_NUM_LOCK_ON, TouchService.editorModifiers(event));
        }
        for (int code : new int[]{KeyEvent.KEYCODE_NUMPAD_ADD, KeyEvent.KEYCODE_NUMPAD_SUBTRACT,
                KeyEvent.KEYCODE_NUMPAD_MULTIPLY, KeyEvent.KEYCODE_NUMPAD_DIVIDE,
                KeyEvent.KEYCODE_NUMPAD_DOT, KeyEvent.KEYCODE_NUMPAD_COMMA, KeyEvent.KEYCODE_NUMPAD_EQUALS}) {
            assertEquals(code, TouchService.editorKey(MessageOuterClass.KeyEvent.newBuilder()
                    .setControlKey(DesktopKeyboard.special(code)).addModifiers(ControlKey.NumLock).build()));
        }
    }

    @Test public void unlockedKeypadUsesNavigationLegends() {
        int[] expected = {KeyEvent.KEYCODE_INSERT, KeyEvent.KEYCODE_MOVE_END, KeyEvent.KEYCODE_DPAD_DOWN,
                KeyEvent.KEYCODE_PAGE_DOWN, KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_UNKNOWN,
                KeyEvent.KEYCODE_DPAD_RIGHT, KeyEvent.KEYCODE_MOVE_HOME, KeyEvent.KEYCODE_DPAD_UP,
                KeyEvent.KEYCODE_PAGE_UP};
        for (int digit = 0; digit < expected.length; digit++) {
            MessageOuterClass.KeyEvent event = MessageOuterClass.KeyEvent.newBuilder()
                    .setControlKeyValue(ControlKey.Numpad0_VALUE + digit).addModifiers(ControlKey.Shift).build();
            assertEquals(expected[digit], TouchService.editorKey(event));
            assertEquals(KeyEvent.META_SHIFT_ON, TouchService.editorModifiers(event));
        }
        assertEquals(KeyEvent.KEYCODE_FORWARD_DEL, TouchService.editorKey(MessageOuterClass.KeyEvent.newBuilder()
                .setControlKey(ControlKey.Decimal).build()));
    }

    @Test public void digitAndPunctuationChordsStayKeyEvents() {
        MessageOuterClass.KeyEvent.Builder event = MessageOuterClass.KeyEvent.newBuilder()
                .setChr('2').addModifiers(ControlKey.NumLock);
        assertEquals("2", TouchService.editorText(event.build()));
        event.addModifiers(ControlKey.Control);
        assertNull(TouchService.editorText(event.build()));
        assertEquals(KeyEvent.KEYCODE_2, TouchService.editorKey(event.build()));
        assertEquals(KeyEvent.KEYCODE_SLASH, TouchService.editorKey(event.setChr('/').build()));
    }

    @Test public void shiftedDigitShortcutsKeepDigitKeyCodes() {
        String symbols = "!@#$%^&*()";
        for (int i = 0; i < symbols.length(); i++) {
            MessageOuterClass.KeyEvent.Builder key = MessageOuterClass.KeyEvent.newBuilder()
                    .setChr(symbols.charAt(i)).addModifiers(ControlKey.RShift);
            assertEquals(String.valueOf(symbols.charAt(i)), TouchService.editorText(key.build()));
            key.addModifiers(ControlKey.RControl);
            assertNull(TouchService.editorText(key.build()));
            assertEquals(KeyEvent.KEYCODE_0 + (i + 1) % 10, TouchService.editorKey(key.build()));
            assertEquals(KeyEvent.META_CTRL_ON | KeyEvent.META_SHIFT_ON, TouchService.editorModifiers(key.build()));
        }
    }

    @Test public void functionKeysAndInsertRetainTheirAndroidKeyCodes() {
        for (int code = KeyEvent.KEYCODE_F1; code <= KeyEvent.KEYCODE_F12; code++) {
            MessageOuterClass.KeyEvent event = MessageOuterClass.KeyEvent.newBuilder()
                    .setControlKey(DesktopKeyboard.special(code)).addModifiers(ControlKey.Control).build();
            assertNull(TouchService.editorText(event));
            assertEquals(code, TouchService.editorKey(event));
            assertEquals(KeyEvent.META_CTRL_ON, TouchService.editorModifiers(event));
        }
        assertEquals(KeyEvent.KEYCODE_INSERT, TouchService.editorKey(MessageOuterClass.KeyEvent.newBuilder()
                .setControlKey(DesktopKeyboard.special(KeyEvent.KEYCODE_INSERT)).build()));
    }

    @Test public void editingChordsKeepTheirModifiers() {
        MessageOuterClass.KeyEvent.Builder key = MessageOuterClass.KeyEvent.newBuilder()
                .setChr('a').addModifiers(ControlKey.RControl);
        assertNull(TouchService.editorText(key.build()));
        assertEquals(KeyEvent.KEYCODE_A, TouchService.editorKey(key.build()));
        assertEquals(KeyEvent.META_CTRL_ON, TouchService.editorModifiers(key.build()));
        key.clearModifiers().addModifiers(ControlKey.RShift).setControlKey(ControlKey.End);
        assertEquals(KeyEvent.KEYCODE_MOVE_END, TouchService.editorKey(key.build()));
        assertEquals(KeyEvent.META_SHIFT_ON, TouchService.editorModifiers(key.build()));
        assertEquals(KeyEvent.KEYCODE_FORWARD_DEL, TouchService.editorKey(key.setControlKey(ControlKey.Delete).build()));
    }
}
