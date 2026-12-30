package com.meetdesk.mobile;

import android.media.MediaCodec;
import android.media.MediaFormat;
import android.util.Xml;

import hbb.MessageOuterClass.MeetdeskStreamOffer;

import org.xmlpull.v1.XmlPullParser;

import java.io.*;
import java.net.*;
import java.nio.ByteBuffer;
import java.security.*;
import java.security.cert.CertificateFactory;
import java.security.cert.X509Certificate;
import java.util.UUID;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

import javax.net.ssl.*;

/** One Sunshine launch, bound to the token and certificate delivered by the desktop session. */
final class SunshineStream implements AutoCloseable {
    static {
        System.loadLibrary("meetdesk_stream");
    }

    private static final Object NATIVE_RUN = new Object();
    private final DesktopSession desktop;
    final MeetdeskStreamOffer offer;
    final StreamRelay relay;
    private final int width, height;
    final int fps, bitrate;
    private final boolean hevc;
    final String high444Decoder, hdrDecoder;
    volatile boolean stream10bit, hostHdr;
    volatile int outputTransfer;
    volatile int minLiveKbps = 1000;

    final FrameSequence frames = new FrameSequence();

    static final class FrameSequence {
        private int last;
        private long received, missing;

        private final int[] hostTenthsMs = new int[60];
        private final long[] assemblyUs = new long[60];
        private int nextSample;

        synchronized void record(int number, int hostTime, long assemblyTime) {
            if (received != 0) {
                // Signed subtraction preserves small forward steps across a 32-bit wrap.
                int advance = number - last;
                if (advance <= 0) return;
                missing += advance - 1;
            }
            hostTenthsMs[nextSample] = hostTime;
            assemblyUs[nextSample] = assemblyTime;
            nextSample = (nextSample + 1) % assemblyUs.length;
            last = number;
            received++;
        }

        synchronized String summary() {
            String counts = "本次串流 · 收到 " + received + " 帧 · 解码前帧号缺口 " + missing + " 帧";
            int samples = (int) Math.min(received, assemblyUs.length);
            if (samples == 0) return counts;
            double hostSum = 0, assemblySum = 0;
            int hosts = 0, assemblies = 0;
            for (int i = 0; i < samples; i++) {
                if (hostTenthsMs[i] > 0) {
                    hostSum += hostTenthsMs[i];
                    hosts++;
                }
                if (assemblyUs[i] >= 0) {
                    assemblySum += assemblyUs[i];
                    assemblies++;
                }
            }
            return counts + "\n最近 " + samples + " 帧均值 · 主机处理 "
                    + averageMs(hostSum / 10, hosts) + " · 手机组帧 " + averageMs(assemblySum / 1000, assemblies);
        }

        private static String averageMs(double totalMs, int samples) {
            return samples == 0 ? "暂无数据" : String.format(java.util.Locale.ROOT, "%.1f ms", totalMs / samples);
        }
    }

    private volatile boolean requestedMain10;

    String dynamicRange(boolean explainHdr) {
        if (!stream10bit) {
            String detail = "";
            if (explainHdr) {
                if (hdrDecoder == null) detail = " · 当前解码配置不支持此分辨率的 HDR10";
                else if (!requestedMain10) detail = " · 主机未公布 HEVC Main10 编码能力";
                else detail = " · 已请求 Main10，实际收到 8 位码流";
            }
            return "码流 SDR · 8 位" + detail;
        }
        String transfer = outputTransfer == android.media.MediaFormat.COLOR_TRANSFER_ST2084 ? " · 解码输出 PQ" : "";
        return "HEVC Main10 · 主机 " + (hostHdr ? "HDR" : "SDR") + transfer;
    }
    volatile boolean stream444;
    private final CountDownLatch end = new CountDownLatch(1);
    private volatile boolean closed;
    private final java.util.concurrent.atomic.AtomicReference<String> failure = new java.util.concurrent.atomic.AtomicReference<>();
    private boolean nativeOwner, connected;
    final Handshake handshake;

    SunshineStream(
            DesktopSession desktop,
            Wire wire,
            Handshake handshake,
            int width,
            int height,
            int fps,
            int bitrate,
            boolean hevc)
            throws Exception {
        this.desktop = desktop;
        this.handshake = handshake;
        this.offer = handshake.offer;
        this.width = width;
        this.height = height;
        this.fps = fps;
        this.bitrate = bitrate;
        this.hevc = hevc;
        hdrDecoder = hevc ? desktop.hdrDecoder(width, height) : null;
        high444Decoder = desktop.trueColor ? desktop.high444Decoder(width, height) : null;
        relay = new StreamRelay(wire, offer.getId(), offer.getPort(), desktop.streamChannels,
                desktop::transmit);
    }

    // Allocate only the negotiated SDR decoder. Configuration and Surface
    // ownership stay with DesktopSession after it sees the first keyframe.
    private volatile DecoderPreparation<MediaCodec> preparing;

    private synchronized void prepareDecoder(boolean h265) {
        if (ended() || desktop.softwareDecode || preparing != null) return;
        String mime = h265 ? MediaFormat.MIMETYPE_VIDEO_HEVC : MediaFormat.MIMETYPE_VIDEO_AVC;
        preparing = DecoderPreparation.allocateDecoder(mime);
    }

    MediaCodec takeDecoder(String mime) {
        return preparing == null ? null : preparing.take(mime);
    }

    private synchronized void discardDecoder() {
        if (preparing != null) preparing.close();
    }

    void start() {
        new Thread(this::run, "meetdesk-gamestream").start();
    }

    private SunshineResponse request(String path) throws Exception {
        if (closed) throw new EOFException();
        return handshake.request(path);
    }

    static final class Handshake {
        private final SSLSocketFactory tls;
        private final X509Certificate identity;

        final MeetdeskStreamOffer offer;
        private final HostnameVerifier verifier;

        Handshake(MeetdeskStreamOffer offer) throws Exception {
            this.offer = offer;
            // A reply containing just the request ID means host startup failed.
            if (offer.getId() != 0 && offer.equals(MeetdeskStreamOffer.newBuilder()
                    .setId(offer.getId()).build()))
                throw new IOException("主机未能启动 Sunshine，继续使用 RustDesk");
            if (!offer.getToken().matches("[0-9A-Fa-f]{64}") || offer.getCertificate().length() > 4096)
                throw new IOException("串流授权无效");
            X509Certificate cert =
                    (X509Certificate)
                            CertificateFactory.getInstance("X.509")
                                    .generateCertificate(offer.getCertificateBytes().newInput());
            identity = cert;
            KeyStore roots = KeyStore.getInstance(KeyStore.getDefaultType());
            roots.load(null);
            roots.setCertificateEntry("sunshine", cert);
            TrustManagerFactory tm =
                    TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
            tm.init(roots);
            SSLContext ssl = SSLContext.getInstance("TLS");
            ssl.init(null, tm.getTrustManagers(), null);
            tls = ssl.getSocketFactory();
            // The loopback address identifies the relay. The authenticated offer identifies Sunshine.
            verifier =
                    (host, session) -> {
                        try {
                            return "127.0.0.1".equals(host)
                                    && identity.equals(session.getPeerCertificates()[0]);
                        } catch (SSLPeerUnverifiedException e) {
                            return false;
                        }
                    };
        }

        SunshineResponse request(String path) throws Exception {
            URL url =
                    new URL(
                            "https://127.0.0.1:"
                                    + (offer.getPort() - 5)
                                    + "/"
                                    + path
                                    + (path.contains("?") ? "&" : "?")
                                    + "uniqueid=0123456789ABCDEF&uuid="
                                    + UUID.randomUUID());
            HttpsURLConnection c = (HttpsURLConnection) url.openConnection(Proxy.NO_PROXY);
            c.setSSLSocketFactory(tls);
            c.setHostnameVerifier(verifier);
            c.setInstanceFollowRedirects(false);
            String operation = path.split("\\?", 2)[0];
            // Share only the discovery connection within this certificate-pinned handshake.
            boolean discovery = operation.equals("serverinfo") || operation.equals("applist");
            c.setRequestProperty("Connection", discovery ? "keep-alive" : "close");
            android.util.Log.d("MeetDeskStream", operation);
            c.setRequestProperty("X-MeetDesk-Session", offer.getToken());
            c.setReadTimeout(operation.equals("launch") || operation.equals("resume")
                    ? DesktopSession.StreamDeadline.LAUNCH_MS : 12000);
            c.setConnectTimeout(4000);
            try (InputStream in = c.getInputStream()) {
                XmlPullParser xml = Xml.newPullParser();
                xml.setInput(in, "UTF-8");
                return SunshineResponse.parse(xml);
            } catch (IOException failure) {
                throw new IOException(operation + " · " + failure.getMessage(), failure);
            } finally {
                c.disconnect();
            }
        }
    }

    private void run() {
        String problem = "";
        boolean reported = false;
        try {
            java.util.Map<String, String> info = request("serverinfo").fields;
            if ("500".equals(info.get("meetdeskMinLiveKbps"))) minLiveKbps = 500;
            if (info.get("appversion") == null) throw new IOException("串流主机未报告版本");
            int app = 0;
            try {
                app = Integer.parseInt(info.get("meetdeskDesktopAppId"));
            } catch (NumberFormatException ignored) {
                // Older hosts advertise the desktop only in their application list.
            }
            if (app <= 0) {
                app = request("applist").desktopId;
                if (app <= 0) throw new IOException("缺少桌面串流入口");
            }
            int running = Integer.parseInt(info.getOrDefault("currentgame", "0"));
            if (running != 0 && running != app) throw new IOException("主机正在串流其他应用");
            byte[] key = new byte[16], iv = new byte[16];
            SecureRandom random = new SecureRandom();
            random.nextBytes(key);
            int keyId = random.nextInt();
            ByteBuffer.wrap(iv).putInt(keyId);
            StringBuilder hex = new StringBuilder(32);
            for (byte b : key) hex.append(String.format(java.util.Locale.ROOT, "%02x", b));
            int modes = Integer.parseInt(info.getOrDefault("ServerCodecModeSupport", "1"));
            int formats = videoFormats(modes, hevc, high444Decoder != null, hdrDecoder != null);
            requestedMain10 = tenBit(formats);
            String path =
                    (running == 0 ? "launch" : "resume")
                            + "?appid="
                            + app
                            + "&mode="
                            + width
                            + "x"
                            + height
                            + "x"
                            + fps
                            + "&additionalStates=1&sops=0&rikey="
                            + hex
                            + "&rikeyid="
                            + keyId
                            + (requestedMain10 ? "&hdrMode=1" : "")
                            + "&localAudioPlayMode=1&surroundAudioInfo=196610&remoteControllersBitmap=0&gcmap=0&gcpersist=0&corever=1";
            String endpoint = request(path).fields.get("sessionUrl0");
            URI rtsp = new URI(endpoint);
            if (rtsp.getPort() != offer.getPort() + 21
                    || !("rtsp".equals(rtsp.getScheme()) || "rtspenc".equals(rtsp.getScheme())))
                throw new IOException("无效的串流协商地址");
            endpoint = rtsp.getScheme() + "://127.0.0.1:" + rtsp.getPort();
            synchronized (NATIVE_RUN) {
                synchronized (this) {
                    if (closed) return;
                    nativeOwner = true;
                }
                boolean started = false;
                try {
                    int code =
                            startNative(
                                    info.get("appversion"),
                                    info.getOrDefault("GfeVersion", ""),
                                    modes,
                                    endpoint,
                                    width,
                                    height,
                                    fps,
                                    bitrate,
                                    formats,
                                    key,
                                    iv);
                    if (code != 0) throw new IOException("串流协商失败 (" + code + ")");
                    started = true;
                    synchronized (this) {
                        connected = true;
                    }
                    if (supportsGamepad()) desktop.gamepadsReady(this);
                    // The UI statistics timer starts only after the first decoder input.
                    // Monitor from native connection success, even with no RustDesk video.
                    watchdog.check(pictures, android.os.SystemClock.elapsedRealtime());
                    while (!end.await(1, TimeUnit.SECONDS)) {
                        checkVideoProgress(android.os.SystemClock.elapsedRealtime());
                    }
                    // Resume RustDesk before waiting for the native transport to drain.
                    // The worker owns NATIVE_RUN, so a retry cannot overlap native teardown.
                    desktop.streamEnded(this, failure.get());
                    reported = true;
                } finally {
                    synchronized (this) {
                        nativeOwner = false;
                        connected = false;
                    }
                    inputThread.post(controllers::clear);
                    finishNative(started, closed);
                }
            }
        } catch (Exception e) {
            problem = e.getMessage();
        } finally {
            discardDecoder();
            relay.close();
            if (!reported) {
                String cause = failure.get();
                desktop.streamEnded(this, cause != null ? cause : problem);
            }
        }
    }

    private boolean frame(ByteBuffer data, int number, long pts, boolean key, boolean hevc, boolean yuv444, boolean tenBit, boolean hdr, int w, int h, int hostTenthsMs, long assemblyUs) {
        frames.record(number, hostTenthsMs, assemblyUs);
        stream10bit = tenBit;
        hostHdr = hdr;
        stream444 = yuv444;
        return !closed && desktop.streamFrame(this, data, pts, key, hevc, w, h);
    }

    boolean ended() {
        return closed || end.getCount() == 0;
    }

    // A stream has one decoder output thread at a time. It is joined before replacement.
    private volatile long pictures;
    private final VideoWatchdog watchdog = new VideoWatchdog();

    String recoverySummary() {
        return watchdog.summary(pictures);
    }

    void pictureDecoded() {
        pictures++;
    }

    static final class VideoWatchdog {
        enum Action { WAIT, KEY_FRAME, FALLBACK }

        private long observed = -1, since;
        private int requests, recovered;

        // The readout can refresh between decoded output and the next watchdog tick.
        synchronized String summary(long decoded) {
            int count = recovered;
            if (requests > 0 && observed > 0) {
                if (decoded == observed)
                    return requests == 1 ? "画面中断 · 已请求关键帧" : "画面中断 · 已再次请求关键帧";
                count++;
            }
            return count == 0 ? "" : "画面已恢复 · 本次串流共恢复 " + count + " 次";
        }

        synchronized Action check(long decoded, long now) {
            if (observed != decoded) {
                if (requests > 0 && observed > 0) recovered++;
                observed = decoded;
                since = now;
                requests = 0;
            } else {
                // Retry once during playback in case the first keyframe was also lost.
                // Preserve the 8 s startup and 12 s playback fallback windows.
                long delay = requests == 0 ? 2000 : decoded > 0 && requests == 1 ? 4000 : 6000;
                if (now - since < delay) return Action.WAIT;
                if (requests >= (decoded == 0 ? 1 : 2)) return Action.FALLBACK;
                requests++;
                since = now;
                return Action.KEY_FRAME;
            }
            return Action.WAIT;
        }
    }

    synchronized void refreshPicture() {
        if (connected && !ended()) requestIdrNative();
    }

    private synchronized void checkVideoProgress(long now) {
        if (!connected || ended()) return;
        switch (watchdog.check(pictures, now)) {
            case KEY_FRAME:
                requestIdrNative();
                break;
            case FALLBACK:
                failure.compareAndSet(null, "Sunshine 视频中断，请求关键帧后仍未恢复");
                close();
                break;
            case WAIT:
                break;
        }
    }

    private void terminated(int reason) {
        if (!closed) failure.compareAndSet(null, terminationMessage(reason));
        end.countDown();
    }

    static String terminationMessage(int reason) {
        switch (reason) {
            case 0: return "串流主机已结束 Sunshine";
            case -100: return "Sunshine 未收到视频数据";
            case -101: return "Sunshine 未收到完整视频帧";
            case -102: return "Sunshine 连接提前结束";
            case -103: return "Sunshine 无法捕获受保护的画面";
            case -104: return "Sunshine 主机画面转换失败";
            default: return "Sunshine 连接已中断（" + reason + "）";
        }
    }

    void decoderFailed(Exception error) {
        String detail = error.getMessage();
        failure.compareAndSet(null, "Sunshine 解码失败" + (detail == null ? "" : " · " + detail));
        close();
    }

    synchronized boolean supportsTouch() {
        return offer.getTouchscreen()
                && connected
                && !ended()
                && desktop.control && desktop.hostInputEnabled
                && supportsTouchNative();
    }

    private final TouchContacts contacts = new TouchContacts(SunshineStream::touchNative);

    synchronized void touch(int action, boolean canceled, int id, float x, float y, float pressure) {
        if (supportsTouch()) contacts.event(action, canceled, id, x, y, pressure);
    }

    synchronized void cancelTouches() {
        if (connected && !ended()) contacts.cancel();
    }

    private static native boolean supportsTouchNative();

    private static native void touchNative(int kind, int id, float x, float y, float pressure);

    private final android.os.Handler inputThread = new android.os.Handler(android.os.Looper.getMainLooper());

    private void rumble(int player, int low, int high) {
        ControllerSlots.Pad pad = controllers.player(player);
        if (pad == null) return;
        inputThread.post(() -> {
            if (!supportsGamepad() || controllers.player(player) != pad) return;
            if (low == 0 && high == 0) {
                if (pad.stopRumble != null) pad.stopRumble.run();
                pad.stopRumble = null;
                return;
            }
            android.view.InputDevice device = android.view.InputDevice.getDevice(pad.device);
            if (device == null) return;
            android.os.Vibrator vibrator = device.getVibrator();
            if (!vibrator.hasVibrator()) return;
            if (android.os.Build.VERSION.SDK_INT >= 31) {
                android.os.VibratorManager manager = device.getVibratorManager();
                int[] ids = manager.getVibratorIds();
                if (ids.length == 2) {
                    android.os.CombinedVibration.ParallelCombination motors = android.os.CombinedVibration.startParallel();
                    if (low != 0) motors.addVibrator(ids[0], rumbleEffect(low));
                    if (high != 0) motors.addVibrator(ids[1], rumbleEffect(high));
                    manager.vibrate(motors.combine());
                    pad.stopRumble = manager::cancel;
                    return;
                }
            }
            vibrator.vibrate(rumbleEffect(Math.max(low, high)));
            pad.stopRumble = vibrator::cancel;
        });
    }

    private static android.os.VibrationEffect rumbleEffect(int magnitude) {
        int amplitude = Math.max(1, (magnitude + 128) / 257);
        return android.os.VibrationEffect.createWaveform(new long[] {1000}, new int[] {amplitude}, 0);
    }

    final ControllerSlots controllers = new ControllerSlots(this::gamepad);

    synchronized boolean supportsGamepad() {
        return offer.getGamepad() && connected && !ended() && desktop.control;
    }

    private synchronized boolean gamepad(int player, int present, ControllerSlots.Pad pad) {
        return supportsGamepad()
                && gamepadNative(
                                player,
                                present,
                                pad.buttons | pad.hat,
                                pad.lt,
                                pad.rt,
                                pad.lx,
                                pad.ly,
                                pad.rx,
                                pad.ry)
                        == 0;
    }

    public synchronized void close() {
        cancelTouches();
        closed = true;
        discardDecoder();
        if (nativeOwner && !connected) interruptNative();
        relay.close();
        end.countDown();
    }

    static native int videoFormats(int modes, boolean hevc, boolean high444, boolean hdr);
    static native boolean tenBit(int formats);

    private native int startNative(
            String version,
            String gfe,
            int modes,
            String url,
            int width,
            int height,
            int fps,
            int kbps,
            int formats,
            byte[] key,
            byte[] iv);

    private static native void finishNative(boolean started, boolean relayClosed);

    private static native void interruptNative();

    private static native void requestIdrNative();

    private static native int gamepadNative(
            int player, int present, int buttons, int lt, int rt, int lx, int ly, int rx, int ry);
}
