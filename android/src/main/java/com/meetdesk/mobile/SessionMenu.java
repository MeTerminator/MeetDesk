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
import android.widget.RadioButton;
import android.widget.RadioGroup;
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

    // A host without Windows app support cannot edit the hidden app shortcut.
    static Set<String> editedPins(Set<String> saved, boolean[] checks) {
        Set<String> next = new HashSet<>(saved);
        for (int i = 0; i < checks.length; i++) {
            if (checks[i]) next.add(pinKey(i));
            else next.remove(pinKey(i));
        }
        return next;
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
            DesktopPointer pointer,
            GamepadMapping mapping,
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
        float[] bottomCorners = {radius, radius, radius, radius, 0, 0, 0, 0};
        float[] sideCorners = {radius, radius, 0, 0, 0, 0, radius, radius};
        panel.addOnLayoutChangeListener((v, left, top, right, bottom, oldLeft, oldTop, oldRight, oldBottom) -> {
            android.view.View owner = ui.getWindow().getDecorView();
            background.setCornerRadii(owner.getWidth() > owner.getHeight() ? sideCorners : bottomCorners);
        });
        panel.setBackground(background);
        sheet.getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(Color.TRANSPARENT));
        int pad = ui.dp(12);
        panel.setPadding(pad, pad / 2, pad, pad / 2);
        LinearLayout header = new LinearLayout(ui);
        header.setGravity(Gravity.CENTER_VERTICAL);
        panel.addView(header);
        TextView title = new TextView(ui);
        title.setText("操作");
        title.setTypeface(android.graphics.Typeface.DEFAULT_BOLD);
        title.setTextSize(22);
        title.setTextColor(0xff17283c);
        header.addView(title);
        TextView privacy = new TextView(ui);
        privacy.setTextSize(12);
        privacy.setTextColor(0xff465a72);
        LinearLayout.LayoutParams status = new LinearLayout.LayoutParams(0, -2, 1);
        status.setMarginStart(ui.dp(8));
        header.addView(privacy, status);
        ui.kernelMenu.watch(privacy, () -> privacy.setText(session.privacyAvailable
                ? (session.privacy ? "防窥已开启" : "防窥已关闭") : ""));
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
                                                        Set<String> next = editedPins(pins, checks);
                                                        prefs.edit()
                                                                .putStringSet(key, next)
                                                                .apply();
                                                        sheet.dismiss();
                                                        show(ui, prefs, session, actions, pointer, mapping, touchRequirement, choose);
                                                    })
                                            .create();
                            edit.show();
                            sheet.setOnDismissListener(d -> edit.dismiss());
                        });
        editPins.setStateListAnimator(null);
        header.addView(editPins);
        if (session.control) {
            Button external = ui.button("外屏", () -> {
                sheet.dismiss();
                ui.chooseDesktopOutput(session);
            });
            header.addView(external);
            ui.kernelMenu.watch(external, () -> external.setVisibility(session.hostInputEnabled
                    ? android.view.View.VISIBLE : android.view.View.GONE));
            TextView permission = new TextView(ui);
            permission.setText("仅观看 · 对方已关闭远程输入");
            permission.setTextColor(0xff364c68);
            permission.setTextSize(14);
            permission.setPadding(pad, pad / 2, pad, pad / 2);
            permission.setBackground(ui.rounded(0xffeef3fa, 8));
            permission.setAccessibilityLiveRegion(android.view.View.ACCESSIBILITY_LIVE_REGION_POLITE);
            panel.addView(permission);
            ui.kernelMenu.watch(permission, () -> permission.setVisibility(session.hostInputEnabled
                    ? android.view.View.GONE : android.view.View.VISIBLE));
        }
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

        int[] icons = {R.drawable.session_exit, R.drawable.session_rotate,
                session.muted ? R.drawable.session_muted : R.drawable.session_sound,
                session.control ? R.drawable.session_watch : R.drawable.toolbar_controls, R.drawable.session_pip};
        for (int slot = 0; slot < first.length; slot++) {
            int i = first[slot];
            if (!pins.contains(pinKey(i))) continue;
            Button button = action(ui, session, sheet, actions, choose, i, touchRequirement);
            if (i == 3) {
                button.setText("声音");
                button.setContentDescription(session.muted ? "声音已关闭，点按开启" : "声音已开启，点按静音");
            }
            if (!session.control && i == 4) {
                button.setText("控制模式");
                button.setContentDescription(actions[i]);
            }
            addShortcut(ui, quick, button, icons[slot], i == 3 && !session.muted);
        }
        for (int i = 0; i < actions.length; i++)
            if (!defaults.contains(String.valueOf(i)) && pins.contains(pinKey(i)))
                addShortcut(ui, quick, action(ui, session, sheet, actions, choose, i, touchRequirement), 0, false);

        String[] groups = {"操作方式", "会话设置", "工具与连接"};
        int[][] order = session.control ? new int[][]{
                {9, 24, 21, 5, 12, 13, 18, 22, 23},
                {0, 1, 2, 3, 4, 6, 7, 14, MICROPHONE},
                {16, 17, 19, 8, 25, 10, 11}
        } : new int[][]{{0, 1, 2, 3, 4, 5, 6, 7}};
        RadioGroup sections = new RadioGroup(ui);
        sections.setOrientation(LinearLayout.HORIZONTAL);
        sections.setBackground(ui.rounded(0xffeef2f7, 12));
        int selectedGroup = prefs.getInt("controlMenuGroup", 0);
        int firstGroup = -1;
        for (int group = 0; group < order.length; group++) {
            LinearLayout section = new LinearLayout(ui);
            section.setOrientation(LinearLayout.VERTICAL);
            for (int i : order[group]) {
                if (session.control && i == 5) {
                    section.addView(pointerModes(ui, session, pointer, () -> {
                        sheet.dismiss();
                        choose.accept(5);
                    }));
                    LinearLayout help = new LinearLayout(ui);
                    help.setGravity(Gravity.CENTER_VERTICAL);
                    help.setPadding(ui.dp(8), ui.dp(4), ui.dp(4), ui.dp(4));
                    TextView hint = new TextView(ui);
                    hint.setTextSize(13);
                    hint.setTextColor(0xff526273);
                    help.addView(hint, new LinearLayout.LayoutParams(0, -2, 1));
                    ui.kernelMenu.watch(hint, () -> hint.setText(session.hostInputEnabled
                            ? pointer.windowGestureHint() : "双指缩放，放大后可单指拖动画面。"));
                    if (!pins.contains(pinKey(20))) {
                        Button guide = action(ui, session, sheet, actions, choose, 20, touchRequirement);
                        help.addView(guide);
                    }
                    section.addView(help);
                    continue;
                }
                if (session.control && i == 13) {
                    android.widget.Switch dock = new android.widget.Switch(ui);
                    dock.setText("虚拟鼠标靠左显示");
                    dock.setMinHeight(ui.dp(48));
                    dock.setPadding(ui.dp(12), 0, ui.dp(12), 0);
                    dock.setChecked(prefs.getBoolean("virtualMouseLeft", false));
                    dock.setOnCheckedChangeListener((button, left) -> {
                        pointer.setMousePadLeft(left);
                        prefs.edit().putBoolean("virtualMouseLeft", left).apply();
                    });
                    ui.kernelMenu.watch(dock, () -> dock.setVisibility(session.hostInputEnabled && pointer.mousePadVisible()
                            ? android.view.View.VISIBLE : android.view.View.GONE));
                    section.addView(dock);
                }
                if (i >= actions.length || pins.contains(pinKey(i))) continue;
                if (session.control && i == 9) {
                    android.widget.Switch toggle = new android.widget.Switch(ui);
                    toggle.setText("启用屏幕按键映射");
                    toggle.setMinHeight(ui.dp(48));
                    toggle.setPadding(ui.dp(12), 0, ui.dp(12), 0);
                    toggle.setChecked(mapping.overlayVisible());
                    toggle.setOnClickListener(v -> {
                        choose.accept(i);
                        toggle.setChecked(mapping.overlayVisible());
                        actions[i] = mapping.overlayVisible() ? "隐藏屏幕按键" : "显示屏幕按键";
                        ui.kernelMenu.refresh();
                    });
                    watchInputAvailability(ui, session, toggle, i);
                    section.addView(toggle);
                    continue;
                }
                if (session.control && (i == 12 || i == 13)) {
                    boolean tablet = i == 12;
                    android.widget.Switch toggle = new android.widget.Switch(ui);
                    String label = tablet ? "平板多点触控" : "虚拟鼠标";
                    toggle.setMinHeight(ui.dp(48));
                    toggle.setPadding(ui.dp(12), 0, ui.dp(12), 0);
                    toggle.setOnClickListener(v -> {
                        if (!tablet || touchRequirement.get().isEmpty()) choose.accept(i);
                        actions[5] = pointer.trackpad ? "切换到屏幕触控" : "切换到鼠标指针";
                        actions[12] = pointer.tablet ? "退出平板触控" : "平板多点触控";
                        actions[13] = pointer.mousePadVisible() ? "隐藏虚拟鼠标" : "显示虚拟鼠标";
                        ui.kernelMenu.refresh();
                    });
                    ui.kernelMenu.watch(toggle, () -> {
                        String reason = tablet && session.hostInputEnabled ? touchRequirement.get() : "";
                        toggle.setEnabled(session.hostInputEnabled && reason.isEmpty());
                        toggle.setText(reason.isEmpty() ? label : label + "（" + reason + "）");
                        toggle.setChecked(tablet ? pointer.tablet : pointer.mousePadVisible());
                    });
                    section.addView(toggle);
                    continue;
                }
                Button button = action(ui, session, sheet, actions, choose, i, touchRequirement);
                button.setTextColor(0xff202a36);
                button.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
                if (session.control && group == 2) {
                    int icon;
                    switch (i) {
                        case 16: icon = R.drawable.device_tool_files; break;
                        case 17: icon = R.drawable.device_tool_terminal; break;
                        case 19: icon = R.drawable.device_tool_tunnel; break;
                        case 8: icon = R.drawable.toolbar_keyboard; break;
                        case 25: icon = R.drawable.toolbar_windows; break;
                        case 11: icon = R.drawable.session_exit; break;
                        default: icon = R.drawable.device_tool_more;
                    }
                    android.graphics.drawable.Drawable glyph = ui.getDrawable(icon).mutate();
                    glyph.setTint(0xff4d6480);
                    glyph.setBounds(0, 0, ui.dp(21), ui.dp(21));
                    button.setCompoundDrawablesRelative(glyph, null, null, null);
                    button.setCompoundDrawablePadding(ui.dp(12));
                }
                if (session.control && (i == 21 || i == 24)) {
                    ui.kernelMenu.watch(button, () -> {
                        button.setVisibility(mapping.overlayVisible() ? android.view.View.VISIBLE : android.view.View.GONE);
                        button.setText(i == 24 ? "切换操控方案 · " + mapping.currentLayout() : "编辑当前方案");
                    });
                }
                section.addView(button);
            }
            if (section.getChildCount() == 0) continue;
            tools.addView(section);
            if (!session.control) continue;
            if (firstGroup == -1) firstGroup = group;
            RadioButton tab = new RadioButton(ui);
            tab.setId(android.view.View.generateViewId());
            tab.setTag(group);
            tab.setText(groups[group]);
            tab.setTextSize(14);
            tab.setGravity(Gravity.CENTER);
            tab.setButtonDrawable(null);
            tab.setPadding(0, 0, 0, 0);
            tab.setMinHeight(ui.dp(48));
            android.content.res.ColorStateList ink = new android.content.res.ColorStateList(
                    new int[][]{new int[]{android.R.attr.state_checked}, new int[]{}},
                    new int[]{0xff225bc7, 0xff526273});
            tab.setTextColor(ink);
            sections.addView(tab, new RadioGroup.LayoutParams(0, -2, 1));
            tab.setOnCheckedChangeListener((view, checked) -> {
                tab.setBackground(checked ? new android.graphics.drawable.InsetDrawable(
                        ui.rounded(Color.WHITE, 9), ui.dp(3)) : null);
                section.setVisibility(checked ? android.view.View.VISIBLE : android.view.View.GONE);
                tab.setTypeface(android.graphics.Typeface.DEFAULT, checked
                        ? android.graphics.Typeface.BOLD : android.graphics.Typeface.NORMAL);
                if (checked) scroll.scrollTo(0, 0);
            });
            section.setVisibility(android.view.View.GONE);
        }
        if (firstGroup >= 0) {
            LinearLayout.LayoutParams tabs = new LinearLayout.LayoutParams(-1, -2);
            tabs.setMargins(0, ui.dp(6), 0, ui.dp(4));
            panel.addView(sections, panel.indexOfChild(scroll), tabs);
            RadioButton current = sections.findViewWithTag(selectedGroup);
            if (current == null) current = sections.findViewWithTag(firstGroup);
            sections.check(current.getId());
            sections.setOnCheckedChangeListener((group, id) -> {
                RadioButton selected = group.findViewById(id);
                if (selected != null) prefs.edit().putInt("controlMenuGroup", (int) selected.getTag()).apply();
            });
        }
        sheet.setContentView(panel);
        sheet.getWindow().setGravity(Gravity.BOTTOM);
        ui.showSessionMenu(sheet);
        ui.trackDesktopDialog(sheet);
    }

    private static RadioGroup pointerModes(MainActivity ui, DesktopSession session, DesktopPointer pointer, Runnable change) {
        RadioGroup modes = new RadioGroup(ui);
        modes.setOrientation(LinearLayout.HORIZONTAL);
        modes.setBackground(ui.rounded(0xfff2f5fa, 10));
        int inset = ui.dp(3);
        modes.setPadding(inset, inset, inset, inset);
        String[] labels = {"屏幕触控", "鼠标指针"};
        for (int i = 0; i < labels.length; i++) {
            boolean trackpadMode = i == 1;
            RadioButton button = new RadioButton(ui);
            button.setId(android.view.View.generateViewId());
            button.setButtonDrawable(null);
            button.setText(labels[i]);
            button.setGravity(Gravity.CENTER);
            button.setPadding(0, 0, 0, 0);
            button.setOnClickListener(v -> {
                if (pointer.tablet && !trackpadMode) {
                    pointer.tablet(false);
                    ui.kernelMenu.refresh();
                }
                else if (pointer.trackpad != trackpadMode) change.run();
            });
            modes.addView(button, new RadioGroup.LayoutParams(0, ui.dp(48), 1));
        }
        ui.kernelMenu.watch(modes, () -> {
            if (pointer.tablet) modes.clearCheck();
            for (int i = 0; i < modes.getChildCount(); i++) {
                RadioButton button = (RadioButton) modes.getChildAt(i);
                button.setEnabled(session.hostInputEnabled);
                button.setAlpha(session.hostInputEnabled ? 1f : .55f);
                boolean active = !pointer.tablet && i == (pointer.trackpad ? 1 : 0);
                if (active) modes.check(button.getId());
                button.setTextColor(active ? 0xff225bc7 : 0xff526273);
                button.setBackground(active ? ui.rounded(Color.WHITE, 8) : null);
            }
        });
        return modes;
    }

    private static void addShortcut(MainActivity ui, LinearLayout row, Button button, int icon, boolean highlighted) {
        button.setMinWidth(ui.dp(60));
        button.setMinimumWidth(ui.dp(60));
        button.setSingleLine();
        button.setTextSize(12);
        int ink = highlighted ? Color.WHITE : 0xff202a36;
        button.setTextColor(ink);
        button.setPadding(ui.dp(4), ui.dp(7), ui.dp(4), ui.dp(4));
        if (icon != 0) {
            android.graphics.drawable.Drawable glyph = ui.getDrawable(icon).mutate();
            glyph.setTint(ink);
            glyph.setBounds(0, 0, ui.dp(22), ui.dp(22));
            button.setCompoundDrawables(null, glyph, null, null);
        }
        android.graphics.drawable.GradientDrawable fill = new android.graphics.drawable.GradientDrawable();
        fill.setColor(highlighted ? 0xff285ed0 : 0xfff2f5fa);
        fill.setCornerRadius(ui.dp(8));
        button.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x22275edf), fill, null));
        LinearLayout.LayoutParams slot = new LinearLayout.LayoutParams(-2, ui.dp(60), 1);
        slot.setMarginEnd(ui.dp(4));
        row.addView(button, slot);
    }

    private static void watchInputAvailability(MainActivity ui, DesktopSession session,
            android.view.View action, int index) {
        if (!session.control) return;
        switch (index) {
            case 5: case 8: case 9: case 13: case 18: case 21: case 22: case 23: case 24:
                ui.kernelMenu.watch(action, () -> {
                    action.setEnabled(session.hostInputEnabled);
                    action.setAlpha(session.hostInputEnabled ? 1f : .55f);
                });
        }
    }

    private static Button action(
            MainActivity ui, DesktopSession session, Dialog sheet, String[] labels, IntConsumer choose, int i, java.util.function.Supplier<String> touchRequirement) {
        Button button = ui.button(
                labels[i],
                () -> {
                    if (i == 12 && !touchRequirement.get().isEmpty()) return;
                    sheet.dismiss();
                    choose.accept(i);
                });
        if (i == 5 && labels.length > 12) ui.kernelMenu.watch(button, () -> button.setText(labels[i]));
        if (i == 12) ui.kernelMenu.watch(button, () -> {
            String reason = touchRequirement.get();
            boolean available = session.hostInputEnabled && reason.isEmpty();
            button.setEnabled(available);
            button.setAlpha(available ? 1f : .55f);
            button.setText(reason.isEmpty() ? labels[i] : labels[i] + "（" + reason + "）");
        });
        if (i != 12) watchInputAvailability(ui, session, button, i);
        button.setStateListAnimator(null);
        return button;
    }
}
