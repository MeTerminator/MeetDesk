package com.meetdesk.mobile;

import android.view.MotionEvent;
import org.junit.Test;
import static org.junit.Assert.*;

public class ToolbarIdleTest {
    @Test public void pinchStaysActiveUntilFinalLift() {
        ToolbarIdle idle = new ToolbarIdle();
        idle.touch(MotionEvent.ACTION_DOWN);
        assertTrue(idle.restart(0));
        idle.touch(MotionEvent.ACTION_POINTER_DOWN);
        idle.touch(MotionEvent.ACTION_POINTER_UP);
        assertEquals(5500, idle.remaining(5500, false));
        idle.touch(MotionEvent.ACTION_UP);
        assertFalse(idle.restart(6000));
        assertEquals(500, idle.remaining(11000, false));
        assertEquals(0, idle.remaining(11500, false));
    }

    @Test public void captureMovesReuseCallbackAndHoldStillDefersHide() {
        ToolbarIdle idle = new ToolbarIdle();
        assertTrue(idle.restart(0));
        for (int i = 1; i <= 5000; i++) assertFalse(idle.restart(i));
        assertEquals(5000, idle.remaining(5500, false));
        assertEquals(5500, idle.remaining(10500, true));
        assertFalse(idle.restart(11600));
        assertEquals(1100, idle.remaining(16000, false));
        assertEquals(0, idle.remaining(17100, false));
        assertTrue(idle.restart(20000));
    }

    @Test public void cancelAndFocusLossDoNotLeaveStuckContacts() {
        ToolbarIdle idle = new ToolbarIdle();
        idle.touch(MotionEvent.ACTION_DOWN);
        idle.restart(0);
        idle.touch(MotionEvent.ACTION_CANCEL);
        idle.restart(1200);
        assertEquals(0, idle.remaining(6700, false));
        idle.touch(MotionEvent.ACTION_DOWN);
        idle.restart(6800);
        idle.clear();
        assertTrue(idle.restart(7500));
        assertEquals(0, idle.remaining(13000, false));
    }
}
