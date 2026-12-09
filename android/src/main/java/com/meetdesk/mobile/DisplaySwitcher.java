package com.meetdesk.mobile;

import android.graphics.Color;
import android.view.LayoutInflater;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.widget.BaseAdapter;
import android.widget.TextView;
import android.view.ViewConfiguration;
import android.widget.Button;

import hbb.MessageOuterClass.DisplayInfo;
import java.util.List;

/** A monitor picker that reserves only its own touch area for switching screens. */
final class DisplaySwitcher extends Button {
    private final DesktopSession session;
    private final int slop, swipe;
    private int startDisplay;
    private List<DisplayInfo> startScreens;
    private float startX, startY;
    private int requested = -1;
    private List<DisplayInfo> requestedScreens;
    private boolean toolbarVisible;
    private final Runnable switchTimeout = () -> {
        refresh(toolbarVisible);
        if (requested < 0) return;
        clearRequest();
        refresh(toolbarVisible);
        android.widget.Toast.makeText(getContext(), "尚未收到切屏确认，可重新选择显示屏",
                android.widget.Toast.LENGTH_SHORT).show();
    };

    DisplaySwitcher(MainActivity ui, DesktopSession session, Runnable choose) {
        super(ui);
        this.session = session;
        slop = ViewConfiguration.get(ui).getScaledTouchSlop();
        swipe = Math.max(ui.dp(28), 2 * slop);
        setTextColor(Color.WHITE);
        setTextSize(13);
        setPadding(0, 0, 0, 0);
        setStateListAnimator(null);
        android.graphics.drawable.GradientDrawable shape = new android.graphics.drawable.GradientDrawable();
        shape.setColor(0xbb293441);
        shape.setCornerRadius(ui.dp(8));
        setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x44ffffff), shape, null));
        setOnClickListener(v -> choose.run());
        setAccessibilityLiveRegion(ACCESSIBILITY_LIVE_REGION_POLITE);
        setVisibility(GONE);
    }

    void requestDisplay(int index) {
        if (requested >= 0) {
            if (requested != index)
                android.widget.Toast.makeText(getContext(), "正在切换到显示屏 " + (requested + 1),
                        android.widget.Toast.LENGTH_SHORT).show();
            return;
        }
        if (index == session.currentDisplay || index < 0 || index >= session.displayCount) return;
        requested = index;
        requestedScreens = session.peerInfo.getDisplaysList();
        refresh(toolbarVisible);
        session.selectDisplay(index);
        postDelayed(switchTimeout, 5000);
    }

    private void clearRequest() {
        removeCallbacks(switchTimeout);
        requested = -1;
        requestedScreens = null;
    }

    @Override protected void onDetachedFromWindow() {
        clearRequest();
        super.onDetachedFromWindow();
    }

    void refresh(boolean toolbarVisible) {
        this.toolbarVisible = toolbarVisible;
        int count = session.peerInfo.getDisplaysCount(), index = session.currentDisplay;
        if (requested >= 0 && (index == requested || !requestedScreens.equals(session.peerInfo.getDisplaysList())))
            clearRequest();
        boolean show = toolbarVisible && count > 1 && index >= 0 && index < count;
        setVisibility(show ? VISIBLE : GONE);
        if (!show) {
            startScreens = null;
            setPressed(false);
        } else if (requested >= 0) {
            String status = "正在从显示屏 " + (index + 1) + " 切换到 " + (requested + 1);
            setText((index + 1) + "→" + (requested + 1));
            setContentDescription(status);
            setTooltipText(status);
        } else {
            setTooltipText("轻点选择显示屏，上下滑动或按 PgUp / PgDn 切屏");
            setText((index + 1) + "/" + count);
            setContentDescription("显示屏 " + (index + 1) + "，共 " + count + " 个。轻点选择，上下滑动切屏");
        }
    }

    static final class Choices extends BaseAdapter {
        private final DesktopSession session;
        private List<DisplayInfo> screens;
        private int current;

        Choices(DesktopSession session) {
            this.session = session;
            refresh();
        }

        void refresh() {
            List<DisplayInfo> latest = session.peerInfo.getDisplaysList();
            int index = session.currentDisplay;
            if (latest.equals(screens) && current == index) return;
            screens = latest;
            current = index;
            notifyDataSetChanged();
        }

        @Override public int getCount() { return Math.max(1, screens.size()); }
        @Override public DisplayInfo getItem(int index) { return screens.isEmpty() ? null : screens.get(index); }
        @Override public long getItemId(int index) { return index; }
        @Override public boolean areAllItemsEnabled() { return false; }
        @Override public boolean isEnabled(int index) { return !screens.isEmpty(); }

        @Override public View getView(int index, View recycled, ViewGroup parent) {
            TextView row = recycled == null ? (TextView) LayoutInflater.from(parent.getContext())
                    .inflate(android.R.layout.select_dialog_item, parent, false) : (TextView) recycled;
            DisplayInfo screen = getItem(index);
            row.setTag(screen);
            row.setEnabled(screen != null);
            row.setSingleLine(false);
            if (screen == null) {
                row.setText("暂无可用显示屏");
            } else {
                row.setText("显示屏 " + (index + 1) + " · " + screen.getWidth() + " × " + screen.getHeight()
                        + (screen.getMeetdeskRefreshRate() > 0 ? " · " + screen.getMeetdeskRefreshRate() + " Hz" : "")
                        + (index == current ? " · 当前" : "")
                        + (screen.getFriendlyName().isEmpty() ? "" : "\n" + screen.getFriendlyName()));
            }
            return row;
        }
    }

    @Override
    public boolean onKeyDown(int code, KeyEvent event) {
        if (!event.hasNoModifiers() || (code != KeyEvent.KEYCODE_PAGE_UP && code != KeyEvent.KEYCODE_PAGE_DOWN))
            return super.onKeyDown(code, event);
        if (event.getRepeatCount() == 0) event.startTracking();
        return true;
    }

    @Override
    public boolean onKeyUp(int code, KeyEvent event) {
        if ((code == KeyEvent.KEYCODE_PAGE_UP || code == KeyEvent.KEYCODE_PAGE_DOWN) && event.isTracking()) {
            if (!event.isCanceled() && event.hasNoModifiers() && requested < 0 && isShown()) {
                int count = session.peerInfo.getDisplaysCount();
                int index = session.currentDisplay;
                if (count > 1 && index >= 0 && index < count)
                    requestDisplay((index + count + (code == KeyEvent.KEYCODE_PAGE_DOWN ? 1 : -1)) % count);
            }
            return true;
        }
        return super.onKeyUp(code, event);
    }

    @Override
    public boolean onTouchEvent(MotionEvent event) {
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                startScreens = session.peerInfo.getDisplaysList();
                startDisplay = session.currentDisplay;
                startX = event.getRawX();
                startY = event.getRawY();
                setPressed(true);
                return true;
            case MotionEvent.ACTION_UP:
                setPressed(false);
                if (startScreens == null || startDisplay != session.currentDisplay
                        || !startScreens.equals(session.peerInfo.getDisplaysList())) return true;
                int count = startScreens.size();
                startScreens = null;
                float dx = Math.abs(event.getRawX() - startX), dy = event.getRawY() - startY;
                if (count > 1 && Math.abs(dy) >= swipe && Math.abs(dy) > dx)
                    requestDisplay((startDisplay + count + (dy < 0 ? 1 : -1)) % count);
                else if (Math.max(dx, Math.abs(dy)) <= slop) performClick();
                return true;
            case MotionEvent.ACTION_POINTER_DOWN:
            case MotionEvent.ACTION_CANCEL:
                startScreens = null;
                setPressed(false);
                return true;
            default:
                return true;
        }
    }
}
