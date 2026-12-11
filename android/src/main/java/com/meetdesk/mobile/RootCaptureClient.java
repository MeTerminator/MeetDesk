package com.meetdesk.mobile;

import android.content.Context;
import android.net.LocalServerSocket;
import android.net.LocalSocket;

import java.io.BufferedInputStream;
import java.io.BufferedOutputStream;
import java.io.BufferedReader;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.concurrent.TimeUnit;

/**
 * Manages the {@code su} + {@code app_process} lifecycle for {@link RootHostDaemon}
 * and bridges video frames and input commands over an authenticated abstract LocalSocket.
 */
final class RootCaptureClient implements AutoCloseable {
    interface Listener {
        void onReady(int width, int height, String backend);

        void onFrame(byte[] data, long ptsMs, boolean key);

        void onError(String message);

        default void onPrivacyState(boolean active, String error) {}
    }

    private static final String[] SU_PATHS = {
        "/system/bin/su",
        "/system/xbin/su",
        "/sbin/su",
        "/su/bin/su",
        "/magisk/.core/bin/su",
        "/data/adb/ksu/bin/su",
        "/data/adb/ap/bin/su"
    };

    private static final int CONNECT_TIMEOUT_MS = 20_000;

    private final LocalServerSocket server;
    private final String socketName;
    private final String token;
    private final Process process;
    private final StringBuilder stderrTail = new StringBuilder();
    private volatile LocalSocket client;
    private volatile DataOutputStream out;
    private volatile boolean closed;
    private volatile int actualWidth;
    private volatile int actualHeight;
    private volatile String backendName = "";

    static boolean hasSuBinary() {
        for (String path : SU_PATHS) {
            if (new File(path).exists()) return true;
        }
        String envPath = System.getenv("PATH");
        if (envPath != null) {
            for (String dir : envPath.split(":")) {
                if (!dir.isEmpty() && new File(dir, "su").exists()) return true;
            }
        }
        return false;
    }

    static String shellQuote(String value) {
        return "'" + value.replace("'", "'\\''") + "'";
    }

    static String buildLaunchCommand(
            String apkPath,
            String socketName,
            String token,
            int width,
            int height,
            int dpi,
            int appPid,
            String packageName) {
        return "CLASSPATH="
                + shellQuote(apkPath)
                + " exec /system/bin/app_process /system/bin "
                + RootHostDaemon.class.getName()
                + " "
                + shellQuote(socketName)
                + " "
                + shellQuote(token)
                + " "
                + width
                + " "
                + height
                + " "
                + dpi
                + " "
                + appPid
                + " "
                + shellQuote(packageName != null ? packageName : "")
                + "\n";
    }

    private static String randomHex(int bytes) {
        byte[] raw = new byte[bytes];
        new SecureRandom().nextBytes(raw);
        StringBuilder sb = new StringBuilder(bytes * 2);
        for (byte b : raw) {
            sb.append(Character.forDigit((b >>> 4) & 0xf, 16));
            sb.append(Character.forDigit(b & 0xf, 16));
        }
        return sb.toString();
    }

    RootCaptureClient(Context context, int width, int height, int dpi) throws IOException {
        this.socketName = "meetdesk_root_" + randomHex(12);
        this.token = randomHex(24);
        this.server = new LocalServerSocket(socketName);
        String apkPath = context.getApplicationInfo().sourceDir;
        try {
            this.process = new ProcessBuilder("su").redirectErrorStream(false).start();
            Thread stderrReader =
                    new Thread(this::drainStderr, "meetdesk-root-stderr");
            stderrReader.setDaemon(true);
            stderrReader.start();
            OutputStream stdin = process.getOutputStream();
            String cmd =
                    buildLaunchCommand(
                            apkPath,
                            socketName,
                            token,
                            width,
                            height,
                            dpi,
                            android.os.Process.myPid(),
                            context.getPackageName());
            stdin.write(cmd.getBytes(StandardCharsets.UTF_8));
            stdin.flush();
            stdin.close();
        } catch (IOException e) {
            closeQuietly(server);
            throw new IOException("无法调用 su，请确认设备已获取 Root 权限", e);
        }
    }

    private void drainStderr() {
        try (BufferedReader reader =
                new BufferedReader(
                        new InputStreamReader(process.getErrorStream(), StandardCharsets.UTF_8))) {
            String line;
            while ((line = reader.readLine()) != null) {
                synchronized (stderrTail) {
                    if (stderrTail.length() > 1024) {
                        stderrTail.delete(0, stderrTail.length() - 512);
                    }
                    if (stderrTail.length() > 0) stderrTail.append('\n');
                    stderrTail.append(line);
                }
            }
        } catch (IOException ignored) {
        }
    }

    private String stderrSummary() {
        synchronized (stderrTail) {
            String text = stderrTail.toString().trim();
            if (text.isEmpty()) return "";
            int nl = text.lastIndexOf('\n');
            return nl >= 0 ? text.substring(nl + 1).trim() : text;
        }
    }

    /**
     * Blocks until the root daemon connects, authenticates, and finishes initializing capture.
     * Then enters the frame reading loop until {@link #close()} or daemon exit.
     */
    void runLoop(Listener listener) {
        Thread watchdog =
                new Thread(
                        () -> {
                            long deadline = System.currentTimeMillis() + CONNECT_TIMEOUT_MS;
                            while (!closed && client == null) {
                                if (!process.isAlive() || System.currentTimeMillis() >= deadline) {
                                    closeQuietly(server);
                                    return;
                                }
                                try {
                                    Thread.sleep(100);
                                } catch (InterruptedException e) {
                                    return;
                                }
                            }
                        },
                        "meetdesk-root-connect-watchdog");
        watchdog.setDaemon(true);
        watchdog.start();

        try {
            LocalSocket accepted = server.accept();
            closeQuietly(server);
            if (closed) {
                closeQuietly(accepted);
                return;
            }
            client = accepted;
            DataInputStream in =
                    new DataInputStream(new BufferedInputStream(accepted.getInputStream()));
            out = new DataOutputStream(new BufferedOutputStream(accepted.getOutputStream()));

            String peerToken = in.readUTF();
            if (!token.equals(peerToken)) {
                throw new SecurityException("Root 守护进程握手校验失败");
            }

            while (!closed) {
                int type = in.readUnsignedByte();
                switch (type) {
                    case RootHostDaemon.MSG_READY: {
                        actualWidth = in.readInt();
                        actualHeight = in.readInt();
                        backendName = in.readUTF();
                        listener.onReady(actualWidth, actualHeight, backendName);
                        break;
                    }
                    case RootHostDaemon.MSG_FRAME: {
                        long ptsMs = in.readLong();
                        boolean key = (in.readUnsignedByte() & 1) != 0;
                        int length = in.readInt();
                        if (length < 0 || length > 32 * 1024 * 1024) {
                            throw new IOException("异常视频帧长度: " + length);
                        }
                        byte[] data = new byte[length];
                        in.readFully(data);
                        listener.onFrame(data, ptsMs, key);
                        break;
                    }
                    case RootHostDaemon.MSG_ERROR: {
                        String msg = in.readUTF();
                        if (!closed) listener.onError(msg);
                        return;
                    }
                    case RootHostDaemon.MSG_PRIVACY_STATE: {
                        boolean active = (in.readUnsignedByte() & 1) != 0;
                        String error = in.readUTF();
                        if (!closed) listener.onPrivacyState(active, error);
                        break;
                    }
                    default:
                        throw new IOException("未知 Root 守护进程消息类型: " + type);
                }
            }
        } catch (Throwable t) {
            if (!closed) {
                String detail = stderrSummary();
                if (client == null) {
                    String msg =
                            !process.isAlive()
                                    ? "未获得 Root 权限或守护进程启动失败"
                                    : "等待 Root 权限授权超时";
                    if (!detail.isEmpty()) msg += " (" + detail + ")";
                    listener.onError(msg);
                } else {
                    String msg = t.getMessage();
                    if (msg == null || msg.isEmpty()) msg = t.getClass().getSimpleName();
                    if (!detail.isEmpty()) msg += " (" + detail + ")";
                    listener.onError("Root 屏幕采集已中断: " + msg);
                }
            }
        } finally {
            close();
        }
    }

    int width() {
        return actualWidth;
    }

    int height() {
        return actualHeight;
    }

    String backendName() {
        return backendName;
    }

    void requestKeyframe() {
        send(o -> o.writeByte(RootHostDaemon.CMD_KEYFRAME));
    }

    void requestRefreshCapture() {
        send(o -> o.writeByte(RootHostDaemon.CMD_REFRESH_CAPTURE));
    }

    void setPrivacy(boolean enabled) {
        send(
                o -> {
                    o.writeByte(RootHostDaemon.CMD_PRIVACY);
                    o.writeByte(enabled ? 1 : 0);
                });
    }

    void sendTouch(int action, float x, float y) {
        send(
                o -> {
                    o.writeByte(RootHostDaemon.CMD_TOUCH);
                    o.writeInt(action);
                    o.writeFloat(x);
                    o.writeFloat(y);
                });
    }

    void sendKey(int keyCode, int metaState) {
        send(
                o -> {
                    o.writeByte(RootHostDaemon.CMD_KEY);
                    o.writeInt(keyCode);
                    o.writeInt(metaState);
                });
    }

    void sendText(String text) {
        if (text == null || text.isEmpty()) return;
        send(
                o -> {
                    o.writeByte(RootHostDaemon.CMD_TEXT);
                    o.writeUTF(text);
                });
    }

    private interface Writer {
        void write(DataOutputStream out) throws IOException;
    }

    private void send(Writer writer) {
        DataOutputStream stream = out;
        if (closed || stream == null) return;
        synchronized (stream) {
            try {
                writer.write(stream);
                stream.flush();
            } catch (IOException ignored) {
            }
        }
    }

    @Override
    public void close() {
        if (closed) return;
        closed = true;
        DataOutputStream stream = out;
        if (stream != null) {
            synchronized (stream) {
                try {
                    stream.writeByte(RootHostDaemon.CMD_STOP);
                    stream.flush();
                } catch (IOException ignored) {
                }
            }
        }
        closeQuietly(client);
        closeQuietly(server);
        if (process != null) {
            try {
                if (!process.waitFor(500, TimeUnit.MILLISECONDS)) {
                    process.destroy();
                    if (!process.waitFor(500, TimeUnit.MILLISECONDS)) {
                        process.destroyForcibly();
                    }
                }
            } catch (InterruptedException e) {
                process.destroyForcibly();
                Thread.currentThread().interrupt();
            }
        }
    }

    private static void closeQuietly(AutoCloseable c) {
        if (c == null) return;
        try {
            c.close();
        } catch (Exception ignored) {
        }
    }
}
