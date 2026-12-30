package com.meetdesk.mobile;

import org.junit.Test;
import static org.junit.Assert.assertEquals;

public class DesktopOutputTest {
    @Test public void externalPictureFitsBothWideAndPortraitScreens() {
        assertEquals(2f, DesktopOutput.fitScale(1920, 1080, 5120, 2160), .0001f);
        assertEquals(.5625f, DesktopOutput.fitScale(1920, 1080, 1080, 1920), .0001f);
        assertEquals(1f, DesktopOutput.fitScale(3840, 2160, 3840, 2160), .0001f);
    }
}
