package com.meetdesk.mobile;

import android.app.AlertDialog;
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
        List<String> labels = new ArrayList<>();
        for (Tool tool : order) labels.add(tool.title);
        labels.add("调整顺序");
        android.widget.ArrayAdapter<String> rows = new android.widget.ArrayAdapter<String>(
                activity, android.R.layout.select_dialog_item, labels) {
            @Override public android.view.View getView(int position, android.view.View recycled,
                    android.view.ViewGroup parent) {
                android.widget.TextView row = (android.widget.TextView) super.getView(position, recycled, parent);
                int icon = position < order.size() ? order.get(position).icon : 0;
                row.setCompoundDrawablesRelativeWithIntrinsicBounds(icon, 0, 0, 0);
                row.setCompoundDrawablePadding(activity.dp(12));
                return row;
            }
        };
        new AlertDialog.Builder(activity)
                .setTitle("更多工具")
                .setAdapter(
                        rows,
                        (d, i) -> {
                            if (i == order.size()) editOrder();
                            else open.accept(order.get(i));
                        })
                .show();
    }

    private void editOrder() {
        String[] items = new String[order.size()];
        for (int i = 0; i < items.length; i++) items[i] = (i + 1) + "   " + order.get(i).title;
        new AlertDialog.Builder(activity)
                .setTitle("选择要移动的工具")
                .setItems(
                        items,
                        (d, from) -> {
                            String[] positions = new String[items.length];
                            for (int i = 0; i < positions.length; i++)
                                positions[i] = "第 " + (i + 1) + " 位 · " + (i < 3 ? "设备详情" : "更多工具");
                            new AlertDialog.Builder(activity)
                                    .setTitle(order.get(from).title)
                                    .setSingleChoiceItems(
                                            positions,
                                            from,
                                            (picker, to) -> {
                                                order.add(to, order.remove(from));
                                                List<String> names = new ArrayList<>();
                                                for (Tool tool : order) names.add(tool.name());
                                                preferences
                                                        .edit()
                                                        .putString(key, String.join(",", names))
                                                        .apply();
                                                picker.dismiss();
                                                render();
                                            })
                                    .show();
                        })
                .show();
    }
}
