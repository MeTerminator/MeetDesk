package com.meetdesk.mobile;

import android.media.MediaCodec;
import android.media.MediaCodecList;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.Surface;

import com.google.protobuf.ByteString;

import hbb.MessageOuterClass.*;
import hbb.Rendezvous.ConnType;
import hbb.Rendezvous.RelayResponse;

import org.json.*;

import java.io.*;
import java.net.InetAddress;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.net.SocketException;
import java.net.URI;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Base64;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;

final class DesktopSession implements AutoCloseable {
    interface Listener {
        void display(int width, int height);

        void status(String text);

        void ended(String reason);

        default void clipboard(String value) {}

        default void startMenu(String reply) {}

        default void displayError(String message) {}
        default void screensChanged(boolean switched) {}
        default void firstFrame() {}
        default void displayRecovery(String message, boolean retry) {}
        default void voiceChanged() {}
        default void kernelChanged() {}
        default void gamepadsReady() {}
        default void hostMuteResult(String message) {}
        default void logonScreen(DesktopSession session) {}
        default void terminalChallenge(DesktopSession session) {}
        default void terminalAccepted(DesktopSession session) {}

        default void fps(int rate) {}
    }

    interface Tool extends AutoCloseable {
        void connected(Wire wire, PeerInfo info) throws Exception;

        void handle(Message msg) throws Exception;

        default void secureDesktop() throws IOException {}

        void close();
    }

    private final Tool tool;
    private final CountDownLatch stopped = new CountDownLatch(1);
    final String mode;
    final boolean control;
    private final Account account;
    private WirelessDisplay wireless;
    private boolean wirelessContact;
    private float contactX, contactY;
    private final long accessGeneration;
    final String target;
    private final Listener ui;
    private final AtomicReference<String> endReason = new AtomicReference<>();

    private boolean isClosed() {
        return endReason.get() != null || account.clientLock.state().locked
                || account.clientLock.generation() != accessGeneration;
    }
    private final ScheduledExecutorService lease = Executors.newSingleThreadScheduledExecutor();
    private final ExecutorService inputs = Executors.newSingleThreadExecutor();
    private final DesktopWrites writes = new DesktopWrites(inputs);
    private volatile Wire wire;
    private volatile LanDial pendingDial;
    private volatile boolean ready;
    String expectedPlatform = "";
    private volatile HostVerification verification;
    volatile boolean hostInputEnabled = true;
    private volatile boolean hostPermission = true;
    private volatile int inputGeneration;
    private final DisplayRecovery recovery = new DisplayRecovery();
    private boolean recoveryScheduled;
    private volatile int displayRequest;
    private final Runnable recoverDisplay = this::retryDisplay;
    private final Runnable displayTimeout = this::displayTimedOut;
    private volatile int x, y;
    volatile int currentDisplay, displayCount;
    volatile boolean muted;
    private volatile boolean videoCovered;
    boolean autoLock;
    volatile boolean hostMuted, hostMuteAvailable, blockedInput;
    volatile boolean logonScreen;
    volatile PeerInfo peerInfo = PeerInfo.getDefaultInstance();
    volatile SupportedResolutions resolutions = SupportedResolutions.getDefaultInstance();
    private Thread microphone;
    private volatile long voiceRequest;
    private long lastVoiceRequest;
    volatile String voiceStatus = "麦克风已关闭";

    private void voiceStatus(String status) {
        voiceStatus = status;
        ui.status(status);
        ui.voiceChanged();
    }

    boolean voiceRequested() {
        return voiceRequest != 0;
    }

    volatile boolean clipboardEnabled;
    private volatile int width, height;
    private volatile MediaCodec decoder;
    private int vp9Color = Vp9Color.UNKNOWN;
    private SunshineStream decoderSource;
    DesktopCursor cursor;
    private boolean embeddedCursor;
    private Surface videoSurface;
    private int decoderWidth, decoderHeight;
    private volatile String outputSize = "";
    volatile SunshineStream sunshine;
    private int streamRound;
    // Keep TCP channel numbers distinct across reconnects to the same relay.
    final AtomicInteger streamChannels = new AtomicInteger();
    private PausedStream pausedStream;
    private final AtomicReference<Object> fallbackRefresh = new AtomicReference<>();
    private final Runnable expirePause = () -> {
        synchronized (this) {
            if (pausedStream != null && pausedStream.expired(SystemClock.elapsedRealtime()))
                pausedStream = null;
        }
    };
    private final StreamUpdates streamUpdates = new StreamUpdates();
    private boolean nativeGamepad;
    private boolean requestedGamepad;

    synchronized void setNativeGamepad(boolean needed) {
        nativeGamepad = needed;
        if (needsGamepad() && !requestedGamepad && (streaming || streamStarting())) {
            requestStream();
        }
    }

    private boolean needsGamepad() {
        return control && hostInputEnabled && nativeGamepad && !isClosed();
    }

    synchronized String gamepadStatus() {
        if (sunshine != null && sunshine.supportsGamepad()) return "原生手柄透传已就绪 · 最多 4 位玩家";
        if (streaming && !nativeGamepad) return "连接手柄后自动申请原生透传";
        if (streamStarting() && requestedGamepad) return "正在连接支持手柄透传的 Sunshine";
        return "当前主机或串流内核未提供原生手柄透传";
    }

    // Covers the entire attempt after the host offer, including HTTPS and native RTSP.
    static final class StreamDeadline implements Runnable {
        static final int LAUNCH_MS = 18000;
        final boolean resume;
        private Runnable timeout;

        StreamDeadline(boolean resume, Runnable timeout) {
            this.resume = resume;
            this.timeout = timeout;
        }

        int delayMillis() {
            return resume ? 5000 : LAUNCH_MS;
        }

        synchronized void cancel() {
            timeout = null;
        }

        @Override public void run() {
            Runnable action;
            synchronized (this) {
                action = timeout;
                timeout = null;
            }
            if (action != null) action.run();
        }
    }

    private StreamDeadline streamDeadline;
    private Runnable pendingOfferTimeout;

    private void clearStreamDeadline() {
        if (streamDeadline != null) {
            streamDeadline.cancel();
            main.removeCallbacks(streamDeadline);
            streamDeadline = null;
        }
    }

    synchronized boolean streamStarting() {
        return !streaming && (pendingOfferTimeout != null || sunshine != null);
    }

    private void clearOfferTimeout() {
        if (pendingOfferTimeout != null) main.removeCallbacks(pendingOfferTimeout);
        pendingOfferTimeout = null;
    }

    private android.util.Size liveStreamSize;
    private boolean resizingStream;
    private final Runnable verifyStreamSize = this::checkStreamSize;

    private boolean waitingForDisplayMode;
    private final Runnable resumeAfterResolutionChange = () -> {
        synchronized (this) {
            if (waitingForDisplayMode && !isClosed()) requestStream();
        }
    };

    private int portRetries;
    private boolean secureDesktop, useSunshine = true;
    private volatile boolean streaming;
    private volatile JSONObject ownedDisplays = new JSONObject();
    volatile boolean virtualScreens, privacyAvailable, privacy, extended;
    private volatile int customKbps;
    private volatile int rtt;
    boolean forceRelay;
    private boolean streamFailed;
    private volatile String streamIssue = "";

    String streamRequirement() {
        return streaming ? "" : "需使用 Moonlight + Sunshine";
    }

    synchronized String streamStartRequirement() {
        if (!ready || tool != null || isClosed()) return "等待桌面会话就绪";
        if (recovery.missing()) return "等待可用显示屏";
        if (!peerInfo.getMeetdeskEmbeddedStream()) return "主机未提供 Sunshine";
        if (secureDesktop) return "安全桌面使用 RustDesk";
        if (decoding.getAbilityH264() == 0 && decoding.getAbilityH265() == 0)
            return "本机缺少 H.264 或 HEVC 解码器";
        return "";
    }

    SunshineStream touchStream() {
        SunshineStream current = sunshine;
        return streaming && current != null && current.supportsTouch() ? current : null;
    }

    boolean supportsScreenTouch() {
        return touchStream() != null || peerInfo.getMeetdeskTouchSupported();
    }

    void desktopTouch(MeetDeskTouch.Phase phase, float u, float v) {
        MeetDeskTouch.Builder touch = MeetDeskTouch.newBuilder().setPhase(phase)
                .setX(x + Math.round(u * (width - 1))).setY(y + Math.round(v * (height - 1)));
        send(Message.newBuilder().setPointerDeviceEvent(
                PointerDeviceEvent.newBuilder().setMeetdeskTouch(touch)).build());
    }

    String touchRequirement() {
        if (!streaming) return streamRequirement();
        return touchStream() != null ? "" : "被控端未提供原生触控";
    }

    String kernel() {
        return streaming ? "Sunshine" : "RustDesk";
    }

    String streamDetails() {
        return streamIssue;
    }

    private volatile String decoderMime = "";
    private String fallbackMime = "";
    private DecoderPreparation<MediaCodec> fallbackDecoder;
    private Thread outputThread;
    private volatile boolean stopOutput;
    private volatile RuntimeException decodeError;

    int launchShortcut = -1;
    String launchApp;
    private final StartMenuRequests startMenu = new StartMenuRequests();

    enum VideoProfile {
        LOW_BANDWIDTH_TEXT("弱网文字 · 10 FPS · 500 kbps", 10, 40, 1920, 500),
        VERY_LOW_BANDWIDTH("极弱网 · 15 FPS · 500 kbps", 15, 10, 640, 500),
        LOW_BANDWIDTH("弱网 · 20 FPS", 20, 15, 960, 1000),
        BALANCED("均衡 · 30 FPS", 30, 0),
        HIGH("高清 · 60 FPS", 60, 135),
        FAST("高刷新率 · 90 FPS", 90, 220),
        ULTRA("高刷新率 · 120 FPS", 120, 250),
        MAX("高刷新率 · 144 FPS", 144, 250),
        FPS165("高刷新率 · 165 FPS", 165, 250),
        FPS180("高刷新率 · 180 FPS", 180, 250),
        FPS240("高刷新率 · 240 FPS", 240, 250),
        FOLLOW_DISPLAY("跟随目标显示器", 0, 250);

        final String title;
        final int fps, quality, longEdge, fixedKbps;

        VideoProfile(String title, int fps, int quality) {
            this(title, fps, quality, 4096, 0);
        }

        VideoProfile(String title, int fps, int quality, int longEdge, int fixedKbps) {
            this.fixedKbps = fixedKbps;
            this.longEdge = longEdge;
            this.title = title;
            this.fps = fps;
            this.quality = quality;
        }

        int framesPerSecond(PeerInfo peer, int display) {
            DisplayInfo screen = display >= 0 && display < peer.getDisplaysCount()
                    ? peer.getDisplays(display) : DisplayInfo.getDefaultInstance();
            int limit = screen.getMeetdeskPhysicalFpsLimit();
            int rate = fps;
            if (this == FOLLOW_DISPLAY) {
                rate = limit >= 5 ? limit : screen.getMeetdeskRefreshRate();
                if (rate < 5) rate = 60;
            }
            if (limit >= 5) rate = Math.min(rate, limit);
            return Math.min(240, rate);
        }

        int defaultKbps(int width, int height, int targetFps, boolean lanStream) {
            if (fixedKbps > 0) return fixedKbps;
            int preset = this == BALANCED ? 8 : 14;
            if (!lanStream || width <= 0 || height <= 0) return preset * 1000;
            // Sunshine limits the encoded image to 4K pixels and a 4096-pixel long edge.
            double scale = Math.min(1.0, 4096.0 / Math.max(width, height));
            double pixels = Math.min(3840.0 * 2160, width * scale * height * scale);
            // Match the desktop client's pixel budget and sublinear frame-rate scaling.
            double baseMbps = Math.max(4, pixels / 160_000);
            double qualityFactor = this == BALANCED ? 1.0 : 1.5;
            int target = (int) Math.round(baseMbps * Math.sqrt(targetFps / 60.0) * qualityFactor);
            return Math.min(150, Math.max(preset, target)) * 1000;
        }

        static VideoProfile from(String value) {
            for (VideoProfile profile : values()) if (profile.name().equals(value)) return profile;
            return HIGH;
        }
    }

    volatile VideoProfile videoProfile = VideoProfile.HIGH;
    private long videoBytes, inputFrames;
    private long previousInputFrames;
    private final PictureTiming pictureTiming = new PictureTiming();
    private final DecoderTiming decoderTiming = new DecoderTiming();
    private String measuredVideo = "等待视频采样";
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Runnable sampleVideo = this::videoStats;
    private boolean sampling;
    private final java.util.concurrent.atomic.AtomicLong rendered =
            new java.util.concurrent.atomic.AtomicLong();
    private long sampleStart, previousFrames, previousBytes;
    private volatile String route = "";
    private volatile boolean lanDirect;

    private void route(String text) {
        route = text;
        ui.status(text);
    }

    private synchronized void videoStats() {
        if (!sampling || isClosed()) return;
        // An old tick may already have been dequeued when the decoder changed.
        main.removeCallbacks(sampleVideo);
        main.postDelayed(sampleVideo, 2000);
        long bytes = videoBytes;
        long received = inputFrames;
        long now = android.os.SystemClock.elapsedRealtime();
        long frames = rendered.get();
        if (decoderSource != null && !streaming) return;
        long interval = now - sampleStart;
        if (interval < 2000) return;
        double fps = (frames - previousFrames) * 1000.0 / interval;
        String bitrate = sampledVideoBitrate(bytes - previousBytes, interval);
        double inputFps = (received - previousInputFrames) * 1000.0 / interval;
        measuredVideo = String.format(java.util.Locale.ROOT,
                "送入解码器 %.1f FPS · 实际呈现 %.1f FPS\n视频数据 %s", inputFps, fps, bitrate);
        String sample = String.format(java.util.Locale.ROOT, "%s · %s · %.1f FPS · ", route,
                outputSize.isEmpty() ? "等待画面尺寸" : outputSize, fps);
        String codec = " · " + kernel() + " " + codecName();
        ui.status(decoderNotice.isEmpty() ? sample + bitrate + codec : decoderNotice);
        if (android.util.Log.isLoggable("MeetDeskVideo", android.util.Log.DEBUG)) {
            double mbps = (bytes - previousBytes) * 0.008 / interval;
            android.util.Log.d("MeetDeskVideo", sample
                    + String.format(java.util.Locale.ROOT, "%.6f Mbps", mbps) + codec);
            android.util.Log.d(
                    "MeetDeskVideo",
                    String.format(
                            java.util.Locale.ROOT,
                            "%.1f compressed frames/s",
                            inputFps));
        }
        previousInputFrames = received;
        sampleStart = now;
        previousFrames = frames;
        previousBytes = bytes;
    }

    private final RemoteAudio audio = new RemoteAudio();

    DesktopSession(Account account, String target, String mode, Tool tool, Listener ui) {
        this.account = account;
        accessGeneration = account.clientLock.generation();
        this.target = target;
        this.mode = mode;
        this.control = mode.equals("control");
        this.tool = tool;
        this.ui = ui;
    }

    DesktopSession(Account account, WirelessDisplay.Invitation invite, Listener ui) {
        this(account, invite.device, "control", null, ui);
        wireless = new WirelessDisplay(invite);
        expectedPlatform = invite.platform;
        currentDisplay = -1;
        hostInputEnabled = false;
        muted = true;
        // RustDesk identifies the source of every video frame. A fallback
        // stream without that check could show a physical monitor.
        useSunshine = false;
    }

    static final class PlaybackSettings {
        final VideoProfile profile;
        final int customKbps;
        final boolean useSunshine, muted;

        PlaybackSettings(VideoProfile profile, int customKbps, boolean useSunshine, boolean muted) {
            this.profile = profile;
            this.customKbps = customKbps;
            this.useSunshine = useSunshine;
            this.muted = muted;
        }
    }

    synchronized PlaybackSettings playbackSettings() {
        return new PlaybackSettings(videoProfile, customKbps, useSunshine, muted);
    }

    void restorePlaybackSettings(PlaybackSettings settings) {
        videoProfile = settings.profile;
        customKbps = settings.customKbps;
        useSunshine = settings.useSunshine;
        muted = settings.muted;
    }

    // Serialize surface changes with decoder setup and stream handoffs.
    synchronized boolean routeVideo(Surface target) {
        if (isClosed() || !ready || !target.isValid()) return false;
        if (decoder != null) {
            try {
                decoder.setOutputSurface(target);
            } catch (IllegalStateException | IllegalArgumentException unsupported) {
                // Some vendor codecs require a new decoder for a different display.
                releaseDecoder();
            }
        }
        videoSurface = target;
        if (sunshine != null) sunshine.refreshPicture();
        if (!streaming)
            transmit(Message.newBuilder().setMisc(Misc.newBuilder().setRefreshVideo(true)).build());
        return true;
    }

    void start(Surface surface) {
        pictureTiming.begin(SystemClock.uptimeMillis());
        new Thread(() -> run(surface), "meetdesk-session").start();
    }

    private void run(Surface surface) {
        videoSurface = surface;
        String path = null;
        try {
            if (!account.clientLock.attach(accessGeneration, this) || isClosed()) return;
            if (ShareService.owner != account) account.pulse(true);
            if (isClosed()) return;
            JSONObject grant = wireless == null
                    ? new JSONObject(account.call("POST", "sessions",
                            new JSONObject().put("target", target).put("mode", mode)))
                    : wireless.accept(account);
            path = "sessions/" + grant.getString("id");
            final String active = path;
            if (isClosed()) return;
            lease.scheduleWithFixedDelay(
                    () -> {
                        try {
                            if (ShareService.owner != account) account.pulse();
                            account.call("GET", active, null);
                        } catch (Exception e) {
                            String reason = e instanceof Account.ServiceError ? e.getMessage() : "与授权服务的连接已中断";
                            closeWithReason(reason, "lease", e);
                        }
                    },
                    3,
                    3,
                    TimeUnit.SECONDS);
            String peer = grant.getString("target");
            if (tool instanceof TunnelTool) {
                ((TunnelTool) tool).authorized(this, active, grant);
                stopped.await();
                return;
            }
            connect(path, peer);
            login(grant, null);
            // The Wayland desktop may prompt the host to select a screen before login completes.
            if (mode.equals("control") || mode.equals("view")) wire.setReadTimeout(120_000);
            while (!isClosed()) handle(wire.readMessage(), surface);
        } catch (Exception e) {
            Exception cause = decodeError != null ? decodeError : e;
            String reason;
            if (cause instanceof java.net.SocketTimeoutException) reason = "连接超时";
            else if (cause instanceof java.io.EOFException) reason = "远端已关闭连接";
            else if (cause instanceof java.net.SocketException) reason = "与主机的网络连接已中断";
            else if (wireless != null && cause instanceof JSONException) reason = "无线副屏响应格式无效";
            else reason = cause.getMessage() == null ? "连接失败" : cause.getMessage();
            closeWithReason(reason, decodeError != null ? "decoder" : ready ? "receive" : "connect", cause);
        } finally {
            close();
            account.clientLock.detach(this);
            if (tool != null) tool.close();
            releaseDecoder();
            audio.close();
            if (wireless != null) wireless.failed(account);
            if (path != null) {
                try {
                    account.call("DELETE", path, null);
                } catch (Exception ignored) {
                }
            }
            ui.ended(endReason.get());
        }
    }

    private Wire newWire() throws IOException {
        Wire next = new Wire(account.tls);
        wire = next;
        if (isClosed()) {
            next.close();
            throw new IOException("会话已结束");
        }
        return next;
    }

    private static List<String> lanCandidates(JSONArray advertised) throws JSONException {
        List<InterfaceAddress> networks = new ArrayList<>();
        try {
            for (NetworkInterface iface : Collections.list(NetworkInterface.getNetworkInterfaces()))
                if (iface.isUp() && !iface.isLoopback()) networks.addAll(iface.getInterfaceAddresses());
        } catch (SocketException ignored) {
            // Retain the advertised order when interface information is unavailable.
        }
        List<String> local = new ArrayList<>(), remaining = new ArrayList<>();
        java.util.Set<java.net.InetSocketAddress> seen = new java.util.HashSet<>();
        for (int i = 0; i < advertised.length(); i++) {
            String endpoint = advertised.getString(i);
            boolean matches = false;
            try {
                URI uri = URI.create("tcp://" + endpoint);
                String host = uri.getHost();
                if (host == null || uri.getPort() <= 0 || uri.getPort() > 65535
                        || !endpoint.equals(uri.getRawAuthority()) || uri.getUserInfo() != null
                        || host.contains("%") || !(host.contains(":") || host.matches("[0-9.]+"))) continue;
                InetAddress address = InetAddress.getByName(host);
                byte[] peer = address.getAddress();
                for (InterfaceAddress network : networks) {
                    if (sameSubnet(peer, network.getAddress().getAddress(), network.getNetworkPrefixLength())) {
                        matches = true;
                        break;
                    }
                }
                if (!localAddress(address, matches)
                        || !seen.add(new java.net.InetSocketAddress(address, uri.getPort()))) continue;
            } catch (IllegalArgumentException | java.net.UnknownHostException ignored) {
                continue;
            }
            (matches ? local : remaining).add(endpoint);
        }
        local.addAll(remaining);
        return local;
    }

    static boolean localAddress(InetAddress address, boolean nearby) {
        byte[] bytes = address.getAddress();
        if (bytes.length == 4) return address.isSiteLocalAddress();
        return (bytes[0] & 0xfe) == 0xfc || (nearby && (bytes[0] & 0xe0) == 0x20);
    }

    static boolean sameSubnet(byte[] peer, byte[] local, int prefix) {
        if (peer.length != local.length || prefix <= 0 || prefix > local.length * 8) return false;
        for (int i = 0; i * 8 < prefix; i++) {
            int mask = 0xff << Math.max(0, 8 - (prefix - i * 8));
            if (((peer[i] ^ local[i]) & mask) != 0) return false;
        }
        return true;
    }

    private boolean tryDirect(String raw, String peer, boolean trace) throws IOException, InterruptedException {
        List<String> lan;
        byte[] signingKey;
        try {
            JSONObject offer = new JSONObject(raw);
            lan = lanCandidates(offer.getJSONArray("lan"));
            signingKey = Base64.getDecoder().decode(offer.getString("key"));
        } catch (JSONException | IllegalArgumentException invalid) {
            return false;
        }
        if (trace) android.util.Log.d("MeetDeskRoute", "LAN candidates=" + lan.size());
        if (lan.isEmpty() || signingKey.length != 32) return false;
        LanDial dial = new LanDial(lan.size(), account.tls);
        pendingDial = dial;
        try {
            if (isClosed()) {
                dial.close();
                throw new IOException("会话已结束");
            }
            Wire direct = dial.connect(lan, peer, signingKey);
            if (direct != null) {
                wire = direct;
                if (isClosed()) {
                    direct.close();
                    throw new IOException("会话已结束");
                }
                lanDirect = true;
                route("局域网直连");
                return true;
            }
        } finally {
            pendingDial = null;
        }
        return false;
    }

    private void connect(String path, String peer) throws Exception {
        JSONObject network = account.transport;
        boolean trace = android.util.Log.isLoggable("MeetDeskRoute", android.util.Log.DEBUG);
        if (trace)
            android.util.Log.d("MeetDeskRoute", "relay policy=" + network.optBoolean("forceRelay") + ", session override=" + forceRelay);
        if (!network.optBoolean("forceRelay") && !forceRelay) {
            String raw = account.call("GET", path + "/direct", null);
            if (trace && raw.equals("null")) android.util.Log.d("MeetDeskRoute", "No direct offer");
            if (!raw.equals("null") && tryDirect(raw, peer, trace)) return;
        }
        String key = network.getString("key");
        ConnType type;
        switch (mode) {
            case "files":
                type = ConnType.FILE_TRANSFER;
                break;
            case "tunnel":
                type = ConnType.PORT_FORWARD;
                break;
            case "terminal":
                type = ConnType.TERMINAL;
                break;
            default:
                type = ConnType.DEFAULT_CONN;
        }
        RelayResponse reply;
        try (Wire signal = newWire()) {
            signal.connect(network.getString("rendezvous"), 21116, 4000);
            reply = Wire.requestRelay(signal, peer, key, type);
        }
        Wire relay = newWire();
        relay.connect(network.getString("relay"), 21117, 4000);
        relay.joinRelay(reply, peer, key, type);
        lanDirect = false;
        route("加密中继");
    }

    DesktopSession mapping(
            String path,
            JSONObject grant,
            PortForward destination,
            Tool handler,
            Listener listener) {
        DesktopSession child = new DesktopSession(account, target, "tunnel", handler, listener);
        new Thread(
                        () -> {
                            String reason = "映射已移除";
                            try {
                                if (isClosed() || !account.clientLock.attach(accessGeneration, child) || child.isClosed()) return;
                                child.connect(path, grant.getString("target"));
                                child.login(grant, destination);
                                while (!child.isClosed())
                                    child.handle(child.wire.readMessage(), null);
                            } catch (Exception e) {
                                if (!child.isClosed()) reason = e.getMessage();
                            } finally {
                                child.close();
                                account.clientLock.detach(child);
                                handler.close();
                                listener.ended("会话已结束".equals(child.endReason.get()) ? reason : child.endReason.get());
                            }
                        },
                        "meetdesk-mapping")
                .start();
        return child;
    }

    volatile boolean softwareDecode, trueColor, preferHdr;
    private boolean hdrDisplay;

    synchronized void setHdrDisplay(android.view.Display display) {
        boolean supports = false;
        android.view.Display.HdrCapabilities capabilities = display == null ? null : display.getHdrCapabilities();
        if (capabilities != null) {
            for (int type : capabilities.getSupportedHdrTypes())
                if (type == android.view.Display.HdrCapabilities.HDR_TYPE_HDR10) supports = true;
        }
        if (hdrDisplay == supports) return;
        hdrDisplay = supports;
        if (preferHdr && useSunshine && ready) requestStream();
    }

    synchronized void setPreferHdr(boolean enabled) {
        if (preferHdr == enabled) return;
        preferHdr = enabled;
        if (useSunshine && hdrDisplay) requestStream();
    }

    synchronized String hdrDecoder(int w, int h) {
        if (!preferHdr || !hdrDisplay) return null;
        return decoderFor(new MediaCodecList(MediaCodecList.REGULAR_CODECS), MediaFormat.MIMETYPE_VIDEO_HEVC,
                w, h, softwareDecode, MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10);
    }
    private volatile String decoderComponent = "", decoderNotice = "";
    private SupportedDecoding decoding = SupportedDecoding.getDefaultInstance();

    private static String decoderFor(MediaCodecList codecs, String mime, int w, int h, boolean software) {
        return decoderFor(codecs, mime, w, h, software, 0);
    }

    String high444Decoder(int w, int h) {
        return decoderFor(new MediaCodecList(MediaCodecList.REGULAR_CODECS), MediaFormat.MIMETYPE_VIDEO_AVC,
                w, h, softwareDecode, MediaCodecInfo.CodecProfileLevel.AVCProfileHigh444);
    }

    synchronized void setTrueColor(boolean enabled) {
        if (trueColor == enabled) return;
        trueColor = enabled;
        if (useSunshine) requestStream();
    }

    private static String decoderFor(MediaCodecList codecs, String mime, int w, int h, boolean software, int profile) {
        MediaFormat format = MediaFormat.createVideoFormat(mime, w, h);
        if (!software && profile == 0) return codecs.findDecoderForFormat(format);
        if (profile != 0) format.setInteger(MediaFormat.KEY_PROFILE, profile);
        for (MediaCodecInfo info : codecs.getCodecInfos()) {
            if (info.isEncoder()) continue;
            String name = info.getName();
            boolean softwareOnly = android.os.Build.VERSION.SDK_INT >= 29
                    ? info.isSoftwareOnly() : name.startsWith("OMX.google.") || name.startsWith("c2.android.");
            if ((software && !softwareOnly) || !java.util.Arrays.asList(info.getSupportedTypes()).contains(mime)) continue;
            MediaCodecInfo.CodecCapabilities caps = info.getCapabilitiesForType(mime);
            if (profile != 0) {
                boolean supported = false;
                for (MediaCodecInfo.CodecProfileLevel level : caps.profileLevels)
                    if (level.profile == profile) supported = true;
                if (!supported) continue;
            }
            if (caps.isFormatSupported(format)) return name;
        }
        return null;
    }

    private SupportedDecoding decoderAbilities(boolean software, int w, int h) {
        MediaCodecList codecs = new MediaCodecList(MediaCodecList.REGULAR_CODECS);
        boolean avc = decoderFor(codecs, MediaFormat.MIMETYPE_VIDEO_AVC, w, h, software) != null;
        boolean hevc = decoderFor(codecs, MediaFormat.MIMETYPE_VIDEO_HEVC, w, h, software) != null;
        boolean vp9 = decoderFor(codecs, MediaFormat.MIMETYPE_VIDEO_VP9, w, h, software) != null;
        boolean vp8 = decoderFor(codecs, MediaFormat.MIMETYPE_VIDEO_VP8, w, h, software) != null;
        return SupportedDecoding.newBuilder().setAbilityVp9(vp9 ? 1 : 0).setAbilityVp8(vp8 ? 1 : 0)
                .setAbilityH264(avc ? 1 : 0).setAbilityH265(hevc ? 1 : 0)
                .setPrefer(hevc ? SupportedDecoding.PreferCodec.H265 : avc ? SupportedDecoding.PreferCodec.H264
                        : vp9 ? SupportedDecoding.PreferCodec.VP9 : SupportedDecoding.PreferCodec.VP8).build();
    }

    synchronized boolean setSoftwareDecode(boolean enabled) {
        if (softwareDecode == enabled) return true;
        SupportedDecoding next = decoderAbilities(enabled, width > 0 ? width : 1920, height > 0 ? height : 1080);
        if (next.getAbilityVp9() + next.getAbilityVp8() + next.getAbilityH264() + next.getAbilityH265() == 0)
            return false;
        decoderNotice = "";
        softwareDecode = enabled;
        decoding = next;
        stopStream();
        releaseDecoder();
        configure(OptionMessage.newBuilder().setSupportedDecoding(next));
        requestStream();
        transmit(Message.newBuilder().setMisc(Misc.newBuilder().setRefreshVideo(true)).build());
        return true;
    }

    private void login(JSONObject grant, PortForward destination) throws Exception {
        Message challenge = Message.parseFrom(wire.read());
        if (!challenge.hasHash()) throw new IOException("主机未返回登录质询");
        Hash hash = challenge.getHash();
        MessageDigest digest = MessageDigest.getInstance("SHA-256");
        digest.update(grant.getString("secret").getBytes(StandardCharsets.UTF_8));
        digest.update(digest.digest(hash.getSaltBytes().toByteArray()));
        byte[] response = digest.digest(hash.getChallengeBytes().toByteArray());
        if (tool == null && !mode.equals("tunnel")) decoding = decoderAbilities(softwareDecode, 1920, 1080);
        OptionMessage options =
                OptionMessage.newBuilder()
                        .setDisableClipboardValue(2)
                        .setDisableAudio(muted || tool != null || mode.equals("tunnel")
                                ? OptionMessage.BoolOption.Yes : OptionMessage.BoolOption.No)
                        .setShowRemoteCursorValue(2)
                        .setCustomFps(rustDeskFps())
                        .setImageQuality(ImageQuality.NotSet)
                        .setCustomImageQuality(videoProfile.quality << 8)
                        .setSupportedDecoding(decoding)
                        .build();
        verification = new HostVerification(mode, expectedPlatform, target,
                grant.getString("target"), wire.encrypted());
        LoginRequest.Builder login =
                LoginRequest.newBuilder()
                        .setOption(options)
                        .setUsername(grant.getString("target"))
                        .setMyId(grant.getString("controller"))
                        .setMyName(android.os.Build.MODEL)
                        .setMyPlatform("Android")
                        .setVersion("1.4.7")
                        .setPassword(ByteString.copyFrom(response));
        switch (mode) {
            case "files":
                login.setFileTransfer(FileTransfer.getDefaultInstance());
                break;
            case "terminal":
                login.setTerminal(Terminal.newBuilder().setMeetdeskResume(true)
                        .setMeetdeskVerify(verification.terminal()));
                break;
            case "tunnel":
                login.setPortForward(destination);
                break;
        }
        wire.send(Message.newBuilder().setLoginRequest(login).build());
    }

    private synchronized void display(int left, int top, int w, int h) throws IOException {
        if (w < 1 || h < 1 || w > 16384 || h > 16384) throw new IOException("不支持的屏幕尺寸");
        boolean sizeChanged = w != width || h != height;
        if (wireless == null && softwareDecode && sizeChanged) {
            SupportedDecoding next = decoderAbilities(true, w, h);
            if (!next.equals(decoding)) {
                decoding = next;
                configure(OptionMessage.newBuilder().setSupportedDecoding(next));
            }
        }
        x = left;
        y = top;
        width = w;
        height = h;
        if (wireless == null && ready && sizeChanged && rustDeskBudgetKbps() > 0) configureVideo();
        ui.display(w, h);
        if (cursor != null) cursor.display(w, h, !embeddedCursor || streaming);
    }

    private void handle(Message msg, Surface surface) throws Exception {
        if (wireless != null && !msg.hasLoginResponse() && !msg.hasTestDelay()) {
            if (!ready) return;
            if (msg.hasVideoFrame()) {
                if (!wireless.acceptsFrame(msg.getVideoFrame().getDisplay())) return;
            } else if (!wireless.connected()
                    || !(msg.hasCursorData() || msg.hasCursorPosition() || msg.hasCursorId())) {
                handleWireless(msg);
                return;
            }
        }
        if (msg.hasLoginResponse()) {
            LoginResponse login = msg.getLoginResponse();
            if (!login.hasPeerInfo()) throw new IOException(login.getError());
            PeerInfo info = login.getPeerInfo();
            if (!verification.acceptLogin(info.getPlatform())) throw new IOException("主机登录验证响应与当前会话不符");
            wire.hostTimeout(); // Idle tools stay connected until the account lease ends.
            if (wireless != null) {
                updatePeer(info);
                wireless.begin(info, wire.encrypted(), virtualScreens, WirelessDisplay.owned(ownedDisplays));
                ready = true;
                ui.status("正在创建扩展屏…");
                wire.send(Message.newBuilder().setMisc(Misc.newBuilder().setToggleVirtualDisplay(
                        ToggleVirtualDisplay.newBuilder().setDisplay(0).setOn(true))).build());
                return;
            }
            if (tool != null) {
                ready = true;
                tool.connected(wire, info);
                if (verification.terminal()) ui.terminalAccepted(this);
                return;
            }
            if (info.getCurrentDisplay() < 0 || info.getCurrentDisplay() >= info.getDisplaysCount())
                throw new IOException("主机没有可用显示器");
            int previousFps = targetFps();
            updatePeer(info);
            currentDisplay = info.getCurrentDisplay();
            ui.screensChanged(false);
            DisplayInfo d = info.getDisplays(currentDisplay);
            embeddedCursor = d.getCursorEmbedded();
            display(d.getX(), d.getY(), d.getWidth(), d.getHeight());
            ready = true;
            if (rustDeskBudgetKbps() > 0) configureVideo();
            if (softwareDecode) configure(OptionMessage.newBuilder().setSupportedDecoding(decoding));
            updateDisplayFps(previousFps);
            updateLogonScreen(info.getMeetdeskLogonScreen());
            if (control && info.getPlatform().equalsIgnoreCase("windows")) {
                if (launchApp != null) {
                    if (info.getMeetdeskStartMenuSupported()) startMenuRequest(launchApp);
                    else ui.startMenu("{\"error\":\"此主机版本未提供应用目录\"}");
                    launchApp = null;
                }
                switch (launchShortcut) {
                    case 0:
                        shortcut(KeyEvent.newBuilder().setChr('e'), ControlKey.Meta);
                        break;
                    case 1:
                        shortcut(KeyEvent.newBuilder().setChr('i'), ControlKey.Meta);
                        break;
                    case 2:
                        shortcut(
                                KeyEvent.newBuilder().setControlKey(ControlKey.Escape),
                                ControlKey.Control,
                                ControlKey.Shift);
                        break;
                }
                launchShortcut = -1;
            }
            requestStream();
        } else if (ready && tool == null && msg.hasPeerInfo()) {
            updateTopology(msg.getPeerInfo());
        } else if (cursor != null && msg.hasCursorData()) {
            cursor.define(msg.getCursorData());
        } else if (cursor != null && msg.hasCursorId()) {
            cursor.select(msg.getCursorId());
        } else if (cursor != null && msg.hasCursorPosition() && width > 1 && height > 1) {
            CursorPosition pos = msg.getCursorPosition();
            cursor.position(
                    (float) (pos.getX() - x) / (width - 1),
                    (float) (pos.getY() - y) / (height - 1));
        } else if (control && msg.hasVoiceCallResponse()) {
            voiceResponse(msg.getVoiceCallResponse());
        } else if (control
                && msg.hasVoiceCallRequest()
                && !msg.getVoiceCallRequest().getIsConnect()) {
            synchronized (this) {
                if (voiceRequested()) {
                    stopMicrophone();
                    voiceStatus("被控端已关闭麦克风映射");
                }
            }
        } else if (control && clipboardEnabled && ready && msg.hasClipboard()) {
            receiveClipboard(msg.getClipboard());
        } else if (control && clipboardEnabled && ready && msg.hasMultiClipboards()) {
            for (Clipboard clip : msg.getMultiClipboards().getClipboardsList())
                if (clip.getFormat() == ClipboardFormat.Text) {
                    receiveClipboard(clip);
                    break;
                }
        } else if (msg.hasMisc()) {
            Misc misc = msg.getMisc();
            if (misc.hasMeetdeskLogonScreen()) {
                updateLogonScreen(misc.getMeetdeskLogonScreen());
                return;
            }
            if (misc.hasMeetdeskTerminalChallenge()) {
                String platform = misc.getMeetdeskTerminalChallenge();
                if (ready || !(tool instanceof TerminalTool) || !verification.challenge(platform))
                    throw new IOException("主机终端验证请求与当前会话不匹配");
                wire.setReadTimeout(60_000);
                lease.schedule(() -> {
                    if (!ready && !isClosed()) closeWithReason("终端验证超时", "verify", null);
                }, 60, TimeUnit.SECONDS);
                ui.terminalChallenge(this);
                return;
            }
            if (misc.hasPermissionInfo() && "Android".equalsIgnoreCase(peerInfo.getPlatform())) {
                PermissionInfo permission = misc.getPermissionInfo();
                if (permission.getPermission() == PermissionInfo.Permission.Keyboard
                        && hostPermission != permission.getEnabled()) {
                    synchronized (this) {
                        hostPermission = permission.getEnabled();
                        hostInputEnabled = hostPermission && !recovery.obscured();
                        if (!hostPermission) inputGeneration++;
                        if (hostInputEnabled) setNativeGamepad(nativeGamepad);
                    }
                    if (control) ui.status(hostPermission ? "被控端已允许输入" : "被控端已关闭远端输入");
                }
            }
            if (misc.hasMeetdeskStartMenuReply()) {
                startMenu.replied();
                ui.startMenu(misc.getMeetdeskStartMenuReply());
                return;
            }
            if (misc.hasMeetdeskMoonlightRelay()) {
                SunshineStream current = sunshine;
                if (current != null) current.relay.receive(misc.getMeetdeskMoonlightRelay());
                return;
            }
            if (misc.hasMeetdeskStreamOffer()) {
                acceptStream(misc.getMeetdeskStreamOffer());
                return;
            }
            if (misc.hasMeetdeskSecureDesktop() && secureDesktop != misc.getMeetdeskSecureDesktop()) {
                secureDesktop = misc.getMeetdeskSecureDesktop();
                if (secureDesktop && tool != null) tool.secureDesktop();
                if (startMenu.desktopChanged(secureDesktop, SystemClock.elapsedRealtime()))
                    ui.startMenu(StartMenuRequests.SECURE_REPLY);
                ui.kernelChanged();
                if (secureDesktop) {
                    pictureTiming.cancel();
                    stopStream();
                    streamIssue = "Windows 安全桌面 · 由 RustDesk 显示";
                } else {
                    streamIssue = "";
                    requestStream();
                }
            }
            if (ready && tool == null && msg.getMisc().hasAudioFormat()) {
                AudioFormat format = msg.getMisc().getAudioFormat();
                audio.format(format.getSampleRate(), format.getChannels());
            }
            if (msg.getMisc().hasBackNotification()) {
                BackNotification back = msg.getMisc().getBackNotification();
                if (back.hasBlockInputState()) {
                    switch (back.getBlockInputState()) {
                        case BlkOnSucceeded:
                            blockedInput = true;
                            break;
                        case BlkOffSucceeded:
                            blockedInput = false;
                            break;
                        default:
                            ui.status("被控端未能更改本地输入状态");
                            break;
                    }
                }
            }
            if (msg.getMisc().hasCloseReason()) {
                String reason = msg.getMisc().getCloseReason();
                closeWithReason(reason.isEmpty() ? "主机已结束会话" : reason, "peer", null);
                return;
            }
            if (msg.getMisc().hasSwitchDisplay()) {
                switchDisplay(msg.getMisc().getSwitchDisplay());
            }
        } else if (tool == null && msg.hasMessageBox()) {
            MessageBox box = msg.getMessageBox();
            switch (box.getMsgtype()) {
                case "meetdesk-virtual-display-error":
                    ui.displayError(box.getText());
                    return;
                case "meetdesk-super-on":
                    privacy = true;
                    break;
                case "meetdesk-super-off":
                    privacy = false;
                    break;
                case "meetdesk-display-updated":
                    try {
                        ownedDisplays = new JSONObject(box.getTitle());
                    } catch (JSONException ignored) {
                        ownedDisplays = new JSONObject();
                    }
                    extended = true;
                    break;
                case "meetdesk-displays-removed":
                    ownedDisplays = new JSONObject();
                    extended = false;
                    break;
            }
            if (box.getMsgtype().equals("meetdesk-mute-updated") || box.getMsgtype().equals("meetdesk-mute-error")) {
                hostMuted = Boolean.parseBoolean(box.getTitle());
                String message = box.getMsgtype().equals("meetdesk-mute-error") ? box.getText()
                        : hostMuted ? "被控端已静音" : "已结束本次会话的被控端静音";
                ui.hostMuteResult(message);
                return;
            }
            if (!box.getText().isEmpty()) ui.status(box.getText());
        } else if (msg.hasTestDelay() && !msg.getTestDelay().getFromClient()) {
            rtt = msg.getTestDelay().getLastDelay();
            wire.send(msg);
        } else if (tool != null && ready) {
            tool.handle(msg);
        } else if (msg.hasAudioFrame() && ready && tool == null) {
            if (!muted) audio.frame(msg.getAudioFrame().getData());
        } else if (msg.hasVideoFrame() && ready) {
            VideoFrame video = msg.getVideoFrame();
            if (recovery.missing() || video.getDisplay() != currentDisplay) return;
            EncodedVideoFrames frames;
            String mime;
            if (video.hasH265S()) {
                mime = MediaFormat.MIMETYPE_VIDEO_HEVC;
                frames = video.getH265S();
            } else if (video.hasH264S()) {
                mime = MediaFormat.MIMETYPE_VIDEO_AVC;
                frames = video.getH264S();
            } else if (video.hasVp8S()) {
                mime = MediaFormat.MIMETYPE_VIDEO_VP8;
                frames = video.getVp8S();
            } else if (video.hasVp9S()) {
                mime = MediaFormat.MIMETYPE_VIDEO_VP9;
                frames = video.getVp9S();
            } else {
                throw new IOException("主机未提供支持的视频格式");
            }
            for (EncodedVideoFrame frame : frames.getFramesList()) {
                synchronized (this) {
                    if (streaming || isClosed() || decoderSource != null) return;
                    if (softwareDecode && ((video.hasH265S() && decoding.getAbilityH265() == 0)
                            || (video.hasH264S() && decoding.getAbilityH264() == 0)
                            || (video.hasVp8S() && decoding.getAbilityVp8() == 0)
                            || (video.hasVp9S() && decoding.getAbilityVp9() == 0))) {
                        if (decoderNotice.isEmpty()) {
                            decoderNotice = "软件解码器不支持当前 " + width + " × " + height + " " + mime
                                    + "，可切换自动解码或降低远端分辨率";
                            ui.status(decoderNotice);
                        }
                        return;
                    }
                    if (decoder == null && !frame.getKey()) continue;
                    if (!decode(mime, frame.getData().asReadOnlyByteBuffer(), frame.getKey(),
                            frame.getPts() * 1000, width, height, null)) return;
                }
            }
        }
    }

    private void handleWireless(Message msg) throws Exception {
        int select = -1;
        if (msg.hasPeerInfo()) {
            peerInfo = withDisplayList(peerInfo, msg.getPeerInfo());
            displayCount = peerInfo.getDisplaysCount();
            select = wireless.layout(peerInfo);
        } else if (msg.hasMessageBox()) {
            MessageBox box = msg.getMessageBox();
            switch (box.getMsgtype()) {
                case "meetdesk-display-updated":
                    select = wireless.created(WirelessDisplay.owned(new JSONObject(box.getTitle())));
                    break;
                case "meetdesk-virtual-display-error":
                    throw new IOException(box.getText().isEmpty() ? "电脑无法创建扩展屏" : box.getText());
                case "meetdesk-displays-removed":
                    throw new IOException("电脑已移除扩展屏");
            }
        } else if (msg.hasMisc()) {
            Misc misc = msg.getMisc();
            if (misc.hasCloseReason()) throw new IOException("电脑已断开无线副屏");
            if (misc.getMeetdeskSecureDesktop()) throw new IOException("电脑已进入安全桌面");
            if (misc.hasPermissionInfo()
                    && misc.getPermissionInfo().getPermission() == PermissionInfo.Permission.Keyboard
                    && !misc.getPermissionInfo().getEnabled()) throw new IOException("电脑未允许副屏触控");
            if (misc.hasSwitchDisplay() && wireless.confirm(misc.getSwitchDisplay())) {
                SwitchDisplay selected = misc.getSwitchDisplay();
                currentDisplay = selected.getDisplay();
                embeddedCursor = selected.getCursorEmbedded();
                display(selected.getX(), selected.getY(), selected.getWidth(), selected.getHeight());
                ui.status("正在等待副屏画面…");
            }
        }
        if (select >= 0 && !isClosed()) {
            ui.status("正在切换到新建的扩展屏…");
            requestDisplay(select);
        } else if (wireless.acceptsFrame(currentDisplay)) {
            moveWirelessDisplay(wireless.panel());
        }
    }

    private synchronized void moveWirelessDisplay(DisplayInfo panel) {
        if (x == panel.getX() && y == panel.getY()) return;
        inputGeneration++;
        x = panel.getX();
        y = panel.getY();
        // Coordinates on the former desktop rectangle no longer belong to us.
        wirelessTouch(MeetDeskTouch.Phase.CANCEL, contactX, contactY);
        if (cursor != null) cursor.resetPosition();
    }

    synchronized void wirelessTouch(MeetDeskTouch.Phase phase, float u, float v) {
        if (wireless == null || !wireless.connected() || !hostInputEnabled || isClosed()) return;
        boolean down = phase == MeetDeskTouch.Phase.DOWN;
        if (!down && !wirelessContact) return;
        wirelessContact = down || phase == MeetDeskTouch.Phase.MOVE;
        contactX = u;
        contactY = v;
        if (supportsScreenTouch()) desktopTouch(phase, u, v);
        else if (wirelessContact) {
            pointer(0, u, v);
            if (down) pointer(9, u, v);
        } else pointer(10, u, v);
    }

    private void confirmWireless() {
        try {
            lease.execute(() -> {
                if (isClosed()) return;
                try {
                    wireless.firstFrame(account);
                    if (isClosed() || !wireless.connected()) return;
                    hostInputEnabled = true;
                    ui.firstFrame();
                } catch (Exception failure) {
                    closeWithReason("无线副屏邀请已失效", "wireless", failure);
                }
            });
        } catch (RejectedExecutionException closed) {
            // Session teardown already canceled the pending acceptance.
        }
    }

    private boolean decode(
            String mime,
            ByteBuffer payload,
            boolean key,
            long pts,
            int w,
            int h,
            SunshineStream source)
            throws IOException {
        int color = key && MediaFormat.MIMETYPE_VIDEO_VP9.equals(mime)
                ? Vp9Color.read(payload) : Vp9Color.UNKNOWN;
        if (decoder != null
                && (decoderWidth != w
                        || decoderHeight != h
                        || !mime.equals(decoderMime)
                        || (color != Vp9Color.UNKNOWN && color != vp9Color)))
            releaseDecoder();
        if (decoder == null) {
            if (!key) return false;
            MediaFormat format = MediaFormat.createVideoFormat(mime, w, h);
            vp9Color = color;
            Vp9Color.apply(format, color);
            boolean hevc = MediaFormat.MIMETYPE_VIDEO_HEVC.equals(mime);
            if ((hevc || MediaFormat.MIMETYPE_VIDEO_AVC.equals(mime))
                    && !codecParameters(format, payload, hevc)) return false;
            format.setInteger(MediaFormat.KEY_FRAME_RATE, source == null ? rustDeskFps() : targetFps());
            if (source != null && source.stream10bit) {
                if (source.hdrDecoder == null) throw new IOException("本机缺少 HEVC HDR10 解码器");
                format.setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10);
                decoder = MediaCodec.createByCodecName(source.hdrDecoder);
            } else if (source != null && source.stream444) {
                if (source.high444Decoder == null) throw new IOException("解码器不支持 H.264 High 4:4:4");
                format.setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AVCProfileHigh444);
                decoder = MediaCodec.createByCodecName(source.high444Decoder);
            } else if (softwareDecode) {
                String name = decoderFor(new MediaCodecList(MediaCodecList.REGULAR_CODECS), mime, w, h, true);
                if (name == null) throw new IOException("软件解码器不支持 " + mime + " " + w + " × " + h);
                decoder = MediaCodec.createByCodecName(name);
            } else {
                if (source != null) decoder = source.takeDecoder(mime);
                else if (fallbackDecoder != null) {
                    decoder = fallbackDecoder.take(mime);
                    discardFallback();
                }
                if (decoder == null) decoder = MediaCodec.createDecoderByType(mime);
            }
            format.setInteger(MediaFormat.KEY_PRIORITY, 0);
            if (android.os.Build.VERSION.SDK_INT >= 30
                    && decoder.getCodecInfo()
                            .getCapabilitiesForType(mime)
                            .isFeatureSupported(
                                    android.media.MediaCodecInfo.CodecCapabilities
                                            .FEATURE_LowLatency))
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1);
            decoderSource = source;
            decoder.configure(format, videoSurface, null, 0);
            decoderWidth = w;
            decoderHeight = h;
            decoderMime = mime;
            decoder.setOnFrameRenderedListener(
                    (codec, presentationUs, time) -> {
                        if (codec != decoder || isClosed()) return;
                        if (recovery.obscured()) displayRendered(codec);
                        if (rendered.incrementAndGet() == 1) {
                            if (wireless == null) ui.firstFrame();
                            else confirmWireless();
                        }
                    }, main);
            decoder.start();
            if (source == null) fallbackMime = mime;
            decoderComponent = decoder.getName();
            decoderNotice = "";
            MediaCodec running = decoder;
            stopOutput = false;
            outputThread = new Thread(() -> render(running, source), "meetdesk-video-output");
            outputThread.start();
        }
        MediaCodec active = decoder;
        int index = DecoderInput.await(this,
                () -> !isClosed() && decoder == active && (source == null || sunshine == source),
                () -> {
                    if (decodeError != null) throw decodeError;
                    return active.dequeueInputBuffer(1000);
                },
                () -> source == null && streamStarting());
        if (index == DecoderInput.CANCELLED || isClosed()) return false;
        if (index == DecoderInput.TIMEOUT) {
            if (source != null) throw new IOException("等待解码输入缓冲区超时");
            // A missing reference frame invalidates subsequent delta frames.
            releaseDecoder();
            transmit(Message.newBuilder().setMisc(Misc.newBuilder().setRefreshVideo(true)).build());
            return false;
        }
        ByteBuffer buffer = decoder.getInputBuffer(index);
        int length = payload.remaining();
        if (buffer == null || length > buffer.capacity()) throw new IOException("解码缓冲区不足");
        buffer.put(payload);
        if (!sampling) previousFrames = rendered.get();
        decoderTiming.submit(pts, System.nanoTime());
        decoder.queueInputBuffer(index, 0, length, pts, 0);
        if (!sampling) {
            // Count the first queued frame even if the desktop then stays still.
            sampling = true;
            sampleStart = android.os.SystemClock.elapsedRealtime();
            previousInputFrames = inputFrames;
            previousBytes = videoBytes;
            main.postDelayed(sampleVideo, 2000);
        }
        videoBytes += length;
        inputFrames++;
        return true;
    }

    void gamepadsReady(SunshineStream source) {
        if (sunshine == source && !isClosed()) ui.gamepadsReady();
    }

    private synchronized void requestStream() {
        portRetries = 0;
        requestStreamOffer();
    }

    private android.util.Size streamSize() {
        return streamSize(videoProfile);
    }

    private android.util.Size streamSize(VideoProfile profile) {
        int longest = profile.longEdge;
        double scale = Math.min(1, Math.min((double) longest / Math.max(width, height),
                Math.sqrt(3840.0 * 2160 / ((double) width * height))));
        return new android.util.Size(Math.max(2, (int) (width * scale) & ~1),
                Math.max(2, (int) (height * scale) & ~1));
    }

    private void requestStreamOffer() {
        streamFailed = false;
        stopStream();
        if (!useSunshine || !streamStartRequirement().isEmpty()) return;
        android.util.Size size = streamSize();
        boolean requestHdr = decoding.getAbilityH265() != 0
                && hdrDecoder(size.getWidth(), size.getHeight()) != null;
        requestedGamepad = needsGamepad();
        int round = ++streamRound;
        streamIssue = "正在启动 Sunshine";
        // Allow the host its 40-second startup deadline plus transit time.
        pendingOfferTimeout = () -> {
            synchronized (this) {
                if (round != streamRound || pendingOfferTimeout == null || isClosed()) return;
                pendingOfferTimeout = null;
                streamUpdates.cancel();
                streamFailure("等待 Sunshine 串流授权超时");
            }
        };
        main.postDelayed(pendingOfferTimeout, 42000);
        ui.kernelChanged();
        transmitStreamUpdate(streamRequest(round, currentDisplay, requestHdr, requestedGamepad, control));
    }

    static Message streamRequest(int round, int display, boolean hdr, boolean gamepad, boolean control) {
        MeetdeskStreamRequest.Builder request = MeetdeskStreamRequest.newBuilder()
                .setId(round)
                .setDisplay(display)
                .setHdr(hdr)
                .setBatchVideo(true)
                .setH264Only444(true)
                .setGamepad(gamepad)
                .setTouchscreen(control);
        return Message.newBuilder().setMisc(Misc.newBuilder().setMeetdeskEmbeddedRequest(request)).build();
    }

    // A profile is a complete snapshot and can only follow an accepted offer.
    // Never coalesce activation/deactivation: the host refreshes RustDesk on active -> zero.
    static final class StreamUpdates {
        private final AtomicReference<Object> queued = new AtomicReference<>();

        private final AtomicReference<Object> desktopRates = new AtomicReference<>();

        static boolean needsInitialProfile(boolean covered, int launchFps, int launchKbps,
                int currentFps, int currentKbps) {
            return covered || launchFps != currentFps || launchKbps != currentKbps;
        }

        java.util.function.BooleanSupplier enqueue() {
            return replace(queued);
        }

        // The RustDesk fallback keeps its latest rates even if Sunshine stops.
        java.util.function.BooleanSupplier enqueueDesktopRates() {
            return replace(desktopRates);
        }

        private static java.util.function.BooleanSupplier replace(AtomicReference<Object> slot) {
            Object ticket = new Object();
            slot.set(ticket);
            return () -> slot.compareAndSet(ticket, null);
        }

        void cancel() {
            queued.set(null);
        }
    }

    private void transmitStreamUpdate(Message update) {
        java.util.function.BooleanSupplier current = streamUpdates.enqueue();
        transmit(() -> {
            if (current.getAsBoolean()) wire.send(update);
        });
    }

    private void discardFallback() {
        if (fallbackDecoder != null) fallbackDecoder.close();
        fallbackDecoder = null;
    }

    private synchronized boolean stopStream() {
        fallbackRefresh.set(null);
        discardFallback();
        streamUpdates.cancel();
        main.removeCallbacks(expirePause);
        pausedStream = null;
        clearStreamDeadline();
        clearOfferTimeout();
        waitingForDisplayMode = false;
        main.removeCallbacks(resumeAfterResolutionChange);
        main.removeCallbacks(verifyStreamSize);
        liveStreamSize = null;
        resizingStream = false;
        SunshineStream old = sunshine;
        sunshine = null;
        if (old != null) old.close();
        // The new decoder can be primed without having output a picture yet.
        boolean refreshFallback = !streaming && decoderSource != null;
        if (refreshFallback) {
            // The fallback decoder was discarded before the active notification.
            transmit(Message.newBuilder().setMisc(Misc.newBuilder().setRefreshVideo(true)).build());
            releaseDecoder();
        }
        if (streaming) {
            streaming = false;
            if (!isClosed()) ui.status(route + " · RustDesk · 等待视频帧");
            ui.fps(surfaceFps());
            ui.kernelChanged();
            if (cursor != null) cursor.display(width, height, !embeddedCursor);
            // The reader takes the session lock before decoding, so the host can
            // already send a keyframe while the old Surface owner shuts down.
            transmit(
                    Message.newBuilder()
                            .setMisc(Misc.newBuilder().setMeetdeskEmbeddedActive(0))
                            .build());
            if (!useSunshine && !softwareDecode && !isClosed() && !fallbackMime.isEmpty()) {
                fallbackDecoder = DecoderPreparation.allocateDecoder(fallbackMime);
                // A late timeout must only retire this particular allocation.
                main.postDelayed(fallbackDecoder::close, 2000);
            }
            releaseDecoder();
        }
        return refreshFallback;
    }

    synchronized boolean kernelSelected(boolean sunshineRequested) {
        return sunshineRequested ? streaming : !useSunshine;
    }

    synchronized void selectKernel(boolean enabled) {
        // A manual connection attempt while on fallback also serves as a retry.
        if (kernelSelected(enabled) || (enabled && streamStarting())) return;
        if (enabled && !streamStartRequirement().isEmpty()) return;
        pictureTiming.select(enabled, streaming, SystemClock.uptimeMillis());
        useSunshine = enabled;
        if (enabled) {
            fallbackRefresh.set(null);
            discardFallback();
        }
        streamIssue = "";
        boolean hdr = preferHdr && hdrDisplay;
        if (!enabled) {
            boolean switching = streaming;
            PausedStream paused = streaming && sunshine != null && !sunshine.ended()
                    ? new PausedStream(sunshine.handshake, currentDisplay, hdr, SystemClock.elapsedRealtime())
                    : null;
            stopStream();
            if (switching && !isClosed()) {
                // Deactivation normally produces a keyframe. A still desktop may
                // never send another picture if that first one is missing.
                Object ticket = new Object();
                fallbackRefresh.set(ticket);
                main.postDelayed(() -> {
                    synchronized (this) {
                        if (fallbackRefresh.compareAndSet(ticket, null) && !isClosed() && !useSunshine) {
                            transmit(Message.newBuilder().setMisc(Misc.newBuilder().setRefreshVideo(true)).build());
                        }
                    }
                }, 1000);
            }
            pausedStream = paused;
            if (paused != null) main.postDelayed(expirePause, PausedStream.LIFETIME_MS);
            return;
        }
        SunshineStream.Handshake resumed = pausedStream != null && (!needsGamepad() || requestedGamepad)
                ? pausedStream.resume(streamRound, currentDisplay, hdr, SystemClock.elapsedRealtime()) : null;
        main.removeCallbacks(expirePause);
        pausedStream = null;
        if (resumed == null) {
            requestStream();
            return;
        }
        portRetries = 0;
        streamIssue = "正在恢复 Sunshine";
        startMoonlight(resumed, true);
        ui.kernelChanged();
    }

    private synchronized void acceptStream(MeetdeskStreamOffer offer) {
        if (pendingOfferTimeout == null || offer.getId() != streamRound
                || !useSunshine
                || secureDesktop
                || isClosed()
                || sunshine != null) return;
        clearOfferTimeout();
        try {
            startMoonlight(new SunshineStream.Handshake(offer), false);
        } catch (Exception e) {
            streamFailure(e.getMessage());
        }
    }

    private void startMoonlight(SunshineStream.Handshake handshake, boolean resume) {
        try {
            int bitrate = bitrateKbps();
            android.util.Size size = streamSize();
            SunshineStream next =
                    new SunshineStream(this, wire, handshake, size.getWidth(), size.getHeight(), targetFps(), bitrate, decoding.getAbilityH265() != 0);
            sunshine = next;
            streamDeadline = new StreamDeadline(resume, () -> {
                synchronized (this) {
                    if (sunshine != next || streaming || isClosed()) return;
                    streamEnded(next, "Sunshine 连接超时，未收到首帧");
                }
            });
            main.postDelayed(streamDeadline, streamDeadline.delayMillis());
            next.start();
        } catch (SocketException e) {
            // A port available to Sunshine on the host can be reserved on Android.
            // Each fresh offer chooses a new set of loopback ports on both sides.
            if (portRetries < 2) {
                portRetries++;
                requestStreamOffer();
            } else {
                streamFailure(e.getMessage());
            }
        } catch (Exception | LinkageError e) {
            if (resume) requestStream();
            else streamFailure(e.getMessage());
        }
    }

    synchronized boolean canRetryStream() {
        return streamFailed && useSunshine && streamStartRequirement().isEmpty();
    }

    synchronized void retryFailedStream() {
        if (canRetryStream()) requestStream();
    }

    private void streamFailure(String reason) {
        pictureTiming.cancel();
        streamFailed = true;
        streamIssue = reason == null || reason.isEmpty() ? "Sunshine 未连接" : reason;
        android.util.Log.i("MeetDeskVideo", "Sunshine: " + streamIssue);
        ui.kernelChanged();
    }

    synchronized boolean streamFrame(
            SunshineStream source, ByteBuffer data, long pts, boolean key, boolean hevc, int w, int h) {
        if (sunshine != source || source.ended() || isClosed() || w < 2 || h < 2 || w > 4096 || h > 4096)
            return false;
        try {
            if (decoderSource != source) {
                if (!key) return false;
                releaseDecoder();
            }
            // Moonlight's setup dimensions describe the original RTSP negotiation.
            // Keep decoding the old format until an IDR can initialize the resized decoder.
            if (liveStreamSize != null) {
                if (!key && decoder == null) return false;
                w = key ? liveStreamSize.getWidth() : decoderWidth;
                h = key ? liveStreamSize.getHeight() : decoderHeight;
            }
            if (!decode(
                    hevc ? MediaFormat.MIMETYPE_VIDEO_HEVC : MediaFormat.MIMETYPE_VIDEO_AVC,
                    data,
                    key,
                    pts,
                    w,
                    h,
                    source)) return false;
            return true;
        } catch (Exception e) {
            source.decoderFailed(e);
            releaseDecoder();
            return false;
        }
    }

    private synchronized void streamPictureReady(MediaCodec codec, SunshineStream source) {
        if (isClosed() || streaming || codec != decoder || decoderSource != source
                || sunshine != source || source.ended() || decodeError != null) return;
        clearStreamDeadline();
        streaming = true;
        ui.status(route + " · Sunshine " + codecName() + " · 等待视频采样");
        ui.fps(surfaceFps());
        if (cursor != null) cursor.display(width, height, true);
        streamIssue = "";
        transmit(
                Message.newBuilder()
                        .setMisc(Misc.newBuilder().setMeetdeskEmbeddedActive(streamRound))
                        .build());
        if (StreamUpdates.needsInitialProfile(videoCovered, source.fps, source.bitrate,
                targetFps(), bitrateKbps())) updateLiveRates();
        ui.kernelChanged();
    }

    synchronized void streamEnded(SunshineStream source, String reason) {
        if (sunshine != source) return;
        boolean retry = (streamDeadline != null && streamDeadline.resume)
                || (resizingStream && !hasRequestedSize());
        boolean refreshed = stopStream();
        if (retry && !isClosed()) {
            requestStream();
            return;
        }
        if (!isClosed()) {
            streamFailure(reason);
            if (!refreshed) transmit(Message.newBuilder().setMisc(Misc.newBuilder().setRefreshVideo(true)).build());
        }
    }

    // AVC uses separate SPS/PPS buffers. HEVC takes VPS, SPS and PPS in a single buffer.
    private static boolean codecParameters(MediaFormat format, ByteBuffer packet, boolean hevc) {
        ByteBuffer[] sets = new ByteBuffer[hevc ? 3 : 2];
        ByteBuffer data = packet.slice();
        int payload = -1, zeros = 0;
        for (int i = 0; i <= data.limit(); i++) {
            int value = i == data.limit() ? -1 : data.get(i) & 255;
            if (value == 0) {
                zeros++;
                continue;
            }
            if (value == -1 || (value == 1 && zeros >= 2)) {
                int end = i - zeros;
                if (payload >= 0 && payload < end) {
                    int slot =
                            hevc
                                    ? ((data.get(payload) & 0x7e) >> 1) - 32
                                    : (data.get(payload) & 31) - 7;
                    if (slot >= 0 && slot < sets.length) {
                        ByteBuffer csd = ByteBuffer.allocate(4 + end - payload);
                        csd.putInt(1);
                        ByteBuffer nal = data.duplicate();
                        nal.position(payload);
                        nal.limit(end);
                        csd.put(nal);
                        csd.flip();
                        sets[slot] = csd;
                        if (sets[0] != null && sets[1] != null && (!hevc || sets[2] != null)) {
                            if (hevc) {
                                ByteBuffer all =
                                        ByteBuffer.allocate(
                                                sets[0].remaining()
                                                        + sets[1].remaining()
                                                        + sets[2].remaining());
                                for (ByteBuffer set : sets) all.put(set);
                                all.flip();
                                format.setByteBuffer("csd-0", all);
                            } else {
                                format.setByteBuffer("csd-0", sets[0]);
                                format.setByteBuffer("csd-1", sets[1]);
                            }
                            return true;
                        }
                    }
                }
                payload = i + 1;
            }
            zeros = 0;
        }
        return false;
    }

    private void render(MediaCodec codec, SunshineStream source) {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        FramePacing pacing = new FramePacing(control);
        boolean firstPicture = true;
        try {
            while (!stopOutput && !isClosed()) {
                int fps = source == null ? rustDeskFps() : targetFps();
                // MediaCodec wakes this wait when a frame is ready. Bound idle waits so
                // changing decoders can still join the output thread promptly.
                long waitUs = Math.min(32_000, Math.max(10_000, 500_000 / fps));
                int index = codec.dequeueOutputBuffer(info, waitUs);
                if (index == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    MediaFormat format = codec.getOutputFormat();
                    int w = format.getInteger(MediaFormat.KEY_WIDTH);
                    int h = format.getInteger(MediaFormat.KEY_HEIGHT);
                    if (format.containsKey("crop-left") && format.containsKey("crop-right")
                            && format.containsKey("crop-top") && format.containsKey("crop-bottom")) {
                        int visibleWidth = format.getInteger("crop-right") - format.getInteger("crop-left") + 1;
                        int visibleHeight = format.getInteger("crop-bottom") - format.getInteger("crop-top") + 1;
                        if (visibleWidth > 0 && visibleWidth <= w && visibleHeight > 0 && visibleHeight <= h) {
                            w = visibleWidth;
                            h = visibleHeight;
                        }
                    }
                    outputSize = w + " × " + h;
                    if (source != null && source.stream10bit)
                        source.outputTransfer = format.containsKey(MediaFormat.KEY_COLOR_TRANSFER)
                                ? format.getInteger(MediaFormat.KEY_COLOR_TRANSFER) : 0;
                }
                if (index < 0) continue;
                if ((info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                        || (info.size == 0 && (info.flags & MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0)) {
                    codec.releaseOutputBuffer(index, false);
                    continue;
                }
                long now = System.nanoTime();
                long scheduled = pacing.schedule(info.presentationTimeUs, now, fps,
                        lanDirect && source != null);
                codec.releaseOutputBuffer(index, scheduled);
                if (source != null) source.pictureDecoded();
                if (firstPicture) {
                    firstPicture = false;
                    if (!stopOutput) {
                        if (source == null) fallbackRefresh.set(null);
                        pictureTiming.submit(source != null, SystemClock.uptimeMillis());
                    }
                    if (source != null) {
                        // releaseDecoder joins this thread under the session lock.
                        main.post(() -> streamPictureReady(codec, source));
                    }
                }
                decoderTiming.output(info.presentationTimeUs, now, scheduled);
            }
        } catch (RuntimeException e) {
            if (!stopOutput && !isClosed()) {
                decodeError = e;
                if (source != null) source.decoderFailed(e);
                else if (wire != null) wire.close();
            }
        }
    }

    private String codecName() {
        String mime = decoderMime;
        return mime.isEmpty() ? "" : mime.substring("video/".length());
    }

    private synchronized void releaseDecoder() {
        decoderSource = null;
        stopOutput = true;
        boolean interrupted = false;
        while (outputThread != null && outputThread.isAlive()) {
            try {
                outputThread.join();
            } catch (InterruptedException e) {
                interrupted = true;
            }
        }
        outputThread = null;
        main.removeCallbacks(sampleVideo);
        sampling = false;
        measuredVideo = "等待视频采样";
        decoderTiming.reset();
        outputSize = "";
        decoderMime = "";
        decoderComponent = "";
        if (decoder != null) {
            decoder.release();
            decoder = null;
        }
        decodeError = null;
        if (interrupted) Thread.currentThread().interrupt();
    }

    void pointer(int mask, float u, float v) {
        pointer(mask, u, v, 0);
    }

    void pointer(int mask, float u, float v, int meta) {
        // The low three protocol bits identify the action. A button press can
        // select another field while a paced multiline send is in progress.
        if ((mask & 7) == 1) cancelText();
        if (!hostInputEnabled && (mask & 7) != 2) return;
        if (mask == 0 && cursor != null && ready) cursor.position(u, v);
        mouse(mask, x + Math.round(u * (width - 1)), y + Math.round(v * (height - 1)), meta);
    }

    void relativeMouse(int dx, int dy, int meta) {
        mouse(5, dx, dy, meta);
    }

    void scroll(int horizontal, int vertical, boolean precise, int meta) {
        mouse(precise ? 4 : 3, horizontal, vertical, meta);
    }

    private void mouse(int mask, int x, int y, int meta) {
        MouseEvent.Builder event = MouseEvent.newBuilder().setMask(mask).setX(x).setY(y);
        int modifiers = android.view.KeyEvent.normalizeMetaState(meta);
        if ((modifiers & android.view.KeyEvent.META_CTRL_ON) != 0) event.addModifiers(ControlKey.Control);
        if ((modifiers & android.view.KeyEvent.META_SHIFT_ON) != 0) event.addModifiers(ControlKey.Shift);
        if ((modifiers & android.view.KeyEvent.META_ALT_ON) != 0) event.addModifiers(ControlKey.Alt);
        if ((modifiers & android.view.KeyEvent.META_META_ON) != 0) event.addModifiers(ControlKey.Meta);
        send(Message.newBuilder().setMouseEvent(event).build());
    }

    static Message powerRequest(boolean shutdown) {
        Misc.Builder power = Misc.newBuilder();
        if (shutdown) power.setMeetdeskShutdown(true);
        else power.setRestartRemoteDevice(true);
        return Message.newBuilder().setMisc(power).build();
    }

    void shutDownHost() {
        send(powerRequest(true));
    }

    void restartHost() {
        send(powerRequest(false));
    }

    void key(ControlKey key) {
        send(
                Message.newBuilder()
                        .setKeyEvent(KeyEvent.newBuilder().setControlKey(key).setPress(true))
                        .build());
    }

    void keyboard(KeyEvent event) {
        send(Message.newBuilder().setKeyEvent(event).build());
    }

    private void receiveClipboard(Clipboard clip) {
        if (clip.getFormat() != ClipboardFormat.Text) return;
        try {
            ui.clipboard(
                    new String(
                            ToolData.decode(clip.getContent(), clip.getCompress()),
                            StandardCharsets.UTF_8));
        } catch (IOException ignored) {
            // Skip malformed or oversized clipboard updates without interrupting video.
        }
    }

    void shareClipboard(boolean enabled) {
        clipboardEnabled = enabled;
        configure(
                OptionMessage.newBuilder()
                        .setDisableClipboard(
                                enabled
                                        ? OptionMessage.BoolOption.No
                                        : OptionMessage.BoolOption.Yes));
    }

    void clipboard(String value) {
        if (!clipboardEnabled || value.length() > 1024 * 1024) return;
        send(
                Message.newBuilder()
                        .setClipboard(
                                Clipboard.newBuilder()
                                        .setFormat(ClipboardFormat.Text)
                                        .setContent(ByteString.copyFromUtf8(value)))
                        .build());
    }

    static boolean guardedLogin(PeerInfo info) {
        String platform = info.getPlatform();
        if (!"windows".equalsIgnoreCase(platform) && !"mac os".equalsIgnoreCase(platform)
                && !"macos".equalsIgnoreCase(platform)) return false;
        return versionAtLeast(info.getVersion(), 1, 5, 1);
    }

    static boolean versionAtLeast(String value, int majorMin, int minorMin, int patchMin) {
        String[] version = value.split("[.-]", 4);
        if (version.length < 3) return false;
        try {
            int major = Integer.parseInt(version[0]), minor = Integer.parseInt(version[1]);
            int patch = Integer.parseInt(version[2]);
            return major > majorMin || (major == majorMin && (minor > minorMin || (minor == minorMin && patch >= patchMin)));
        } catch (NumberFormatException invalid) { return false; }
    }

    byte[] hostKey() { return wire.hostKey(); }

    private void updateLogonScreen(boolean locked) {
        if (!ready || !control || tool != null || wireless != null || logonScreen == locked) return;
        logonScreen = locked;
        ui.logonScreen(this);
    }

    boolean supportsUnlock() {
        return wireless == null && ready && control && tool == null && hostPermission && hostInputEnabled && !isClosed()
                && guardedLogin(peerInfo) && verification.desktop(peerInfo.getPlatform());
    }

    boolean waitingForPassword() {
        return !isClosed() && !ready && verification != null && verification.waiting();
    }

    // Terminal verification precedes ready. Keep reading lease and test-delay
    // messages on the reader thread while the user authenticates.
    void replyHostPassword(HostPassword.Access access) {
        boolean terminal = "terminal".equals(mode);
        if (terminal ? !waitingForPassword() || !verification.queue() : access == null || !supportsUnlock()) {
            if (access != null) access.cancel();
            return;
        }
        try {
            inputs.execute(() -> {
                boolean sent = false;
                try {
                    // A fast LoginResponse can race the writer returning from flush.
                    synchronized (verification) {
                        sent = wire.sendHostPassword(this, terminal, access, () -> terminal
                                ? !isClosed() && !ready && verification.queued() : supportsUnlock());
                        if (terminal && sent && access != null) verification.sent();
                    }
                } catch (java.security.GeneralSecurityException | RuntimeException invalid) {
                    // Do not propagate provider diagnostics or any secret data.
                } catch (IOException failed) {
                    closeWithReason("无法向主机发送数据", "send", failed);
                    return;
                } finally {
                    if (access != null) access.cancel();
                }
                if (terminal && (access == null || !sent)) {
                    closeWithReason(access == null ? "已取消终端验证" : "验证失效，请重新连接", "verify", null);
                } else if (!terminal) {
                    ui.status(sent ? "已请求主机检查锁屏并解锁" : "无法解锁，请在安全设置中重试或重新保存密码");
                }
            });
        } catch (RejectedExecutionException closed) {
            if (access != null) access.cancel();
        }
    }

    synchronized void setVoice(boolean start) {
        if (!control || !ready || isClosed() || start == voiceRequested()) return;
        if (!start) stopMicrophone();
        long now = Math.max(lastVoiceRequest + 1, System.currentTimeMillis());
        lastVoiceRequest = now;
        voiceRequest = start ? now : 0;
        send(
                Message.newBuilder()
                        .setVoiceCallRequest(
                                VoiceCallRequest.newBuilder()
                                        .setReqTimestamp(now)
                                        .setIsConnect(start))
                        .build());
        voiceStatus(start ? "等待被控端接受麦克风请求" : "麦克风已关闭");
    }

    private synchronized void voiceResponse(VoiceCallResponse reply) {
        if (isClosed()
                || voiceRequest == 0
                || reply.getReqTimestamp() != voiceRequest
                || microphone != null) return;
        if (!reply.getAccepted()) {
            voiceRequest = 0;
            voiceStatus("被控端未接受麦克风映射");
            return;
        }
        long request = voiceRequest;
        Wire stream = wire;
        voiceStatus("被控端已接受，正在启动麦克风");
        microphone =
                new Thread(
                        () -> {
                            String[] failure = {null};
                            boolean[] firstPacket = {true};
                            try {
                                stream.send(
                                        Message.newBuilder()
                                                .setMisc(
                                                        Misc.newBuilder()
                                                                .setAudioFormat(
                                                                        AudioFormat.newBuilder()
                                                                                .setChannels(1)
                                                                                .setSampleRate(
                                                                                        48000)))
                                                .build());
                                PlaybackCapture.microphone(
                                        bytes -> {
                                            if (voiceRequest != request || isClosed()) return;
                                            try {
                                                stream.send(
                                                        Message.newBuilder()
                                                                .setAudioFrame(
                                                                        AudioFrame.newBuilder()
                                                                                .setData(
                                                                                        ByteString
                                                                                                .copyFrom(
                                                                                                        bytes)))
                                                                .build());
                                                if (firstPacket[0]) {
                                                    firstPacket[0] = false;
                                                    synchronized (DesktopSession.this) {
                                                        if (voiceRequest == request) voiceStatus("正在发送麦克风音频");
                                                    }
                                                }
                                            } catch (IOException e) {
                                                throw new java.io.UncheckedIOException(e);
                                            }
                                        },
                                        reason -> failure[0] = reason == null ? "无法采集音频" : reason);
                            } catch (IOException ex) {
                                failure[0] = "麦克风通道已断开";
                            } catch (RuntimeException ex) {
                                failure[0] = ex.getMessage() == null ? "无法采集音频" : ex.getMessage();
                            } finally {
                                synchronized (DesktopSession.this) {
                                    if (voiceRequest == request) {
                                        setVoice(false);
                                        if (failure[0] != null) voiceStatus("麦克风已停止 · " + failure[0]);
                                    }
                                }
                            }
                        },
                        "meetdesk-microphone");
        microphone.start();
    }

    private synchronized void stopMicrophone() {
        voiceRequest = 0;
        if (microphone != null) microphone.interrupt();
        microphone = null;
    }

    private synchronized void switchDisplay(SwitchDisplay d) throws IOException {
        if (d.getDisplay() < 0) throw new IOException("显示屏编号无效");
        boolean switched = currentDisplay != d.getDisplay();
        boolean recovering = restoreDisplay();
        boolean changed = recovering || switched || width != d.getWidth() || height != d.getHeight();
        int previousFps = recovering ? -1 : targetFps();
        currentDisplay = d.getDisplay();
        if (switched || d.hasResolutions()) resolutions = d.getResolutions();
        ui.screensChanged(switched);
        embeddedCursor = d.getCursorEmbedded();
        display(d.getX(), d.getY(), d.getWidth(), d.getHeight());
        updateDisplayFps(previousFps);
        if (changed) restartDisplay();
    }

    private void restartDisplay() {
        pictureTiming.cancel();
        if (cursor != null) cursor.resetPosition();
        // Deactivating a live stream already requests a RustDesk keyframe.
        // During startup, release the pending decoder before stopStream so
        // it cannot request a second refresh for the same display change.
        if (!streaming) {
            releaseDecoder();
            transmit(Message.newBuilder().setMisc(Misc.newBuilder().setRefreshVideo(true)).build());
        }
        requestStream(); // Also invalidate any paused offer for the previous screen.
    }

    enum DisplayChange { NONE, RATE, RESIZE, REPLACE }

    // SwitchDisplay may have already applied the size before PeerInfo arrives.
    // Compare with the actual desktop, not the previous topology's dimensions.
    static DisplayChange displayChange(PeerInfo previous, int index, int width, int height,
            DisplayInfo next, int previousFps, int nextFps) {
        if (index >= 0 && index < previous.getDisplaysCount()) {
            String name = previous.getDisplays(index).getName();
            if (!name.isEmpty() && !next.getName().isEmpty() && !name.equals(next.getName()))
                return DisplayChange.REPLACE;
        }
        if (next.getWidth() != width || next.getHeight() != height) return DisplayChange.RESIZE;
        return previousFps != nextFps ? DisplayChange.RATE : DisplayChange.NONE;
    }

    boolean pictureObscured() {
        return recovery.obscured();
    }

    private synchronized void displayRendered(MediaCodec codec) {
        if (codec != decoder || isClosed() || !recovery.rendered()) return;
        hostInputEnabled = hostPermission;
        ui.displayRecovery("", false);
        ui.screensChanged(false);
        if (hostInputEnabled) setNativeGamepad(nativeGamepad);
    }

    private boolean restoreDisplay() {
        if (!recovery.restored()) return false;
        displayRequest++;
        main.removeCallbacks(recoverDisplay);
        recoveryScheduled = false;
        main.removeCallbacks(displayTimeout);
        ui.displayRecovery("已连接，正在等待首帧", false);
        return true;
    }

    synchronized void retryDisplay() {
        main.removeCallbacks(recoverDisplay);
        recoveryScheduled = false;
        if (isClosed() || !ready) return;
        int target = recovery.request(peerInfo);
        if (target < 0) return;
        ui.displayRecovery("正在切换显示屏", false);
        selectDisplay(target);
        main.postDelayed(displayTimeout, 5000);
    }

    private synchronized void displayTimedOut() {
        if (isClosed() || !recovery.pending()) return;
        displayRequest++;
        recovery.timeout();
        ui.displayRecovery("未收到切屏确认", displayCount > 0);
    }

    private void lostDisplay(PeerInfo previous) {
        boolean first = recovery.lost(previous, currentDisplay);
        if (first) {
            if (cursor != null) cursor.resetPosition();
            pictureTiming.cancel();
            hostInputEnabled = false;
            inputGeneration++;
            main.post(this::cancelText);
            resolutions = SupportedResolutions.getDefaultInstance();
            stopStream();
            releaseDecoder();
        }
        ui.screensChanged(first);
        if (recovery.stillPending(peerInfo)) return;
        displayRequest++;
        recovery.timeout();
        main.removeCallbacks(displayTimeout);
        if (displayCount == 0) {
            main.removeCallbacks(recoverDisplay);
            recoveryScheduled = false;
            ui.displayRecovery("等待主机连接显示屏", false);
        } else {
            ui.displayRecovery("原显示屏已断开", true);
            // Give the host's own SwitchDisplay, sent on the video channel, priority.
            if (!recoveryScheduled) recoveryScheduled = main.postDelayed(recoverDisplay, 350);
        }
    }

    private synchronized void updateTopology(PeerInfo topology) throws IOException {
        PeerInfo previous = peerInfo;
        int previousFps = targetFps();
        peerInfo = withDisplayList(previous, topology);
        displayCount = topology.getDisplaysCount();
        if (currentDisplay < 0 || currentDisplay >= displayCount) {
            lostDisplay(previous);
            return;
        }
        DisplayInfo next = topology.getDisplays(currentDisplay);
        DisplayChange change = displayChange(previous, currentDisplay, width, height, next,
                previousFps, targetFps());
        boolean recovering = restoreDisplay();
        if (recovering) previousFps = -1;
        boolean replaced = recovering || change == DisplayChange.REPLACE;
        if (replaced) resolutions = SupportedResolutions.getDefaultInstance();
        ui.screensChanged(replaced);
        embeddedCursor = next.getCursorEmbedded();
        display(next.getX(), next.getY(), next.getWidth(), next.getHeight());
        updateDisplayFps(previousFps);
        if (replaced || change == DisplayChange.RESIZE) {
            restartDisplay();
        } else if (change == DisplayChange.RATE) {
            updateStreamProfile(false);
        }
    }

    static PeerInfo withDisplayList(PeerInfo login, PeerInfo topology) {
        return login.toBuilder().clearDisplays().addAllDisplays(topology.getDisplaysList()).build();
    }

    private void updatePeer(PeerInfo info) {
        peerInfo = info;
        displayCount = info.getDisplaysCount();
        if (info.hasResolutions()) resolutions = info.getResolutions();
        try {
            JSONObject additions = new JSONObject(info.getPlatformAdditions());
            virtualScreens = additions.optBoolean("meetdesk_native_displays");
            privacyAvailable = additions.optBoolean("meetdesk_privacy_curtain");
            privacy = additions.optBoolean("meetdesk_super_active");
            JSONObject owned = additions.optJSONObject("meetdesk_owned_displays");
            ownedDisplays = owned != null ? owned : new JSONObject();
            extended = additions.optBoolean("meetdesk_extra_active");
            hostMuteAvailable = additions.has("meetdesk_host_mute");
            hostMuted = additions.optBoolean("meetdesk_host_mute");
        } catch (JSONException ignored) {
            hostMuteAvailable = false;
        }
    }

    int selectedOwnedDisplayKey() {
        PeerInfo info = peerInfo;
        int index = currentDisplay;
        if (info == null || index < 0 || index >= info.getDisplaysCount()) return 0;
        int key = ownedDisplays.optInt(info.getDisplays(index).getName(), 0);
        return key > 0 && key <= Integer.MAX_VALUE - 2 ? key : 0;
    }

    void virtualDisplay(int index, boolean enabled) {
        send(
                Message.newBuilder()
                        .setMisc(
                                Misc.newBuilder()
                                        .setToggleVirtualDisplay(
                                                ToggleVirtualDisplay.newBuilder()
                                                        .setDisplay(index)
                                                        .setOn(enabled)))
                        .build());
    }

    int bitrateKbps() {
        return customKbps > 0 ? customKbps : defaultBitrateKbps();
    }

    int automaticVideoBudget() {
        return streaming ? defaultBitrateKbps() : videoProfile.fixedKbps;
    }

    int selectedVideoBudget() {
        return automaticBitrate() ? automaticVideoBudget() : customKbps;
    }

    String videoBudgetTitle() {
        return streaming ? "目标视频码率" : "参考视频码率";
    }

    int defaultBitrateKbps() {
        return videoProfile.defaultKbps(width, height, targetFps(), lanDirect && useSunshine);
    }

    static String sampledVideoBitrate(long bytes, long milliseconds) {
        if (bytes == 0) return "0 kbps";
        double kbps = bytes * 8.0 / milliseconds;
        if (kbps < 1) return "<1 kbps";
        if (kbps < 1000) return Math.round(kbps) + " kbps";
        return String.format(java.util.Locale.ROOT, "%.1f Mbps", kbps / 1000);
    }

    static String formatBitrate(int kbps) {
        return kbps % 1000 == 0 ? (kbps / 1000) + " Mbps" : kbps + " kbps";
    }

    boolean automaticBitrate() {
        return customKbps == 0;
    }

    static int parseCustomMbps(String input) {
        String value = input.trim().replace(',', '.');
        if (!value.matches("[0-9]{0,3}(?:\\.[0-9]{1,3})?") || value.isEmpty()) return -1;
        int kbps = new java.math.BigDecimal(value).movePointRight(3).intValueExact();
        return kbps >= 500 && kbps <= 500_000 ? kbps : -1;
    }

    void bitrateMbps(int rate) {
        setBitrateKbps(Math.multiplyExact(rate, 1000));
    }

    synchronized void setBitrateKbps(int rate) {
        if (rate != 0 && (rate < 500 || rate > 500_000)) throw new IllegalArgumentException("bitrate out of range");
        if (customKbps == rate) return;
        customKbps = rate;
        updateStreamProfile(false);
        configureVideo();
    }

    private boolean hasRequestedSize() {
        return outputSize.equals(liveStreamSize.getWidth() + " × " + liveStreamSize.getHeight());
    }

    private synchronized void checkStreamSize() {
        if (!resizingStream || isClosed()) return;
        resizingStream = false;
        if (!hasRequestedSize()) requestStream();
    }

    synchronized void setVideoCovered(boolean covered) {
        if (videoCovered == covered || isClosed()) return;
        videoCovered = covered;
        ui.fps(surfaceFps());
        configureVideo();
        updateLiveRates();
    }

    private void updateLiveRates() {
        // Keep the live connection. Older hosts can only change rates by reconnecting.
        if (streaming && sunshine != null && peerInfo.getMeetdeskLiveDisplay()
                && bitrateKbps() >= sunshine.minLiveKbps) updateStreamProfile(false);
    }

    private void updateStreamProfile(boolean sizeChanged) {
        if (sunshine == null) return;
        if (!peerInfo.getMeetdeskLiveDisplay() || bitrateKbps() < sunshine.minLiveKbps
                || (sizeChanged && (!streaming || sunshine.stream444 || sunshine.stream10bit))) {
            requestStream();
            return;
        }
        // The first frame reconciles rate edits with the launch snapshot.
        if (!streaming) return;
        MeetdeskStreamProfile.Builder profile = MeetdeskStreamProfile.newBuilder()
                .setId(streamRound).setFps(videoCovered ? 5 : targetFps())
                .setBitrateKbps(videoCovered ? sunshine.minLiveKbps : bitrateKbps());
        if (sizeChanged) {
            liveStreamSize = streamSize();
            resizingStream = true;
            main.removeCallbacks(verifyStreamSize);
            main.postDelayed(verifyStreamSize, 5000);
        }
        // Include the size on subsequent bitrate updates so the host keeps the resize.
        if (liveStreamSize != null)
            profile.setWidth(liveStreamSize.getWidth()).setHeight(liveStreamSize.getHeight());
        transmitStreamUpdate(Message.newBuilder().setMisc(Misc.newBuilder().setMeetdeskStreamProfile(profile)).build());
    }

    private int rustDeskBudgetKbps() {
        if (videoCovered) return 500;
        return automaticBitrate() ? videoProfile.fixedKbps : customKbps;
    }

    private OptionMessage.Builder qualityOptions() {
        int budget = rustDeskBudgetKbps();
        if (budget == 0 || width <= 0 || height <= 0) {
            return OptionMessage.newBuilder()
                    .setCustomImageQuality(videoProfile.quality << 8)
                    .setImageQuality(videoProfile.quality == 0 ? ImageQuality.Balanced : ImageQuality.NotSet);
        }
        // RustDesk expresses target bitrate as an approximate encoder quality ratio.
        long pixels = Math.max(400000L, (long) width * height);
        int quality =
                (int) Math.max(10, Math.min(2000, Math.round(budget * 50000.0 / pixels)));
        return OptionMessage.newBuilder().setCustomImageQuality(quality << 8);
    }

    synchronized String diagnostics() {
        // A primed Sunshine decoder does not describe the RustDesk picture still on screen.
        boolean pending = decoderSource != null && !streaming;
        String recovery = streaming && sunshine != null ? sunshine.recoverySummary() : "";
        return route
                + " · "
                + kernel()
                + (pending || decoderMime.isEmpty() ? " · 等待视频帧" : " " + codecName())
                + "\n"
                + width
                + " × "
                + height
                + (pending || outputSize.isEmpty() ? "" : " · 串流 " + outputSize)
                + " · 目标 "
                + (streaming ? targetFps() : rustDeskFps())
                + " FPS · "
                + (streaming ? formatBitrate(bitrateKbps()) : rustDeskBudgetKbps() > 0
                        ? "参考码率 " + formatBitrate(rustDeskBudgetKbps()) : "自动码率")
                + "\n" + measuredVideo + (pending ? "" : decoderTiming.summary())
                + pictureTiming.summary()
                + (recovery.isEmpty() ? "" : "\n" + recovery)
                + (streaming && sunshine != null ? "\n" + sunshine.frames.summary() : "")
                + (streaming && sunshine != null ? "\nSunshine 码流色彩采样 " + (sunshine.stream444 ? "4:4:4" : "4:2:0") : "")
                + (streaming && sunshine != null ? "\n" + sunshine.dynamicRange(preferHdr && hdrDisplay) : "")
                + (preferHdr && !hdrDisplay ? "\n当前手机屏幕未报告 HDR10 支持" : "")
                + (pending || decoderComponent.isEmpty() ? "" : "\n解码器 " + decoderComponent)
                + (decoderNotice.isEmpty() ? "" : "\n" + decoderNotice)
                + (rtt > 0 ? "\n控制连接往返延迟 " + rtt + " ms" : "")
                + (streamIssue.isEmpty() ? "" : "\n" + streamIssue);
    }

    void setHostMuted(boolean enabled) {
        if (!ready || !hostMuteAvailable) return;
        send(Message.newBuilder().setMisc(Misc.newBuilder().setMeetdeskHostMute(enabled)).build());
    }

    void setAutoLock(boolean enabled) {
        autoLock = enabled;
        configure(
                OptionMessage.newBuilder()
                        .setLockAfterSessionEnd(
                                enabled
                                        ? OptionMessage.BoolOption.Yes
                                        : OptionMessage.BoolOption.No));
    }

    void setBlockedInput(boolean enabled) {
        configure(
                OptionMessage.newBuilder()
                        .setBlockInput(
                                enabled
                                        ? OptionMessage.BoolOption.Yes
                                        : OptionMessage.BoolOption.No));
    }

    synchronized Resolution desktopResolution() {
        return Resolution.newBuilder().setWidth(width).setHeight(height).build();
    }

    synchronized void resolution(Resolution size) {
        if (recovery.obscured() || !control || !ready || isClosed()) return;
        if (useSunshine && (width != size.getWidth() || height != size.getHeight())) {
            // Older hosts suspend native desktop capture and its mode notifications during Sunshine.
            // Resume it until the host reports the actual desktop geometry.
            stopStream();
            streamRound++;
            waitingForDisplayMode = true;
            main.postDelayed(resumeAfterResolutionChange, 5000);
        }
        send(
                Message.newBuilder()
                        .setMisc(
                                Misc.newBuilder()
                                        .setChangeDisplayResolution(
                                                DisplayResolution.newBuilder()
                                                        .setDisplay(currentDisplay)
                                                        .setResolution(size)))
                        .build());
    }

    void editShortcut(int letter) {
        String platform = peerInfo.getPlatform();
        boolean mac = "Mac OS".equalsIgnoreCase(platform) || "macOS".equalsIgnoreCase(platform);
        shortcut(KeyEvent.newBuilder().setChr(letter), mac ? ControlKey.Meta : ControlKey.Control);
    }

    void shortcut(KeyEvent.Builder key, ControlKey... modifiers) {
        for (ControlKey modifier : modifiers) key.addModifiers(modifier);
        keyboard(key.setPress(true).build());
    }

    void setMuted(boolean enabled) {
        muted = enabled;
        configure(
                OptionMessage.newBuilder()
                        .setDisableAudio(
                                enabled
                                        ? OptionMessage.BoolOption.Yes
                                        : OptionMessage.BoolOption.No));
    }

    int targetFps() {
        return videoProfile.framesPerSecond(peerInfo, currentDisplay);
    }

    String profileChoice(VideoProfile profile) {
        if (!ready || width <= 0 || height <= 0) return profile.title;
        int fps = profile.framesPerSecond(peerInfo, currentDisplay);
        String title = profile.title.split(" · ", 2)[0];
        // A different fixed-budget preset starts at its default. The active preset keeps its override.
        boolean useDefault = automaticBitrate() || (profile != videoProfile && profile.fixedKbps > 0);
        if (!streaming) {
            int budget = useDefault ? profile.fixedKbps : customKbps;
            int requested = profile.fps == 0 ? fps : profile.fps;
            int effective = Math.min(144, fps);
            return title + " · " + requested + " FPS\n桌面 " + width + " × " + height
                    + (budget > 0 ? " · 参考码率 " + formatBitrate(budget) : " · 自动码率")
                    + (effective < requested ? " · 生效 " + effective + " FPS" : "");
        }
        android.util.Size size = streamSize(profile);
        int kbps = useDefault
                ? profile.defaultKbps(width, height, fps, lanDirect && useSunshine)
                : customKbps;
        return title + " · " + (profile.fps == 0 ? fps : profile.fps)
                + " FPS\n目标 " + size.getWidth() + " × " + size.getHeight() + " · "
                + formatBitrate(kbps) + (profile.fps > fps ? " · 主机限 " + fps + " FPS" : "");
    }

    int surfaceFps() {
        if (videoCovered) return 5;
        return streaming ? targetFps() : rustDeskFps();
    }

    private int rustDeskFps() {
        // The compatibility host ignores custom rates above video_qos::MAX_FPS.
        return videoCovered ? 5 : Math.min(144, targetFps());
    }

    private void updateDisplayFps(int previousFps) {
        int rate = targetFps();
        if (rate == previousFps) return;
        ui.fps(surfaceFps());
        configure(OptionMessage.newBuilder().setCustomFps(rustDeskFps()));
    }

    synchronized void setProfile(VideoProfile profile) {
        if (profile == videoProfile) return;
        android.util.Size previousSize = sunshine == null ? null : streamSize();
        videoProfile = profile;
        if (profile.fixedKbps > 0) customKbps = 0;
        ui.fps(surfaceFps());
        if (previousSize != null) updateStreamProfile(!previousSize.equals(streamSize()));
        configureVideo();
    }

    private void configureVideo() {
        // Always include FPS so a bitrate edit can replace a pending preset change.
        OptionMessage.Builder rates = qualityOptions().setCustomFps(rustDeskFps());
        Message update = Message.newBuilder().setMisc(Misc.newBuilder().setOption(rates)).build();
        java.util.function.BooleanSupplier current = streamUpdates.enqueueDesktopRates();
        transmit(() -> {
            if (current.getAsBoolean()) wire.send(update);
        });
    }

    private void configure(OptionMessage.Builder options) {
        transmit(Message.newBuilder().setMisc(Misc.newBuilder().setOption(options)).build());
    }

    synchronized void selectDisplay(int index) {
        if (wireless != null || index < 0 || index >= peerInfo.getDisplaysCount()) return;
        int request = ++displayRequest;
        String name = peerInfo.getDisplays(index).getName();
        transmit(() -> {
            PeerInfo current = peerInfo;
            if (request != displayRequest || index >= current.getDisplaysCount()
                    || !current.getDisplays(index).getName().equals(name)) return;
            // Keep both messages together. A late recovery request must not
            // redirect capture after a host-initiated switch has won the race.
            requestDisplay(index);
        });
    }

    private void requestDisplay(int index) throws IOException {
        wire.send(Message.newBuilder().setMisc(Misc.newBuilder()
                .setSwitchDisplay(SwitchDisplay.newBuilder().setDisplay(index))).build());
        if (wireless != null) return; // This grant is strictly single-monitor.
        wire.send(Message.newBuilder().setMisc(Misc.newBuilder()
                .setCaptureDisplays(CaptureDisplays.newBuilder().addSet(index))).build());
    }

    long startMenuRequest(String request) {
        if (!control || !peerInfo.getMeetdeskStartMenuSupported()) return 0;
        long ticket = startMenu.begin(SystemClock.elapsedRealtime());
        if (ticket == 0) {
            ui.startMenu(StartMenuRequests.SECURE_REPLY);
            return 0;
        }
        transmit(() -> {
            if (startMenu.active(ticket, SystemClock.elapsedRealtime()))
                wire.send(WindowsApps.request(request));
        });
        return ticket;
    }

    void cancelStartMenu(long ticket) {
        startMenu.cancel(ticket);
    }

    private volatile int textGeneration;
    // Queue accounting and the button callback belong to the UI thread.
    private int pendingText;
    java.util.function.Consumer<Boolean> textSendingChanged;

    boolean isSendingText() {
        return pendingText > 0;
    }

    void cancelText() {
        if (pendingText == 0) return;
        textGeneration++;
        pendingText = 0;
        if (textSendingChanged != null) textSendingChanged.accept(false);
    }

    void text(String value) {
        int displayGeneration = inputGeneration;
        if (!hostInputEnabled) return;
        if ("Windows".equalsIgnoreCase(peerInfo.getPlatform())
                && (value.indexOf('\n') >= 0 || value.indexOf('\r') >= 0)) {
            if (!control || !ready || isClosed()) return;
            int generation = textGeneration;
            if (++pendingText == 1 && textSendingChanged != null) textSendingChanged.accept(true);
            transmit(() -> {
                try {
                    sendWindowsLines(value, generation, displayGeneration);
                } finally {
                    main.post(() -> {
                        if (generation != textGeneration) return;
                        pendingText--;
                        if (pendingText == 0 && textSendingChanged != null)
                            textSendingChanged.accept(false);
                    });
                }
            });
            return;
        }
        send(
                Message.newBuilder()
                        .setKeyEvent(KeyEvent.newBuilder().setSeq(value).setPress(true))
                        .build());
    }

    private void sendWindowsLines(String text, int generation, int displayGeneration) throws IOException {
        for (int offset = 0; offset < text.length() && generation == textGeneration
                && displayGeneration == inputGeneration && hostInputEnabled && !isClosed();) {
            int ch = text.codePointAt(offset);
            offset += Character.charCount(ch);
            KeyEvent.Builder key = KeyEvent.newBuilder().setPress(true);
            if (ch == '\r' || ch == '\n') {
                if (ch == '\r' && offset < text.length() && text.charAt(offset) == '\n') offset++;
                key.setControlKey(ControlKey.Return).addModifiers(ControlKey.Shift);
            } else key.setUnicode(ch);
            wire.send(Message.newBuilder().setKeyEvent(key).build());
            // RichEdit reads injected Unicode through VK_PACKET. Bursts can
            // repeat the latest code unit while the editor lays out a new line.
            if (offset < text.length()) android.os.SystemClock.sleep(12);
        }
    }

    private interface WireWrite {
        void run() throws IOException;
    }

    static boolean isInputRelease(Message msg) {
        if (msg.hasPointerDeviceEvent()) {
            MeetDeskTouch.Phase phase = msg.getPointerDeviceEvent().getMeetdeskTouch().getPhase();
            return phase == MeetDeskTouch.Phase.UP || phase == MeetDeskTouch.Phase.CANCEL;
        }
        if (msg.hasMouseEvent()) return (msg.getMouseEvent().getMask() & 7) == 2;
        return msg.hasKeyEvent() && !msg.getKeyEvent().getPress() && !msg.getKeyEvent().getDown()
                && !msg.getKeyEvent().hasSeq();
    }

    static boolean supportsDesktopPower(PeerInfo peer, boolean shutdown) {
        return !peer.getPlatform().isEmpty() && !"Android".equalsIgnoreCase(peer.getPlatform())
                && (!shutdown || peer.getMeetdeskShutdownSupported());
    }

    private void send(Message msg) {
        if (!control) return;
        if (wireless != null && (!wireless.connected() || !hostInputEnabled || isClosed()
                || !WirelessDisplay.pointerOnly(msg))) return;
        boolean shutdown = msg.hasMisc() && msg.getMisc().getMeetdeskShutdown();
        boolean power = shutdown || (msg.hasMisc() && msg.getMisc().getRestartRemoteDevice());
        if (power && !supportsDesktopPower(peerInfo, shutdown)) return;
        if (!power && !msg.hasKeyEvent() && !msg.hasMouseEvent() && !msg.hasPointerDeviceEvent()) {
            transmit(msg);
            return;
        }
        int generation = inputGeneration;
        boolean release = isInputRelease(msg);
        if (!hostInputEnabled && !release) return;
        transmit(msg, generation, () -> {
            if (wireless != null && isClosed()) return;
            if (power && !supportsDesktopPower(peerInfo, shutdown)) return;
            if (hostPermission && (release || (generation == inputGeneration && hostInputEnabled)))
                wire.send(msg);
        });
    }

    void transmit(Message msg) {
        transmit(() -> wire.send(msg));
    }

    private void transmit(WireWrite write) {
        transmit(null, 0, write);
    }

    private void transmit(Message input, int generation, WireWrite write) {
        if (!ready || isClosed()) return;
        try {
            writes.enqueue(input, generation,
                    () -> {
                        try {
                            write.run();
                        } catch (IOException e) {
                            closeWithReason("无法向主机发送数据", "send", e);
                        }
                    });
        } catch (RejectedExecutionException ignored) {
        }
    }

    public void close() {
        closeWithReason("会话已结束", "local", null);
    }

    private void closeWithReason(String reason, String stage, Exception cause) {
        if (endReason.compareAndSet(null, reason)
                && android.util.Log.isLoggable("MeetDeskSession", android.util.Log.DEBUG)) {
            android.util.Log.d("MeetDeskSession", mode + " · " + stage + " · " + kernel()
                    + (cause == null ? "" : " · " + cause.getClass().getSimpleName()));
        }
        stopStream();
        stopMicrophone();
        main.removeCallbacks(sampleVideo);
        main.removeCallbacks(recoverDisplay);
        main.removeCallbacks(displayTimeout);
        stopped.countDown();
        LanDial dial = pendingDial;
        if (dial != null) dial.close();
        Wire active = wire;
        if (active != null) active.close();
        inputs.shutdownNow();
        lease.shutdownNow();
    }
}
