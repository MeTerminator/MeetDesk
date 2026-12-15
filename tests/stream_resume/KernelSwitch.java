package com.meetdesk.mobile;

import android.app.Instrumentation;
import android.graphics.ImageFormat;
import android.media.Image;
import android.media.ImageReader;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.Surface;

import hbb.MessageOuterClass.Message;
import hbb.MessageOuterClass.PeerInfo;

import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.net.Socket;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.BooleanSupplier;

/** Test-only package with a private output surface and no account or device permissions. */
public final class KernelSwitch extends Instrumentation implements DesktopSession.Listener {
    private int port;
    private final AtomicReference<Throwable> error = new AtomicReference<>();
    private final AtomicInteger pictures = new AtomicInteger();
    private DesktopSession session;

    @Override public void onCreate(Bundle args) {
        super.onCreate(args);
        port = Integer.parseInt(args.getString("port"));
        start();
    }

    @Override public void display(int w, int h) {}
    @Override public void status(String text) {}
    @Override public void ended(String reason) { error.set(new AssertionError(reason)); }

    private static Field field(String name) throws Exception {
        Field f = DesktopSession.class.getDeclaredField(name);
        f.setAccessible(true);
        return f;
    }

    private static Method method(String name, Class<?>... types) throws Exception {
        Method m = DesktopSession.class.getDeclaredMethod(name, types);
        m.setAccessible(true);
        return m;
    }

    private void waitFor(BooleanSupplier ready) throws Exception {
        long end = SystemClock.uptimeMillis() + 12000;
        while (!ready.getAsBoolean()) {
            if (error.get() != null) throw new AssertionError(error.get());
            if (session.canRetryStream() || SystemClock.uptimeMillis() > end)
                throw new AssertionError(session.diagnostics());
            Thread.sleep(5);
        }
    }

    private String exercise(Wire wire, Surface surface) throws Exception {
        session = new DesktopSession(null, "fixture", "view", null, this);
        field("wire").set(session, wire);
        field("videoSurface").set(session, surface);
        field("width").setInt(session, 1280);
        field("height").setInt(session, 720);
        field("decoding").set(session, method("decoderAbilities", boolean.class, int.class, int.class)
                .invoke(session, false, 1280, 720));
        session.peerInfo = PeerInfo.newBuilder().setMeetdeskEmbeddedStream(true).build();
        field("useSunshine").setBoolean(session, false);
        field("ready").setBoolean(session, true);
        Method handle = method("handle", Message.class, Surface.class);
        Thread reader = new Thread(() -> {
            try {
                while (!Thread.interrupted()) handle.invoke(session, wire.readMessage(), surface);
            } catch (Exception e) {
                error.set(e);
            }
        });
        PictureTiming timing = (PictureTiming) field("pictureTiming").get(session);
        timing.begin(SystemClock.uptimeMillis());
        reader.start();
        try {
            waitFor(() -> pictures.get() > 0 && timing.summary().contains("RustDesk"));
            SunshineStream.Handshake handshake = null;
            StringBuilder results = new StringBuilder();
            for (int i = 1; i <= 4; i++) {
                for (boolean sunshine : new boolean[] {true, false}) {
                    String kernel = sunshine ? "Sunshine" : "RustDesk";
                    int before = pictures.get();
                    long start = SystemClock.uptimeMillis();
                    session.selectKernel(sunshine);
                    waitFor(() -> session.kernelSelected(sunshine)
                            && timing.summary().contains("上次手动切换至 " + kernel)
                            && pictures.get() > before);
                    long elapsed = SystemClock.uptimeMillis() - start;
                    String report = session.diagnostics();
                    String line = timing.summary().substring(timing.summary().lastIndexOf('\n') + 1);
                    String[] parts = line.split(" ");
                    long submitted = Long.parseLong(parts[parts.length - 2]);
                    if (submitted > elapsed || !report.contains(line) || !report.contains("1280 × 720")
                            || field("streamRound").getInt(session) != 1) throw new AssertionError(report);
                    if (sunshine) {
                        SunshineStream current = session.sunshine;
                        if (handshake != null && handshake != current.handshake)
                            throw new AssertionError("lost warm handshake");
                        handshake = current.handshake;
                        int first = pictures.get();
                        waitFor(() -> pictures.get() > first);
                    } else if (session.sunshine != null || !report.contains("vp9")) {
                        throw new AssertionError(report);
                    }
                    results.append("Switch ").append(i).append(" ").append(kernel)
                            .append(" submitted ").append(submitted).append(" ms, observed ")
                            .append(elapsed).append(" ms\n");
                }
            }
            return results.toString();
        } finally {
            reader.interrupt();
            session.close();
            reader.join(2000);
            method("releaseDecoder").invoke(session);
        }
    }

    @Override public void onStart() {
        Bundle result = new Bundle();
        try (ImageReader output = ImageReader.newInstance(1280, 720, ImageFormat.PRIVATE, 4);
                Socket socket = new Socket("127.0.0.1", port);
                Wire wire = new Wire(socket)) {
            output.setOnImageAvailableListener(source -> {
                try (Image image = source.acquireLatestImage()) {
                    if (image != null) pictures.incrementAndGet();
                }
            }, new Handler(Looper.getMainLooper()));
            result.putString("PASS", exercise(wire, output.getSurface()));
        } catch (Throwable t) {
            result.putString("FAIL", android.util.Log.getStackTraceString(t));
        }
        finish(result.containsKey("PASS") ? -1 : 0, result);
    }
}
