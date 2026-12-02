package com.meetdesk.mobile;

import android.app.AlertDialog;
import android.app.Dialog;
import android.content.SharedPreferences;
import android.graphics.Color;
import android.view.Gravity;
import android.view.Window;
import android.widget.Button;
import android.widget.HorizontalScrollView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

import java.util.HashSet;
import java.util.Set;
import java.util.function.IntConsumer;

/** The action sheet keeps pinned controls visible while the tool list scrolls. */
final class SessionMenu {
    static final int MICROPHONE = 15;

    private static int[] firstActions(boolean control) {
        return new int[]{control ? 11 : 5, 1, 3, 4, 2};
    }

    private static Set<String> defaultPins(boolean control) {
        Set<String> defaults = new HashSet<>();
        for (int i : firstActions(control)) defaults.add(String.valueOf(i));
        return defaults;
    }

    private static String pinKey(int index) {
        // Windows app launch already occupies persisted shortcut 24.
        if (index == 24) return "screenLayouts";
        if (index == 25) return "24";
        return String.valueOf(index);
    }

    static boolean microphonePinned(SharedPreferences prefs) {
        return prefs.getStringSet("controlMenuPins", defaultPins(true)).contains(String.valueOf(MICROPHONE));
    }

    static void pinMicrophone(SharedPreferences prefs, boolean pin) {
        Set<String> pins = new HashSet<>(prefs.getStringSet("controlMenuPins", defaultPins(true)));
        if (pin) pins.add(String.valueOf(MICROPHONE));
        else pins.remove(String.valueOf(MICROPHONE));
        prefs.edit().putStringSet("controlMenuPins", pins).apply();
    }

    static void show(
            MainActivity ui,
            SharedPreferences prefs,
            DesktopSession session,
            String[] actions,
            java.util.function.Supplier<String> touchRequirement,
            IntConsumer choose) {
        String key = session.control ? "controlMenuPins" : "viewMenuPins";
        int[] first = firstActions(session.control);
        Set<String> defaults = defaultPins(session.control);
        Set<String> pins = prefs.getStringSet(key, defaults);

        Dialog sheet = new Dialog(ui);
        sheet.requestWindowFeature(Window.FEATURE_NO_TITLE);
        LinearLayout panel = new LinearLayout(ui);
        panel.setOrientation(LinearLayout.VERTICAL);
        android.graphics.drawable.GradientDrawable background = new android.graphics.drawable.GradientDrawable();
        background.setColor(Color.WHITE);
        float radius = ui.dp(16);
        background.setCornerRadii(new float[]{radius, radius, radius, radius, 0, 0, 0, 0});
        panel.setBackground(background);
        sheet.getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(Color.TRANSPARENT));
        int pad = ui.dp(12);
        panel.setPadding(pad, pad / 2, pad, pad / 2);
        LinearLayout header = new LinearLayout(ui);
        header.setGravity(Gravity.CENTER_VERTICAL);
        panel.addView(header);
        TextView title = new TextView(ui);
        title.setText(
                session.privacyAvailable ? "操作 · 防窥" + (session.privacy ? "已开启" : "已关闭") : "操作");
        title.setTextSize(19);
        title.setTextColor(Color.rgb(28, 36, 47));
        header.addView(title, new LinearLayout.LayoutParams(0, -2, 1));
        Button editPins = ui.button(
                        "编辑快捷栏",
                        () -> {
                            boolean[] checks = new boolean[actions.length];
                            for (int i = 0; i < actions.length; i++)
                                checks[i] = pins.contains(pinKey(i));
                            AlertDialog edit =
                                    new AlertDialog.Builder(ui)
                                            .setTitle("编辑快捷栏")
                                            .setMultiChoiceItems(
                                                    actions, checks, (d, i, yes) -> checks[i] = yes)
                                            .setNegativeButton("取消", null)
                                            .setPositiveButton(
                                                    "保存",
                                                    (d, w) -> {
                                                        Set<String> next = new HashSet<>();
                                                        for (int i = 0; i < checks.length; i++)
                                                            if (checks[i])
                                                                next.add(pinKey(i));
                                                        prefs.edit()
                                                                .putStringSet(key, next)
                                                                .apply();
                                                        sheet.dismiss();
                                                        show(ui, prefs, session, actions, touchRequirement, choose);
                                                    })
                                            .create();
                            edit.show();
                            sheet.setOnDismissListener(d -> edit.dismiss());
                        });
        editPins.setStateListAnimator(null);
        header.addView(editPins);
        LinearLayout quick = new LinearLayout(ui);
        HorizontalScrollView strip = new HorizontalScrollView(ui);
        strip.setFillViewport(true);
        strip.setHorizontalScrollBarEnabled(false);
        strip.addView(quick);
        if (!pins.isEmpty()) panel.addView(strip);
        ScrollView scroll = new ScrollView(ui);
        LinearLayout tools = new LinearLayout(ui);
        tools.setOrientation(LinearLayout.VERTICAL);
        scroll.addView(tools);
        panel.addView(scroll, new LinearLayout.LayoutParams(-1, 0, 1));

        for (int i : first)
            if (pins.contains(pinKey(i))) addShortcut(ui, quick, action(ui, sheet, actions, choose, i, touchRequirement));
        for (int i = 0; i < actions.length; i++)
            if (!defaults.contains(String.valueOf(i)) && pins.contains(pinKey(i)))
                addShortcut(ui, quick, action(ui, sheet, actions, choose, i, touchRequirement));

        String[] groups = {"操作方式", "会话设置", "工具与连接"};
        for (int group = 0; group < (session.control ? groups.length : 1); group++) {
            boolean firstInGroup = true;
            for (int i = 0; i < actions.length; i++) {
                if (pins.contains(pinKey(i)) || (session.control && groupFor(i) != group)) continue;
                if (firstInGroup && session.control) {
                    TextView label = new TextView(ui);
                    label.setText(groups[group]);
                    if (android.os.Build.VERSION.SDK_INT >= 28) label.setAccessibilityHeading(true);
                    label.setTextSize(13);
                    label.setTextColor(0xff526273);
                    label.setPadding(pad, pad, pad, pad / 3);
                    tools.addView(label);
                    firstInGroup = false;
                }
                Button button = action(ui, sheet, actions, choose, i, touchRequirement);
                button.setTextColor(0xff202a36);
                button.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
                tools.addView(button);
            }
        }
        sheet.setContentView(panel);
        sheet.getWindow().setGravity(Gravity.BOTTOM);
        ui.showToolDialog(sheet, .67f);
        ui.trackDesktopDialog(sheet);
    }

    private static int groupFor(int index) {
        switch (index) {
            case 5: case 9: case 12: case 13: case 18: case 20: case 21: case 22: case 23: case 24:
                return 0;
            case 0: case 1: case 2: case 3: case 4: case 6: case 7: case 14: case MICROPHONE:
                return 1;
            default:
                return 2;
        }
    }

    private static void addShortcut(MainActivity ui, LinearLayout row, Button button) {
        button.setMinWidth(ui.dp(60));
        button.setMinimumWidth(ui.dp(60));
        button.setSingleLine();
        button.setTextSize(13);
        button.setPadding(ui.dp(6), 0, ui.dp(6), 0);
        android.graphics.drawable.GradientDrawable fill = new android.graphics.drawable.GradientDrawable();
        fill.setColor(0xfff2f5fa);
        fill.setCornerRadius(ui.dp(8));
        button.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x22275edf), fill, null));
        LinearLayout.LayoutParams slot = new LinearLayout.LayoutParams(-2, ui.dp(48), 1);
        slot.setMarginEnd(ui.dp(4));
        row.addView(button, slot);
    }

    private static Button action(
            MainActivity ui, Dialog sheet, String[] labels, IntConsumer choose, int i, java.util.function.Supplier<String> touchRequirement) {
        Button button = ui.button(
                labels[i],
                () -> {
                    if (i == 12 && !touchRequirement.get().isEmpty()) return;
                    sheet.dismiss();
                    choose.accept(i);
                });
        if (i == 12) ui.kernelMenu.watch(button, () -> {
            String reason = touchRequirement.get();
            button.setEnabled(reason.isEmpty());
            button.setAlpha(reason.isEmpty() ? 1f : .55f);
            button.setText(reason.isEmpty() ? labels[i] : labels[i] + "（" + reason + "）");
        });
        button.setStateListAnimator(null);
        return button;
    }
}
