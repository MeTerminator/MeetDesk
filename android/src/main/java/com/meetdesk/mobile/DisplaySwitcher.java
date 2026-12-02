package com.meetdesk.mobile;

import android.graphics.Color;
import android.view.MotionEvent;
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
        setTooltipText("轻点选择显示屏，上下滑动切屏");
        setVisibility(GONE);
    }

    void refresh(boolean toolbarVisible) {
        int count = session.peerInfo.getDisplaysCount(), index = session.currentDisplay;
        boolean show = toolbarVisible && count > 1 && index >= 0 && index < count;
        setVisibility(show ? VISIBLE : GONE);
        if (!show) {
            startScreens = null;
            setPressed(false);
        } else {
            setText((index + 1) + "/" + count);
            setContentDescription("显示屏 " + (index + 1) + "，共 " + count + " 个。轻点选择，上下滑动切屏");
        }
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
                    session.selectDisplay((startDisplay + count + (dy < 0 ? 1 : -1)) % count);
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
