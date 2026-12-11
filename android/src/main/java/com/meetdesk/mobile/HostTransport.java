package com.meetdesk.mobile;

import android.os.SystemClock;

import com.google.protobuf.ByteString;
import com.iwebpp.crypto.TweetNaclFast;

import hbb.MessageOuterClass.*;
import hbb.Rendezvous.*;

import org.json.*;

import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicBoolean;

/** One interactive phone-sharing session. The broker remains authoritative throughout capture. */
final class HostTransport implements AutoCloseable {
    interface Screen {
        int width();

        int height();

        void keyframe();

        boolean acceptsInput();

        void key(KeyEvent event);

        void pointer(MouseEvent event);

        void endPointerInput();

        void status(String status);

        void stop(String reason);

        default boolean privacySupported() {
            return false;
        }

        default boolean privacyActive() {
            return false;
        }

        default void requestPrivacy(boolean enabled) {}
    }

    private final Account account;
    private final Screen screen;
    private final String id;
    private final TweetNaclFast.Signature.KeyPair signing;
    private final byte[] registrationId;
    private final DatagramSocket udp;
    private final ServerSocket listener;
    private final ScheduledExecutorService presence = Executors.newSingleThreadScheduledExecutor();
    private final Semaphore slots = new Semaphore(8);
    private final Map<Wire, String> connections = new ConcurrentHashMap<>();
    private final android.content.Context context;
    private final boolean toolsEnabled;
    private volatile boolean closed;
    private final AtomicBoolean closing = new AtomicBoolean();
    private volatile Wire viewer;
    private volatile boolean audioEnabled;
    private Wire announcedAudio;
    private volatile String sessionId;
    private volatile long verified;
    private volatile JSONArray grants = new JSONArray();
    private boolean requested;
    private final SharingStatus sharingStatus = new SharingStatus();
    private final String relay, signal, registration;
    private volatile long registered;
    private final Object updates = new Object();

    HostTransport(
            Account account,
            String install,
            Screen screen,
            android.content.Context context,
            boolean toolsEnabled)
            throws Exception {
        this.account = account;
        this.context = context;
        this.toolsEnabled = toolsEnabled;
        this.screen = screen;
        id = "m" + account.device.substring(0, 23);
        MessageDigest digest = MessageDigest.getInstance("SHA-256");
        byte[] installation = Base64.getUrlDecoder().decode(install);
        digest.update(installation);
        signing =
                TweetNaclFast.Signature.keyPair_fromSeed(
                        digest.digest(id.getBytes(StandardCharsets.UTF_8)));
        digest.update(installation);
        registrationId = digest.digest("MeetDesk registration".getBytes(StandardCharsets.UTF_8));
        relay = account.transport.getString("relay");
        signal = account.transport.getString("rendezvous");
        registration =
                account.transport.optBoolean("websocket")
                        ? account.transport.getString("registration")
                        : signal;
        URI server = new URI("tcp://" + registration);
        udp = new DatagramSocket();
        try {
            udp.connect(
                    new InetSocketAddress(
                            server.getHost(), server.getPort() < 0 ? 21116 : server.getPort()));
            udp.setSoTimeout(1000);
            listener = new ServerSocket(0, 4);
        } catch (Exception e) {
            udp.close();
            throw e;
        }
    }

    void start() {
        new Thread(this::direct, "meetdesk-incoming").start();
        new Thread(this::register, "meetdesk-registration").start();
        presence.scheduleWithFixedDelay(this::pulse, 0, 2, TimeUnit.SECONDS);
    }

    private void direct() {
        while (!closed) {
            try {
                Socket socket = listener.accept();
                if (closed || account.transport.optBoolean("forceRelay") || !slots.tryAcquire()) {
                    socket.close();
                    continue;
                }
                new Thread(
                                () -> {
                                    try (Wire wire = new Wire(socket)) {
                                        serve(wire);
                                    } catch (Exception ignored) {
                                    } finally {
                                        slots.release();
                                    }
                                },
                                "meetdesk-direct-host")
                        .start();
            } catch (IOException e) {
                if (!closed) screen.stop("共享连接已中断");
            }
        }
    }

    private void announce(boolean publicKey) throws IOException {
        RendezvousMessage.Builder msg = RendezvousMessage.newBuilder();
        if (publicKey)
            msg.setRegisterPk(
                    RegisterPk.newBuilder()
                            .setId(id)
                            .setUuid(ByteString.copyFrom(registrationId))
                            .setPk(ByteString.copyFrom(signing.getPublicKey())));
        else msg.setRegisterPeer(RegisterPeer.newBuilder().setId(id));
        byte[] bytes = msg.build().toByteArray();
        udp.send(new DatagramPacket(bytes, bytes.length));
    }

    private void register() {
        long next = 0;
        byte[] bytes = new byte[8192];
        while (!closed) {
            try {
                long now = SystemClock.elapsedRealtime();
                if (now >= next) {
                    announce(registered == 0);
                    next = now + 6000;
                }
                DatagramPacket packet = new DatagramPacket(bytes, bytes.length);
                udp.receive(packet);
                RendezvousMessage msg =
                        RendezvousMessage.parseFrom(
                                ByteString.copyFrom(bytes, 0, packet.getLength()));
                if (msg.hasRegisterPeerResponse()) {
                    if (msg.getRegisterPeerResponse().getRequestPk()) announce(true);
                    else registered = now;
                } else if (msg.hasRegisterPkResponse()) {
                    if (msg.getRegisterPkResponse().getResultValue() == 0) registered = now;
                } else if (msg.hasPunchHole() && !msg.getPunchHole().getMeetdeskDirectOnly()) {
                    relay(msg.getPunchHole().getSocketAddr(), UUID.randomUUID().toString(), true);
                } else if (msg.hasFetchLocalAddr()) {
                    relay(
                            msg.getFetchLocalAddr().getSocketAddr(),
                            UUID.randomUUID().toString(),
                            true);
                } else if (msg.hasRequestRelay()) {
                    relay(
                            msg.getRequestRelay().getSocketAddr(),
                            msg.getRequestRelay().getUuid(),
                            false);
                }
            } catch (SocketTimeoutException ignored) {
            } catch (Exception e) {
                if (!closed) SystemClock.sleep(250);
            }
        }
    }

    private void relay(ByteString peerAddress, String uuid, boolean initiate) {
        if (uuid.length() != 36 || !slots.tryAcquire()) return;
        new Thread(
                        () -> {
                            try {
                                RelayResponse.Builder response =
                                        RelayResponse.newBuilder()
                                                .setSocketAddr(peerAddress)
                                                .setVersion("1.4.7");
                                if (initiate)
                                    response.setId(id).setRelayServer(relay).setUuid(uuid);
                                try (Wire rendezvous = new Wire(account.tls)) {
                                    rendezvous.connect(registration, 21116, 4000);
                                    rendezvous.send(
                                            RendezvousMessage.newBuilder()
                                                    .setRelayResponse(response)
                                                    .build());
                                }
                                try (Wire wire = new Wire(account.tls)) {
                                    wire.connect(relay, 21117, 4000);
                                    wire.send(
                                            RendezvousMessage.newBuilder()
                                                    .setRequestRelay(
                                                            RequestRelay.newBuilder()
                                                                    .setUuid(uuid)
                                                                    .setLicenceKey(
                                                                            account.transport
                                                                                    .getString(
                                                                                            "key"))
                                                                    .setId(id))
                                                    .build());
                                    serve(wire);
                                }
                            } catch (Exception ignored) {
                            } finally {
                                slots.release();
                            }
                        },
                        "meetdesk-relay-host")
                .start();
    }

    private JSONObject offer() throws Exception {
        JSONArray lan = new JSONArray();
        for (NetworkInterface iface : Collections.list(NetworkInterface.getNetworkInterfaces())) {
            if (!iface.isUp() || iface.isLoopback()) continue;
            for (InetAddress addr : Collections.list(iface.getInetAddresses())) {
                if (addr.isLinkLocalAddress() || addr.isLoopbackAddress()) continue;
                String host = addr.getHostAddress();
                if (addr instanceof Inet6Address) host = "[" + host.split("%")[0] + "]";
                if (lan.length() < 16) lan.put(host + ":" + listener.getLocalPort());
            }
        }
        return new JSONObject()
                .put("key", Base64.getEncoder().encodeToString(signing.getPublicKey()))
                .put("lan", lan);
    }

    private synchronized void pulse() {
        if (closed) return;
        try {
            boolean online = registered != 0 && SystemClock.elapsedRealtime() - registered < 19000;
            JSONObject msg = new JSONObject().put("signaling_online", online);
            if (online && !account.transport.optBoolean("forceRelay")) msg.put("direct", offer());
            JSONObject state = new JSONObject(account.call("POST", "pulse", msg));
            if (online && !requested) {
                account.enableSharing(this);
                requested = true;
                screen.status(sharingStatus.label());
            } else if (requested && !state.optBoolean("sharing")) {
                screen.stop("账号已停止共享本机屏幕");
                return;
            }
            grants = state.getJSONArray("grants");
            verified = SystemClock.elapsedRealtime();
            synchronized (updates) {
                updates.notifyAll();
            }
            for (Map.Entry<Wire, String> entry : connections.entrySet()) {
                if (!entry.getValue().isEmpty() && find(entry.getValue()) == null)
                    entry.getKey().close();
            }
        } catch (Exception e) {
            if (!closed) screen.stop("无法与账号服务保持连接，共享已停止");
        }
    }

    private JSONObject find(String wanted) {
        JSONArray current = grants;
        for (int i = 0; i < current.length(); i++) {
            JSONObject g = current.optJSONObject(i);
            if (g != null && wanted.equals(g.optString("id"))) return g;
        }
        return null;
    }

    private JSONObject authorize(LoginRequest login, Hash challenge) throws Exception {
        if (!id.equals(login.getUsername())) return null;
        String requestedMode = mode(login);
        if (requestedMode == null || (!toolsEnabled && !requestedMode.equals("control")))
            return null;
        long deadline = SystemClock.elapsedRealtime() + 3000;
        while (!closed && SystemClock.elapsedRealtime() < deadline) {
            JSONArray current = grants;
            for (int i = 0; i < current.length(); i++) {
                JSONObject g = current.getJSONObject(i);
                if (!id.equals(g.getString("target"))
                        || !login.getMyId().equals(g.getString("controller"))
                        || !(g.getString("mode").equals(requestedMode)
                                || g.getString("mode").equals("control")
                                || (g.getString("mode").equals("view")
                                        && requestedMode.equals("control")))) continue;
                MessageDigest digest = MessageDigest.getInstance("SHA-256");
                digest.update(g.getString("secret").getBytes(StandardCharsets.UTF_8));
                byte[] h1 = digest.digest(challenge.getSaltBytes().toByteArray());
                digest.update(h1);
                if (MessageDigest.isEqual(
                        digest.digest(challenge.getChallengeBytes().toByteArray()),
                        login.getPassword().toByteArray())) return g;
            }
            synchronized (updates) {
                updates.wait(300);
            }
        }
        return null;
    }

    private static String mode(LoginRequest login) {
        switch (login.getUnionCase()) {
            case UNION_NOT_SET:
                return "control";
            case FILE_TRANSFER:
                return "files";
            case TERMINAL:
                return "terminal";
            case PORT_FORWARD:
                return login.getPortForward().getMultiplex() ? "tunnel" : null;
            default:
                return null;
        }
    }

    // The host accepts one screen session and multiple independent tool sessions.
    static final class SharingStatus {
        private static final String CONTROLLING = "同账号设备正在控制";
        private static final String VIEWING = "同账号设备正在观看";
        private String screenActivity;

        static String withoutInput(String status) {
            // A connection update queued before revocation may still say "controlling".
            if (status.startsWith(CONTROLLING)) status = VIEWING + status.substring(CONTROLLING.length());
            return status + " · 远程输入已关闭";
        }
        private int tools;

        void connected(boolean video, boolean input) {
            if (video) screenActivity = input ? CONTROLLING : VIEWING;
            else tools++;
        }

        void disconnected(boolean video) {
            if (video) screenActivity = null;
            else tools--;
        }

        String label() {
            if (screenActivity == null) return tools == 0 ? "已共享屏幕" : "同账号设备正在使用远程工具";
            return tools == 0 ? screenActivity : screenActivity + "，并有远程工具连接";
        }
    }

    private static void notifyViewOnly(Wire wire) throws IOException {
        wire.send(Message.newBuilder().setMisc(Misc.newBuilder().setPermissionInfo(
                PermissionInfo.newBuilder().setPermission(PermissionInfo.Permission.Keyboard)
                        .setEnabled(false))).build());
    }

    private void serve(Wire wire) throws Exception {
        boolean announced = false, video = false;
        connections.put(wire, "");
        try {
            if (closed) return;
            wire.acceptHandshake(id, signing);
            Hash challenge = Hash.newBuilder().setSalt(random()).setChallenge(random()).build();
            wire.send(Message.newBuilder().setHash(challenge).build());
            LoginRequest login = Message.parseFrom(wire.read()).getLoginRequest();
            JSONObject grant = authorize(login, challenge);
            if (grant == null) {
                wire.send(
                        Message.newBuilder()
                                .setLoginResponse(
                                        LoginResponse.newBuilder().setError("此工具尚未开启或会话未获授权"))
                                .build());
                return;
            }
            String scope = mode(login), leaseId = grant.getString("id");
            video = scope.equals("control");
            boolean control = video && grant.getString("mode").equals("control");
            boolean input = control && screen.acceptsInput();
            connections.put(wire, leaseId);
            DisplayInfo display =
                    DisplayInfo.newBuilder()
                            .setWidth(screen.width())
                            .setHeight(screen.height())
                            .setName("Android")
                            .setScale(1)
                            .setOnline(true)
                            .build();
            String additions =
                    screen.privacySupported()
                            ? "{\"meetdesk_download_offsets\":true,\"meetdesk_native_displays\":false,\"meetdesk_privacy_curtain\":true,\"meetdesk_super_active\":"
                                    + screen.privacyActive()
                                    + "}"
                            : "{\"meetdesk_download_offsets\":true}";
            PeerInfo info =
                    PeerInfo.newBuilder()
                            .setPlatform("Android")
                            .setPlatformAdditions(additions)
                            .setMeetdeskWakeSupported(control)
                            .setHostname(android.os.Build.MODEL)
                            .setUsername("Android")
                            .setVersion("1.4.7")
                            .setFeatures(
                                    Features.newBuilder()
                                            .setTerminal(toolsEnabled)
                                            .setPortForwardMux(toolsEnabled))
                            .addDisplays(display)
                            .setEncoding(SupportedEncoding.newBuilder().setVp8(true))
                            .build();
            if (video) {
                synchronized (this) {
                    if (viewer != null) {
                        wire.send(
                                Message.newBuilder()
                                        .setLoginResponse(
                                                LoginResponse.newBuilder().setError("屏幕正在其他会话中使用"))
                                        .build());
                        return;
                    }
                    wire.send(
                            Message.newBuilder()
                                    .setLoginResponse(LoginResponse.newBuilder().setPeerInfo(info))
                                    .build());
                    if (!input) {
                        notifyViewOnly(wire);
                    }
                    sessionId = leaseId;
                    audioEnabled = login.getOption().getDisableAudioValue() != 2;
                    viewer = wire;
                }
            }
            if (!video)
                wire.send(
                        Message.newBuilder()
                                .setLoginResponse(LoginResponse.newBuilder().setPeerInfo(info))
                                .build());
            wire.hostTimeout();
            if (video) screen.keyframe();
            synchronized (this) {
                if (closed) return;
                sharingStatus.connected(video, input);
                announced = true;
                screen.status(sharingStatus.label());
            }
            Thread ping =
                    new Thread(
                            () -> {
                                try {
                                    boolean reportedInput = input;
                                    while (!Thread.currentThread().isInterrupted()) {
                                        Thread.sleep(3500);
                                        if (!live(leaseId)) {
                                            wire.close();
                                            return;
                                        }
                                        if (reportedInput && !screen.acceptsInput()) {
                                            reportedInput = false;
                                            notifyViewOnly(wire);
                                            synchronized (HostTransport.this) {
                                                if (viewer == wire) {
                                                    sharingStatus.connected(true, false);
                                                    screen.status(sharingStatus.label());
                                                }
                                            }
                                        }
                                        wire.send(
                                                Message.newBuilder()
                                                        .setTestDelay(
                                                                TestDelay.newBuilder()
                                                                        .setTime(
                                                                                System
                                                                                        .currentTimeMillis()))
                                                        .build());
                                    }
                                } catch (InterruptedException ignored) {
                                } catch (Exception e) {
                                    wire.close();
                                }
                            },
                            "meetdesk-host-ping");
            ping.start();
            try (Channels channels =
                            scope.equals("tunnel")
                                    ? new Channels(wire, login.getPortForward(), screen::status)
                                    : null;
                    HostedFiles files =
                            scope.equals("files") ? new HostedFiles(exchangeFolder(), wire) : null;
                    HostedTerminal terminal =
                            scope.equals("terminal") ? new HostedTerminal(context, wire) : null) {
                if (files != null) files.initial(login.getFileTransfer().getDir());
                boolean wakeAttempted = false;
                while (live(leaseId)) {
                    Message m = Message.parseFrom(wire.read());
                    if (!live(leaseId)) break;
                    if (m.hasTestDelay() && m.getTestDelay().getFromClient()) wire.send(m);
                    if (control && !wakeAttempted && m.hasMisc() && m.getMisc().hasMeetdeskWakeMac()) {
                        wakeAttempted = true;
                        boolean sent = false;
                        try {
                            byte[] mac = m.getMisc().getMeetdeskWakeMac().toByteArray();
                            WakeOnLan.wake(WakeOnLan.packet(mac));
                            sent = true;
                        } catch (IOException | IllegalArgumentException ignored) {}
                        wire.send(Message.newBuilder().setMisc(Misc.newBuilder().setMeetdeskWakeSent(sent)).build());
                    }
                    if (input && screen.acceptsInput()) {
                        if (m.hasKeyEvent()) screen.key(m.getKeyEvent());
                        if (m.hasMouseEvent()) screen.pointer(m.getMouseEvent());
                    }
                    if (video && m.hasMisc() && m.getMisc().hasOption()) {
                        int disable = m.getMisc().getOption().getDisableAudioValue();
                        if (disable != 0) audioEnabled = disable != 2;
                    }
                    if (video && m.hasMisc() && m.getMisc().hasRefreshVideo()) screen.keyframe();
                    if (control
                            && m.hasMisc()
                            && m.getMisc().hasToggleVirtualDisplay()
                            && m.getMisc().getToggleVirtualDisplay().getDisplay() == -2) {
                        if (screen.privacySupported()) {
                            screen.requestPrivacy(m.getMisc().getToggleVirtualDisplay().getOn());
                        } else {
                            sendPrivacyError(wire, "防窥模式需要在安卓端启用 Root 权限共享");
                        }
                    }
                    if (channels != null && m.hasPortForwardChannel())
                        channels.handle(m.getPortForwardChannel());
                    if (files != null) files.handle(m);
                    if (terminal != null && m.hasTerminalAction())
                        terminal.handle(m.getTerminalAction());
                }
            } finally {
                ping.interrupt();
            }
        } finally {
            connections.remove(wire);
            synchronized (this) {
                if (viewer == wire) {
                    screen.endPointerInput();
                    if (screen.privacyActive()) screen.requestPrivacy(false);
                    viewer = null;
                    sessionId = null;
                }
                if (announced) {
                    sharingStatus.disconnected(video);
                    if (!closed) screen.status(sharingStatus.label());
                }
            }
        }
    }

    private File exchangeFolder() throws IOException {
        for (File dir : context.getExternalMediaDirs())
            if (dir != null) return new File(dir, "Shared");
        throw new IOException("没有可用的共享存储");
    }

    private static String random() {
        byte[] bytes = new byte[18];
        new SecureRandom().nextBytes(bytes);
        return Base64.getEncoder().encodeToString(bytes);
    }

    private boolean live(String active) {
        return !closed
                && active != null
                && SystemClock.elapsedRealtime() - verified < 6000
                && find(active) != null;
    }

    void notifyPrivacyState(boolean active, String error) {
        Wire wire = viewer;
        if (wire == null || !live(sessionId)) return;
        try {
            if (error != null && !error.isEmpty()) {
                sendPrivacyError(wire, error);
                return;
            }
            wire.send(
                    Message.newBuilder()
                            .setMessageBox(
                                    MessageBox.newBuilder()
                                            .setMsgtype(
                                                    active
                                                            ? "meetdesk-super-on"
                                                            : "meetdesk-super-off"))
                            .build());
        } catch (IOException ignored) {
        }
    }

    private static void sendPrivacyError(Wire wire, String text) {
        try {
            wire.send(
                    Message.newBuilder()
                            .setMessageBox(
                                    MessageBox.newBuilder()
                                            .setMsgtype("meetdesk-virtual-display-error")
                                            .setText(text))
                            .build());
        } catch (IOException ignored) {
        }
    }

    void audio(byte[] data) {
        Wire wire = viewer;
        if (wire == null || !audioEnabled || !live(sessionId)) {
            announcedAudio = null;
            return;
        }
        try {
            if (announcedAudio != wire) {
                wire.send(
                        Message.newBuilder()
                                .setMisc(
                                        Misc.newBuilder()
                                                .setAudioFormat(
                                                        AudioFormat.newBuilder()
                                                                .setChannels(2)
                                                                .setSampleRate(48000)))
                                .build());
                announcedAudio = wire;
            }
            wire.send(
                    Message.newBuilder()
                            .setAudioFrame(
                                    AudioFrame.newBuilder().setData(ByteString.copyFrom(data)))
                            .build());
        } catch (IOException e) {
            wire.close();
        }
    }

    void frame(byte[] data, long pts, boolean key) {
        Wire wire = viewer;
        if (wire == null || !live(sessionId)) return;
        EncodedVideoFrame frame =
                EncodedVideoFrame.newBuilder()
                        .setData(ByteString.copyFrom(data))
                        .setKey(key)
                        .setPts(pts)
                        .build();
        try {
            wire.send(
                    Message.newBuilder()
                            .setVideoFrame(
                                    VideoFrame.newBuilder()
                                            .setVp8S(
                                                    EncodedVideoFrames.newBuilder()
                                                            .addFrames(frame)))
                            .build());
        } catch (IOException e) {
            wire.close();
        }
    }

    @Override
    public void close() {
        if (!closing.compareAndSet(false, true)) return;
        closed = true;
        try {
            listener.close();
        } catch (IOException ignored) {
        }
        udp.close();
        for (Wire w : connections.keySet()) w.close();
        presence.shutdownNow();
        new Thread(
                        () -> {
                            synchronized (this) {
                                try {
                                    account.disableSharing(this);
                                } catch (Exception ignored) {
                                }
                            }
                        },
                        "meetdesk-revoke")
                .start();
    }
}
