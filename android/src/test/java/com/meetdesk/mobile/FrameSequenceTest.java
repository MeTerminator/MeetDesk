package com.meetdesk.mobile;

import static org.junit.Assert.assertEquals;
import static com.meetdesk.mobile.SunshineStream.VideoWatchdog.Action.FALLBACK;
import static com.meetdesk.mobile.SunshineStream.VideoWatchdog.Action.KEY_FRAME;
import static com.meetdesk.mobile.SunshineStream.VideoWatchdog.Action.WAIT;
import org.junit.Test;

public class FrameSequenceTest {
    @Test
    public void requestsFirstPictureBeforeWarmResumeExpires() {
        SunshineStream.VideoWatchdog watch = new SunshineStream.VideoWatchdog();
        assertEquals(WAIT, watch.check(0, 0));
        assertEquals(WAIT, watch.check(0, 1999));
        assertEquals(KEY_FRAME, watch.check(0, 2000));
        assertEquals(WAIT, watch.check(0, 7999));
        assertEquals(FALLBACK, watch.check(0, 8000));
    }

    @Test
    public void recoveryReadoutCountsInterruptionsOnceAndExcludesStartup() {
        SunshineStream.VideoWatchdog watch = new SunshineStream.VideoWatchdog();
        assertEquals(WAIT, watch.check(0, 0));
        assertEquals(KEY_FRAME, watch.check(0, 2000));
        assertEquals("", watch.summary(1));
        assertEquals(WAIT, watch.check(1, 3000));
        assertEquals("", watch.summary(1));
        assertEquals(KEY_FRAME, watch.check(1, 5000));
        assertEquals("画面中断 · 已请求关键帧", watch.summary(1));
        assertEquals(KEY_FRAME, watch.check(1, 9000));
        assertEquals("画面中断 · 已再次请求关键帧", watch.summary(1));
        assertEquals("画面已恢复 · 本次串流共恢复 1 次", watch.summary(2));
        assertEquals(WAIT, watch.check(3, 10000));
        assertEquals("画面已恢复 · 本次串流共恢复 1 次", watch.summary(3));
        assertEquals(KEY_FRAME, watch.check(3, 12000));
        assertEquals("画面已恢复 · 本次串流共恢复 2 次", watch.summary(4));
    }

    @Test
    public void newDecoderOutputClearsThePreviousRecoveryDeadline() {
        SunshineStream.VideoWatchdog watch = new SunshineStream.VideoWatchdog();
        assertEquals(WAIT, watch.check(0, 10));
        assertEquals(KEY_FRAME, watch.check(0, 2010));
        assertEquals(WAIT, watch.check(2, 8010));
        assertEquals(WAIT, watch.check(2, 10009));
        assertEquals(KEY_FRAME, watch.check(2, 10010));
        assertEquals(WAIT, watch.check(2, 14009));
        assertEquals(KEY_FRAME, watch.check(2, 14010));
        assertEquals(WAIT, watch.check(3, 20010));
        assertEquals(KEY_FRAME, watch.check(3, 22010));
        assertEquals(KEY_FRAME, watch.check(3, 26010));
        assertEquals(WAIT, watch.check(3, 32009));
        assertEquals(FALLBACK, watch.check(3, 32010));
    }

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
