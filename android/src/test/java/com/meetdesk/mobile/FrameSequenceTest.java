package com.meetdesk.mobile;

import static org.junit.Assert.assertEquals;
import org.junit.Test;

public class FrameSequenceTest {
    @Test
    public void ignoresInitialOffsetDuplicatesAndLateFramesAcrossWrap() {
        SunshineStream.FrameSequence sequence = new SunshineStream.FrameSequence();
        for (int number : new int[]{-4, -3, 0, -1, 0, 1}) sequence.record(number, 0, -1);
        assertEquals("本次串流 · 收到 4 帧 · 解码前帧号缺口 2 帧\n最近 4 帧均值 · 主机处理 暂无数据 · 手机组帧 暂无数据", sequence.summary());
    }

    @Test
    public void averagesOnlyAvailableSamplesInLatestSixtyDistinctFrames() {
        SunshineStream.FrameSequence sequence = new SunshineStream.FrameSequence();
        sequence.record(1, 900, 90000);
        for (int i = 2; i <= 59; i++) sequence.record(i, 0, -1);
        sequence.record(60, 12, 0);
        sequence.record(60, 900, 90000);
        sequence.record(61, 24, 3000);
        assertEquals("本次串流 · 收到 61 帧 · 解码前帧号缺口 0 帧\n最近 60 帧均值 · 主机处理 1.8 ms · 手机组帧 1.5 ms",
                sequence.summary());
    }
}
