package com.meetdesk.mobile;

import android.view.MotionEvent;

/** One delayed callback per idle period, even for high-rate captured mice. */
final class ToolbarIdle {
    static final long TIMEOUT = 5500;
    private boolean touching;
    private long deadline = -1;

    void touch(int action) {
        // POINTER_UP still leaves at least one finger on the screen.
        if (action == MotionEvent.ACTION_DOWN) touching = true;
        else if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) touching = false;
    }

    void clear() {
        touching = false;
        deadline = -1;
    }

    boolean restart(long now) {
        boolean schedule = deadline < 0;
        deadline = now + TIMEOUT;
        return schedule;
    }

    long remaining(long now, boolean held) {
        if (touching || held) deadline = now + TIMEOUT;
        if (deadline > now) return deadline - now;
        deadline = -1;
        return 0;
    }
}
