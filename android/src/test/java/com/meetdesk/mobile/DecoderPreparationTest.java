package com.meetdesk.mobile;

import static org.junit.Assert.*;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import org.junit.Test;

public class DecoderPreparationTest {
    @Test public void keyframeTakesOwnershipOnlyOnce() throws Exception {
        Object codec = new Object();
        LinkedBlockingQueue<Object> released = new LinkedBlockingQueue<>();
        CompletableFuture<Object> allocation = CompletableFuture.completedFuture(codec);
        DecoderPreparation<Object> prepared =
                new DecoderPreparation<>("video/hevc", allocation, released::add);
        assertSame(codec, prepared.take("video/hevc"));
        assertNull(prepared.take("video/hevc"));
        prepared.close();
        assertNull(released.poll(100, TimeUnit.MILLISECONDS));
    }

    @Test public void cancellationOrMismatchReleasesEvenALateAllocation() throws Exception {
        for (boolean mismatch : new boolean[]{true, false}) {
            CompletableFuture<Object> allocation = new CompletableFuture<>();
            LinkedBlockingQueue<Object> released = new LinkedBlockingQueue<>();
            DecoderPreparation<Object> prepared =
                    new DecoderPreparation<>("video/hevc", allocation, released::add);
            if (mismatch) assertNull(prepared.take("video/avc"));
            else prepared.close();
            assertNull(prepared.take("video/hevc"));
            prepared.close();
            assertFalse(allocation.isCancelled());
            Object codec = new Object();
            assertTrue(allocation.complete(codec));
            assertSame(codec, released.poll(2, TimeUnit.SECONDS));
            assertNull(released.poll(100, TimeUnit.MILLISECONDS));
        }
    }

    @Test public void unavailableCodecLeavesNormalAllocationToTheDecoder() throws Exception {
        LinkedBlockingQueue<Object> released = new LinkedBlockingQueue<>();
        DecoderPreparation<Object> prepared = new DecoderPreparation<>("video/avc",
                CompletableFuture.completedFuture(null), released::add);
        assertNull(prepared.take("video/avc"));
        prepared.close();
        assertNull(released.poll(100, TimeUnit.MILLISECONDS));
    }
}
