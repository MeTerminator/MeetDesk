package com.meetdesk.mobile;

import android.app.AlertDialog;
import android.content.res.ColorStateList;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.os.Build;
import android.text.InputType;
import android.text.TextUtils;
import android.view.Gravity;
import android.view.View;
import android.view.Window;
import android.view.WindowManager;
import android.view.inputmethod.EditorInfo;
import android.widget.Button;
import android.widget.EditText;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

import java.util.Arrays;
import java.util.concurrent.Executor;
import java.util.function.BiConsumer;
import java.util.function.Consumer;

/** Locked launches have no login form, device list, navigation or editable account settings. */
final class ClientLockScreen {
    private final MainActivity ui;
    private final ClientLockStore store;
    private final Executor io;
    private final Consumer<Account> unlocked;
    private final TextView status;
    private final Button action;
    private AlertDialog prompt;
    private Account session;
    private boolean needsAccount;

    ClientLockScreen(MainActivity ui, ClientLockStore store, Executor io, Consumer<Account> unlocked) {
        this.ui = ui;
        this.store = store;
        this.io = io;
        this.unlocked = unlocked;
        Window window = ui.getWindow();
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        window.setStatusBarColor(0xffe0efff);
        window.setNavigationBarColor(0xfff7fbff);
        window.getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR
                | View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR);
        ScrollView scroll = new ScrollView(ui);
        scroll.setFillViewport(true);
        scroll.setBackground(new GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,
                new int[]{0xffe0efff, 0xfff1f7ff, 0xfff7fbff}));
        LinearLayout center = new LinearLayout(ui);
        center.setOrientation(LinearLayout.VERTICAL);
        center.setGravity(Gravity.CENTER);
        center.setPadding(ui.dp(28), ui.dp(40), ui.dp(28), ui.dp(36));
        scroll.addView(center);
        ImageView shield = new ImageView(ui);
        shield.setImageResource(R.drawable.client_lock_shield);
        center.addView(shield);
        TextView title = line(center, "客户端已锁定", 27, 0xff172d54, 18);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        line(center, "防止本机设置被修改，保障你的数据安全", 15, 0xff526987, 12);
        TextView account = line(center, "当前账号  " + ClientLock.masked(store.user()), 14, 0xff526987, 18);
        account.setPadding(ui.dp(16), ui.dp(7), ui.dp(16), ui.dp(7));
        account.setBackground(ui.rounded(0xccffffff, 20));
        action = ui.button("立即解锁", this::request);
        action.setTextSize(17);
        action.setTypeface(Typeface.DEFAULT_BOLD);
        action.setTextColor(Color.WHITE);
        action.setBackground(new RippleDrawable(ColorStateList.valueOf(0x38ffffff), ui.rounded(0xff2765e8, 15), null));
        LinearLayout.LayoutParams size = new LinearLayout.LayoutParams(ui.dp(310), ui.dp(54));
        size.topMargin = ui.dp(32);
        center.addView(action, size);
        center.addOnLayoutChangeListener((view, l, t, r, b, ol, ot, or, ob) -> {
            int width = Math.min(ui.dp(340), view.getWidth() - view.getPaddingLeft() - view.getPaddingRight());
            if (width > 0 && size.width != width) {
                size.width = width;
                action.setLayoutParams(size);
            }
        });
        status = line(center, "", 14, 0xff435e83, 16);
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        ui.setContentView(scroll);
        verify(null);
    }

    private TextView line(LinearLayout center, String text, int size, int color, int top) {
        TextView label = new TextView(ui);
        label.setText(text);
        label.setGravity(Gravity.CENTER);
        label.setTextColor(color);
        label.setTextSize(size);
        LinearLayout.LayoutParams layout = new LinearLayout.LayoutParams(-2, -2);
        layout.topMargin = ui.dp(top);
        center.addView(label, layout);
        return label;
    }

    void pause() {
        if (prompt != null) prompt.dismiss();
        prompt = null;
    }

    private void request() {
        if (store.pending() && !needsAccount) { verify(null); return; }
        prompt = ask(ui, needsAccount ? "验证原账号" : "解锁客户端",
                needsAccount ? "请先验证此设备原账号的登录密码" : "请输入本机的客户端锁定密码",
                needsAccount ? "账号登录密码" : "锁定密码", false, false,
                (password, ignored) -> verify(password));
    }

    private void ready(String text, boolean account) {
        if (ui.isDestroyed() || ui.isFinishing()) return;
        needsAccount = account;
        action.setEnabled(true);
        action.setText(account ? "验证原账号" : store.pending() ? "重新确认锁定状态" : "立即解锁");
        status.setText(text);
    }

    private void verify(char[] password) {
        action.setEnabled(false);
        status.setText(password == null ? "正在确认锁定状态…" : "正在验证…");
        boolean reauth = needsAccount;
        io.execute(() -> {
            try {
                if (reauth) {
                    session = store.reauthenticate(password);
                } else if (session == null) {
                    try { session = store.restore(); }
                    catch (Exception missing) {
                        ui.runOnUiThread(() -> ready("请先验证此设备原账号的身份", true));
                        return;
                    }
                }
                boolean submitted = password != null && !reauth;
                if (!submitted && !store.pending()) {
                    ui.runOnUiThread(() -> ready("", false));
                    return;
                }
                ClientLock.State result;
                if (submitted) {
                    try { result = session.lockRequest("unlock", password, null); }
                    catch (Account.ServiceError error) {
                        // An earlier unlock may have succeeded before the connection dropped.
                        if (error.code != 409) throw error;
                        result = session.lockRequest(null, null, null);
                    }
                } else {
                    result = session.lockRequest(null, null, null);
                }
                if (result.locked) {
                    store.mark(session, false);
                    ui.runOnUiThread(() -> ready("", false));
                    return;
                }
                store.clear();
                session.clientLock.release(result);
                ui.runOnUiThread(() -> {
                    if (ui.isFinishing() || ui.isDestroyed()) return;
                    if (!submitted) android.widget.Toast.makeText(ui, "账号服务确认本机未锁定",
                            android.widget.Toast.LENGTH_LONG).show();
                    unlocked.accept(session);
                });
            } catch (Exception failure) {
                boolean expired = failure instanceof Account.ServiceError
                        && ((Account.ServiceError) failure).code == 401;
                String text = expired ? "账号会话已过期，请验证原账号" : error(failure);
                ui.runOnUiThread(() -> ready(text, expired || reauth));
            } finally { wipe(password); }
        });
    }

    static String error(Exception failure) {
        if (failure instanceof Account.ServiceError || failure instanceof Account.InvalidCredentials
                || ClientLock.UPGRADE.equals(failure.getMessage())) return failure.getMessage();
        return "无法确认操作结果，请检查网络后重试";
    }

    static void wipe(char[] password) {
        if (password != null) Arrays.fill(password, '\0');
    }

    private static char[] take(EditText input) {
        char[] value = new char[input.length()];
        input.getText().getChars(0, value.length, value, 0);
        input.getText().clear();
        return value;
    }

    private static EditText field(MainActivity ui, LinearLayout form, String hint) {
        EditText field = new EditText(ui);
        field.setHint(hint);
        field.setSingleLine();
        field.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD);
        field.setImeOptions(EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
                | EditorInfo.IME_FLAG_NO_EXTRACT_UI | EditorInfo.IME_FLAG_NO_FULLSCREEN);
        field.setSaveEnabled(false);
        field.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
        if (Build.VERSION.SDK_INT >= 30) field.setImportantForContentCapture(View.IMPORTANT_FOR_CONTENT_CAPTURE_NO);
        form.addView(field);
        return field;
    }

    static AlertDialog ask(MainActivity ui, String title, String explanation, String hint,
            boolean confirm, boolean previous, BiConsumer<char[], char[]> accept) {
        ScrollView scroll = new ScrollView(ui);
        LinearLayout form = new LinearLayout(ui);
        form.setOrientation(LinearLayout.VERTICAL);
        form.setPadding(ui.dp(20), ui.dp(4), ui.dp(20), ui.dp(12));
        scroll.addView(form);
        EditText old = previous ? field(ui, form, "当前锁定密码") : null;
        EditText input = field(ui, form, hint);
        EditText again = confirm ? field(ui, form, "再次输入锁定密码") : null;
        AlertDialog dialog = new AlertDialog.Builder(ui)
                .setTitle(title).setMessage(explanation).setView(scroll)
                .setPositiveButton("确定", null).setNegativeButton("取消", null).create();
        dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        dialog.setOnDismissListener(d -> {
            input.getText().clear();
            if (old != null) old.getText().clear();
            if (again != null) again.getText().clear();
        });
        dialog.show();
        Button submit = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
        MainActivity.submitOnDone(again == null ? input : again, submit);
        submit.setOnClickListener(v -> {
            if (old != null && old.length() == 0) { old.setError("请输入当前锁定密码"); return; }
            if (input.length() == 0) { input.setError("请输入密码"); return; }
            if (confirm && !ClientLock.valid(input.getText())) {
                input.setError("需要 8–128 个字符，不能全是空白或包含控制字符");
                return;
            }
            if (again != null && !TextUtils.equals(input.getText(), again.getText())) {
                again.setError("两次输入的密码不一致");
                return;
            }
            char[] value = take(input), current = old == null ? null : take(old);
            if (again != null) again.getText().clear();
            dialog.dismiss();
            accept.accept(value, current);
        });
        return dialog;
    }
}
