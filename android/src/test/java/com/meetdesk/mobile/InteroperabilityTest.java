package com.meetdesk.mobile;

import static org.junit.Assert.*;

import com.google.protobuf.ByteString;
import com.iwebpp.crypto.TweetNaclFast;

import hbb.MessageOuterClass.*;

import org.junit.Test;

import java.io.IOException;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.concurrent.*;

public class InteroperabilityTest {
    @Test public void desktopPowerRequiresKnownComputerAndCurrentCapability() {
        PeerInfo.Builder peer = PeerInfo.newBuilder();
        assertFalse(DesktopSession.supportsDesktopPower(peer.build(), false));
        peer.setPlatform("Windows");
        assertTrue(DesktopSession.supportsDesktopPower(peer.build(), false));
        assertFalse(DesktopSession.supportsDesktopPower(peer.build(), true));
        peer.setMeetdeskShutdownSupported(true);
        assertTrue(DesktopSession.supportsDesktopPower(peer.build(), true));
        peer.setPlatform("android");
        assertFalse(DesktopSession.supportsDesktopPower(peer.build(), false));
        assertFalse(DesktopSession.supportsDesktopPower(peer.build(), true));
        assertFalse(DesktopSession.isInputRelease(DesktopSession.powerRequest(false)));
        assertFalse(DesktopSession.isInputRelease(DesktopSession.powerRequest(true)));
    }

    @Test public void startupPulseUsesOnlyFreshSuccessAndDoesNotSuppressLeaseRenewals() throws Exception {
        Account.SessionPulse pulse = new Account.SessionPulse();
        int[] requests = {0};
        Account.SessionPulse.Request send = () -> requests[0]++;
        pulse.send(false, () -> 0, send);
        pulse.send(true, () -> 3999, send);
        assertEquals(1, requests[0]);
        pulse.send(true, () -> 4000, send);
        pulse.send(false, () -> 5000, send);
        assertEquals(3, requests[0]);
        try {
            pulse.send(false, () -> 6000, () -> { throw new IOException("offline"); });
            fail("Failed pulse must reach the caller");
        } catch (IOException expected) {}
        pulse.send(true, () -> 7000, send);
        assertEquals(4, requests[0]);
        new Account.SessionPulse().send(true, () -> 7001, send);
        assertEquals(5, requests[0]);
    }

    @Test
    public void destinationNamesFollowTheRemotePlatform() {
        for (String name : new String[]{"aux", "Con.txt", "NUL.tar.gz", "com¹.pdf", "LpT3", "NUL .txt",
                "report?", "report:stream", "file.", "name ", "x\ty"}) {
            assertNotNull(name, FilesTool.destinationNameError(name, true));
            assertNull(name, FilesTool.destinationNameError(name, false));
        }
        for (String name : new String[]{".settings", "Résumé 2.txt", "console", "COM10.log", "report.v2"})
            assertNull(name, FilesTool.destinationNameError(name, true));
        assertNotNull(FilesTool.destinationNameError("../file", false));
    }

    @Test
    public void relayPayloadKeepsItsBoundsAndContentsAcrossWireReads() throws Exception {
        try (ServerSocket server = new ServerSocket(0, 1, InetAddress.getLoopbackAddress());
                Wire sender = new Wire(new Socket(server.getInetAddress(), server.getLocalPort()));
                Wire receiver = new Wire(server.accept())) {
            byte[] first = new byte[8192];
            new java.util.Random(47).nextBytes(first);
            sender.send(Message.newBuilder().setMisc(Misc.newBuilder()
                    .setMeetdeskMoonlightRelay(ByteString.copyFrom(first))).build());
            sender.send(Message.newBuilder().setMisc(Misc.newBuilder()
                    .setMeetdeskMoonlightRelay(ByteString.copyFromUtf8("next"))).build());
            ByteString retained = receiver.readMessage().getMisc().getMeetdeskMoonlightRelay();
            assertEquals("next", receiver.readMessage().getMisc().getMeetdeskMoonlightRelay().toStringUtf8());
            assertEquals(java.nio.ByteBuffer.wrap(first), retained.asReadOnlyByteBuffer());
        }
    }

    @Test
    public void legacyDeviceShortcutsIgnoreRemovedToolsAndKeepTheirOrder() {
        java.util.List<DeviceTools.Tool> tools = DeviceTools.readOrder("TUNNEL,VIEW,FILES,WAKE,TERMINAL");
        assertEquals(java.util.Arrays.asList(DeviceTools.Tool.TUNNEL, DeviceTools.Tool.VIEW, DeviceTools.Tool.FILES,
                DeviceTools.Tool.TERMINAL, DeviceTools.Tool.RESTART, DeviceTools.Tool.SHUTDOWN), tools);
        assertTrue(DesktopSession.powerRequest(false).getMisc().getRestartRemoteDevice());
        assertTrue(DesktopSession.powerRequest(true).getMisc().getMeetdeskShutdown());
    }

    @Test
    public void unlockRequiresAHostWithGuardedLogin() {
        PeerInfo.Builder host = PeerInfo.newBuilder().setPlatform("Windows");
        assertFalse(DesktopSession.guardedLogin(host.setVersion("1.5.0").build()));
        assertFalse(DesktopSession.guardedLogin(host.setVersion("unknown").build()));
        assertTrue(DesktopSession.guardedLogin(host.setVersion("1.5.1").build()));
        assertTrue(DesktopSession.guardedLogin(host.setVersion("1.10.0").build()));
        assertTrue(DesktopSession.guardedLogin(host.setPlatform("Mac OS").build()));
        assertTrue(DesktopSession.guardedLogin(host.setPlatform("macOS").build()));
        assertFalse(DesktopSession.guardedLogin(host.setPlatform("Linux").build()));
        assertFalse(DesktopSession.guardedLogin(host.setPlatform("Android").build()));
    }

    @Test
    public void websocketDeliversFinalFramesBeforeReportingClose() throws Exception {
        WsFrames frames = new WsFrames(java.net.URI.create("ws://localhost"), 100);
        assertThrows(java.net.SocketTimeoutException.class, () -> frames.receive(1));
        for (int i = 0; i < 12; i++)
            frames.onMessage(java.nio.ByteBuffer.wrap(new byte[] {(byte) i}));
        frames.onClose(1000, "", true);
        frames.onError(new IOException("late callback"));
        for (int i = 0; i < 12; i++) assertArrayEquals(new byte[] {(byte) i}, frames.receive(1));
        assertThrows(java.io.EOFException.class, () -> frames.receive(1));
        assertThrows(java.io.EOFException.class, () -> frames.receive(1));
    }

    @Test
    public void videoSampleDistinguishesIdleFromSmallPayloads() {
        assertEquals("0 kbps", DesktopSession.sampledVideoBitrate(0, 2000));
        assertEquals("<1 kbps", DesktopSession.sampledVideoBitrate(1, 2000));
        assertEquals("1 kbps", DesktopSession.sampledVideoBitrate(250, 2000));
        assertEquals("42 kbps", DesktopSession.sampledVideoBitrate(15750, 3000));
        assertEquals("1.0 Mbps", DesktopSession.sampledVideoBitrate(250000, 2000));
        assertEquals("35.5 Mbps", DesktopSession.sampledVideoBitrate(8875000, 2000));
    }

    @Test
    public void customMegabitsPreserveKilobitPrecisionAndBounds() {
        assertEquals(500, DesktopSession.parseCustomMbps(".5"));
        assertEquals(501, DesktopSession.parseCustomMbps("0,501"));
        assertEquals(150001, DesktopSession.parseCustomMbps("150.001"));
        assertEquals(500000, DesktopSession.parseCustomMbps("500"));
        for (String invalid : new String[]{"", ".", "0", "-1", "0.499", "500.001", "1e2", "0.5001"})
            assertEquals(-1, DesktopSession.parseCustomMbps(invalid));
    }

    @Test
    public void automaticLanBitrateScalesWithStreamSizeAndEffectiveFps() {
        DesktopSession.VideoProfile high = DesktopSession.VideoProfile.HIGH;
        DesktopSession.VideoProfile weak = DesktopSession.VideoProfile.LOW_BANDWIDTH;
        DesktopSession.VideoProfile text = DesktopSession.VideoProfile.LOW_BANDWIDTH_TEXT;
        assertEquals(500, text.defaultKbps(2560, 1440, 10, true));
        assertEquals(1920, text.longEdge);
        assertEquals(10, text.framesPerSecond(PeerInfo.getDefaultInstance(), 0));
        assertEquals(500, DesktopSession.VideoProfile.VERY_LOW_BANDWIDTH.defaultKbps(2560, 1440, 15, false));
        assertEquals(1000, weak.defaultKbps(2560, 1440, 20, true));
        assertEquals(1000, weak.defaultKbps(2560, 1440, 20, false));
        assertEquals(35000, high.defaultKbps(2560, 1440, 60, true));
        assertEquals(49000, high.defaultKbps(2560, 1440, 120, true));
        assertEquals(150000, high.defaultKbps(7680, 4320, 240, true));
        assertEquals(14000, high.defaultKbps(2560, 1440, 120, false));
        assertEquals(14000, high.defaultKbps(0, 0, 60, true));
    }

    @Test
    public void targetFpsFollowsOnlyTheSelectedDisplay() {
        PeerInfo host = PeerInfo.newBuilder()
                .addDisplays(DisplayInfo.newBuilder().setMeetdeskRefreshRate(165))
                .addDisplays(DisplayInfo.newBuilder().setMeetdeskRefreshRate(90))
                .addDisplays(DisplayInfo.newBuilder().setMeetdeskRefreshRate(360))
                .addDisplays(DisplayInfo.getDefaultInstance()).build();
        DesktopSession.VideoProfile follow = DesktopSession.VideoProfile.FOLLOW_DISPLAY;
        assertEquals(165, follow.framesPerSecond(host, 0));
        assertEquals(90, follow.framesPerSecond(host, 1));
        assertEquals(240, follow.framesPerSecond(host, 2));
        assertEquals(60, follow.framesPerSecond(host, 3));
        assertEquals(60, follow.framesPerSecond(host, 4));
        PeerInfo capped = host.toBuilder().setDisplays(0, host.getDisplays(0).toBuilder()
                .setMeetdeskPhysicalFpsLimit(120)).build();
        assertEquals(120, follow.framesPerSecond(capped, 0));
        assertEquals(120, DesktopSession.VideoProfile.FPS240.framesPerSecond(capped, 0));
        assertEquals(180, DesktopSession.VideoProfile.FPS180.framesPerSecond(host, 1));
    }

    @Test
    public void refreshOnlyUpdatesDoNotRestartTheStream() {
        DisplayInfo screen = DisplayInfo.newBuilder().setName("primary").setWidth(1920)
                .setHeight(1080).setMeetdeskRefreshRate(60).build();
        PeerInfo login = PeerInfo.newBuilder().addDisplays(screen).build();
        DisplayInfo fast = screen.toBuilder().setMeetdeskRefreshRate(120).build();
        PeerInfo updated = login.toBuilder().setDisplays(0, fast).build();
        DesktopSession.VideoProfile follow = DesktopSession.VideoProfile.FOLLOW_DISPLAY;
        assertEquals(DesktopSession.DisplayChange.RATE, DesktopSession.displayChange(login, 0,
                1920, 1080, fast, follow.framesPerSecond(login, 0), follow.framesPerSecond(updated, 0)));
        assertEquals(DesktopSession.DisplayChange.NONE, DesktopSession.displayChange(login, 0,
                1920, 1080, fast, 60, 60));
        assertEquals(DesktopSession.DisplayChange.REPLACE, DesktopSession.displayChange(login, 0,
                1920, 1080, fast.toBuilder().setName("secondary").build(), 60, 120));
    }

    @Test
    public void repeatedTopologyAfterSwitchKeepsNegotiation() {
        DisplayInfo screen = DisplayInfo.newBuilder().setWidth(1920).setHeight(1080).build();
        PeerInfo login = PeerInfo.newBuilder().addDisplays(screen).build();
        DisplayInfo resized = screen.toBuilder().setName("primary").setWidth(1280).setHeight(720).build();
        assertEquals(DesktopSession.DisplayChange.RESIZE, DesktopSession.displayChange(login, 0,
                1920, 1080, resized, 60, 120));
        assertEquals(DesktopSession.DisplayChange.NONE, DesktopSession.displayChange(login, 0,
                1280, 720, resized, 60, 60));
    }

    @Test
    public void displayTopologyReplacesOnlyTheScreens() {
        DisplayInfo primary = DisplayInfo.newBuilder().setName("primary").setWidth(2560).build();
        DisplayInfo secondary = DisplayInfo.newBuilder().setName("external").setX(2560).build();
        PeerInfo login = PeerInfo.newBuilder().setPlatform("Windows").setMeetdeskEmbeddedStream(true)
                .setMeetdeskLiveDisplay(true).setMeetdeskStartMenuSupported(true)
                .setPlatformAdditions("{\"meetdesk_privacy_curtain\":true}").addDisplays(primary).build();
        PeerInfo topology = PeerInfo.newBuilder().addDisplays(secondary).addDisplays(primary).build();
        PeerInfo updated = DesktopSession.withDisplayList(login, topology);
        assertEquals(topology.getDisplaysList(), updated.getDisplaysList());
        assertEquals(login.toBuilder().clearDisplays().build(), updated.toBuilder().clearDisplays().build());
        assertEquals(login.toBuilder().clearDisplays().build(),
                DesktopSession.withDisplayList(updated, PeerInfo.getDefaultInstance()));
    }

    @Test
    public void lanSelectionRecognizesLocalPrefixes() throws Exception {
        byte[] phone = InetAddress.getByName("192.0.2.164").getAddress();
        byte[] host = InetAddress.getByName("192.0.2.117").getAddress();
        assertTrue(DesktopSession.sameSubnet(host, phone, 24));
        assertFalse(DesktopSession.sameSubnet(host, phone, 25));
        assertFalse(DesktopSession.sameSubnet(InetAddress.getByName("169.254.4.92").getAddress(), phone, 24));
        assertFalse(DesktopSession.sameSubnet(host, phone, 0));
        assertFalse(DesktopSession.sameSubnet(new byte[16], phone, 24));
    }

    @Test
    public void acceptsExplorerCopyAsPathWithoutChangingLiteralUnixPaths() {
        assertEquals("C:\\Program Files", FilesTool.enteredDirectory("  \"C:\\Program Files\"  ", "\\"));
        assertEquals("\\\\server\\share", FilesTool.enteredDirectory("\"\\\\server\\share\"", "\\"));
        assertEquals("folder ", FilesTool.enteredDirectory("folder ", "\\"));
        assertEquals("\"folder\"", FilesTool.enteredDirectory("\"folder\"", "/"));
    }

    @Test
    public void parentDirectoryNavigatesDriveListAndFilesystemRoots() {
        assertEquals("/", FilesTool.parentDirectory("D:\\", "\\"));
        assertEquals("/", FilesTool.parentDirectory("/", "\\"));
        assertEquals("D:\\", FilesTool.parentDirectory("D:\\folder\\", "\\"));
        assertEquals("D:\\folder", FilesTool.parentDirectory("D:/folder/docs", "\\"));
        assertEquals("/", FilesTool.parentDirectory("\\\\server\\share", "\\"));
        assertEquals("\\\\server\\share", FilesTool.parentDirectory("\\\\server\\share\\dir", "\\"));
        assertEquals("/", FilesTool.parentDirectory("/", "/"));
        assertEquals("/home", FilesTool.parentDirectory("/home/user/", "/"));
    }

    @Test
    public void receivedSecretBoxAuthenticatesBeforeReturningPlaintext() {
        byte[] key = new byte[32];
        byte[] nonce = new byte[24];
        java.util.Random random = new java.util.Random(101);
        random.nextBytes(key);
        random.nextBytes(nonce);
        TweetNaclFast.SecretBox sender = new TweetNaclFast.SecretBox(key);
        WireSecretBox receiver = new WireSecretBox(key);
        for (int size : new int[]{0, 1, 16, 1392, 11000, 70000}) {
            byte[] plain = new byte[size];
            random.nextBytes(plain);
            random.nextBytes(nonce);
            byte[] sealed = sender.box(plain, 0, size, nonce);
            assertArrayEquals(plain, receiver.open(sealed, sealed.length, nonce));
            byte[] larger = java.util.Arrays.copyOf(sealed, sealed.length + 100);
            larger[sealed.length] = 42;
            assertArrayEquals(plain, receiver.open(larger, sealed.length, nonce));
            assertNull(receiver.open(larger, sealed.length - 1, nonce));
            nonce[0] ^= 1;
            assertNull(receiver.open(sealed, sealed.length, nonce));
            nonce[0] ^= 1;
            sealed[0] ^= 1;
            assertNull(receiver.open(sealed, sealed.length, nonce));
            if (size > 0) {
                sealed[0] ^= 1;
                sealed[sealed.length - 1] ^= 1;
                assertNull(receiver.open(sealed, sealed.length, nonce));
            }
        }
        assertNull(receiver.open(new byte[15], 15, nonce));
    }

    @Test public void lanScopeMatchesMobileDirectPolicy() throws Exception {
        assertTrue(DesktopSession.localAddress(InetAddress.getByName("192.168.1.2"), false));
        assertTrue(DesktopSession.localAddress(InetAddress.getByName("fd42::2"), false));
        assertFalse(DesktopSession.localAddress(InetAddress.getByName("127.0.0.1"), true));
        assertFalse(DesktopSession.localAddress(InetAddress.getByName("192.0.2.1"), true));
        assertFalse(DesktopSession.localAddress(InetAddress.getByName("2001:db8::1"), false));
        assertTrue(DesktopSession.localAddress(InetAddress.getByName("2001:db8::1"), true));
    }

    @Test public void lanDialSkipsSilentAndWrongPeers() throws Exception {
        TweetNaclFast.Signature.KeyPair signing = TweetNaclFast.Signature.keyPair();
        try (ServerSocket listener = new ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"));
                LanDial dial = new LanDial(3, null)) {
            String endpoint = "127.0.0.1:" + listener.getLocalPort();
            FutureTask<Void> host = new FutureTask<>(() -> {
                try (Socket silent = listener.accept(); Wire wrong = new Wire(listener.accept())) {
                    silent.setSoTimeout(3000);
                    try {
                        wrong.acceptHandshake("wrong", signing);
                        fail("Unexpected client handshake with wrong host");
                    } catch (IOException expected) { }
                    try (Wire valid = new Wire(listener.accept())) {
                        valid.acceptHandshake("peer", signing);
                        assertEquals(-1, silent.getInputStream().read());
                        valid.send(valid.readMessage());
                    }
                }
                return null;
            });
            new Thread(host).start();
            long start = System.nanoTime();
            try (Wire client = dial.connect(java.util.Collections.nCopies(3, endpoint),
                    "peer", signing.getPublicKey())) {
                long elapsed = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - start);
                System.out.println("LAN fallback after silent and wrong peers " + elapsed + " ms");
                assertNotNull(client);
                assertTrue(elapsed < 3000);
                Message ping = Message.newBuilder().setMisc(Misc.newBuilder().setRefreshVideo(true)).build();
                client.send(ping);
                assertEquals(ping, client.readMessage());
                host.get(4, TimeUnit.SECONDS);
            }
        }
    }

    @Test public void silentLanCandidatesShareOneDeadlineBeforeRelay() throws Exception {
        try (ServerSocket listener = new ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"));
                LanDial dial = new LanDial(4, null)) {
            String endpoint = "127.0.0.1:" + listener.getLocalPort();
            listener.setSoTimeout(3000);
            long start = System.nanoTime();
            assertNull(dial.connect(java.util.Collections.nCopies(4, endpoint), "peer", new byte[32]));
            long elapsed = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - start);
            System.out.println("Silent LAN fallback " + elapsed + " ms");
            assertTrue(elapsed >= 4900 && elapsed < 7000);
            for (int i = 0; i < 4; ++i) {
                try (Socket peer = listener.accept()) {
                    peer.setSoTimeout(2000);
                    assertEquals(-1, peer.getInputStream().read());
                }
            }
        }
    }

    @Test public void cancelledDialReleasesSilentSocket() throws Exception {
        try (ServerSocket listener = new ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"));
                LanDial dial = new LanDial(1, null)) {
            listener.setSoTimeout(3000);
            FutureTask<Wire> pending = new FutureTask<>(() -> dial.connect(
                    java.util.Collections.singletonList("127.0.0.1:" + listener.getLocalPort()), "peer", new byte[32]));
            new Thread(pending).start();
            try (Socket silent = listener.accept()) {
                dial.close();
                assertNull(pending.get(2, TimeUnit.SECONDS));
                silent.setSoTimeout(2000);
                assertEquals(-1, silent.getInputStream().read());
            }
        }
    }

    @Test
    public void encryptedFramesRoundTrip() throws Exception {
        TweetNaclFast.Signature.KeyPair signing = TweetNaclFast.Signature.keyPair();
        try (ServerSocket listener = new ServerSocket(0, 1, InetAddress.getLoopbackAddress());
                Wire client =
                        new Wire(new Socket(listener.getInetAddress(), listener.getLocalPort()));
                Wire server = new Wire(listener.accept())) {
            int[] sizes = {11000, 70000, 1392, 11000};
            FutureTask<Void> host =
                    new FutureTask<>(
                            () -> {
                                server.acceptHandshake("peer", signing);
                                for (int ignored : sizes) server.send(server.readMessage());
                                return null;
                            });
            new Thread(host).start();
            client.handshake("peer", signing.getPublicKey());
            ByteString first = null;
            for (int i = 0; i < sizes.length; i++) {
                byte[] content = new byte[sizes[i]];
                java.util.Arrays.fill(content, (byte) (i + 1));
                Message packet = Message.newBuilder().setAudioFrame(AudioFrame.newBuilder()
                        .setData(ByteString.copyFrom(content))).build();
                client.send(packet);
                Message received = client.readMessage();
                assertEquals(packet, received);
                if (i == 0) first = received.getAudioFrame().getData();
            }
            assertEquals(1, first.byteAt(first.size() - 1));
            host.get(5, TimeUnit.SECONDS);
        }
    }

    @Test
    public void shareRejectsPathsOutsideRoot() throws Exception {
        Path parent = Files.createTempDirectory("meetdesk-test");
        Path root = Files.createDirectory(parent.resolve("shared"));
        try (ServerSocket listener = new ServerSocket(0, 1, InetAddress.getLoopbackAddress());
                Wire client =
                        new Wire(new Socket(listener.getInetAddress(), listener.getLocalPort()));
                Wire server = new Wire(listener.accept());
                HostedFiles host = new HostedFiles(root.toFile(), server)) {
            FileAction create =
                    FileAction.newBuilder()
                            .setCreate(FileDirCreate.newBuilder().setId(42).setPath("../outside"))
                            .build();
            host.handle(Message.newBuilder().setFileAction(create).build());
            FileResponse reply = Message.parseFrom(client.read()).getFileResponse();
            assertTrue(reply.hasError());
            assertEquals(42, reply.getError().getId());
            assertFalse(Files.exists(parent.resolve("outside")));
        } finally {
            Files.delete(root);
            Files.delete(parent);
        }
    }

    @Test
    public void receiveFileWithoutDigestCommitsOnlyCompleteNewFile() throws Exception {
        Path shared = Files.createTempDirectory("meetdesk-transfer");
        Path destination = shared.resolve("received.txt");
        ByteString data = ByteString.copyFromUtf8("MeetDesk");
        int id = 7;
        try (ServerSocket listener = new ServerSocket(0, 1, InetAddress.getLoopbackAddress());
                Wire client =
                        new Wire(new Socket(listener.getInetAddress(), listener.getLocalPort()));
                Wire server = new Wire(listener.accept());
                HostedFiles host = new HostedFiles(shared.toFile(), server)) {
            Message receive =
                    Message.newBuilder()
                            .setFileAction(
                                    FileAction.newBuilder()
                                            .setReceive(
                                                    FileTransferReceiveRequest.newBuilder()
                                                            .setId(id)
                                                            .setPath("/received.txt")
                                                            .addFiles(
                                                                    FileEntry.newBuilder()
                                                                            .setEntryType(
                                                                                    FileType.File)
                                                                            .setSize(data.size()))))
                            .build();
            FileTransferBlock.Builder block = FileTransferBlock.newBuilder().setId(id);
            Message payload =
                    Message.newBuilder()
                            .setFileResponse(
                                    FileResponse.newBuilder().setBlock(block.setData(data)))
                            .build();
            host.handle(receive);
            host.handle(payload);
            assertFalse(Files.exists(destination));
            host.handle(
                    Message.newBuilder()
                            .setFileResponse(FileResponse.newBuilder().setBlock(block.clearData()))
                            .build());
            assertArrayEquals(data.toByteArray(), Files.readAllBytes(destination));
            host.handle(
                    Message.newBuilder()
                            .setFileResponse(
                                    FileResponse.newBuilder()
                                            .setDone(
                                                    FileTransferDone.newBuilder()
                                                            .setId(id)
                                                            .setFileNum(1)))
                            .build());
            assertTrue(Message.parseFrom(client.read()).getFileResponse().hasDone());
            host.handle(receive);
            host.handle(payload);
            assertTrue(Message.parseFrom(client.read()).getFileResponse().hasError());
            assertArrayEquals(data.toByteArray(), Files.readAllBytes(destination));
        } finally {
            Files.deleteIfExists(destination);
            Files.delete(shared);
        }
    }

    @Test
    public void mappingReturnsCreditInBatchesAndDrainsBeforeEof() throws Exception {
        InetAddress loopback = InetAddress.getByName("127.0.0.1");
        try (ServerSocket link = new ServerSocket(0, 1, loopback);
                Wire client = new Wire(new Socket(loopback, link.getLocalPort()));
                Wire peer = new Wire(link.accept());
                Channels channels = new Channels(client, null, s -> {})) {
            peer.setReadTimeout(3000);
            int port = channels.map(0, "localhost", 9123);
            try (Socket app = new Socket(loopback, port)) {
                app.setSoTimeout(3000);
                int id = Message.parseFrom(peer.read()).getPortForwardChannel().getOpen().getChannelId();
                channels.handle(PortForwardChannel.newBuilder().setOpened(PortForwardOpened.newBuilder()
                        .setChannelId(id).setSuccess(true).setWindow(256 * 1024)).build());

                byte[] expected = new byte[128 * 1024 + 17];
                new java.util.Random(42).nextBytes(expected);
                for (int offset = 0; offset < expected.length; offset += 32768) {
                    ByteString bytes = ByteString.copyFrom(expected, offset, Math.min(32768, expected.length - offset));
                    channels.handle(PortForwardChannel.newBuilder().setData(PortForwardData.newBuilder()
                            .setChannelId(id).setData(bytes)).build());
                }
                channels.handle(PortForwardChannel.newBuilder().setClose(PortForwardClose.newBuilder()
                        .setChannelId(id)).build());
                byte[] received = new byte[expected.length];
                new java.io.DataInputStream(app.getInputStream()).readFully(received);
                assertArrayEquals(expected, received);
                assertEquals(-1, app.getInputStream().read());
                PortForwardWindowUpdate grant = Message.parseFrom(peer.read()).getPortForwardChannel().getWindowUpdate();
                assertEquals(id, grant.getChannelId());
                assertEquals(128 * 1024, grant.getAdd());
                assertTrue(Message.parseFrom(peer.read()).getPortForwardChannel().hasClose());
            }
        }
    }

    @Test
    public void mappingRequiresLoginDestination() throws Exception {
        PortForward authorized =
                PortForward.newBuilder().setHost("localhost").setPort(9123).build();
        try (Channels channels = new Channels(null, authorized, s -> {})) {
            PortForwardChannel wrongTarget =
                    PortForwardChannel.newBuilder()
                            .setOpen(
                                    PortForwardOpen.newBuilder()
                                            .setChannelId(1)
                                            .setHost("localhost")
                                            .setPort(9124))
                            .build();
            assertThrows(IOException.class, () -> channels.handle(wrongTarget));
        }
    }
}
