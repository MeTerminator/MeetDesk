package com.meetdesk.mobile;

import android.app.AlertDialog;
import android.app.Dialog;
import android.graphics.Color;
import android.view.Gravity;
import android.view.Window;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;

import hbb.MessageOuterClass.ControlKey;
import hbb.MessageOuterClass.KeyEvent;

import java.util.EnumSet;

final class ScreenKeyboard {
    private static final String[][] LETTERS = {
        {"Esc", "1", "2", "3", "4", "5", "6", "7", "8", "9", "0"},
        {"Tab", "q", "w", "e", "r", "t", "y", "u", "i", "o", "p"},
        {"Caps", "a", "s", "d", "f", "g", "h", "j", "k", "l"},
        {"Shift", "符号", "z", "x", "c", "v", "b", "n", "m", "退格"},
        {"Ctrl", "Mod1", "Mod2", "空格", "Fn", "输入法", "回车"}
    };
    private static final String[][] WIDE_LETTERS = {
        {"Esc", "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12"},
        {"`", "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "-", "=", "退格"},
        {"Tab", "q", "w", "e", "r", "t", "y", "u", "i", "o", "p", "[", "]", "\\"},
        {"Caps", "a", "s", "d", "f", "g", "h", "j", "k", "l", ";", "'", "回车"},
        {"Shift", "z", "x", "c", "v", "b", "n", "m", ",", ".", "/", "↑"},
        {"Ctrl", "Mod1", "Mod2", "空格", "Fn", "符号", "数字区", "输入法", "←", "↓", "→"}
    };
    private static final String[][] FUNCTION = {
        {"Esc", "F1", "F2", "F3", "F4", "F5", "F6"},
        {"Tab", "F7", "F8", "F9", "F10", "F11", "F12"},
        {"Home", "End", "PgUp", "PgDn", "Ins", "Del"},
        {"PrtSc", "ScrLk", "Pause"},
        {"Ctrl", "Alt", "Shift", "Meta", "←", "↑", "↓", "→"},
        {"ABC", "数字区", "符号", "空格", "退格", "回车", "输入法"}
    };
    private static final String[][] NUMPAD = {
        {"7", "8", "9", "÷"},
        {"4", "5", "6", "×"},
        {"1", "2", "3", "−"},
        {"0", ".", "+", "回车"},
        {"ABC", "Fn", "符号", "退格"}
    };
    private static final String[][] SYMBOLS = {
        {"!", "@", "#", "$", "%", "^", "&", "*", "(", ")"},
        {"-", "_", "=", "+", "[", "]", "{", "}", "|", "\\"},
        {";", ":", "'", "\"", ",", ".", "<", ">", "/", "?"},
        {"ABC", "Ctrl", "Mod1", "Mod2", "Fn", "数字区", "`", "~", "空格", "退格", "回车"}
    };
    private final MainActivity ui;
    private final DesktopSession session;
    private final EnumSet<ControlKey> modifiers = EnumSet.noneOf(ControlKey.class);
    private final LinearLayout panel;
    private boolean caps;
    private String[][] layout = LETTERS;

    ScreenKeyboard(MainActivity ui, DesktopSession session) {
        this.ui = ui;
        this.session = session;
        Dialog dialog = new Dialog(ui);
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);
        panel = new LinearLayout(ui) {
            @Override
            protected void onConfigurationChanged(android.content.res.Configuration config) {
                super.onConfigurationChanged(config);
                post(ScreenKeyboard.this::draw);
            }
        };
        panel.setOrientation(LinearLayout.VERTICAL);
        panel.setBackgroundColor(0xffe4e9f0);
        panel.setPadding(ui.dp(2), ui.dp(3), ui.dp(2), ui.dp(3));
        draw();
        dialog.setContentView(panel);
        dialog.getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(Color.TRANSPARENT));
        dialog.show();
        ui.trackDesktopDialog(dialog);
        dialog.getWindow().setGravity(Gravity.BOTTOM);
        dialog.getWindow().setLayout(-1, -2);
    }

    private void draw() {
        panel.removeAllViews();
        android.content.res.Configuration config = ui.getResources().getConfiguration();
        boolean wide = config.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE
                && config.screenWidthDp >= 560;
        String platform = session.peerInfo.getPlatform().toLowerCase(java.util.Locale.ROOT);
        boolean mac = platform.contains("mac");
        String[][] rows = layout == LETTERS && wide ? WIDE_LETTERS : layout;
        int height = ui.dp(Math.min(48, Math.max(28, config.screenHeightDp * 3 / (4 * rows.length))));
        for (String[] row : rows) {
            LinearLayout line = new LinearLayout(ui);
            panel.addView(line);
            for (String slot : row) {
                String value = slot.equals("Mod1") ? (mac ? "Alt" : "Meta")
                        : slot.equals("Mod2") ? (mac ? "Meta" : "Alt") : slot;
                ControlKey special = layout == NUMPAD ? numpad(value) : special(value);
                String title = value;
                if (value.equals("Meta")) title = mac ? "⌘" : platform.equals("linux") ? "Super" : "Win";
                else if (mac && value.equals("Alt")) title = "⌥";
                else if (value.length() == 1 && special == null) title = String.valueOf(character(value.charAt(0)));
                Button key = ui.button(title, () -> press(value, special));
                key.setMinWidth(0);
                key.setMinimumWidth(0);
                key.setSingleLine();
                key.setStateListAnimator(null);
                key.setAutoSizeTextTypeUniformWithConfiguration(9, 14, 1, android.util.TypedValue.COMPLEX_UNIT_SP);
                boolean selected = (special != null && modifiers.contains(special)) || (caps && value.equals("Caps"));
                boolean function = value.length() > 1 || special != null;
                int fill = selected ? 0xff2459a8 : function ? 0xffd2dbe7 : Color.WHITE;
                key.setSelected(selected);
                key.setTextColor(selected ? Color.WHITE : 0xff18283d);
                key.setBackground(new android.graphics.drawable.RippleDrawable(
                        android.content.res.ColorStateList.valueOf(0x33233d61),
                        new android.graphics.drawable.InsetDrawable(ui.rounded(fill, 5), ui.dp(1)), null));
                key.setPadding(0, 0, 0, 0);
                if (mac && value.equals("Meta")) key.setContentDescription("Command");
                if (mac && value.equals("Alt")) key.setContentDescription("Option");
                line.addView(key, new LinearLayout.LayoutParams(0, height, value.equals("空格") ? 2 : 1));
            }
        }
    }

    private void press(String value, ControlKey special) {
        switch (value) {
            case "Caps":
                caps = !caps;
                draw();
                return;
            case "ABC":
                layout = LETTERS;
                draw();
                return;
            case "Fn":
                layout = FUNCTION;
                draw();
                return;
            case "数字区":
                layout = NUMPAD;
                draw();
                return;
            case "符号":
                layout = SYMBOLS;
                draw();
                return;
        }
        if (value.equals("输入法")) {
            EditText text = new EditText(ui);
            ui.trackDesktopDialog(new AlertDialog.Builder(ui)
                    .setTitle("发送到远程桌面")
                    .setView(text)
                    .setPositiveButton("发送", (d, w) -> session.text(text.getText().toString()))
                    .setNegativeButton("取消", null)
                    .show());
            return;
        }
        if (special == ControlKey.Shift
                || special == ControlKey.Control
                || special == ControlKey.Meta
                || special == ControlKey.Alt) {
            if (!modifiers.remove(special)) modifiers.add(special);
        } else {
            KeyEvent.Builder key = KeyEvent.newBuilder().setPress(true);
            if (special != null) key.setControlKey(special);
            else {
                char ch = character(value.charAt(0));
                if (layout == SYMBOLS && modifiers.isEmpty()) key.setUnicode(ch);
                else key.setChr(ch);
            }
            if (caps) key.addModifiers(ControlKey.CapsLock);
            if (layout == NUMPAD) key.addModifiers(ControlKey.NumLock);
            session.keyboard(key.addAllModifiers(modifiers).build());
            modifiers.clear();
        }
        draw();
    }

    private char character(char key) {
        boolean shifted = modifiers.contains(ControlKey.Shift);
        if (key >= 'a' && key <= 'z') return caps != shifted ? Character.toUpperCase(key) : key;
        if (!shifted || layout == SYMBOLS) return key;
        String plain = "1234567890`-=[]\\;',./";
        String upper = "!@#$%^&*()~_+{}|:\"<>?";
        int index = plain.indexOf(key);
        return index < 0 ? key : upper.charAt(index);
    }

    static ControlKey numpad(String key) {
        if (key.length() == 1 && key.charAt(0) >= '0' && key.charAt(0) <= '9')
            return ControlKey.forNumber(ControlKey.Numpad0_VALUE + key.charAt(0) - '0');
        switch (key) {
            case "÷":
                return ControlKey.Divide;
            case "×":
                return ControlKey.Multiply;
            case "−":
                return ControlKey.Subtract;
            case "+":
                return ControlKey.Add;
            case ".":
                return ControlKey.Decimal;
            case "回车":
                return ControlKey.NumpadEnter;
            default:
                return special(key);
        }
    }

    private static ControlKey special(String key) {
        switch (key) {
            case "回车":
                return ControlKey.Return;
            case "退格":
                return ControlKey.Backspace;
            case "Esc":
                return ControlKey.Escape;
            case "空格":
                return ControlKey.Space;
            case "Ctrl":
                return ControlKey.Control;
            case "PrtSc":
                return ControlKey.Snapshot;
            case "ScrLk":
                return ControlKey.Scroll;
            case "PgUp":
                return ControlKey.PageUp;
            case "PgDn":
                return ControlKey.PageDown;
            case "Ins":
                return ControlKey.Insert;
            case "Del":
                return ControlKey.Delete;
            case "←":
                return ControlKey.LeftArrow;
            case "↑":
                return ControlKey.UpArrow;
            case "↓":
                return ControlKey.DownArrow;
            case "→":
                return ControlKey.RightArrow;
            default:
                if (key.length() > 1 && !key.equals("Fn")) {
                    try {
                        return ControlKey.valueOf(key);
                    } catch (IllegalArgumentException ignored) {
                    }
                }
                return null;
        }
    }
}
