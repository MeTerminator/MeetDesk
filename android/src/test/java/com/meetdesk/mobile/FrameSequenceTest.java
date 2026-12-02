package com.meetdesk.mobile;

import static org.junit.Assert.assertEquals;
import org.junit.Test;

public class FrameSequenceTest {
    @Test
    public void ignoresInitialOffsetDuplicatesAndLateFramesAcrossWrap() {
        SunshineStream.FrameSequence sequence = new SunshineStream.FrameSequence();
        for (int number : new int[]{-4, -3, 0, -1, 0, 1}) sequence.record(number);
        assertEquals("本次串流 · 收到 4 帧 · 解码前帧号缺口 2 帧", sequence.summary());
    }
}
