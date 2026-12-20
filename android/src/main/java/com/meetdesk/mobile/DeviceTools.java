package com.meetdesk.mobile;

import android.app.AlertDialog;
import android.app.Dialog;
import android.graphics.Color;
import android.view.DragEvent;
import android.view.Gravity;
import android.view.KeyEvent;
import android.view.View;
import android.view.Window;
import android.widget.ScrollView;
import android.widget.TextView;
import android.content.SharedPreferences;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.GridLayout;

import java.util.ArrayList;
import java.util.List;
import java.util.function.Consumer;

/** The first three entries appear directly on the device details page. */
final class DeviceTools extends GridLayout {
    enum Tool {
        FILES("文件传输", R.drawable.device_tool_files),
        VIEW("观看模式", R.drawable.device_tool_view),
        TERMINAL("终端", R.drawable.device_tool_terminal),
        TUNNEL("端口映射", R.drawable.device_tool_tunnel),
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
    private int shortcutColumns;

    DeviceTools(MainActivity activity, String key, boolean headless, Consumer<Tool> open) {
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
        if (headless) order.removeIf(tool -> tool != Tool.FILES && tool != Tool.TERMINAL && tool != Tool.TUNNEL);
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
        shortcutColumns = 0;
        for (Tool tool : order.subList(0, 3)) shortcut(tool.title, tool.icon, () -> open.accept(tool));
        if (order.size() > 3) shortcut("更多", R.drawable.device_tool_more, this::more);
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
        addView(button);
    }

    @Override
    protected void onMeasure(int widthSpec, int heightSpec) {
        int width = MeasureSpec.getSize(widthSpec) - getPaddingLeft() - getPaddingRight();
        int minimum = activity.dp(48);
        for (int i = 0; i < getChildCount(); i++) {
            Button button = (Button) getChildAt(i);
            int label = (int) Math.ceil(button.getPaint().measureText(button.getText().toString()));
            minimum = Math.max(minimum, label + button.getPaddingLeft() + button.getPaddingRight());
        }
        int columns = width >= minimum * getChildCount() ? getChildCount() : width >= minimum * 2 ? 2 : 1;
        if (columns != shortcutColumns) {
            shortcutColumns = columns;
            for (int i = 0; i < getChildCount(); i++) {
                GridLayout.LayoutParams cell = new GridLayout.LayoutParams(
                        GridLayout.spec(i / columns, GridLayout.FILL),
                        GridLayout.spec(i % columns, GridLayout.FILL, 1f));
                cell.width = 0;
                cell.height = LayoutParams.WRAP_CONTENT;
                getChildAt(i).setLayoutParams(cell);
            }
        }
        super.onMeasure(widthSpec, heightSpec);
    }

    private void more() {
        new ToolPage().show();
    }

    private final class ToolPage {
        final Dialog dialog = new Dialog(activity);
        final LinearLayout rows = new LinearLayout(activity);
        final List<Tool> draft = new ArrayList<>(order);
        Button back, edit;
        TextView reorderHint;
        boolean editing;

        void show() {
            dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);
            dialog.getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(0xfff2f5f8));
            LinearLayout page = new LinearLayout(activity);
            page.setOrientation(LinearLayout.VERTICAL);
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
            back.setMinWidth(activity.dp(48));
            back.setMinimumWidth(activity.dp(48));
            header.addView(back, new LinearLayout.LayoutParams(-2, -2));
            TextView title = new TextView(activity);
            title.setText("更多工具");
            title.setTextSize(19);
            title.setTypeface(android.graphics.Typeface.DEFAULT_BOLD);
            title.setTextColor(0xff20242b);
            title.setPaddingRelative(activity.dp(12), 0, 0, 0);
            title.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
            header.addView(title, new LinearLayout.LayoutParams(0, -2, 1));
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
            header.addView(edit, new LinearLayout.LayoutParams(-2, -2));
            for (Button button : new Button[]{back, edit}) {
                button.setStateListAnimator(null);
                button.setSingleLine();
                button.setPadding(activity.dp(12), 0, activity.dp(12), 0);
            }
            back.setBackground(new android.graphics.drawable.RippleDrawable(
                    android.content.res.ColorStateList.valueOf(0x22275edf), activity.rounded(Color.WHITE, 24), null));
            page.addView(header);
            reorderHint = new TextView(activity);
            reorderHint.setText("前三项显示在设备详情。点按可选位置，也可用 Alt + ↑ / ↓ 移动。");
            reorderHint.setTextColor(0xff465464);
            reorderHint.setTextSize(14);
            reorderHint.setPaddingRelative(activity.dp(4), activity.dp(8), activity.dp(4), 0);
            page.addView(reorderHint);
            ScrollView scroll = new ScrollView(activity);
            rows.setOrientation(LinearLayout.VERTICAL);
            scroll.setVerticalScrollBarEnabled(false);
            scroll.addView(rows);
            LinearLayout.LayoutParams area = new LinearLayout.LayoutParams(-1, -1);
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
            Window window = dialog.getWindow();
            window.addFlags(android.view.WindowManager.LayoutParams.FLAG_DRAWS_SYSTEM_BAR_BACKGROUNDS);
            window.setStatusBarColor(0xfff2f5f8);
            window.setNavigationBarColor(0xfff2f5f8);
            window.getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR
                    | View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR);
            window.setLayout(-1, -1);
        }

        void setEditing(boolean enable) {
            editing = enable;
            back.setText(editing ? "取消" : "‹");
            back.setContentDescription(editing ? "取消调整顺序" : "返回设备详情");
            back.setTextSize(editing ? 14 : 25);
            edit.setText(editing ? "保存" : "调整顺序");
            edit.setTextColor(editing ? Color.WHITE : 0xff284768);
            edit.setBackground(new android.graphics.drawable.RippleDrawable(
                    android.content.res.ColorStateList.valueOf(0x22375173),
                    activity.rounded(editing ? 0xff275edf : 0xffe3ebf6, 24), null));
            reorderHint.setVisibility(editing ? View.VISIBLE : View.GONE);
            rows.removeAllViews();
            LinearLayout shortcuts = section("设备详情快捷工具");
            boolean tiles = !editing && activity.getResources().getConfiguration().screenWidthDp >=
                    300 * activity.getResources().getConfiguration().fontScale;
            if (tiles) shortcuts.setOrientation(LinearLayout.HORIZONTAL);
            for (Tool tool : draft.subList(0, 3)) addRow(shortcuts, tool, tiles);
            LinearLayout remaining = section("其他工具");
            for (Tool tool : draft.subList(3, draft.size())) addRow(remaining, tool, false);
        }

        LinearLayout section(String title) {
            TextView label = new TextView(activity);
            label.setText(title);
            label.setTextSize(15);
            label.setTextColor(0xff36465a);
            label.setTypeface(android.graphics.Typeface.DEFAULT_BOLD);
            label.setPaddingRelative(activity.dp(2), activity.dp(12), 0, activity.dp(8));
            if (android.os.Build.VERSION.SDK_INT >= 28) label.setAccessibilityHeading(true);
            rows.addView(label);
            LinearLayout group = new LinearLayout(activity);
            group.setOrientation(LinearLayout.VERTICAL);
            group.setBackground(activity.rounded(Color.WHITE, 16));
            group.setClipToOutline(true);
            rows.addView(group);
            return group;
        }

        void addRow(LinearLayout group, Tool tool, boolean tile) {
            boolean shortcut = draft.indexOf(tool) < 3;
            Button row = activity.button(tool.title, () -> {
                if (editing) choosePosition(tool);
                else {
                    dialog.dismiss();
                    open.accept(tool);
                }
            });
            row.setTag(tool);
            row.setStateListAnimator(null);
            row.setMinWidth(0);
            row.setMinimumWidth(0);
            row.setTextColor(tile ? Color.WHITE : 0xff202d40);
            row.setTextSize(tile ? 14 : 15);
            row.setGravity(tile ? Gravity.CENTER : Gravity.START | Gravity.CENTER_VERTICAL);
            row.setPaddingRelative(activity.dp(tile ? 4 : 16), activity.dp(6),
                    activity.dp(tile ? 4 : 16), activity.dp(6));
            row.setBackground(new android.graphics.drawable.RippleDrawable(
                    android.content.res.ColorStateList.valueOf(0x33275edf),
                    activity.rounded(tile ? 0xff263d59 : Color.WHITE, tile ? 14 : 0), null));
            android.graphics.drawable.Drawable icon = activity.getDrawable(tool.icon).mutate();
            icon.setTint(tile ? 0xffdceaff : 0xff4c6380);
            icon.setBounds(0, 0, activity.dp(23), activity.dp(23));
            android.graphics.drawable.Drawable end = tile ? null :
                    activity.getDrawable(editing ? R.drawable.tool_reorder : R.drawable.file_page_next);
            if (end != null) end.setBounds(0, 0, activity.dp(16), activity.dp(16));
            row.setCompoundDrawablesRelative(tile ? null : icon, tile ? icon : null, end, null);
            row.setCompoundDrawablePadding(activity.dp(tile ? 8 : 12));
            row.setMinimumHeight(activity.dp(tile ? 84 : 54));
            LinearLayout.LayoutParams size = new LinearLayout.LayoutParams(tile ? 0 : -1, -2, tile ? 1 : 0);
            if (tile) {
                group.setBackgroundColor(Color.TRANSPARENT);
                if (group.getChildCount() > 0) size.setMarginStart(activity.dp(6));
            } else if (group.getChildCount() > 0) {
                View divider = new View(activity);
                divider.setBackgroundColor(0xffedf0f4);
                LinearLayout.LayoutParams line = new LinearLayout.LayoutParams(-1, activity.dp(1));
                line.setMarginStart(activity.dp(52));
                group.addView(divider, line);
            }
            group.addView(row, size);
            if (!editing) return;
            row.setContentDescription(tool.title + "，第 " + (draft.indexOf(tool) + 1) + " 位" + (shortcut ? "，设备详情快捷工具" : "") + "，点按选位置或长按拖动");
            row.setOnKeyListener((v, code, event) -> {
                if (!event.hasModifiers(KeyEvent.META_ALT_ON)
                        || (code != KeyEvent.KEYCODE_DPAD_UP && code != KeyEvent.KEYCODE_DPAD_DOWN))
                    return false;
                if (event.getAction() == KeyEvent.ACTION_DOWN) {
                    int to = draft.indexOf(tool) + (code == KeyEvent.KEYCODE_DPAD_UP ? -1 : 1);
                    if (to >= 0 && to < draft.size()) move(tool, to);
                }
                return true;
            });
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
            if (!rows.isInTouchMode()) rows.findViewWithTag(tool).requestFocus();
        }
    }
}
