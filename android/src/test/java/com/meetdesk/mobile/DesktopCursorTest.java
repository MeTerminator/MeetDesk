package com.meetdesk.mobile;

import org.junit.Test;
import static org.junit.Assert.*;

public class DesktopCursorTest {
    @Test public void fallbackArrowStaysLegibleWithoutGrowingPast18dp() {
        assertEquals(1f, DesktopCursor.arrowScale(.2f, 3f), 0f);
        assertEquals(1.5f, DesktopCursor.arrowScale(1.5f, 3f), 0f);
        assertEquals(3f, DesktopCursor.arrowScale(12f, 3f), 0f);
        assertEquals(2f, DesktopCursor.arrowScale(20f, 2f), 0f);
    }

    @Test public void newStrokeStartsAtHostButLateUpdatesCannotRedirectHeldDrag() {
        DesktopCursor.Position host = new DesktopCursor.Position();
        DesktopCursor.Position stroke = new DesktopCursor.Position();
        host.x = .25f;
        host.y = .2f;
        stroke.anchor(host, false);
        stroke.x += .1f;
        host.x = .9f;
        host.y = .8f;
        assertEquals(.35f, stroke.x, .0001f);
        stroke.anchor(host, true);
        assertEquals(.35f, stroke.x, .0001f);
        assertEquals(.2f, stroke.y, 0f);
        stroke.anchor(host, false);
        assertEquals(.9f, stroke.x, 0f);
        assertEquals(.8f, stroke.y, 0f);
    }

    @Test public void ignoreOtherDisplaysButAcceptAllEdges() {
        DesktopCursor.Position host = new DesktopCursor.Position();
        DesktopCursor.Position stroke = new DesktopCursor.Position();
        for (float invalid : new float[] {-1f, 1.01f, Float.NaN, Float.POSITIVE_INFINITY}) {
            host.x = invalid;
            host.y = 0;
            stroke.anchor(host, false);
            host.x = 1;
            host.y = invalid;
            stroke.anchor(host, false);
            assertEquals(.5f, stroke.x, 0f);
            assertEquals(.5f, stroke.y, 0f);
        }
        host.x = 0;
        host.y = 1;
        stroke.anchor(host, false);
        assertEquals(0f, stroke.x, 0f);
        assertEquals(1f, stroke.y, 0f);
    }
}
