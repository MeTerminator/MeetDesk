package com.meetdesk.mobile;

import static org.junit.Assert.assertEquals;
import org.junit.Test;

public class ScreenDirectionPadTest {
    @Test public void centerIsNeutralAndEachSectorHasOneOrTwoKeys() {
        assertEquals(0, GamepadMapping.directionMask(.1f, -.1f));
        int[] clockwise = {8, 10, 2, 6, 4, 5, 1, 9};
        for (int degrees = 0; degrees < 360; degrees++) {
            double angle = Math.toRadians(degrees);
            assertEquals("angle " + degrees, clockwise[((degrees + 22) / 45) % 8],
                    GamepadMapping.directionMask((float) Math.cos(angle), (float) Math.sin(angle)));
        }
    }
}
