package com.meetdesk.mobile;

import android.app.AlertDialog;
import android.os.Build;
import android.text.InputType;
import android.view.View;
import android.view.WindowManager;
import android.view.inputmethod.EditorInfo;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.Toast;

import java.io.IOException;
import java.util.function.BooleanSupplier;

/** One foreground request, tied to one authenticated connection. */
final class HostPasswordDialog {
    final DesktopSession session;
    private final MainActivity activity;
    private final HostPassword password;
    private final BooleanSupplier current;
    private final boolean terminal;
    private final String target;
    private AlertDialog dialog;
    private EditText entry;

    HostPasswordDialog(MainActivity activity, DesktopSession session, HostPassword password,
            String target, BooleanSupplier current) {
        this.activity = activity;
        this.session = session;
        this.password = password;
        this.target = target;
        this.current = current;
        terminal = "terminal".equals(session.mode);
    }

    private void message(String text) {
        Toast.makeText(activity, text, Toast.LENGTH_LONG).show();
    }

    private void dismiss() {
        if (entry != null) entry.getText().clear();
        entry = null;
        if (dialog != null) dialog.dismiss();
        dialog = null;
    }

    void cancel() {
        password.cancel();
        dismiss();
        if (terminal && session.waitingForPassword()) session.replyHostPassword(null);
    }

    void commit() {
        try {
            if (password.commit()) message("电脑登录密码已加密保存在本机");
        } catch (IOException failed) { message("未能在本机保存密码"); }
    }

    void show(boolean fromLockScreen) {
        if (!current.getAsBoolean()) { cancel(); return; }
        if (terminal) {
            edit();
        } else if (fromLockScreen && password.saved()) {
            useSaved();
        } else if (!password.saved()) {
            if (Build.VERSION.SDK_INT < 28) {
                message("保存电脑密码需要 Android 9 或以上系统，请手动解锁");
                return;
            }
            edit();
        } else {
            dialog = new AlertDialog.Builder(activity)
                    .setTitle("电脑登录密码")
                    .setMessage(target + "\n密码仅在本机验证后发送。请确认远端已选中正确账号和密码框。")
                    .setPositiveButton("验证并解锁", (d, w) -> useSaved())
                    .setNegativeButton("更改密码", (d, w) -> edit())
                    .setNeutralButton("清除密码", (d, w) -> forget())
                    .setOnCancelListener(d -> cancel()).show();
        }
    }

    private void forget() {
        password.cancel();
        try {
            password.forget();
            message("已清除本机保存的电脑密码");
        } catch (Exception error) {
            message("清除本机密码失败");
        }
    }

    private void useSaved() {
        dismiss();
        if (!current.getAsBoolean()) { cancel(); return; }
        password.authenticate(activity, terminal ? "验证并进入终端" : "验证并解锁电脑",
                target + (terminal ? "\n仅验证当前系统用户，不解锁屏幕" : "\n将向这台电脑发送已保存的登录密码"),
                null, current, session::replyHostPassword, error -> {
                    message(error);
                    if (terminal && current.getAsBoolean()) edit();
                });
    }

    private void edit() {
        dismiss();
        if (!current.getAsBoolean()) { cancel(); return; }
        LinearLayout fields = new LinearLayout(activity);
        fields.setOrientation(LinearLayout.VERTICAL);
        fields.setPadding(activity.dp(20), 0, activity.dp(20), 0);
        EditText input = new EditText(activity);
        entry = input;
        input.setSingleLine();
        input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        input.setImeOptions(EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
                | EditorInfo.IME_FLAG_NO_EXTRACT_UI | EditorInfo.IME_FLAG_NO_FULLSCREEN);
        input.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        if (Build.VERSION.SDK_INT >= 30) input.setImportantForContentCapture(View.IMPORTANT_FOR_CONTENT_CAPTURE_NO);
        input.setSaveEnabled(false);
        input.setHint("电脑当前用户的系统登录密码");
        fields.addView(input);
        CheckBox save = new CheckBox(activity);
        if (terminal && Build.VERSION.SDK_INT >= 28) {
            save.setText("验证本机身份，成功进入后加密保存");
            fields.addView(save);
        }
        AlertDialog.Builder builder = new AlertDialog.Builder(activity)
                .setTitle(terminal ? "电脑已锁屏 · 验证后进入终端" : "保存电脑登录密码")
                .setMessage(target + (terminal ? "\n仅验证当前系统用户，不解锁屏幕。"
                        : "\n仅在本机加密保存。每次解锁电脑或验证锁屏终端时都需要本机验证。"))
                .setView(fields)
                .setPositiveButton(terminal ? "进入终端" : "验证并保存", null)
                .setNegativeButton("取消", (d, w) -> cancel())
                .setOnCancelListener(d -> cancel());
        if (terminal && password.saved()) {
            builder.setNeutralButton("用已保存密码", (d, w) -> useSaved());
            Button clear = new Button(activity);
            clear.setText("清除已保存的密码");
            clear.setOnClickListener(v -> {
                forget();
                edit();
            });
            fields.addView(clear);
        }
        dialog = builder.create();
        dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        dialog.show();
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            if (!current.getAsBoolean()) { cancel(); return; }
            if (!HostPassword.valid(input.getText())) {
                input.setError("请输入 1–1024 个 UTF-8 字节的密码，不能包含控制字符");
                return;
            }
            if (terminal && !save.isChecked()) {
                session.replyHostPassword(password.manual(input.getText()));
                dismiss();
                return;
            }
            input.setEnabled(false);
            v.setEnabled(false);
            password.authenticate(activity, "验证并保存电脑登录密码", target, input.getText(),
                    () -> current.getAsBoolean() && entry == input && dialog.isShowing(), ignored -> {
                        if (terminal) {
                            session.replyHostPassword(password.manual(input.getText()));
                            dismiss();
                        } else {
                            commit();
                            dismiss();
                            show(false);
                        }
                    }, error -> {
                        input.getText().clear();
                        input.setEnabled(true);
                        v.setEnabled(true);
                        save.setChecked(false);
                        message(error);
                    });
        });
    }
}
