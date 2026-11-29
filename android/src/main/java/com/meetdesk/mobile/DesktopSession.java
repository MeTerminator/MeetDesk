package com.meetdesk.mobile;

import android.media.MediaCodec;
import android.media.MediaCodecList;
import android.media.MediaFormat;
import android.os.Handler;
import android.os.Looper;
import android.view.Surface;

import com.google.protobuf.ByteString;

import hbb.MessageOuterClass.*;
import hbb.Rendezvous.ConnType;
import hbb.Rendezvous.RelayResponse;

import org.json.*;

import java.io.*;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Base64;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicBoolean;

final class DesktopSession implements AutoCloseable {
    interface Listener {
        void display(int width, int height);

        void status(String text);

        void ended(String reason);
    }

    interface Tool extends AutoCloseable {
        void connected(Wire wire, PeerInfo info) throws Exception;

        void handle(Message msg) throws Exception;

        void close();
    }

    private final Tool tool;
    private final CountDownLatch stopped = new CountDownLatch(1);
    final String mode;
    final boolean control;
    private final Account account;
    private final String target;
    private final Listener ui;
    private final AtomicBoolean closed = new AtomicBoolean();
    private final ScheduledExecutorService lease = Executors.newSingleThreadScheduledExecutor();
    private final ExecutorService inputs = Executors.newSingleThreadExecutor();
    private volatile Wire wire;
    private volatile boolean ready;
    private volatile int x, y;
    private int currentDisplay;
    private volatile int width, height;
    private MediaCodec decoder;
    private Thread outputThread;
    private volatile boolean stopOutput;
    private volatile RuntimeException decodeError;

    enum VideoProfile {
        BALANCED("均衡 · 30 FPS", 30, 0),
        HIGH("高清 · 60 FPS", 60, 600),
        FAST("高刷新率 · 90 FPS", 90, 900);

        final String title;
        final int fps, quality;

        VideoProfile(String title, int fps, int quality) {
            this.title = title;
            this.fps = fps;
            this.quality = quality;
        }

        static VideoProfile from(String value) {
            for (VideoProfile profile : values()) if (profile.name().equals(value)) return profile;
            return HIGH;
        }
    }

    VideoProfile videoProfile = VideoProfile.HIGH;
    private volatile long videoBytes, inputFrames;
    private long previousInputFrames;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Runnable sampleVideo = this::videoStats;
    private boolean sampling;
    private final java.util.concurrent.atomic.AtomicLong rendered =
            new java.util.concurrent.atomic.AtomicLong();
    private long sampleStart, previousFrames, previousBytes;
    private volatile String route = "";

    private void route(String text) {
        route = text;
        ui.status(text);
    }

    private void videoStats() {
        if (closed.get()) return;
        main.postDelayed(sampleVideo, 2000);
        long bytes = videoBytes;
        long received = inputFrames;
        long now = android.os.SystemClock.elapsedRealtime();
        long frames = rendered.get();
        if (sampleStart == 0) {
            sampleStart = now;
            previousFrames = frames;
            previousInputFrames = received;
            previousBytes = bytes;
            return;
        }
        long interval = now - sampleStart;
        if (interval < 2000) return;
        double fps = (frames - previousFrames) * 1000.0 / interval;
        double mbps = (bytes - previousBytes) * 0.008 / interval;
        String stats =
                String.format(
                        java.util.Locale.ROOT,
                        "%s · %d×%d · %.1f FPS · %.1f Mbps",
                        route,
                        width,
                        height,
                        fps,
                        mbps);
        ui.status(stats);
        if (android.util.Log.isLoggable("MeetDeskVideo", android.util.Log.DEBUG)) {
            android.util.Log.d("MeetDeskVideo", stats);
            android.util.Log.d(
                    "MeetDeskVideo",
                    String.format(
                            java.util.Locale.ROOT,
                            "%.1f compressed frames/s",
                            (received - previousInputFrames) * 1000.0 / interval));
        }
        previousInputFrames = received;
        sampleStart = now;
        previousFrames = frames;
        previousBytes = bytes;
    }

    private final RemoteAudio audio = new RemoteAudio();

    DesktopSession(Account account, String target, String mode, Tool tool, Listener ui) {
        this.account = account;
        this.target = target;
        this.mode = mode;
        this.control = mode.equals("control");
        this.tool = tool;
        this.ui = ui;
    }

    void start(Surface surface) {
        new Thread(() -> run(surface), "meetdesk-session").start();
    }

    private void run(Surface surface) {
        String path = null;
        String error = "会话已结束";
        try {
            if (ShareService.owner != account) account.pulse();
            JSONObject grant =
                    new JSONObject(
                            account.call(
                                    "POST",
                                    "sessions",
                                    new JSONObject().put("target", target).put("mode", mode)));
            path = "sessions/" + grant.getString("id");
            final String active = path;
            if (closed.get()) return;
            lease.scheduleWithFixedDelay(
                    () -> {
                        try {
                            if (ShareService.owner != account) account.pulse();
                            account.call("GET", active, null);
                        } catch (Exception e) {
                            ui.status("授权已中断");
                            close();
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
            while (!closed.get()) handle(Message.parseFrom(wire.read()), surface);
        } catch (Exception e) {
            if (!closed.get()) {
                Exception cause = decodeError != null ? decodeError : e;
                error = cause.getMessage() == null ? "连接失败" : cause.getMessage();
            }
        } finally {
            close();
            if (tool != null) tool.close();
            releaseDecoder();
            audio.close();
            if (path != null) {
                try {
                    account.call("DELETE", path, null);
                } catch (Exception ignored) {
                }
            }
            if (android.util.Log.isLoggable("MeetDeskSession", android.util.Log.DEBUG))
                android.util.Log.d("MeetDeskSession", mode + " · " + error);
            ui.ended(error);
        }
    }

    private Wire newWire() throws IOException {
        Wire next = new Wire(account.tls);
        wire = next;
        if (closed.get()) {
            next.close();
            throw new IOException("会话已结束");
        }
        return next;
    }

    private void connect(String path, String peer) throws Exception {
        JSONObject network = account.transport;
        if (!network.optBoolean("forceRelay")) {
            String raw = account.call("GET", path + "/direct", null);
            if (!raw.equals("null")) {
                JSONObject offer = new JSONObject(raw);
                JSONArray lan = offer.getJSONArray("lan");
                for (int i = 0; i < Math.min(lan.length(), 4); i++) {
                    Wire direct = newWire();
                    try {
                        direct.connect(lan.getString(i), 0, 750);
                        direct.handshake(peer, Base64.getDecoder().decode(offer.getString("key")));
                        route("局域网直连");
                        return;
                    } catch (Exception e) {
                        direct.close();
                    }
                }
            }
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
                                child.connect(path, grant.getString("target"));
                                child.login(grant, destination);
                                while (!child.closed.get())
                                    child.handle(Message.parseFrom(child.wire.read()), null);
                            } catch (Exception e) {
                                if (!child.closed.get()) reason = e.getMessage();
                            } finally {
                                child.close();
                                handler.close();
                                listener.ended(reason);
                            }
                        },
                        "meetdesk-mapping")
                .start();
        return child;
    }

    private void login(JSONObject grant, PortForward destination) throws Exception {
        Message challenge = Message.parseFrom(wire.read());
        if (!challenge.hasHash()) throw new IOException("主机未返回登录质询");
        Hash hash = challenge.getHash();
        MessageDigest digest = MessageDigest.getInstance("SHA-256");
        digest.update(grant.getString("secret").getBytes(StandardCharsets.UTF_8));
        digest.update(digest.digest(hash.getSaltBytes().toByteArray()));
        byte[] response = digest.digest(hash.getChallengeBytes().toByteArray());
        boolean avc =
                tool == null
                        && videoProfile == VideoProfile.HIGH
                        && new MediaCodecList(MediaCodecList.REGULAR_CODECS)
                                        .findDecoderForFormat(
                                                MediaFormat.createVideoFormat(
                                                        MediaFormat.MIMETYPE_VIDEO_AVC, 1920, 1080))
                                != null;
        OptionMessage options =
                OptionMessage.newBuilder()
                        .setDisableClipboardValue(2)
                        .setDisableAudioValue(tool == null && !mode.equals("tunnel") ? 1 : 2)
                        .setShowRemoteCursorValue(2)
                        .setCustomFps(videoProfile.fps)
                        .setCustomImageQuality(videoProfile.quality << 8)
                        .setSupportedDecoding(
                                SupportedDecoding.newBuilder()
                                        .setAbilityVp9(1)
                                        .setAbilityVp8(1)
                                        .setAbilityH264(avc ? 1 : 0)
                                        .setPrefer(
                                                videoProfile == VideoProfile.FAST
                                                        ? SupportedDecoding.PreferCodec.VP8
                                                        : avc
                                                                ? SupportedDecoding.PreferCodec.H264
                                                                : SupportedDecoding.PreferCodec
                                                                        .VP9))
                        .build();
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
                login.setTerminal(Terminal.getDefaultInstance());
                break;
            case "tunnel":
                login.setPortForward(destination);
                break;
        }
        wire.send(Message.newBuilder().setLoginRequest(login).build());
    }

    private void display(int left, int top, int w, int h) throws IOException {
        if (w < 1 || h < 1 || w > 16384 || h > 16384) throw new IOException("不支持的屏幕尺寸");
        if (decoder != null && (w != width || h != height)) {
            releaseDecoder();
            wire.send(
                    Message.newBuilder().setMisc(Misc.newBuilder().setRefreshVideo(true)).build());
        }
        x = left;
        y = top;
        width = w;
        height = h;
        ui.display(w, h);
    }

    private void handle(Message msg, Surface surface) throws Exception {
        if (msg.hasLoginResponse()) {
            LoginResponse login = msg.getLoginResponse();
            if (!login.hasPeerInfo()) throw new IOException(login.getError());
            wire.hostTimeout(); // Idle tools stay connected until the account lease ends.
            PeerInfo info = login.getPeerInfo();
            if (tool != null) {
                ready = true;
                tool.connected(wire, info);
                return;
            }
            if (info.getCurrentDisplay() < 0 || info.getCurrentDisplay() >= info.getDisplaysCount())
                throw new IOException("主机没有可用显示器");
            currentDisplay = info.getCurrentDisplay();
            DisplayInfo d = info.getDisplays(currentDisplay);
            display(d.getX(), d.getY(), d.getWidth(), d.getHeight());
            ready = true;
        } else if (ready && tool == null && msg.hasPeerInfo()) {
            PeerInfo peer = msg.getPeerInfo();
            if (currentDisplay < peer.getDisplaysCount()) {
                DisplayInfo d = peer.getDisplays(currentDisplay);
                display(d.getX(), d.getY(), d.getWidth(), d.getHeight());
            }
        } else if (msg.hasMisc()) {
            if (ready && tool == null && msg.getMisc().hasAudioFormat()) {
                AudioFormat format = msg.getMisc().getAudioFormat();
                audio.format(format.getSampleRate(), format.getChannels());
            }
            if (msg.getMisc().hasCloseReason())
                throw new IOException(msg.getMisc().getCloseReason());
            if (msg.getMisc().hasSwitchDisplay()) {
                SwitchDisplay d = msg.getMisc().getSwitchDisplay();
                currentDisplay = Math.max(0, d.getDisplay());
                display(d.getX(), d.getY(), d.getWidth(), d.getHeight());
            }
        } else if (msg.hasTestDelay() && !msg.getTestDelay().getFromClient()) {
            wire.send(msg);
        } else if (tool != null && ready) {
            tool.handle(msg);
        } else if (msg.hasAudioFrame() && ready && tool == null) {
            audio.frame(msg.getAudioFrame().getData());
        } else if (msg.hasVideoFrame() && ready) {
            VideoFrame video = msg.getVideoFrame();
            EncodedVideoFrames frames;
            String mime;
            if (video.hasH264S()) {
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
            if (decoder != null
                    && !mime.equals(decoder.getInputFormat().getString(MediaFormat.KEY_MIME))) {
                releaseDecoder();
            }
            for (EncodedVideoFrame frame : frames.getFramesList()) {
                if (decoder == null) {
                    if (!frame.getKey()) continue;
                    MediaFormat format = MediaFormat.createVideoFormat(mime, width, height);
                    if (video.hasH264S() && !avcParameters(format, frame.getData())) continue;
                    format.setInteger(MediaFormat.KEY_FRAME_RATE, videoProfile.fps);
                    decoder = MediaCodec.createDecoderByType(mime);
                    decoder.configure(format, surface, null, 0);
                    decoder.setOnFrameRenderedListener(
                            (codec, pts, time) -> rendered.incrementAndGet(), main);
                    decoder.start();
                    MediaCodec running = decoder;
                    stopOutput = false;
                    outputThread = new Thread(() -> render(running), "meetdesk-video-output");
                    outputThread.start();
                }
                int index;
                while ((index = decoder.dequeueInputBuffer(10000)) < 0 && !closed.get()) {
                    if (decodeError != null) throw decodeError;
                }
                if (closed.get()) return;
                ByteBuffer buffer = decoder.getInputBuffer(index);
                if (buffer == null || frame.getData().size() > buffer.capacity())
                    throw new IOException("解码缓冲区不足");
                buffer.put(frame.getData().asReadOnlyByteBuffer());
                decoder.queueInputBuffer(
                        index, 0, frame.getData().size(), frame.getPts() * 1000, 0);
                videoBytes += frame.getData().size();
                inputFrames++;
                if (!sampling) {
                    sampling = true;
                    main.post(sampleVideo);
                }
            }
        }
    }

    // Android expects Annex B SPS and PPS with a four-byte start code in each CSD entry.
    private static boolean avcParameters(MediaFormat format, ByteString packet) {
        ByteBuffer data = packet.asReadOnlyByteBuffer();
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
                    int type = data.get(payload) & 31;
                    if (type == 7 || type == 8) {
                        ByteBuffer csd = ByteBuffer.allocate(4 + end - payload);
                        csd.putInt(1);
                        ByteBuffer nal = data.duplicate();
                        nal.position(payload);
                        nal.limit(end);
                        csd.put(nal);
                        csd.flip();
                        format.setByteBuffer(type == 7 ? "csd-0" : "csd-1", csd);
                        if (format.containsKey("csd-0") && format.containsKey("csd-1")) return true;
                    }
                }
                payload = i + 1;
            }
            zeros = 0;
        }
        return false;
    }

    private void render(MediaCodec codec) {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        long lastPtsUs = -1, presentationNs = 0, sourceDeadlineNs = 0;
        long periodNs = 1_000_000_000L / videoProfile.fps;
        // Keep a short playout margin so frames delivered together can use separate vsyncs.
        long marginNs = control ? 24_000_000L : 32_000_000L;
        try {
            while (!stopOutput && !closed.get()) {
                int index = codec.dequeueOutputBuffer(info, 10000);
                if (index < 0) continue;
                long now = System.nanoTime();
                long stepUs = info.presentationTimeUs - lastPtsUs;
                if (lastPtsUs < 0 || stepUs <= 0 || stepUs > 250_000) {
                    sourceDeadlineNs = presentationNs = now + marginNs;
                } else {
                    sourceDeadlineNs += stepUs * 1000;
                    // Absorb capture jitter around the requested cadence. Follow larger
                    // source gaps and reset the clock after a transport stall.
                    long next = presentationNs + periodNs;
                    long phaseError = sourceDeadlineNs - next;
                    presentationNs = Math.abs(phaseError) < periodNs
                            ? next + phaseError / 8 : sourceDeadlineNs;
                    if (presentationNs < now || presentationNs > now + 90_000_000L) {
                        sourceDeadlineNs = presentationNs = now + marginNs;
                    }
                }
                lastPtsUs = info.presentationTimeUs;
                codec.releaseOutputBuffer(index, Math.max(now, presentationNs));
            }
        } catch (RuntimeException e) {
            if (!stopOutput && !closed.get()) {
                decodeError = e;
                Wire active = wire;
                if (active != null) active.close();
            }
        }
    }

    private void releaseDecoder() {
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
        if (decoder != null) {
            decoder.release();
            decoder = null;
        }
        if (interrupted) Thread.currentThread().interrupt();
    }

    void pointer(int mask, float u, float v) {
        send(
                Message.newBuilder()
                        .setMouseEvent(
                                MouseEvent.newBuilder()
                                        .setMask(mask)
                                        .setX(x + Math.round(u * (width - 1)))
                                        .setY(y + Math.round(v * (height - 1))))
                        .build());
    }

    void key(ControlKey key) {
        send(
                Message.newBuilder()
                        .setKeyEvent(KeyEvent.newBuilder().setControlKey(key).setPress(true))
                        .build());
    }

    void text(String value) {
        send(
                Message.newBuilder()
                        .setKeyEvent(KeyEvent.newBuilder().setSeq(value).setPress(true))
                        .build());
    }

    private void send(Message msg) {
        if (!control || !ready || closed.get()) return;
        try {
            inputs.execute(
                    () -> {
                        try {
                            wire.send(msg);
                        } catch (IOException e) {
                            close();
                        }
                    });
        } catch (RejectedExecutionException ignored) {
        }
    }

    public void close() {
        closed.set(true);
        main.removeCallbacks(sampleVideo);
        stopped.countDown();
        Wire active = wire;
        if (active != null) active.close();
        inputs.shutdownNow();
        lease.shutdownNow();
    }
}
