package com.meetdesk.mobile;

import hbb.MessageOuterClass.MeetdeskStreamOffer;
import hbb.MessageOuterClass.MeetdeskStreamRequest;
import hbb.MessageOuterClass.Message;
import com.google.protobuf.ByteString;
import java.net.BindException;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.BooleanSupplier;
import org.junit.Test;
import static org.junit.Assert.*;

public class PausedStreamTest {
    @Test public void hostStartupFailureIsDistinctFromInvalidCredentials() throws Exception {
        MeetdeskStreamOffer rejected = MeetdeskStreamOffer.newBuilder().setId(17).build();
        MeetdeskStreamOffer reply = MeetdeskStreamOffer.parseFrom(rejected.toByteArray());
        assertEquals("主机未能启动 Sunshine，继续使用 RustDesk", assertThrows(java.io.IOException.class,
                () -> new SunshineStream.Handshake(reply)).getMessage());
        for (MeetdeskStreamOffer invalid : new MeetdeskStreamOffer[]{
                MeetdeskStreamOffer.getDefaultInstance(),
                reply.toBuilder().setPort(41000).build(),
                reply.toBuilder().setToken("invalid").build()}) {
            assertEquals("串流授权无效", assertThrows(java.io.IOException.class,
                    () -> new SunshineStream.Handshake(invalid)).getMessage());
        }
    }

    @Test public void streamDeadlineFiresOnceAndCancelsOnFirstFrameOrReplacement() {
        for (boolean resume : new boolean[]{true, false}) {
            AtomicInteger fired = new AtomicInteger();
            DesktopSession.StreamDeadline old =
                    new DesktopSession.StreamDeadline(resume, fired::incrementAndGet);
            old.cancel();
            old.run();
            assertEquals(0, fired.get());
            DesktopSession.StreamDeadline current =
                    new DesktopSession.StreamDeadline(resume, fired::incrementAndGet);
            assertEquals(resume, current.resume);
            assertEquals(resume ? 5000 : 18000, current.delayMillis());
            current.run();
            current.run();
            current.cancel();
            assertEquals(1, fired.get());
        }
    }

    @Test public void mobileOfferLimitsOnlyChromaAndKeepsHdrAndInputFlags() throws Exception {
        for (boolean control : new boolean[] {false, true}) {
            Message sent = DesktopSession.streamRequest(13, 2, true, control, control);
            MeetdeskStreamRequest request = Message.parseFrom(sent.toByteArray())
                    .getMisc().getMeetdeskEmbeddedRequest();
            assertEquals(13, request.getId());
            assertEquals(2, request.getDisplay());
            assertTrue(request.getH264Only444());
            assertTrue(request.getHdr());
            assertTrue(request.getBatchVideo());
            assertEquals(control, request.getGamepad());
            assertEquals(control, request.getTouchscreen());
        }
        assertFalse(MeetdeskStreamRequest.getDefaultInstance().getH264Only444());
    }

    @Test public void firstFrameReconcilesOnlyOutstandingRateOrCoverChanges() {
        assertFalse(DesktopSession.StreamUpdates.needsInitialProfile(false, 60, 8000, 60, 8000));
        assertTrue(DesktopSession.StreamUpdates.needsInitialProfile(false, 60, 8000, 60, 6000));
        assertTrue(DesktopSession.StreamUpdates.needsInitialProfile(false, 60, 8000, 90, 8000));
        assertTrue(DesktopSession.StreamUpdates.needsInitialProfile(true, 60, 8000, 60, 8000));
    }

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

    @Test public void switchKeepsOnlyLatestDesktopRatesIndependentOfSunshine() {
        DesktopSession.StreamUpdates updates = new DesktopSession.StreamUpdates();
        BooleanSupplier preset = updates.enqueueDesktopRates();
        BooleanSupplier profile = updates.enqueue();
        BooleanSupplier bitrate = updates.enqueueDesktopRates();
        assertTrue(profile.getAsBoolean());
        BooleanSupplier pending = updates.enqueue();
        updates.cancel();
        assertFalse(pending.getAsBoolean());
        assertFalse(preset.getAsBoolean());
        assertTrue(bitrate.getAsBoolean());
        assertFalse(bitrate.getAsBoolean());
    }

    @Test public void relayCanReopenSameLoopbackPorts() throws Exception {
        AtomicInteger channels = new AtomicInteger();
        for (int port = 37700; port < 38500; port += 43) {
            try (StreamRelay first = new StreamRelay(null, 7, port, channels, ignored -> {})) {
                // Reserve the entire set, then close each listener before reconnecting.
            } catch (BindException busy) {
                continue;
            }
            for (int attempt = 0; attempt < 3; attempt++) {
                try (StreamRelay next = new StreamRelay(null, 7, port, channels, ignored -> {})) {
                    assertNotNull(next);
                }
            }
            return;
        }
        fail("No free loopback ports");
    }

    private static void assertRelay(Wire peer, int kind, int id, int offset) throws Exception {
        byte[] frame = Message.parseFrom(peer.read()).getMisc().getMeetdeskMoonlightRelay().toByteArray();
        assertArrayEquals(ByteBuffer.allocate(11).putInt(7).put((byte) kind)
                .putInt(id).putShort((short) offset).array(), frame);
    }

    @Test public void warmSwitchReleasesEveryOpenHostSlot() throws Exception {
        InetAddress local = InetAddress.getByName("127.0.0.1");
        AtomicInteger channels = new AtomicInteger();
        try (ServerSocket listener = new ServerSocket(0, 1, local);
                Wire client = new Wire(new Socket(local, listener.getLocalPort()));
                Wire host = new Wire(listener.accept())) {
            host.setReadTimeout(2000);
            ConcurrentLinkedQueue<Message> resets = new ConcurrentLinkedQueue<>();
            for (int port = 38700; port < 39500; port += 43) {
                try (StreamRelay probe = new StreamRelay(client, 7, port, channels, resets::add)) {
                    // Find one complete port set before testing repeated reuse.
                } catch (BindException busy) {
                    continue;
                }
                // A single host offer accepts up to 16 concurrent TCP channels.
                for (int id = 1; id <= 20; id++) {
                    int offset = id % 2 == 0 ? 21 : -5;
                    try (StreamRelay relay = new StreamRelay(client, 7, port, channels, resets::add);
                            Socket socket = new Socket(local, port + offset)) {
                        assertRelay(host, 0, id, offset);
                        if (id % 3 == 0) {
                            socket.shutdownOutput();
                            assertRelay(host, 2, id, 0);
                        }
                        relay.close();
                        relay.close();
                        assertEquals(1, resets.size());
                        client.send(resets.remove());
                        assertRelay(host, 3, id, 0);
                    }
                }
                // A host RESET already released the slot and must not be echoed.
                try (StreamRelay relay = new StreamRelay(client, 7, port, channels, resets::add);
                        Socket first = new Socket(local, port - 5)) {
                    assertRelay(host, 0, 21, -5);
                    try (Socket second = new Socket(local, port + 21)) {
                        assertRelay(host, 0, 22, 21);
                        relay.receive(ByteString.copyFrom(ByteBuffer.allocate(11)
                                .putInt(7).put((byte) 3).putInt(21).putShort((short) 0).array()));
                        assertTrue(resets.isEmpty());
                        relay.close();
                        assertEquals(1, resets.size());
                        client.send(resets.remove());
                        assertRelay(host, 3, 22, 0);
                    }
                }
                return;
            }
            fail("No free loopback ports");
        }
    }

    private static MeetdeskStreamOffer offer() throws Exception {
        // Use a public certificate from the JDK as a stand-in for the offer pin.
        javax.net.ssl.TrustManagerFactory trust = javax.net.ssl.TrustManagerFactory.getInstance(
                javax.net.ssl.TrustManagerFactory.getDefaultAlgorithm());
        trust.init((java.security.KeyStore) null);
        javax.net.ssl.X509TrustManager manager = (javax.net.ssl.X509TrustManager) trust.getTrustManagers()[0];
        String der = java.util.Base64.getEncoder().encodeToString(manager.getAcceptedIssuers()[0].getEncoded());
        return MeetdeskStreamOffer.newBuilder().setId(7).setToken("ab".repeat(32))
                .setCertificate("-----BEGIN CERTIFICATE-----\n" + der + "\n-----END CERTIFICATE-----\n").build();
    }

    @Test public void reuseRequiresSameRoundDisplayAndHdrWithinOneMinute() throws Exception {
        MeetdeskStreamOffer offer = offer();
        SunshineStream.Handshake pinned = new SunshineStream.Handshake(offer);
        PausedStream paused = new PausedStream(pinned, 1, true, 100);
        assertFalse(paused.expired(60099));
        assertTrue(paused.expired(60100));
        assertSame(pinned, paused.resume(7, 1, true, 60099));
        assertSame(offer, pinned.offer);
        assertNull(paused.resume(7, 1, true, 60100));
        assertNull(paused.resume(7, 1, true, 99));
        assertNull(paused.resume(8, 1, true, 101));
        assertNull(paused.resume(7, 0, true, 101));
        assertNull(paused.resume(7, 1, false, 101));
    }

    @Test public void newOfferAlwaysValidatesCredentialsEvenWithSameRound() throws Exception {
        MeetdeskStreamOffer offer = offer();
        SunshineStream.Handshake first = new SunshineStream.Handshake(offer);
        assertNotSame(first, new SunshineStream.Handshake(offer));
        assertThrows(java.io.IOException.class,
                () -> new SunshineStream.Handshake(offer.toBuilder().setToken("invalid").build()));
        assertThrows(java.security.cert.CertificateException.class,
                () -> new SunshineStream.Handshake(offer.toBuilder().setCertificate("invalid").build()));
    }
}
