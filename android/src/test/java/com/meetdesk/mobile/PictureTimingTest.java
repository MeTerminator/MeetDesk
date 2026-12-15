package com.meetdesk.mobile;

import org.junit.Test;

import static org.junit.Assert.assertEquals;

public class PictureTimingTest {
    @Test public void firstMatchingOutputCompletesManualSwitch() {
        PictureTiming timing = new PictureTiming();
        timing.begin(1000);
        assertEquals("", timing.summary());
        timing.submit(false, 1321);
        timing.select(true, false, 2000);
        timing.submit(false, 2050);
        String first = "\n会话首帧提交 · RustDesk 321 ms";
        assertEquals(first, timing.summary());
        timing.submit(true, 2234);
        timing.submit(true, 2500);
        assertEquals(first + "\n上次手动切换至 Sunshine · 首帧提交 234 ms", timing.summary());
        timing.select(false, true, 3000);
        timing.submit(false, 3120);
        timing.select(true, false, 4000);
        timing.cancel();
        timing.submit(true, 6000);
        assertEquals(first + "\n上次手动切换至 RustDesk · 首帧提交 120 ms", timing.summary());
    }

    @Test public void cancellingPendingSunshineIsNotASwitchBack() {
        PictureTiming timing = new PictureTiming();
        timing.select(true, false, 1000);
        timing.select(false, false, 1100);
        timing.submit(false, 1200);
        timing.submit(true, 1300);
        assertEquals("", timing.summary());
    }
}
