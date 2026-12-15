package com.meetdesk.mobile;

import static org.junit.Assert.*;
import org.junit.Test;

public class FramePacingTest {
    @Test public void firstFrameIsImmediateAndBufferReturnsGradually() {
        for (boolean control : new boolean[]{false, true}) {
            for (int fps : new int[]{5, 10, 30, 60, 90, 120, 144, 165, 240}) {
                FramePacing pacing = new FramePacing(control);
                long period = 1_000_000_000L / fps;
                long start = 90_000_000_000L;
                long previous = pacing.schedule(0, start, fps, false);
                assertEquals(start, previous);
                for (int n = 1; n <= fps; n++) {
                    long ready = start + n * period;
                    long next = pacing.schedule(n * period / 1000, ready, fps, false);
                    assertTrue(next >= ready);
                    assertTrue(next > previous);
                    assertTrue(next - previous <= period + period / 8 + 1000);
                    previous = next;
                }
                long expected = control ? 24_000_000L : 32_000_000L;
                assertEquals(expected, previous - (start + fps * period), 1000);
            }
        }
    }

    @Test public void idleInputResponseAndDecoderRestartsAreImmediate() {
        FramePacing control = new FramePacing(true);
        FramePacing viewer = new FramePacing(false);
        for (FramePacing p : new FramePacing[]{control, viewer})
            assertEquals(0, p.schedule(1000, 0, 60, true));
        assertEquals(500_000_000L, control.schedule(501000, 500_000_000L, 60, true));
        assertEquals(532_000_000L, viewer.schedule(501000, 500_000_000L, 60, true));
        assertEquals(510_000_000L, new FramePacing(false).schedule(501000, 510_000_000L, 60, true));
    }

    @Test public void highRefreshLeadCorrectionOnlyAppliesToLocalMoonlightControl() {
        for (boolean control : new boolean[]{true, false}) {
            for (boolean local : new boolean[]{true, false}) {
                FramePacing pacing = new FramePacing(control);
                long lead = 0;
                for (int n = 0; n < 180; n++) {
                    long now = n * 1_000_000_000L / 120;
                    lead = pacing.schedule(now / 1000, now, 120, local) - now;
                }
                long expected = control ? (local ? 14_583_333L : 24_000_000L) : 32_000_000L;
                assertEquals(expected, lead, 2000);
            }
        }
    }

    @Test public void directControlTrimsSteadyLeadAtCommonRefreshRates() {
        for (int fps : new int[]{30, 60, 90}) {
            FramePacing pacing = new FramePacing(true);
            long period = 1_000_000_000L / fps;
            long lead = 0;
            for (int n = 0; n < 180; n++) {
                long now = n * period;
                lead = pacing.schedule(now / 1000, now, fps, true) - now;
            }
            assertEquals(16_666_666L, lead, 2000);
        }
    }

    @Test public void shorterTransitTimeIsRecoveredWithoutABurst() {
        FramePacing pacing = new FramePacing(true);
        long period = 16_667_000L;
        long previous = 0;
        for (int i = 0; i < 60; i++) {
            long pts = i * period;
            // After a stable start, the next ten frames arrive 12 ms earlier.
            long now = pts + (i < 50 ? 12_000_000L : 0);
            long scheduled = pacing.schedule(pts / 1000, now, 60, true);
            if (i >= 50) {
                assertTrue(scheduled - previous >= period - 2_001_000L);
                assertTrue(scheduled - previous <= period + 1000L);
            }
            previous = scheduled;
        }
        assertEquals(16_666_666L, previous - 59 * period, 2000);
    }

    @Test public void lateDirectControlFrameDoesNotWaitForAnotherBuffer() {
        for (boolean control : new boolean[]{true, false}) {
            for (boolean local : new boolean[]{true, false}) {
                FramePacing pacing = new FramePacing(control);
                for (int i = 0; i < 90; i++)
                    pacing.schedule(i * 16667L, i * 16667000L, 60, local);
                long now = 90 * 16667000L + 50_000_000L;
                long late = pacing.schedule(90 * 16667L, now, 60, local);
                long expected = control ? (local ? 0 : 24_000_000L) : 32_000_000L;
                assertEquals(now + expected, late);
                long next = pacing.schedule(91 * 16667L, now + 16667000L, 60, local);
                assertTrue(next > late && next - late < 19_000_000L);
            }
        }
    }

    @Test public void discontinuitiesAndStallsNeverScheduleIntoThePast() {
        FramePacing pacing = new FramePacing(true);
        long now = 0;
        for (long pts : new long[]{0, 0, 16000, 4000, 99000, 199000, 201000, 302000, 999000}) {
            long scheduled = pacing.schedule(pts, now, 60, true);
            assertTrue(scheduled >= now && scheduled <= now + 90_000_000L);
            now += pts == 199000 ? 400_000_000L : 1_000_000L;
        }
    }
}
