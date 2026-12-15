package com.meetdesk.mobile;

import java.io.InterruptedIOException;
import java.util.function.BooleanSupplier;
import java.util.function.IntSupplier;

final class DecoderInput {
    static final int CANCELLED = -1;
    static final int TIMEOUT = -2;

    // Caller holds the session monitor through dequeue and queue. Yield only
    // between unsuccessful polls, when we own no codec input buffer.
    static int await(Object session, BooleanSupplier current, IntSupplier poll,
            BooleanSupplier switchingFromFallback) throws InterruptedIOException {
        long start = System.nanoTime();
        while (current.getAsBoolean()) {
            int index = poll.getAsInt();
            if (index >= 0) return index;
            // The fallback reader must also process the incoming Moonlight offer.
            long budget = switchingFromFallback.getAsBoolean() ? 50_000_000L : 2_000_000_000L;
            if (System.nanoTime() - start >= budget) return TIMEOUT;
            try {
                session.wait(2);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                if (!current.getAsBoolean()) return CANCELLED;
                throw new InterruptedIOException("等待解码输入缓冲区被中断");
            }
        }
        return CANCELLED;
    }
}
