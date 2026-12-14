package com.meetdesk.mobile;

import hbb.MessageOuterClass.MeetdeskStreamOffer;
import java.net.BindException;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.BooleanSupplier;
import org.junit.Test;
import static org.junit.Assert.*;

public class PausedStreamTest {
    @Test public void switchDiscardsQueuedOfferAndObsoleteProfiles() {
        DesktopSession.StreamUpdates updates = new DesktopSession.StreamUpdates();
        BooleanSupplier cancelled = updates.enqueue();
        updates.cancel();
        BooleanSupplier retry = updates.enqueue();
        assertFalse(cancelled.getAsBoolean());
        assertTrue(retry.getAsBoolean());
        assertFalse(retry.getAsBoolean());

        BooleanSupplier first = updates.enqueue();
        BooleanSupplier latest = updates.enqueue();
        assertFalse(first.getAsBoolean());
        assertTrue(latest.getAsBoolean());
        BooleanSupplier stale = updates.enqueue();
        updates.cancel();
        assertFalse(stale.getAsBoolean());
    }

    @Test public void relayCanReopenSameLoopbackPorts() throws Exception {
        AtomicInteger channels = new AtomicInteger();
        for (int port = 37700; port < 38500; port += 43) {
            try (StreamRelay first = new StreamRelay(null, 7, port, channels)) {
                // Reserve the entire set, then close each listener before reconnecting.
            } catch (BindException busy) {
                continue;
            }
            for (int attempt = 0; attempt < 3; attempt++) {
                try (StreamRelay next = new StreamRelay(null, 7, port, channels)) {
                    assertNotNull(next);
                }
            }
            return;
        }
        fail("No free loopback ports");
    }

    @Test public void reuseRequiresSameRoundDisplayAndHdrWithinOneMinute() {
        PausedStream paused = new PausedStream(
                MeetdeskStreamOffer.newBuilder().setId(7).build(), 1, true, 100);
        assertTrue(paused.matches(7, 1, true, 60099));
        assertFalse(paused.matches(7, 1, true, 60100));
        assertFalse(paused.matches(8, 1, true, 101));
        assertFalse(paused.matches(7, 0, true, 101));
        assertFalse(paused.matches(7, 1, false, 101));
    }
}
