package com.meetdesk.mobile;

import static org.junit.Assert.*;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.Test;

public class DecoderInputTest {
    private final Object session = new Object();
    private boolean current = true, switching;

    @Test public void retriesUntilBufferIsReady() throws Exception {
        AtomicInteger attempts = new AtomicInteger();
        synchronized (session) {
            assertEquals(0, DecoderInput.await(session, () -> current, () -> {
                assertTrue(Thread.holdsLock(session));
                return attempts.incrementAndGet() < 3 ? -1 : 0;
            }, () -> false));
            assertEquals(3, attempts.get());
        }
    }

    private FutureTask<Integer> stall() throws Exception {
        CountDownLatch polling = new CountDownLatch(1);
        FutureTask<Integer> result = new FutureTask<>(() -> {
            synchronized (session) {
                return DecoderInput.await(session, () -> current, () -> {
                    assertTrue("polled a released decoder", current);
                    polling.countDown();
                    return -1;
                }, () -> switching);
            }
        });
        new Thread(result).start();
        assertTrue(polling.await(1, TimeUnit.SECONDS));
        return result;
    }

    @Test(timeout = 1500) public void replacementCancelsWaitBeforeAnotherPoll() throws Exception {
        FutureTask<Integer> result = stall();
        synchronized (session) { current = false; }
        assertEquals(DecoderInput.CANCELLED, result.get(1, TimeUnit.SECONDS).intValue());
    }

    @Test(timeout = 1500) public void switchShortensAlreadyRunningFallbackWait() throws Exception {
        FutureTask<Integer> result = stall();
        synchronized (session) { switching = true; }
        assertEquals(DecoderInput.TIMEOUT, result.get(1, TimeUnit.SECONDS).intValue());
    }

    @Test(expected = IllegalStateException.class)
    public void outputFailurePropagates() throws Exception {
        synchronized (session) {
            DecoderInput.await(session, () -> true, () -> { throw new IllegalStateException(); }, () -> false);
        }
    }

    @Test public void stalledDecoderHasFiniteDeadlineWithoutSwitch() throws Exception {
        FutureTask<Integer> result = stall();
        Thread.sleep(100);
        assertFalse(result.isDone());
        assertEquals(DecoderInput.TIMEOUT, result.get(3, TimeUnit.SECONDS).intValue());
    }
}
