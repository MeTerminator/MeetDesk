package com.meetdesk.mobile;

import android.app.AlertDialog;
import android.app.Dialog;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.StateListDrawable;
import android.text.Editable;
import android.text.InputType;
import android.text.TextWatcher;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.View;
import android.view.Window;
import android.view.WindowManager;
import android.view.inputmethod.EditorInfo;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;

import hbb.MessageOuterClass;
import hbb.MessageOuterClass.ControlKey;

import java.util.EnumSet;

final class ScreenKeyboard {
    private static final String[][] LETTERS = {
        {"Esc", "1", "2", "3", "4", "5", "6", "7", "8", "9", "0"},
        {"Tab", "q", "w", "e", "r", "t", "y", "u", "i", "o", "p"},
        {"Caps", "a", "s", "d", "f", "g", "h", "j", "k", "l"},
        {"Shift", "z", "x", "c", "v", "b", "n", "m", "退格"},
        {"Ctrl", "Mod1", "Mod2", "空格", "符号", "回车"},
        {"Fn", "输入法", "←", "↑", "↓", "→", "收起"}
    };
    private static final String[][] WIDE_LETTERS = {
        {"Esc", "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12"},
        {"`", "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "-", "=", "退格"},
        {"Tab", "q", "w", "e", "r", "t", "y", "u", "i", "o", "p", "[", "]", "\\"},
        {"Caps", "a", "s", "d", "f", "g", "h", "j", "k", "l", ";", "'", "回车"},
        {"Shift", "z", "x", "c", "v", "b", "n", "m", ",", ".", "/", "↑"},
        {"Ctrl", "Mod1", "Mod2", "空格", "Fn", "符号", "数字区", "输入法", "←", "↓", "→", "收起"}
    };
    private static final String[][] FUNCTION = {
        {"Esc", "F1", "F2", "F3", "F4", "F5", "F6"},
        {"Tab", "F7", "F8", "F9", "F10", "F11", "F12"},
        {"Home", "End", "PgUp", "PgDn", "Ins", "Del"},
        {"PrtSc", "ScrLk", "Pause"},
        {"全选", "剪切", "复制", "粘贴"},
        {"Ctrl", "Alt", "Shift", "Meta", "←", "↑", "↓", "→"},
        {"ABC", "数字区", "符号", "空格", "退格", "回车", "输入法", "收起"}
    };
    private static final String[][] NUMPAD = {
        {"7", "8", "9", "÷"},
        {"4", "5", "6", "×"},
        {"1", "2", "3", "−"},
        {"0", ".", "+", "回车"},
        {"ABC", "Fn", "符号", "退格", "收起"}
    };
    private static final String[][] SYMBOLS = {
        {"!", "@", "#", "$", "%", "^", "&", "*", "(", ")"},
        {"-", "_", "=", "+", "[", "]", "{", "}", "|", "\\"},
        {";", ":", "'", "\"", ",", ".", "<", ">", "/", "?"},
        {"ABC", "Ctrl", "Mod1", "Mod2", "Fn", "数字区", "`", "~", "空格", "退格", "回车", "收起"}
    };
    private final MainActivity ui;
    private final DesktopSession session;
    private final EnumSet<ControlKey> modifiers = EnumSet.noneOf(ControlKey.class);
    private final LinearLayout panel;
    private final DesktopViewport viewport;
    private AlertDialog composer;
    private final Dialog dialog;
    private final boolean fullScreen;
    private boolean caps;
    private String[][] layout = LETTERS;

    ScreenKeyboard(MainActivity ui, DesktopSession session, DesktopViewport viewport) {
        this(ui, session, viewport, false);
    }

    void dismiss() {
        if (composer != null) composer.dismiss();
        dialog.dismiss();
    }

    ScreenKeyboard(MainActivity ui, DesktopSession session, DesktopViewport viewport, boolean fullScreen) {
        this.fullScreen = fullScreen;
        this.ui = ui;
        this.session = session;
        this.viewport = viewport;
        dialog = fullScreen ? new Dialog(ui, android.R.style.Theme_Material_NoActionBar_Fullscreen)
                : new Dialog(ui);
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);
        panel = new LinearLayout(ui) {
            @Override
            protected void onConfigurationChanged(android.content.res.Configuration config) {
                super.onConfigurationChanged(config);
                post(() -> ScreenKeyboard.this.draw(true));
            }
        };
        panel.setOrientation(LinearLayout.VERTICAL);
        panel.setBackgroundColor(0xff101925);
        panel.setPadding(ui.dp(2), ui.dp(3), ui.dp(2), ui.dp(3));
        draw();
        dialog.setContentView(panel);
        dialog.getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(Color.TRANSPARENT));
        dialog.setOnKeyListener((d, code, event) -> {
            if (code != KeyEvent.KEYCODE_ESCAPE || !event.hasNoModifiers()) return false;
            if (event.getAction() == KeyEvent.ACTION_UP && !event.isCanceled()) dialog.dismiss();
            return true;
        });
        dialog.setOnDismissListener(d -> viewport.post(() -> {
            if (viewport.isShown() && viewport.isAttachedToWindow())
                (session.hostInputEnabled ? viewport.video : viewport).requestFocus();
        }));
        dialog.show();
        ui.trackDesktopDialog(dialog);
        ui.kernelMenu.watch(panel, () -> {
            if (!session.hostInputEnabled && composer == null) panel.post(() -> {
                if (!session.hostInputEnabled && composer == null && dialog.isShowing()) dialog.dismiss();
            });
        });
        dialog.getWindow().setGravity(Gravity.BOTTOM);
        dialog.getWindow().setLayout(-1, fullScreen ? -1 : -2);
    }

    private static boolean hasKey(String[][] rows, Object key) {
        for (String[] row : rows)
            for (String value : row)
                if (value.equals(key)) return true;
        return false;
    }

    private void draw() {
        draw(false);
    }

    private void draw(boolean configurationChanged) {
        View previousFocus = panel.findFocus();
        Object focusedKey = previousFocus == null ? null : previousFocus.getTag();
        panel.removeAllViews();
        android.content.res.Configuration config = ui.getResources().getConfiguration();
        boolean wide = config.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE
                && config.screenWidthDp >= 560;
        String platform = session.peerInfo.getPlatform().toLowerCase(java.util.Locale.ROOT);
        boolean mac = platform.contains("mac");
        if (configurationChanged && layout == LETTERS && !wide && focusedKey != null
                && !panel.isInTouchMode() && !"Alt".equals(focusedKey) && !"Meta".equals(focusedKey)
                && !hasKey(LETTERS, focusedKey)) {
            // Landscape exposes function and punctuation keys directly. Keep a
            // keyboard user's focused key available on the compact layout.
            if (hasKey(FUNCTION, focusedKey)) layout = FUNCTION;
            else if (hasKey(SYMBOLS, focusedKey)) layout = SYMBOLS;
        }
        String[][] rows = layout == LETTERS && wide ? WIDE_LETTERS : layout;
        int height = ui.dp(Math.min(48, Math.max(28, config.screenHeightDp * 3 / (4 * rows.length))));
        for (String[] row : rows) {
            LinearLayout line = new LinearLayout(ui);
            if (fullScreen) panel.addView(line, new LinearLayout.LayoutParams(-1, 0, 1));
            else panel.addView(line);
            for (String slot : row) {
                String value = slot.equals("Mod1") ? (mac ? "Alt" : "Meta")
                        : slot.equals("Mod2") ? (mac ? "Meta" : "Alt") : slot;
                ControlKey special = layout == NUMPAD ? numpad(value) : special(value);
                Button key = ui.button(value, () -> press(value, special));
                if (fullScreen && value.equals("收起")) key.setText("触控板");
                key.setTag(value);
                key.setMinWidth(0);
                key.setMinimumWidth(0);
                key.setSingleLine();
                key.setStateListAnimator(null);
                key.setAutoSizeTextTypeUniformWithConfiguration(9, 14, 1, android.util.TypedValue.COMPLEX_UNIT_SP);
                boolean characterKey = value.length() == 1 && (special == null || layout == NUMPAD);
                int fill = characterKey ? 0xff283749 : 0xff1c2939;
                if (value.equals("回车")) fill = 0xff345cad;
                StateListDrawable face = new StateListDrawable();
                face.addState(new int[]{android.R.attr.state_selected, android.R.attr.state_focused},
                        focusedFace(0xff3866bf, 0xffffcf70));
                face.addState(new int[]{android.R.attr.state_selected}, ui.rounded(0xff3866bf, 7));
                face.addState(new int[]{android.R.attr.state_focused}, focusedFace(fill, 0xffa7caff));
                face.addState(new int[0], ui.rounded(fill, 7));
                key.setTextColor(new android.content.res.ColorStateList(
                        new int[][]{{android.R.attr.state_selected}, {}}, new int[]{Color.WHITE, 0xfff1f5fb}));
                key.setBackground(new android.graphics.drawable.RippleDrawable(
                        android.content.res.ColorStateList.valueOf(0x44c9deff),
                        new android.graphics.drawable.InsetDrawable(face, ui.dp(2)), null));
                key.setPadding(0, 0, 0, 0);
                if (value.equals("Meta")) {
                    key.setText(mac ? "⌘" : platform.equals("linux") ? "Super" : "Win");
                    if (mac) key.setContentDescription("Command");
                } else if (mac && value.equals("Alt")) {
                    key.setText("⌥");
                    key.setContentDescription("Option");
                }
                if (special != null) {
                    switch (special) {
                        case Escape: key.setContentDescription("发送 Esc 到远端"); break;
                        case LeftArrow: key.setContentDescription("向左"); break;
                        case RightArrow: key.setContentDescription("向右"); break;
                        case UpArrow: key.setContentDescription("向上"); break;
                        case DownArrow: key.setContentDescription("向下"); break;
                        default: break;
                    }
                }
                line.addView(key, new LinearLayout.LayoutParams(0, fullScreen ? -1 : height, value.equals("空格") ? 2 : 1));
            }
        }
        refreshKeys();
        if (focusedKey != null && !panel.isInTouchMode()) {
            View next = panel.findViewWithTag(focusedKey);
            if (next == null) next = panel.findViewWithTag(layout == LETTERS ? "Fn" : "ABC");
            if (next != null) next.requestFocus();
        }
    }

    private GradientDrawable focusedFace(int fill, int border) {
        GradientDrawable face = ui.rounded(fill, 7);
        face.setStroke(ui.dp(2), border);
        return face;
    }

    private void refreshKeys() {
        for (int i = 0; i < panel.getChildCount(); i++) {
            LinearLayout row = (LinearLayout) panel.getChildAt(i);
            for (int j = 0; j < row.getChildCount(); j++) {
                Button key = (Button) row.getChildAt(j);
                String value = (String) key.getTag();
                ControlKey code = layout == NUMPAD ? numpad(value) : special(value);
                boolean latched = (code != null && modifiers.contains(code)) || (caps && value.equals("Caps"));
                key.setSelected(latched);
                int underline = android.graphics.Paint.UNDERLINE_TEXT_FLAG;
                key.setPaintFlags(latched ? key.getPaintFlags() | underline : key.getPaintFlags() & ~underline);
                if (value.length() == 1 && code == null) {
                    String label = String.valueOf(character(value.charAt(0)));
                    if (!label.contentEquals(key.getText())) key.setText(label);
                }
            }
        }
    }

    private void press(String value, ControlKey special) {
        switch (value) {
            case "全选": edit('a'); return;
            case "剪切": edit('x'); return;
            case "复制": edit('c'); return;
            case "粘贴": edit('v'); return;
            case "收起":
                dialog.dismiss();
                return;
            case "Caps":
                caps = !caps;
                refreshKeys();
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
            composeText();
            return;
        }
        if (special == ControlKey.Shift
                || special == ControlKey.Control
                || special == ControlKey.Meta
                || special == ControlKey.Alt) {
            if (!modifiers.remove(special)) modifiers.add(special);
        } else {
            MessageOuterClass.KeyEvent.Builder key = MessageOuterClass.KeyEvent.newBuilder().setPress(true);
            if (special != null) key.setControlKey(special);
            else {
                char ch = character(value.charAt(0));
                if (layout == SYMBOLS && modifiers.isEmpty()) key.setUnicode(ch);
                else key.setChr(ch);
            }
            if (caps) key.addModifiers(ControlKey.CapsLock);
            if (layout == NUMPAD) key.addModifiers(ControlKey.NumLock);
            session.keyboard(key.addAllModifiers(modifiers).build());
            if (modifiers.isEmpty()) return;
            modifiers.clear();
        }
        refreshKeys();
    }

    private void edit(char letter) {
        session.editShortcut(letter);
        modifiers.clear();
        refreshKeys();
    }

    private void composeText() {
        ComposerField text = new ComposerField(ui);
        text.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_MULTI_LINE);
        text.setImeOptions(EditorInfo.IME_FLAG_NO_EXTRACT_UI | EditorInfo.IME_FLAG_NO_FULLSCREEN);
        text.setMaxLines(5);
        text.setGravity(Gravity.TOP | Gravity.START);
        text.setHint("输入要发送的文字");
        if (ui.getResources().getConfiguration().keyboard == android.content.res.Configuration.KEYBOARD_QWERTY)
            text.setHint("Enter 换行，Ctrl + Enter 发送");
        LinearLayout content = new LinearLayout(ui);
        content.setPadding(ui.dp(20), ui.dp(8), ui.dp(20), 0);
        content.addView(text, new LinearLayout.LayoutParams(-1, -2));
        composer = new AlertDialog.Builder(ui)
                .setTitle("发送到远程桌面")
                .setView(content)
                .setPositiveButton("发送", null)
                .setNegativeButton("取消", null)
                .create();
        text.requestFocus();
        composer.getWindow().setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_VISIBLE
                | WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        composer.show();
        ui.trackDesktopDialog(composer);
        Button send = composer.getButton(AlertDialog.BUTTON_POSITIVE);
        send.setOnClickListener(view -> {
            if (!session.hostInputEnabled || text.length() == 0) return;
            session.text(text.getText().toString());
            composer.dismiss();
            dialog.dismiss();
        });
        composer.setOnDismissListener(d -> {
            composer = null;
            if (!session.hostInputEnabled && dialog.isShowing()) dialog.dismiss();
        });
        ui.kernelMenu.watch(send, () -> {
            composer.setTitle(session.hostInputEnabled ? "发送到远程桌面" : "远程输入已关闭");
            send.setEnabled(session.hostInputEnabled && text.length() > 0);
        });
        text.addTextChangedListener(new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            @Override public void onTextChanged(CharSequence s, int start, int before, int count) {
                send.setEnabled(session.hostInputEnabled && s.length() > 0);
            }
            @Override public void afterTextChanged(Editable value) {}
        });
        send.setTooltipText("Ctrl + Enter");
        text.send = send;
    }

    private static final class ComposerField extends EditText {
        private Button send;
        private int enterCode = KeyEvent.KEYCODE_UNKNOWN;
        private int keyboardId;
        private long enterDownTime;

        ComposerField(MainActivity ui) {
            super(ui);
        }

        @Override
        public boolean dispatchKeyEventPreIme(KeyEvent event) {
            return handleSendShortcut(event) || super.dispatchKeyEventPreIme(event);
        }

        @Override
        public boolean dispatchKeyEvent(KeyEvent event) {
            return handleSendShortcut(event) || super.dispatchKeyEvent(event);
        }

        @Override
        protected void onFocusChanged(boolean focused, int direction, android.graphics.Rect previous) {
            super.onFocusChanged(focused, direction, previous);
            if (!focused) enterCode = KeyEvent.KEYCODE_UNKNOWN;
        }

        @Override
        public void onWindowFocusChanged(boolean focused) {
            super.onWindowFocusChanged(focused);
            if (!focused) enterCode = KeyEvent.KEYCODE_UNKNOWN;
        }

        private boolean handleSendShortcut(KeyEvent event) {
            int code = event.getKeyCode();
            if (code != KeyEvent.KEYCODE_ENTER && code != KeyEvent.KEYCODE_NUMPAD_ENTER) return false;
            if (event.getAction() == KeyEvent.ACTION_DOWN && event.getRepeatCount() == 0) {
                if (!event.hasModifiers(KeyEvent.META_CTRL_ON)) {
                    if (code == enterCode && keyboardId == event.getDeviceId()) enterCode = KeyEvent.KEYCODE_UNKNOWN;
                    return false;
                }
                enterCode = code;
                keyboardId = event.getDeviceId();
                enterDownTime = event.getDownTime();
            }
            if (code != enterCode || event.getDeviceId() != keyboardId || event.getDownTime() != enterDownTime) return false;
            if (event.getAction() == KeyEvent.ACTION_UP) {
                enterCode = KeyEvent.KEYCODE_UNKNOWN;
                if (!event.isCanceled() && send != null && send.isEnabled()) send.performClick();
            }
            return true;
        }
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
