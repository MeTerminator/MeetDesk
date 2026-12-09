package com.meetdesk.mobile;

import org.junit.Test;
import static org.junit.Assert.assertEquals;

public class PhoneScrollTest {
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
