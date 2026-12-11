package com.meetdesk.mobile;

import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.Rect;
import android.hardware.HardwareBuffer;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.os.Build;
import android.os.Bundle;
import android.os.IBinder;
import android.os.Looper;
import android.os.SystemClock;
import android.view.Display;
import android.view.InputDevice;
import android.view.InputEvent;
import android.view.KeyCharacterMap;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.Surface;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.ByteBuffer;

/**
 * Privileged helper process launched via {@code su} + {@code app_process}.
 * Captures the primary display directly from SurfaceFlinger/DisplayManager with
 * secure-layer access (bypassing FLAG_SECURE and MediaProjection) and injects
 * touch/key events via InputManager without requiring AccessibilityService.
 */
public final class RootHostDaemon {
    static final int MSG_READY = 1;
    static final int MSG_FRAME = 2;
    static final int MSG_ERROR = 3;
    static final int MSG_PRIVACY_STATE = 4;

    static final int CMD_KEYFRAME = 1;
    static final int CMD_TOUCH = 2;
    static final int CMD_KEY = 4;
    static final int CMD_TEXT = 5;
    static final int CMD_STOP = 6;
    static final int CMD_REFRESH_CAPTURE = 7;
    static final int CMD_PRIVACY = 8;

    private static final int VIRTUAL_DISPLAY_FLAG_PUBLIC = 1 << 0;
    private static final int VIRTUAL_DISPLAY_FLAG_SECURE = 1 << 2;
    private static final int VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR = 1 << 4;

    private final String socketName;
    private final String token;
    private final int width;
    private final int height;
    private final int dpi;
    private final int appPid;
    private final String packageName;
    private int appUid = -1;

    private volatile boolean stopped;
    private volatile boolean refreshRequested;
    private volatile long lastRefreshTriggerMs;
    private volatile boolean privacyActive;
    private volatile boolean privacyPowerModeUsed;
    private volatile String privacyBacklightPath;
    private volatile int savedBacklight = -1;
    private volatile DataOutputStream activeOut;
    private volatile MediaCodec encoder;
    private volatile Object inputManager;
    private volatile Method injectInputMethod;
    private volatile Object greezeManager;
    private volatile Method greezeThawUids;
    private volatile Method greezeThawPids;
    private long touchDownTime;
    private long lastOffTapMs;
    private final Object inputLock = new Object();

    private RootHostDaemon(
            String socketName,
            String token,
            int width,
            int height,
            int dpi,
            int appPid,
            String packageName) {
        this.socketName = socketName;
        this.token = token;
        this.width = width;
        this.height = height;
        this.dpi = dpi;
        this.appPid = appPid;
        this.packageName = packageName;
    }

    public static void main(String[] args) {
        try {
            Looper.prepareMainLooper();
        } catch (Throwable ignored) {
        }
        exemptHiddenApis();

        if (args.length >= 1 && "--probe".equals(args[0])) {
            runProbe();
            System.exit(0);
            return;
        }
        if (args.length < 5) {
            System.err.println(
                    "Usage: RootHostDaemon <socket> <token> <width> <height> <dpi> [appPid] [pkg]");
            System.exit(2);
            return;
        }
        int width = Integer.parseInt(args[2]);
        int height = Integer.parseInt(args[3]);
        int dpi = Integer.parseInt(args[4]);
        int appPid = args.length >= 6 ? Integer.parseInt(args[5]) : -1;
        String pkg = args.length >= 7 ? args[6] : "";
        RootHostDaemon daemon =
                new RootHostDaemon(args[0], args[1], width, height, dpi, appPid, pkg);
        int code = daemon.run();
        System.exit(code);
    }

    private static void exemptHiddenApis() {
        if (Build.VERSION.SDK_INT < 28) return;
        try {
            Method forName = Class.class.getDeclaredMethod("forName", String.class);
            Method getDeclaredMethod =
                    Class.class.getDeclaredMethod("getDeclaredMethod", String.class, Class[].class);
            Class<?> vmRuntimeClass = (Class<?>) forName.invoke(null, "dalvik.system.VMRuntime");
            Method getRuntime =
                    (Method) getDeclaredMethod.invoke(vmRuntimeClass, "getRuntime", new Class<?>[0]);
            Method setExemptions =
                    (Method)
                            getDeclaredMethod.invoke(
                                    vmRuntimeClass,
                                    "setHiddenApiExemptions",
                                    new Class<?>[] {String[].class});
            Object runtime = getRuntime.invoke(null);
            setExemptions.invoke(runtime, (Object) new String[] {"L"});
        } catch (Throwable ignored) {
        }
    }

    private static void runProbe() {
        System.out.println("SDK=" + Build.VERSION.SDK_INT + " UID=" + android.os.Process.myUid());
        DisplayInfo info = queryDisplayInfo();
        System.out.println(
                "Display="
                        + info.width
                        + "x"
                        + info.height
                        + " layerStack="
                        + info.layerStack
                        + " state="
                        + info.state);
        try {
            MediaFormat format =
                    MediaFormat.createVideoFormat(
                            "video/x-vnd.on2.vp8",
                            Math.max(2, (info.width / 2) & ~1),
                            Math.max(2, (info.height / 2) & ~1));
            format.setInteger(
                    MediaFormat.KEY_COLOR_FORMAT,
                    MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
            format.setInteger(MediaFormat.KEY_BIT_RATE, 2_000_000);
            format.setInteger(MediaFormat.KEY_FRAME_RATE, 24);
            format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2);
            MediaCodec codec = MediaCodec.createEncoderByType("video/x-vnd.on2.vp8");
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            Surface surface = codec.createInputSurface();
            codec.start();
            CaptureBackend backend =
                    openCapture(
                            surface,
                            Math.max(2, (info.width / 2) & ~1),
                            Math.max(2, (info.height / 2) & ~1),
                            320,
                            info);
            System.out.println("CaptureBackend=" + backend.name());
            MediaCodec.BufferInfo bi = new MediaCodec.BufferInfo();
            long deadline = SystemClock.elapsedRealtime() + 2500;
            int frames = 0;
            int totalBytes = 0;
            while (SystemClock.elapsedRealtime() < deadline && frames < 3) {
                int idx = codec.dequeueOutputBuffer(bi, 100_000);
                if (idx >= 0) {
                    if (bi.size > 0 && (bi.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0) {
                        frames++;
                        totalBytes += bi.size;
                    }
                    codec.releaseOutputBuffer(idx, false);
                }
            }
            System.out.println("EncodedFrames=" + frames + " TotalBytes=" + totalBytes);
            backend.close();
            surface.release();
            codec.release();
        } catch (Throwable t) {
            System.out.println("CaptureProbeFailed=" + t);
            t.printStackTrace(System.out);
        }
        try {
            RootHostDaemon d = new RootHostDaemon("", "", 0, 0, 0, -1, "");
            d.initInput();
            System.out.println(
                    "InputManager=" + (d.inputManager != null ? d.inputManager.getClass().getName() : "null"));
        } catch (Throwable t) {
            System.out.println("InputProbeFailed=" + t);
        }
    }

    private int run() {
        LocalSocket socket = new LocalSocket();
        DataOutputStream out = null;
        try {
            appUid = resolveAppUid(appPid);
            initGreeze();
            applyProcessProtection(true);
            socket.connect(
                    new LocalSocketAddress(socketName, LocalSocketAddress.Namespace.ABSTRACT));
            DataInputStream in =
                    new DataInputStream(new BufferedInputStream(socket.getInputStream()));
            out = new DataOutputStream(new BufferedOutputStream(socket.getOutputStream()));
            activeOut = out;

            out.writeUTF(token);
            out.flush();

            initInput();

            DisplayInfo initialInfo = queryDisplayInfo();
            int encWidth = width > 0 ? (width & ~1) : Math.max(2, initialInfo.width & ~1);
            int encHeight = height > 0 ? (height & ~1) : Math.max(2, initialInfo.height & ~1);
            int targetDpi = dpi > 0 ? dpi : 320;

            Thread commandThread = new Thread(() -> readCommands(in), "meetdesk-root-cmd");
            commandThread.setDaemon(true);
            commandThread.start();

            Thread monitorThread =
                    new Thread(this::monitorDisplayAndProtection, "meetdesk-root-monitor");
            monitorThread.setDaemon(true);
            monitorThread.start();

            boolean announcedReady = false;
            int consecutiveFailures = 0;
            while (!stopped) {
                refreshRequested = false;
                CaptureBackend backend = null;
                Surface surface = null;
                MediaCodec codec = null;
                try {
                    DisplayInfo displayInfo = queryDisplayInfo();
                    MediaFormat format =
                            MediaFormat.createVideoFormat(
                                    "video/x-vnd.on2.vp8", encWidth, encHeight);
                    format.setInteger(
                            MediaFormat.KEY_COLOR_FORMAT,
                            MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
                    format.setInteger(MediaFormat.KEY_BIT_RATE, 2_500_000);
                    format.setInteger(MediaFormat.KEY_FRAME_RATE, 24);
                    format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2);
                    format.setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 300_000);
                    codec = MediaCodec.createEncoderByType("video/x-vnd.on2.vp8");
                    codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
                    surface = codec.createInputSurface();
                    codec.start();
                    encoder = codec;

                    backend = openCapture(surface, encWidth, encHeight, targetDpi, displayInfo);
                    consecutiveFailures = 0;

                    if (!announcedReady) {
                        announcedReady = true;
                        synchronized (out) {
                            out.writeByte(MSG_READY);
                            out.writeInt(encWidth);
                            out.writeInt(encHeight);
                            out.writeUTF(backend.name());
                            out.flush();
                        }
                    } else {
                        requestKeyframe();
                        new Thread(
                                        () -> {
                                            SystemClock.sleep(250);
                                            if (!stopped) requestKeyframe();
                                        },
                                        "meetdesk-root-idr")
                                .start();
                    }

                    MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
                    while (!stopped && !refreshRequested) {
                        int index = codec.dequeueOutputBuffer(info, 100_000);
                        if (index < 0) continue;
                        try {
                            ByteBuffer buffer = codec.getOutputBuffer(index);
                            if (buffer != null
                                    && info.size > 0
                                    && (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0) {
                                byte[] data = new byte[info.size];
                                buffer.position(info.offset);
                                buffer.get(data);
                                boolean key = (info.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0;
                                synchronized (out) {
                                    out.writeByte(MSG_FRAME);
                                    out.writeLong(info.presentationTimeUs / 1000L);
                                    out.writeByte(key ? 1 : 0);
                                    out.writeInt(data.length);
                                    out.write(data);
                                    out.flush();
                                }
                            }
                        } finally {
                            codec.releaseOutputBuffer(index, false);
                        }
                    }
                } catch (IOException ioError) {
                    // Socket disconnected by host app -> terminate daemon cleanly.
                    throw ioError;
                } catch (Throwable captureError) {
                    if (stopped) break;
                    if (!announcedReady) throw captureError;
                    consecutiveFailures++;
                    System.err.println(
                            "RootHostDaemon capture interrupted (attempt "
                                    + consecutiveFailures
                                    + "): "
                                    + describeError(captureError));
                    SystemClock.sleep(Math.min(2000L, 300L * consecutiveFailures));
                } finally {
                    encoder = null;
                    if (backend != null) {
                        try {
                            backend.close();
                        } catch (Throwable ignored) {
                        }
                    }
                    if (surface != null) {
                        try {
                            surface.release();
                        } catch (Throwable ignored) {
                        }
                    }
                    if (codec != null) {
                        try {
                            codec.release();
                        } catch (Throwable ignored) {
                        }
                    }
                }
                if (!stopped && refreshRequested) {
                    // Give SurfaceFlinger a brief moment to settle after screen wake.
                    SystemClock.sleep(150);
                }
            }
            return 0;
        } catch (Throwable t) {
            if (!stopped && out != null) {
                try {
                    synchronized (out) {
                        out.writeByte(MSG_ERROR);
                        out.writeUTF(describeError(t));
                        out.flush();
                    }
                } catch (Throwable ignored) {
                }
            }
            if (!stopped) {
                System.err.println("RootHostDaemon failed: " + describeError(t));
                t.printStackTrace(System.err);
            }
            return 1;
        } finally {
            stopped = true;
            if (privacyActive) {
                try {
                    applyPrivacyMode(false);
                } catch (Throwable ignored) {
                }
            }
            activeOut = null;
            try {
                socket.close();
            } catch (IOException ignored) {
            }
        }
    }

    private void triggerRefresh() {
        unfreezeAppProcess();
        long now = SystemClock.elapsedRealtime();
        if (now - lastRefreshTriggerMs < 1500) return;
        lastRefreshTriggerMs = now;
        refreshRequested = true;
    }

    private void monitorDisplayAndProtection() {
        int lastState = queryDisplayInfo().state;
        long lastOomMs = SystemClock.elapsedRealtime();
        long lastThawMs = lastOomMs;
        while (!stopped) {
            SystemClock.sleep(privacyActive ? 200 : 400);
            if (stopped) break;
            if (privacyActive && !privacyPowerModeUsed && privacyBacklightPath != null) {
                enforceZeroBacklight();
            }
            int state = queryDisplayInfo().state;
            if (state != lastState) {
                unfreezeAppProcess();
                if (lastState != Display.STATE_ON && state == Display.STATE_ON) {
                    if (privacyActive) {
                        enforcePrivacyAfterWake();
                    }
                    triggerRefresh();
                }
                lastState = state;
            }
            long now = SystemClock.elapsedRealtime();
            if (now - lastThawMs >= 1500) {
                unfreezeAppProcess();
                lastThawMs = now;
            }
            if (now - lastOomMs >= 10_000) {
                applyProcessProtection(false);
                lastOomMs = now;
            }
        }
    }

    private synchronized void handlePrivacyCommand(boolean enabled) {
        String error = "";
        try {
            applyPrivacyMode(enabled);
        } catch (Throwable t) {
            error = describeError(t);
        }
        DataOutputStream out = activeOut;
        if (out != null && !stopped) {
            try {
                synchronized (out) {
                    out.writeByte(MSG_PRIVACY_STATE);
                    out.writeByte(privacyActive ? 1 : 0);
                    out.writeUTF(error);
                    out.flush();
                }
            } catch (IOException ignored) {
            }
        }
    }

    private synchronized void applyPrivacyMode(boolean enabled) throws Exception {
        if (enabled == privacyActive) return;
        if (enabled) {
            if (setDisplayPowerMode(0)) {
                privacyPowerModeUsed = true;
                privacyActive = true;
                return;
            }
            String path = findBacklightBrightnessPath();
            if (path == null) {
                throw new IllegalStateException("未找到可用的屏幕电源或背光控制接口");
            }
            int current = readIntFile(path, -1);
            int max = readIntFile(path.replace("/brightness", "/max_brightness"), 255);
            savedBacklight = current > 0 ? current : Math.max(1, max / 3);
            privacyBacklightPath = path;
            privacyPowerModeUsed = false;
            writeProcFileStrict(path, "0");
            privacyActive = true;
        } else {
            boolean usedPowerMode = privacyPowerModeUsed;
            String path = privacyBacklightPath;
            int restore = savedBacklight;
            privacyActive = false;
            privacyPowerModeUsed = false;
            privacyBacklightPath = null;
            savedBacklight = -1;
            if (usedPowerMode) {
                setDisplayPowerMode(2);
            } else if (path != null) {
                int target = restore > 0 ? restore : 128;
                writeProcFile(path, Integer.toString(target));
            }
        }
    }

    private void enforceZeroBacklight() {
        String path = privacyBacklightPath;
        if (path == null) return;
        String current = readShortText(new java.io.File(path));
        if (!"0".equals(current)) {
            writeProcFile(path, "0");
        }
    }

    private void enforcePrivacyAfterWake() {
        if (privacyPowerModeUsed) {
            setDisplayPowerMode(0);
        } else {
            enforceZeroBacklight();
        }
    }

    private static boolean setDisplayPowerMode(int mode) {
        try {
            IBinder token = getPhysicalDisplayToken();
            if (token == null) return false;
            Class<?> sc = Class.forName("android.view.SurfaceControl");
            Method setPower = sc.getMethod("setDisplayPowerMode", IBinder.class, int.class);
            setPower.invoke(null, token, mode);
            return true;
        } catch (Throwable ignored) {
            return false;
        }
    }

    private static String findBacklightBrightnessPath() {
        java.io.File backlightDir = new java.io.File("/sys/class/backlight");
        java.io.File[] children = backlightDir.listFiles();
        if (children != null) {
            for (java.io.File child : children) {
                java.io.File brightness = new java.io.File(child, "brightness");
                if (brightness.isFile()) return brightness.getPath();
            }
        }
        java.io.File legacy = new java.io.File("/sys/class/leds/lcd-backlight/brightness");
        if (legacy.isFile()) return legacy.getPath();
        return null;
    }

    private static int readIntFile(String path, int fallback) {
        try {
            String text = readShortText(new java.io.File(path));
            return text.isEmpty() ? fallback : Integer.parseInt(text);
        } catch (Throwable ignored) {
            return fallback;
        }
    }

    private static void writeProcFileStrict(String path, String value) throws IOException {
        try (java.io.FileOutputStream fos = new java.io.FileOutputStream(path)) {
            fos.write(value.getBytes(java.nio.charset.StandardCharsets.US_ASCII));
        }
    }

    private void initGreeze() {
        try {
            Class<?> sm = Class.forName("android.os.ServiceManager");
            IBinder binder =
                    (IBinder) sm.getMethod("getService", String.class).invoke(null, "greezer");
            if (binder == null) return;
            Class<?> stub = Class.forName("miui.greeze.IGreezeManager$Stub");
            Object mgr = stub.getMethod("asInterface", IBinder.class).invoke(null, binder);
            if (mgr == null) return;
            greezeManager = mgr;
            try {
                greezeThawUids =
                        mgr.getClass().getMethod("thawUids", int[].class, int.class, String.class);
            } catch (NoSuchMethodException ignored) {
            }
            try {
                greezeThawPids =
                        mgr.getClass().getMethod("thawPids", int[].class, int.class, String.class);
            } catch (NoSuchMethodException ignored) {
            }
        } catch (Throwable ignored) {
        }
    }

    private void unfreezeAppProcess() {
        if (appPid <= 0) return;
        Object mgr = greezeManager;
        if (mgr != null) {
            try {
                if (appUid > 0 && greezeThawUids != null) {
                    greezeThawUids.invoke(mgr, new int[] {appUid}, 9999, "meetdesk-root");
                }
                if (greezeThawPids != null) {
                    greezeThawPids.invoke(mgr, new int[] {appPid}, 9999, "meetdesk-root");
                }
            } catch (Throwable ignored) {
            }
        }
        unfreezeCgroup(appPid);
    }

    private static void unfreezeCgroup(int pid) {
        try (java.io.BufferedReader reader =
                new java.io.BufferedReader(new java.io.FileReader("/proc/" + pid + "/cgroup"))) {
            String line;
            while ((line = reader.readLine()) != null) {
                int idx = line.indexOf("::");
                if (idx < 0) continue;
                String rel = line.substring(idx + 2).trim();
                if (rel.isEmpty() || "/".equals(rel)) continue;
                java.io.File dir = new java.io.File("/sys/fs/cgroup" + rel);
                for (int depth = 0; depth < 3 && dir != null; depth++) {
                    java.io.File freeze = new java.io.File(dir, "cgroup.freeze");
                    if (freeze.isFile()) {
                        String val = readShortText(freeze);
                        if (!"0".equals(val)) {
                            writeProcFile(freeze.getPath(), "0");
                        }
                    }
                    dir = dir.getParentFile();
                    if (dir != null && "/sys/fs/cgroup".equals(dir.getPath())) break;
                }
            }
        } catch (Throwable ignored) {
        }
    }

    private static String readShortText(java.io.File file) {
        try (java.io.FileInputStream fis = new java.io.FileInputStream(file)) {
            byte[] buf = new byte[16];
            int n = fis.read(buf);
            return n > 0 ? new String(buf, 0, n, java.nio.charset.StandardCharsets.US_ASCII).trim() : "";
        } catch (Throwable ignored) {
            return "";
        }
    }

    private static int resolveAppUid(int pid) {
        if (pid <= 0) return -1;
        try (java.io.BufferedReader reader =
                new java.io.BufferedReader(new java.io.FileReader("/proc/" + pid + "/status"))) {
            String line;
            while ((line = reader.readLine()) != null) {
                if (line.startsWith("Uid:")) {
                    String[] parts = line.substring(4).trim().split("\\s+");
                    if (parts.length > 0) return Integer.parseInt(parts[0]);
                }
            }
        } catch (Throwable ignored) {
        }
        return -1;
    }

    private void applyProcessProtection(boolean initial) {
        writeProcFile("/proc/self/oom_score_adj", "-1000");
        if (appPid > 0) {
            writeProcFile("/proc/" + appPid + "/oom_score_adj", "-900");
        }
        unfreezeAppProcess();
        if (initial && packageName != null && !packageName.isEmpty()) {
            runQuietCommand("cmd", "deviceidle", "whitelist", "+" + packageName);
            runQuietCommand("cmd", "appops", "set", packageName, "RUN_IN_BACKGROUND", "allow");
            runQuietCommand("cmd", "appops", "set", packageName, "RUN_ANY_IN_BACKGROUND", "allow");
            runQuietCommand("cmd", "activity", "set-standby-bucket", packageName, "active");
            // Exempt from Xiaomi/HyperOS PowerKeeper background freezing (GreezeManager).
            runQuietCommand(
                    "content",
                    "update",
                    "--uri",
                    "content://com.miui.powerkeeper.configure/userTable",
                    "--bind",
                    "bgControl:s:noRestrict",
                    "--where",
                    "pkgName='" + packageName + "'");
        }
    }

    private static void writeProcFile(String path, String value) {
        try (java.io.FileOutputStream fos = new java.io.FileOutputStream(path)) {
            fos.write(value.getBytes(java.nio.charset.StandardCharsets.US_ASCII));
        } catch (Throwable ignored) {
        }
    }

    private static void runQuietCommand(String... command) {
        try {
            Process p = new ProcessBuilder(command).redirectErrorStream(true).start();
            p.waitFor(2, java.util.concurrent.TimeUnit.SECONDS);
            p.destroy();
        } catch (Throwable ignored) {
        }
    }

    private static String describeError(Throwable t) {
        Throwable cause = t;
        while (cause.getCause() != null && cause.getCause() != cause) {
            cause = cause.getCause();
        }
        String msg = cause.getMessage();
        return msg != null && !msg.isEmpty()
                ? cause.getClass().getSimpleName() + ": " + msg
                : cause.getClass().getSimpleName();
    }

    private void readCommands(DataInputStream in) {
        try {
            while (!stopped) {
                int cmd = in.readUnsignedByte();
                switch (cmd) {
                    case CMD_KEYFRAME:
                        requestKeyframe();
                        break;
                    case CMD_TOUCH: {
                        int action = in.readInt();
                        float x = in.readFloat();
                        float y = in.readFloat();
                        injectTouch(action, x, y);
                        break;
                    }
                    case CMD_KEY: {
                        int keyCode = in.readInt();
                        int metaState = in.readInt();
                        injectKeyTap(keyCode, metaState);
                        break;
                    }
                    case CMD_TEXT: {
                        String text = in.readUTF();
                        injectText(text);
                        break;
                    }
                    case CMD_STOP:
                        stopped = true;
                        return;
                    case CMD_REFRESH_CAPTURE:
                        triggerRefresh();
                        break;
                    case CMD_PRIVACY:
                        handlePrivacyCommand(in.readUnsignedByte() != 0);
                        break;
                    default:
                        break;
                }
            }
        } catch (IOException e) {
            stopped = true;
        }
    }

    private void requestKeyframe() {
        MediaCodec codec = encoder;
        if (codec == null) return;
        Bundle params = new Bundle();
        params.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0);
        try {
            codec.setParameters(params);
        } catch (IllegalStateException ignored) {
        }
    }

    // ---- Input injection ----

    private void initInput() {
        try {
            Class<?> cls;
            try {
                cls = Class.forName("android.hardware.input.InputManagerGlobal");
            } catch (ClassNotFoundException e) {
                cls = Class.forName("android.hardware.input.InputManager");
            }
            Method getInstance = cls.getMethod("getInstance");
            inputManager = getInstance.invoke(null);
            injectInputMethod = cls.getMethod("injectInputEvent", InputEvent.class, int.class);
        } catch (Throwable t) {
            System.err.println("InputManager init failed: " + describeError(t));
        }
    }

    private void injectEvent(InputEvent event) {
        Object mgr = inputManager;
        Method method = injectInputMethod;
        if (mgr == null || method == null) return;
        try {
            method.invoke(mgr, event, 0); // INJECT_INPUT_EVENT_MODE_ASYNC
        } catch (Throwable ignored) {
        }
    }

    private void injectTouch(int action, float x, float y) {
        synchronized (inputLock) {
            long now = SystemClock.uptimeMillis();
            if (action == MotionEvent.ACTION_DOWN) {
                if (queryDisplayInfo().state != Display.STATE_ON) {
                    if (lastOffTapMs != 0 && now - lastOffTapMs <= 450) {
                        lastOffTapMs = 0;
                        wakeDisplay();
                    } else {
                        lastOffTapMs = now;
                    }
                    return;
                }
                lastOffTapMs = 0;
                touchDownTime = now;
            } else if (touchDownTime == 0) {
                if (queryDisplayInfo().state != Display.STATE_ON) return;
                touchDownTime = now;
            }
            MotionEvent event = MotionEvent.obtain(touchDownTime, now, action, x, y, 0);
            event.setSource(InputDevice.SOURCE_TOUCHSCREEN);
            try {
                injectEvent(event);
            } finally {
                event.recycle();
            }
            if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL) {
                touchDownTime = 0;
            }
        }
    }

    private void wakeDisplay() {
        unfreezeAppProcess();
        injectKeyTap(KeyEvent.KEYCODE_WAKEUP, 0);
        new Thread(
                        () -> {
                            SystemClock.sleep(120);
                            if (!stopped && queryDisplayInfo().state != Display.STATE_ON) {
                                runQuietCommand("input", "keyevent", "KEYCODE_WAKEUP");
                            }
                            if (!stopped) triggerRefresh();
                        },
                        "meetdesk-root-wake")
                .start();
    }

    private void injectKeyTap(int keyCode, int metaState) {
        if (keyCode == KeyEvent.KEYCODE_UNKNOWN) return;
        long now = SystemClock.uptimeMillis();
        KeyEvent down =
                new KeyEvent(
                        now,
                        now,
                        KeyEvent.ACTION_DOWN,
                        keyCode,
                        0,
                        metaState,
                        KeyCharacterMap.VIRTUAL_KEYBOARD,
                        0,
                        0,
                        InputDevice.SOURCE_KEYBOARD);
        KeyEvent up =
                new KeyEvent(
                        now,
                        now,
                        KeyEvent.ACTION_UP,
                        keyCode,
                        0,
                        metaState,
                        KeyCharacterMap.VIRTUAL_KEYBOARD,
                        0,
                        0,
                        InputDevice.SOURCE_KEYBOARD);
        injectEvent(down);
        injectEvent(up);
    }

    private void injectText(String text) {
        if (text == null || text.isEmpty()) return;
        KeyCharacterMap kcm = KeyCharacterMap.load(KeyCharacterMap.VIRTUAL_KEYBOARD);
        KeyEvent[] events = kcm.getEvents(text.toCharArray());
        if (events != null && events.length > 0) {
            for (KeyEvent event : events) {
                injectEvent(event);
            }
            return;
        }
        long now = SystemClock.uptimeMillis();
        KeyEvent multi = new KeyEvent(now, text, KeyCharacterMap.VIRTUAL_KEYBOARD, 0);
        injectEvent(multi);
    }

    // ---- Display info & secure screen capture ----

    private static final class DisplayInfo {
        final int width;
        final int height;
        final int layerStack;
        final int state;

        DisplayInfo(int width, int height, int layerStack, int state) {
            this.width = width;
            this.height = height;
            this.layerStack = layerStack;
            this.state = state;
        }
    }

    private static DisplayInfo queryDisplayInfo() {
        try {
            Class<?> dmgClass = Class.forName("android.hardware.display.DisplayManagerGlobal");
            Object dmg = dmgClass.getMethod("getInstance").invoke(null);
            Object info = dmgClass.getMethod("getDisplayInfo", int.class).invoke(dmg, 0);
            if (info != null) {
                int w = info.getClass().getField("logicalWidth").getInt(info);
                int h = info.getClass().getField("logicalHeight").getInt(info);
                int stack = 0;
                int state = Display.STATE_ON;
                try {
                    stack = info.getClass().getField("layerStack").getInt(info);
                } catch (Throwable ignored) {
                }
                try {
                    state = info.getClass().getField("state").getInt(info);
                } catch (Throwable ignored) {
                }
                if (w > 0 && h > 0) return new DisplayInfo(w, h, stack, state);
            }
        } catch (Throwable ignored) {
        }
        return new DisplayInfo(1080, 1920, 0, Display.STATE_ON);
    }

    private interface CaptureBackend extends AutoCloseable {
        String name();
    }

    private static CaptureBackend openCapture(
            Surface surface, int width, int height, int dpi, DisplayInfo displayInfo)
            throws Exception {
        StringBuilder errors = new StringBuilder();

        // Strategy 1: SurfaceControl.createDisplay(name, secure=true) — Android 8..14
        try {
            return createSurfaceControlCapture(surface, width, height, displayInfo);
        } catch (Throwable t) {
            errors.append("SurfaceControl: ").append(describeError(t)).append("; ");
        }

        // Strategy 2: DisplayManagerGlobal / IDisplayManager with VIRTUAL_DISPLAY_FLAG_SECURE — Android 11..17
        try {
            return createSecureVirtualDisplay(surface, width, height, dpi);
        } catch (Throwable t) {
            errors.append("SecureVirtualDisplay: ").append(describeError(t)).append("; ");
        }

        // Strategy 3: SurfaceFlinger ScreenCapture (captureSecureLayers=true) — Android 12..17 fallback
        try {
            return createScreenCaptureLoop(surface, width, height);
        } catch (Throwable t) {
            errors.append("ScreenCapture: ").append(describeError(t)).append("; ");
        }

        // Strategy 4: DisplayManager.createVirtualDisplay(name, w, h, displayIdToMirror, surface) — Android 15+
        try {
            return createDisplayManagerMirror(surface, width, height);
        } catch (Throwable t) {
            errors.append("DisplayManagerMirror: ").append(describeError(t));
        }

        throw new IllegalStateException("所有 Root 屏幕采集方式均失败 (" + errors + ")");
    }

    private static CaptureBackend createSurfaceControlCapture(
            Surface surface, int width, int height, DisplayInfo displayInfo) throws Exception {
        Class<?> sc = Class.forName("android.view.SurfaceControl");
        Method createDisplay = sc.getMethod("createDisplay", String.class, boolean.class);
        IBinder display = (IBinder) createDisplay.invoke(null, "MeetDeskRoot", true);
        if (display == null) throw new IllegalStateException("createDisplay returned null");
        try {
            Method openTx = sc.getMethod("openTransaction");
            Method closeTx = sc.getMethod("closeTransaction");
            Method setSurface = sc.getMethod("setDisplaySurface", IBinder.class, Surface.class);
            Method setProjection =
                    sc.getMethod(
                            "setDisplayProjection",
                            IBinder.class,
                            int.class,
                            Rect.class,
                            Rect.class);
            Method setLayerStack = sc.getMethod("setDisplayLayerStack", IBinder.class, int.class);
            Method destroyDisplay = sc.getMethod("destroyDisplay", IBinder.class);

            openTx.invoke(null);
            try {
                setSurface.invoke(null, display, surface);
                setProjection.invoke(
                        null,
                        display,
                        0,
                        new Rect(0, 0, displayInfo.width, displayInfo.height),
                        new Rect(0, 0, width, height));
                setLayerStack.invoke(null, display, displayInfo.layerStack);
            } finally {
                closeTx.invoke(null);
            }
            return new CaptureBackend() {
                @Override
                public String name() {
                    return "SurfaceControl(secure)";
                }

                @Override
                public void close() {
                    try {
                        destroyDisplay.invoke(null, display);
                    } catch (Throwable ignored) {
                    }
                }
            };
        } catch (Throwable t) {
            try {
                sc.getMethod("destroyDisplay", IBinder.class).invoke(null, display);
            } catch (Throwable ignored) {
            }
            throw t;
        }
    }

    private static CaptureBackend createSecureVirtualDisplay(
            Surface surface, int width, int height, int dpi) throws Exception {
        Class<?> vdcClass = Class.forName("android.hardware.display.VirtualDisplayConfig");
        Class<?> builderClass =
                Class.forName("android.hardware.display.VirtualDisplayConfig$Builder");
        Constructor<?> ctor =
                builderClass.getConstructor(String.class, int.class, int.class, int.class);
        Object builder = ctor.newInstance("MeetDeskRoot", width, height, dpi);
        builderClass.getMethod("setSurface", Surface.class).invoke(builder, surface);
        int flags = VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR | VIRTUAL_DISPLAY_FLAG_SECURE;
        builderClass.getMethod("setFlags", int.class).invoke(builder, flags);
        try {
            builderClass
                    .getMethod("setDisplayIdToMirror", int.class)
                    .invoke(builder, Display.DEFAULT_DISPLAY);
        } catch (NoSuchMethodException ignored) {
        }
        Object config = builderClass.getMethod("build").invoke(builder);

        Class<?> dmgClass = Class.forName("android.hardware.display.DisplayManagerGlobal");
        Object dmg = dmgClass.getMethod("getInstance").invoke(null);

        // Try invoking IDisplayManager directly so we control the packageName for uid=0.
        Field dmField = dmgClass.getDeclaredField("mDm");
        dmField.setAccessible(true);
        Object idm = dmField.get(dmg);
        Class<?> idmClass = idm.getClass();

        Class<?> cbInterface =
                Class.forName("android.hardware.display.IVirtualDisplayCallback");
        Class<?> cbStub =
                Class.forName("android.hardware.display.IVirtualDisplayCallback$Stub");
        Object callback =
                java.lang.reflect.Proxy.newProxyInstance(
                        cbInterface.getClassLoader(),
                        new Class<?>[] {cbInterface},
                        (proxy, method, args) -> {
                            if ("asBinder".equals(method.getName())) {
                                return new android.os.Binder();
                            }
                            return null;
                        });
        // Prefer a real Stub subclass if Proxy is rejected by binder.
        Object binderCallback = createVirtualDisplayCallback(cbStub);
        if (binderCallback != null) callback = binderCallback;

        Method createMethod = null;
        for (Method m : idmClass.getMethods()) {
            if ("createVirtualDisplay".equals(m.getName())) {
                Class<?>[] params = m.getParameterTypes();
                if (params.length >= 4 && params[0].isAssignableFrom(vdcClass)) {
                    createMethod = m;
                    break;
                }
            }
        }
        if (createMethod == null) {
            throw new NoSuchMethodException("IDisplayManager.createVirtualDisplay not found");
        }

        String[] packages = new String[] {"android", "root", "com.android.shell"};
        Throwable lastError = null;
        for (String pkg : packages) {
            try {
                Object[] invokeArgs = buildCreateVirtualDisplayArgs(createMethod, config, callback, pkg);
                int displayId = (Integer) createMethod.invoke(idm, invokeArgs);
                if (displayId >= 0) {
                    Object finalCallback = callback;
                    Method releaseMethod =
                            idmClass.getMethod("releaseVirtualDisplay", cbInterface);
                    return new CaptureBackend() {
                        @Override
                        public String name() {
                            return "VirtualDisplay(secure,pkg=" + pkg + ",id=" + displayId + ")";
                        }

                        @Override
                        public void close() {
                            try {
                                releaseMethod.invoke(idm, finalCallback);
                            } catch (Throwable ignored) {
                            }
                        }
                    };
                }
            } catch (Throwable t) {
                lastError = t;
            }
        }
        if (lastError instanceof Exception) throw (Exception) lastError;
        throw new IllegalStateException("createVirtualDisplay failed", lastError);
    }

    private static Object createVirtualDisplayCallback(Class<?> stubClass) {
        try {
            Class<?> dmgCallback =
                    Class.forName(
                            "android.hardware.display.DisplayManagerGlobal$VirtualDisplayCallback");
            Constructor<?>[] ctors = dmgCallback.getDeclaredConstructors();
            for (Constructor<?> c : ctors) {
                c.setAccessible(true);
                Class<?>[] p = c.getParameterTypes();
                Object[] nulls = new Object[p.length];
                try {
                    return c.newInstance(nulls);
                } catch (Throwable ignored) {
                }
            }
        } catch (Throwable ignored) {
        }
        return null;
    }

    private static Object[] buildCreateVirtualDisplayArgs(
            Method method, Object config, Object callback, String packageName) {
        Class<?>[] params = method.getParameterTypes();
        Object[] args = new Object[params.length];
        for (int i = 0; i < params.length; i++) {
            Class<?> p = params[i];
            if (p.isInstance(config)) {
                args[i] = config;
            } else if (p.isInstance(callback)) {
                args[i] = callback;
            } else if (p == String.class) {
                args[i] = packageName;
            } else if (p == int.class) {
                args[i] = 0;
            } else if (p == boolean.class) {
                args[i] = false;
            } else {
                args[i] = null;
            }
        }
        return args;
    }

    private static CaptureBackend createDisplayManagerMirror(
            Surface surface, int width, int height) throws Exception {
        Method create =
                DisplayManager.class.getMethod(
                        "createVirtualDisplay",
                        String.class,
                        int.class,
                        int.class,
                        int.class,
                        Surface.class);
        VirtualDisplay vd =
                (VirtualDisplay)
                        create.invoke(
                                null, "MeetDeskRoot", width, height, Display.DEFAULT_DISPLAY, surface);
        if (vd == null) throw new IllegalStateException("DisplayManager.createVirtualDisplay returned null");
        return new CaptureBackend() {
            @Override
            public String name() {
                return "DisplayManagerMirror";
            }

            @Override
            public void close() {
                vd.release();
            }
        };
    }

    /**
     * Fallback that captures directly from SurfaceFlinger with {@code captureSecureLayers=true}
     * and draws each frame onto the encoder's InputSurface.
     */
    private static CaptureBackend createScreenCaptureLoop(
            Surface surface, int width, int height) throws Exception {
        IBinder displayToken = getPhysicalDisplayToken();
        if (displayToken == null) {
            throw new IllegalStateException("Unable to resolve primary display token");
        }

        Class<?> captureClass;
        Class<?> argsClass;
        Class<?> builderClass;
        try {
            captureClass = Class.forName("android.window.ScreenCapture");
            argsClass = Class.forName("android.window.ScreenCapture$DisplayCaptureArgs");
            builderClass = Class.forName("android.window.ScreenCapture$DisplayCaptureArgs$Builder");
        } catch (ClassNotFoundException e) {
            captureClass = Class.forName("android.view.SurfaceControl");
            argsClass = Class.forName("android.view.SurfaceControl$DisplayCaptureArgs");
            builderClass = Class.forName("android.view.SurfaceControl$DisplayCaptureArgs$Builder");
        }

        Constructor<?> builderCtor = builderClass.getConstructor(IBinder.class);
        Object builder = builderCtor.newInstance(displayToken);
        builderClass.getMethod("setSize", int.class, int.class).invoke(builder, width, height);
        try {
            builderClass.getMethod("setCaptureSecureLayers", boolean.class).invoke(builder, true);
        } catch (NoSuchMethodException ignored) {
        }
        try {
            builderClass.getMethod("setAllowProtected", boolean.class).invoke(builder, true);
        } catch (NoSuchMethodException ignored) {
        }
        Object captureArgs = builderClass.getMethod("build").invoke(builder);
        Method captureDisplay = captureClass.getMethod("captureDisplay", argsClass);

        // Verify one frame works before accepting this backend.
        Object firstBuffer = captureDisplay.invoke(null, captureArgs);
        if (firstBuffer == null) {
            throw new IllegalStateException("captureDisplay returned null");
        }
        drawScreenshotBuffer(firstBuffer, surface, width, height);

        final boolean[] running = new boolean[] {true};
        Thread pump =
                new Thread(
                        () -> {
                            Rect dst = new Rect(0, 0, width, height);
                            while (running[0]) {
                                long start = SystemClock.elapsedRealtime();
                                try {
                                    Object buf = captureDisplay.invoke(null, captureArgs);
                                    if (buf != null) {
                                        drawScreenshotBuffer(buf, surface, dst.right, dst.bottom);
                                    }
                                } catch (Throwable ignored) {
                                    if (!running[0]) break;
                                }
                                long elapsed = SystemClock.elapsedRealtime() - start;
                                long sleep = 41 - elapsed; // ~24 fps
                                if (sleep > 0) SystemClock.sleep(sleep);
                            }
                        },
                        "meetdesk-root-sf-pump");
        pump.setDaemon(true);
        pump.start();

        return new CaptureBackend() {
            @Override
            public String name() {
                return "ScreenCapture(secure)";
            }

            @Override
            public void close() {
                running[0] = false;
                pump.interrupt();
            }
        };
    }

    private static void drawScreenshotBuffer(
            Object screenshotBuffer, Surface surface, int width, int height) throws Exception {
        Bitmap bitmap = null;
        HardwareBuffer hw = null;
        try {
            Method asBitmap = screenshotBuffer.getClass().getMethod("asBitmap");
            bitmap = (Bitmap) asBitmap.invoke(screenshotBuffer);
            try {
                Method getHw = screenshotBuffer.getClass().getMethod("getHardwareBuffer");
                hw = (HardwareBuffer) getHw.invoke(screenshotBuffer);
            } catch (Throwable ignored) {
            }
            if (bitmap != null) {
                Canvas canvas = surface.lockHardwareCanvas();
                try {
                    canvas.drawBitmap(bitmap, null, new Rect(0, 0, width, height), null);
                } finally {
                    surface.unlockCanvasAndPost(canvas);
                }
            }
        } finally {
            if (bitmap != null) bitmap.recycle();
            if (hw != null) hw.close();
        }
    }

    private static IBinder getPhysicalDisplayToken() {
        try {
            Class<?> sc = Class.forName("android.view.SurfaceControl");
            try {
                Method getInternal = sc.getMethod("getInternalDisplayToken");
                IBinder token = (IBinder) getInternal.invoke(null);
                if (token != null) return token;
            } catch (NoSuchMethodException ignored) {
            }
            try {
                Class<?> dcp = Class.forName("com.android.server.display.DisplayControl");
                Method getIds = dcp.getMethod("getPhysicalDisplayIds");
                long[] ids = (long[]) getIds.invoke(null);
                if (ids != null && ids.length > 0) {
                    Method getToken = dcp.getMethod("getPhysicalDisplayToken", long.class);
                    IBinder token = (IBinder) getToken.invoke(null, ids[0]);
                    if (token != null) return token;
                }
            } catch (Throwable ignored) {
            }
            try {
                Method getIds = sc.getMethod("getPhysicalDisplayIds");
                long[] ids = (long[]) getIds.invoke(null);
                if (ids != null && ids.length > 0) {
                    Method getToken = sc.getMethod("getPhysicalDisplayToken", long.class);
                    IBinder token = (IBinder) getToken.invoke(null, ids[0]);
                    if (token != null) return token;
                }
            } catch (NoSuchMethodException ignored) {
            }
            try {
                Method getBuiltIn = sc.getMethod("getBuiltInDisplay", int.class);
                return (IBinder) getBuiltIn.invoke(null, 0);
            } catch (NoSuchMethodException ignored) {
            }
        } catch (Throwable ignored) {
        }
        return null;
    }
}
