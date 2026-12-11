package com.meetdesk.mobile;

import org.junit.Test;
import static org.junit.Assert.assertEquals;

public class PhoneScrollTest {
    @Test public void dragStartsExactlyAtPointerAndFollowsEachDelta() {
        PhoneScroll scroll = new PhoneScroll();
        scroll.beginAtPointer(4, 5);
        scroll.add(-3, 10, 1000);
        scroll.drag(301, 301);
        assertEquals(1, scroll.touchX, .001);
        assertEquals(15, scroll.touchY, .001);
        scroll.add(-20, -30, 1016);
        scroll.drag(301, 301);
        scroll.add(2, 3, 1032);
        scroll.drag(301, 301);
        assertEquals(2, scroll.touchX, .001);
        assertEquals(3, scroll.touchY, .001);
    }

    @Test public void smallDiagonalDeltasAccumulateWithinOneGesture() {
        PhoneScroll scroll = new PhoneScroll();
        scroll.add(8, -5, 100);
        org.junit.Assert.assertFalse(scroll.ready(6));
        scroll.add(8, -5, 120);
        org.junit.Assert.assertTrue(scroll.ready(6));
        assertEquals(16, scroll.dx, .001);
        assertEquals(-10, scroll.dy, .001);
        scroll.add(-2, 3, 500);
        assertEquals(-2, scroll.dx, .001);
        assertEquals(3, scroll.dy, .001);
        scroll.clear();
        org.junit.Assert.assertFalse(scroll.ready(6));
    }

    @Test public void activeDragConsumesSmallReversalsWithoutLifting() {
        PhoneScroll scroll = new PhoneScroll();
        scroll.add(0, 36, 1000);
        scroll.begin(120, 200, 501, 801);
        scroll.move(501, 801);
        scroll.add(2, -3, 1010);
        scroll.move(501, 801);
        assertEquals(122, scroll.touchX, .001);
        assertEquals(233, scroll.touchY, .001);
        org.junit.Assert.assertFalse(scroll.idle(1050));
        org.junit.Assert.assertTrue(scroll.idle(1120));
    }

    @Test public void reachingEdgeConsumesOverflowAndAllowsImmediateReversal() {
        PhoneScroll scroll = new PhoneScroll();
        scroll.add(0, 30000, 1000);
        scroll.begin(100, 280, 301, 301);
        for (int frame = 0; frame < 20; frame++) {
            scroll.add(0, 30000, 1000 + frame * 16);
            scroll.move(301, 301);
        }
        assertEquals(300, scroll.touchY, .001);
        org.junit.Assert.assertFalse(scroll.ready(6));
        scroll.add(4, -3, 1320);
        scroll.move(301, 301);
        assertEquals(297, scroll.touchY, .001);
        assertEquals(104, scroll.touchX, .001);
    }

    @Test public void swipeKeepsDirectionAndLengthAtEitherEdge() {
        PhoneScroll.Axis down = PhoneScroll.axis(2, -60, 601);
        assertEquals(60, down.from, .001);
        assertEquals(0, down.to, .001);
        PhoneScroll.Axis up = PhoneScroll.axis(599, 60, 601);
        assertEquals(540, up.from, .001);
        assertEquals(600, up.to, .001);
    }

    @Test public void burstIsBoundedAndStationaryAxisKeepsItsAnchor() {
        PhoneScroll.Axis burst = PhoneScroll.axis(310, 9000, 601);
        assertEquals(310, burst.from, .001);
        assertEquals(510, burst.to, .001);
        PhoneScroll.Axis fixed = PhoneScroll.axis(310, 0, 601);
        assertEquals(310, fixed.from, .001);
        assertEquals(310, fixed.to, .001);
    }
}
