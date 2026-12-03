package com.meetdesk.mobile;

import static org.junit.Assert.assertEquals;
import org.junit.Test;

public class DecoderTimingTest {
    @Test public void pairsReorderedFramesAndConsumesEachTimestampOnce() {
        DecoderTiming timing = new DecoderTiming();
        timing.submit(1, 0);
        timing.submit(2, 1_000_000);
        timing.output(2, 4_000_000, 6_000_000);
        timing.submit(1, 5_000_000);
        timing.output(1, 10_000_000, 14_000_000);
        assertEquals("\n最近 2 帧均值 · 解码输入至输出 6.5 ms · 计划等候呈现 3.0 ms", timing.summary());
        timing.output(1, 10_000_000, 13_000_000);
        timing.output(1, 20_000_000, 25_000_000);
        assertEquals("\n最近 3 帧均值 · 解码输入至输出 6.0 ms · 计划等候呈现 3.0 ms", timing.summary());
        timing.submit(3, 30_000_000);
        timing.reset();
        timing.output(3, 35_000_000, 38_000_000);
        assertEquals("", timing.summary());
    }

    @Test public void keepsOnlyRecentInputsAndRecentMatchedOutputs() {
        DecoderTiming timing = new DecoderTiming();
        timing.submit(0, 0);
        for (int i = 1; i <= 61; i++) {
            long submitted = i * 1_000_000L;
            timing.submit(i, submitted);
            long ready = submitted + (i == 1 ? 90_000_000 : 2_000_000);
            timing.output(i, ready, ready);
        }
        timing.output(0, 100_000_000, 101_000_000);
        assertEquals("\n最近 60 帧均值 · 解码输入至输出 2.0 ms · 计划等候呈现 0.0 ms", timing.summary());
    }
}
