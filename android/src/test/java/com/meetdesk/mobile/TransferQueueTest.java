package com.meetdesk.mobile;

import java.util.concurrent.CountDownLatch;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;
import org.junit.Test;

import static org.junit.Assert.*;

public class TransferQueueTest {
    @Test public void cancelOnlyAnnouncedRequestsOnce() throws Exception {
        for (boolean upload : new boolean[] {false, true}) {
            FilesTool.Transfer transfer = new FilesTool.Transfer(1, "file", upload);
            assertFalse(transfer.beginRequest(() -> false));
            assertFalse(transfer.takeCancellation());
            assertTrue(transfer.beginRequest(() -> true));
            assertFalse(transfer.beginRequest(() -> true));
            transfer.stopped = true;
            assertTrue(transfer.takeCancellation());
            assertFalse(transfer.takeCancellation());
            assertFalse(transfer.beginRequest(() -> true));
        }
    }

    @Test public void pausedStagingWaitsForResumeOrCancel() throws Exception {
        for (boolean cancel : new boolean[] {true, false}) {
            FilesTool.Transfer transfer = new FilesTool.Transfer(2, "upload", true);
            transfer.setUploadPaused(true);
            CountDownLatch waiting = new CountDownLatch(1);
            FutureTask<Boolean> worker = new FutureTask<>(() -> transfer.beginRequest(() -> {
                waiting.countDown();
                return true;
            }));
            new Thread(worker).start();
            try {
                assertTrue(waiting.await(2, TimeUnit.SECONDS));
                synchronized (transfer) {
                    assertFalse(worker.isDone());
                    transfer.stopped = cancel;
                    transfer.setUploadPaused(false);
                }
                assertEquals(!cancel, worker.get(2, TimeUnit.SECONDS));
                assertEquals(!cancel, transfer.takeCancellation());
            } finally {
                worker.cancel(true);
            }
        }
    }
}
