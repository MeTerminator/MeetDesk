package com.meetdesk.mobile;

import android.app.AlertDialog;
import android.app.Dialog;
import android.graphics.Color;
import android.view.DragEvent;
import android.view.Gravity;
import android.view.View;
import android.view.Window;
import android.widget.ScrollView;
import android.widget.TextView;
import android.content.SharedPreferences;
import android.widget.Button;
import android.widget.LinearLayout;

import java.util.ArrayList;
import java.util.List;
import java.util.function.Consumer;

/** The first three entries appear directly on the device details page. */
final class DeviceTools extends LinearLayout {
    enum Tool {
        FILES("文件传输", R.drawable.device_tool_files),
        VIEW("观看模式", R.drawable.device_tool_view),
        TERMINAL("终端", R.drawable.device_tool_terminal),
        TUNNEL("端口映射", R.drawable.device_tool_tunnel),
        WAKE("远程开机", R.drawable.device_tool_wake),
        RESTART("重启电脑", R.drawable.device_tool_restart),
        SHUTDOWN("关机", R.drawable.device_tool_shutdown);
        final String title;
        final int icon;

        Tool(String title, int icon) {
            this.icon = icon;
            this.title = title;
        }
    }

    private final MainActivity activity;
    private final SharedPreferences preferences;
    private final String key;
    private final Consumer<Tool> open;
    private final List<Tool> order;

    DeviceTools(MainActivity activity, String key, Consumer<Tool> open) {
        super(activity);
        this.activity = activity;
        this.key = key;
        this.open = open;
        android.graphics.drawable.GradientDrawable background = new android.graphics.drawable.GradientDrawable();
        background.setColor(android.graphics.Color.WHITE);
        background.setCornerRadius(activity.dp(12));
        setBackground(background);
        setClipToOutline(true);
        preferences = activity.getSharedPreferences("device-tools", 0);
        order = readOrder(preferences.getString(key, ""));
        render();
    }

    static List<Tool> readOrder(String saved) {
        List<Tool> tools = new ArrayList<>();
        for (String name : saved.split(",")) {
            for (Tool tool : Tool.values()) {
                if (name.equals(tool.name()) && !tools.contains(tool)) tools.add(tool);
            }
        }
        for (Tool tool : Tool.values()) if (!tools.contains(tool)) tools.add(tool);
        return tools;
    }

    private void render() {
        removeAllViews();
        for (Tool tool : order.subList(0, 3)) shortcut(tool.title, tool.icon, () -> open.accept(tool));
        shortcut("更多", R.drawable.device_tool_more, this::more);
    }

    private void shortcut(String title, int icon, Runnable action) {
        Button button = activity.button(title, action);
        button.setMinWidth(0);
        button.setMinimumWidth(0);
        button.setTextSize(13);
        button.setTextColor(0xff20242b);
        button.setGravity(android.view.Gravity.CENTER);
        button.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x19275edf), null, null));
        button.setPadding(activity.dp(2), activity.dp(10), activity.dp(2), activity.dp(8));
        button.setCompoundDrawablesWithIntrinsicBounds(0, icon, 0, 0);
        button.setCompoundDrawablePadding(activity.dp(4));
        addView(button, new LayoutParams(0, -2, 1));
    }

    private void more() {
        new ToolPage().show();
    }

    private final class ToolPage {
        final Dialog dialog = new Dialog(activity);
        final LinearLayout rows = new LinearLayout(activity);
        final List<Tool> draft = new ArrayList<>(order);
        Button back, edit;
        boolean editing;

        void show() {
            dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);
            dialog.getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(0xfff2f5f8));
            LinearLayout page = new LinearLayout(activity);
            page.setOrientation(VERTICAL);
            page.setPadding(activity.dp(16), activity.dp(10), activity.dp(16), activity.dp(10));
            page.setBackgroundColor(0xfff2f5f8);
            LinearLayout header = new LinearLayout(activity);
            header.setGravity(Gravity.CENTER_VERTICAL);
            back = activity.button("‹", () -> {
                if (!editing) dialog.dismiss();
                else {
                    draft.clear();
                    draft.addAll(order);
                    setEditing(false);
                }
            });
            header.addView(back, new LayoutParams(activity.dp(80), -2));
            TextView title = new TextView(activity);
            title.setText("更多工具");
            title.setTextSize(19);
            title.setTypeface(android.graphics.Typeface.DEFAULT_BOLD);
            title.setTextColor(0xff20242b);
            title.setGravity(Gravity.CENTER);
            header.addView(title, new LayoutParams(0, -2, 1));
            edit = activity.button("调整顺序", () -> {
                if (editing) {
                    order.clear();
                    order.addAll(draft);
                    List<String> names = new ArrayList<>();
                    for (Tool tool : order) names.add(tool.name());
                    preferences.edit().putString(key, String.join(",", names)).apply();
                    render();
                }
                setEditing(!editing);
            });
            header.addView(edit, new LayoutParams(activity.dp(80), -2));
            android.util.TypedValue ripple = new android.util.TypedValue();
            activity.getTheme().resolveAttribute(android.R.attr.selectableItemBackground, ripple, true);
            for (Button button : new Button[]{back, edit}) {
                button.setBackgroundResource(ripple.resourceId);
                button.setSingleLine();
                button.setPadding(activity.dp(2), 0, activity.dp(2), 0);
            }
            page.addView(header);
            ScrollView scroll = new ScrollView(activity);
            rows.setOrientation(VERTICAL);
            rows.setBackground(activity.rounded(Color.WHITE, 12));
            rows.setClipToOutline(true);
            scroll.addView(rows);
            LayoutParams area = new LayoutParams(-1, -1);
            area.topMargin = activity.dp(12);
            page.addView(scroll, area);
            dialog.setContentView(page);
            View.OnAttachStateChangeListener lifetime = WindowsApps.dismissWithOwner(dialog);
            addOnAttachStateChangeListener(lifetime);
            dialog.setOnDismissListener(d -> removeOnAttachStateChangeListener(lifetime));
            dialog.setOnKeyListener((d, key, event) -> {
                if (key != android.view.KeyEvent.KEYCODE_BACK || !editing) return false;
                if (event.getAction() == android.view.KeyEvent.ACTION_UP) back.performClick();
                return true;
            });
            setEditing(false);
            dialog.show();
            dialog.getWindow().setDimAmount(0);
            dialog.getWindow().setLayout(-1, -1);
        }

        void setEditing(boolean enable) {
            editing = enable;
            back.setText(editing ? "取消" : "‹");
            back.setContentDescription(editing ? "取消调整顺序" : "返回设备详情");
            edit.setText(editing ? "保存" : "调整顺序");
            rows.removeAllViews();
            for (Tool tool : draft) addRow(tool);
        }

        void addRow(Tool tool) {
            boolean shortcut = draft.indexOf(tool) < 3;
            Button row = activity.button(tool.title, () -> {
                if (editing) choosePosition(tool);
                else {
                    dialog.dismiss();
                    open.accept(tool);
                }
            });
            row.setTextColor(0xff20242b);
            row.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
            row.setPaddingRelative(activity.dp(16), 0, activity.dp(16), 0);
            row.setBackground(new android.graphics.drawable.RippleDrawable(
                    android.content.res.ColorStateList.valueOf(0x22275edf),
                    new android.graphics.drawable.ColorDrawable(shortcut ? 0xffe6eaee : Color.WHITE), null));
            row.setCompoundDrawablesRelativeWithIntrinsicBounds(tool.icon, 0,
                    editing ? R.drawable.tool_reorder : R.drawable.file_page_next, 0);
            row.setCompoundDrawablePadding(activity.dp(12));
            row.setMinimumHeight(activity.dp(54));
            rows.addView(row, new LayoutParams(-1, -2));
            if (!editing) return;
            row.setContentDescription(tool.title + (shortcut ? "，设备详情快捷工具" : "") + "，点按选位置或长按拖动");
            row.setOnLongClickListener(v -> v.startDragAndDrop(null, new View.DragShadowBuilder(v), tool, 0));
            row.setOnDragListener((v, event) -> {
                if (!(event.getLocalState() instanceof Tool)) return false;
                switch (event.getAction()) {
                    case DragEvent.ACTION_DRAG_ENTERED: v.setAlpha(.65f); break;
                    case DragEvent.ACTION_DRAG_EXITED:
                    case DragEvent.ACTION_DRAG_ENDED: v.setAlpha(1f); break;
                    case DragEvent.ACTION_DROP: move((Tool) event.getLocalState(), draft.indexOf(tool)); break;
                }
                return true;
            });
        }

        void choosePosition(Tool tool) {
            String[] positions = new String[draft.size()];
            for (int i = 0; i < positions.length; i++)
                positions[i] = "第 " + (i + 1) + " 位 · " + (i < 3 ? "设备详情" : "更多工具");
            AlertDialog picker = new AlertDialog.Builder(activity).setTitle(tool.title)
                    .setSingleChoiceItems(positions, draft.indexOf(tool), (d, to) -> {
                        d.dismiss();
                        move(tool, to);
                    }).create();
            View owner = dialog.getWindow().getDecorView();
            View.OnAttachStateChangeListener lifetime = WindowsApps.dismissWithOwner(picker);
            owner.addOnAttachStateChangeListener(lifetime);
            picker.setOnDismissListener(d -> owner.removeOnAttachStateChangeListener(lifetime));
            picker.show();
        }

        void move(Tool tool, int to) {
            draft.remove(tool);
            draft.add(to, tool);
            setEditing(true);
        }
    }
}
