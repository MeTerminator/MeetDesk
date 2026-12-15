package com.meetdesk.mobile;

import android.app.Instrumentation;
import android.content.res.Configuration;
import android.graphics.ImageFormat;
import android.media.Image;
import android.media.ImageReader;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.InputDevice;
import android.view.MotionEvent;
import android.view.Surface;
import android.view.View;

import hbb.MessageOuterClass.Message;
import hbb.MessageOuterClass.PeerInfo;

import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.net.Socket;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.BooleanSupplier;

/** Test-only package with a private output surface and no account or device permissions. */
public final class KernelSwitch extends Instrumentation implements DesktopSession.Listener {
    private int port, cycles;
    private boolean control, changeCodec, stall, rates;
    private DesktopViewport viewport;
    private DesktopPointer pointer;
    private View floatingPad;
    private final AtomicReference<Throwable> error = new AtomicReference<>();
    private final AtomicInteger pictures = new AtomicInteger();
    private DesktopSession session;

    @Override public void onCreate(Bundle args) {
        super.onCreate(args);
        control = "1".equals(args.getString("pointer"));
        rates = "1".equals(args.getString("rates"));
        stall = "1".equals(args.getString("stall"));
        changeCodec = "1".equals(args.getString("changeCodec"));
        cycles = Integer.parseInt(args.getString("cycles"));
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

    private void createCanvas() {
        Configuration config = new Configuration();
        config.orientation = Configuration.ORIENTATION_PORTRAIT;
        viewport = new DesktopViewport(getTargetContext().createConfigurationContext(config));
        viewport.video.getLayoutParams().width = 640;
        viewport.video.getLayoutParams().height = 360;
        viewport.measure(View.MeasureSpec.makeMeasureSpec(640, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(1280, View.MeasureSpec.EXACTLY));
        viewport.layout(0, 0, 640, 1280);
        pointer = new DesktopPointer(session, viewport);
        pointer.attach(viewport.video, ignored -> {});
        pointer.trackpad(true);
    }

    private void screenTouch() {
        pointer.trackpad(false);
        long now = SystemClock.uptimeMillis();
        for (int action : new int[]{MotionEvent.ACTION_DOWN, MotionEvent.ACTION_MOVE,
                MotionEvent.ACTION_UP, MotionEvent.ACTION_DOWN, MotionEvent.ACTION_CANCEL}) {
            boolean start = action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_CANCEL;
            MotionEvent event = MotionEvent.obtain(now, SystemClock.uptimeMillis(), action,
                    start ? 160 : 480, start ? 270 : 90, 0);
            event.setSource(InputDevice.SOURCE_TOUCHSCREEN);
            try {
                if (!viewport.video.dispatchTouchEvent(event)) throw new AssertionError("screen touch ignored");
            } finally {
                event.recycle();
            }
        }
        pointer.trackpad(true);
    }

    private void tap(View view, float x, float y) {
        long down = SystemClock.uptimeMillis();
        for (int action : new int[] {MotionEvent.ACTION_DOWN, MotionEvent.ACTION_UP}) {
            MotionEvent event = MotionEvent.obtain(down, SystemClock.uptimeMillis(), action, x, y, 0);
            event.setSource(InputDevice.SOURCE_TOUCHSCREEN);
            try {
                if (!view.dispatchTouchEvent(event)) throw new AssertionError("tap ignored");
            } finally {
                event.recycle();
            }
        }
    }

    private void waitForRate(int receipt) throws Exception {
        waitFor(() -> session.diagnostics().contains("控制连接往返延迟 " + receipt + " ms"));
    }

    private void hover(float x) {
        long now = SystemClock.uptimeMillis();
        MotionEvent event = MotionEvent.obtain(now, now, MotionEvent.ACTION_HOVER_MOVE, x, 180, 0);
        event.setSource(InputDevice.SOURCE_MOUSE);
        try {
            if (!viewport.video.dispatchGenericMotionEvent(event)) throw new AssertionError("hover ignored");
        } finally {
            event.recycle();
        }
    }

    private void stroke(boolean upper) {
        stroke(upper, false);
    }

    private void stroke(boolean upper, boolean tapOnly) {
        MotionEvent.PointerProperties finger = new MotionEvent.PointerProperties();
        finger.id = 0;
        finger.toolType = MotionEvent.TOOL_TYPE_FINGER;
        MotionEvent.PointerCoords point = new MotionEvent.PointerCoords();
        point.y = upper ? 100 : 1180;
        long down = SystemClock.uptimeMillis();
        for (int action : new int[] {MotionEvent.ACTION_DOWN, MotionEvent.ACTION_MOVE, MotionEvent.ACTION_UP}) {
            point.x = upper == (action == MotionEvent.ACTION_DOWN || tapOnly) ? 240 : 400;
            MotionEvent event = MotionEvent.obtain(down, SystemClock.uptimeMillis(), action, 1,
                    new MotionEvent.PointerProperties[] {finger}, new MotionEvent.PointerCoords[] {point},
                    0, 0, 1, 1, 0, 0, InputDevice.SOURCE_TOUCHSCREEN, 0);
            try {
                viewport.dispatchTouchEvent(event);
            } finally {
                event.recycle();
            }
        }
    }

    private String exercise(Wire wire, Surface surface) throws Exception {
        session = new DesktopSession(null, "fixture", control ? "control" : "view", null, this);
        field("wire").set(session, wire);
        field("videoSurface").set(session, surface);
        field("width").setInt(session, 1280);
        field("height").setInt(session, 720);
        field("decoding").set(session, method("decoderAbilities", boolean.class, int.class, int.class)
                .invoke(session, false, 1280, 720));
        session.peerInfo = PeerInfo.newBuilder().setMeetdeskEmbeddedStream(true).setMeetdeskTouchSupported(control)
                .setMeetdeskLiveDisplay(rates).build();
        field("useSunshine").setBoolean(session, false);
        field("ready").setBoolean(session, true);
        Method handle = method("handle", Message.class, Surface.class);
        AtomicLong fallback = new AtomicLong();
        AtomicInteger gaps = new AtomicInteger();
        Thread reader = new Thread(() -> {
            long last = 0;
            int previous = 0;
            try {
                while (!Thread.interrupted()) {
                    Message next = wire.readMessage();
                    // Measure gaps between DATA frames on the same TCP channel.
                    // Keep-alive HTTPS can carry more than one reply. Never log payloads.
                    if (next.getMisc().hasMeetdeskMoonlightRelay()) {
                        com.google.protobuf.ByteString packet = next.getMisc().getMeetdeskMoonlightRelay();
                        if (packet.size() >= 11 && packet.byteAt(4) == 1) {
                            long t = SystemClock.uptimeMillis();
                            int id = packet.asReadOnlyByteBuffer().slice().getInt(5);
                            if (id == previous && t - last >= 30) gaps.incrementAndGet();
                            last = t;
                            previous = id;
                        }
                    }
                    if (next.hasVideoFrame()) fallback.compareAndSet(0, SystemClock.uptimeMillis());
                    handle.invoke(session, next, surface);
                }
            } catch (Exception e) {
                error.set(e);
            }
        });
        PictureTiming timing = (PictureTiming) field("pictureTiming").get(session);
        timing.begin(SystemClock.uptimeMillis());
        reader.start();
        try {
            waitFor(() -> pictures.get() > 0 && timing.summary().contains("RustDesk"));
            if (control) {
                session.setNativeGamepad(true);
                runOnMainSync(this::createCanvas);
                if (viewport.video.getTop() != 460 || viewport.video.getBottom() != 820)
                    throw new AssertionError("missing portrait letterbox");
            }
            int moves = 0;
            SunshineStream.Handshake handshake = null;
            StringBuilder results = new StringBuilder();
            for (int i = 1; i <= cycles; i++) {
                gaps.set(0);
                for (boolean sunshine : new boolean[] {true, false}) {
                    String kernel = sunshine ? "Sunshine" : "RustDesk";
                    int before = pictures.get();
                    fallback.set(0);
                    if (!sunshine && changeCodec) {
                        // Simulate a host switching from AVC to VP9 during the pause.
                        field("fallbackMime").set(session, "video/avc");
                    }
                    long start = SystemClock.uptimeMillis();
                    synchronized (session) {
                        session.selectKernel(sunshine);
                        if (!sunshine && field("fallbackDecoder").get(session) == null)
                            throw new AssertionError("missing fallback decoder preparation");
                    }
                    long selection = SystemClock.uptimeMillis() - start;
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
                        if (control) {
                            if (!current.supportsTouch()) throw new AssertionError("no native touch");
                            runOnMainSync(this::screenTouch);
                            current.touch(MotionEvent.ACTION_DOWN, false, 1, .25f, .75f, .5f);
                            current.touch(MotionEvent.ACTION_POINTER_DOWN, false, 2, .75f, .25f, .5f);
                            current.touch(MotionEvent.ACTION_POINTER_UP, true, 1, .25f, .75f, .5f);
                            current.touch(MotionEvent.ACTION_UP, false, 2, .75f, .25f, .5f);
                            current.touch(MotionEvent.ACTION_DOWN, false, 3, .25f, .75f, .5f);
                            current.cancelTouches();
                            String ack = "控制连接往返延迟 " + (100 + i) + " ms";
                            waitFor(() -> session.diagnostics().contains(ack));
                            if (!current.supportsGamepad()) throw new AssertionError("no native gamepad");
                            ControllerSlots slots = current.controllers;
                            ControllerSlots.Pad pad = slots.acquire(10);
                            pad.buttons = 0x1000;
                            pad.lt = 128;
                            pad.rt = 64;
                            pad.lx = 32767;
                            pad.ly = -32767;
                            pad.rx = -16383;
                            pad.ry = 16384;
                            if (!slots.update(pad)) throw new AssertionError("pad input failed");
                            slots.neutralize();
                            String released = "控制连接往返延迟 " + (150 + i) + " ms";
                            waitFor(() -> session.diagnostics().contains(released));
                            slots.remove(10);
                            if (!slots.update(slots.acquire(11))) throw new AssertionError("pad reconnect failed");
                            slots.remove(11);
                            String padAck = "控制连接往返延迟 " + (200 + i) + " ms";
                            waitFor(() -> session.diagnostics().contains(padAck));
                        }
                        boolean interrupted = stall && i == 1;
                        if (interrupted) {
                            waitFor(() -> session.diagnostics().contains("画面中断 · 已请求关键帧"));
                            waitFor(() -> session.diagnostics().contains("控制连接往返延迟 301 ms"));
                        }
                        int first = pictures.get();
                        waitFor(() -> pictures.get() > first);
                        String health = session.diagnostics();
                        if (health.contains("画面中断")
                                || health.contains("画面已恢复 · 本次串流共恢复 1 次") != interrupted)
                            throw new AssertionError(health);
                    } else if (session.sunshine != null || !report.contains("vp9")
                            || field("fallbackDecoder").get(session) != null || fallback.get() < start) {
                        throw new AssertionError(report);
                    }
                    if (rates && i == 1) {
                        if (sunshine) {
                            session.setBitrateKbps(8000);
                            waitForRate(501);
                            session.setProfile(DesktopSession.VideoProfile.LOW_BANDWIDTH);
                            waitForRate(502);
                            waitFor(() -> session.diagnostics().contains("串流 960 × 540"));
                            session.setBitrateKbps(8000);
                            waitForRate(503);
                            session.setProfile(DesktopSession.VideoProfile.BALANCED);
                            waitForRate(504);
                            waitFor(() -> session.diagnostics().contains("串流 1280 × 720"));
                            session.setVideoCovered(true);
                            waitForRate(505);
                            session.setVideoCovered(false);
                            waitForRate(506);
                        } else {
                            session.setBitrateKbps(12000);
                            waitForRate(507);
                        }
                    }
                    if (control) {
                        for (boolean upper : new boolean[] {true, false}) {
                            runOnMainSync(() -> stroke(upper));
                            String receipt = "控制连接往返延迟 " + (++moves) + " ms";
                            waitFor(() -> session.diagnostics().contains(receipt));
                        }
                    }
                    results.append("Switch ").append(i).append(" ").append(kernel)
                            .append(" submitted ").append(submitted).append(" ms, observed ")
                            .append(elapsed).append(" ms, selection ").append(selection).append(" ms");
                    if (sunshine) results.append(", TCP gaps >=30 ms: ").append(gaps.get());
                    if (!sunshine) results.append(", VP9 arrived ").append(fallback.get() - start).append(" ms");
                    results.append("\n");
                }
            }
            if (control) {
                runOnMainSync(() -> {
                    pointer.trackpad(false);
                    PeerInfo capable = session.peerInfo;
                    session.peerInfo = capable.toBuilder().clearMeetdeskTouchSupported().build();
                    tap(viewport.video, 320, 180);
                    session.peerInfo = capable;
                    screenTouch();
                    pointer.trackpad(false);
                    android.widget.FrameLayout host = new android.widget.FrameLayout(viewport.getContext());
                    pointer.toggleMousePad(host);
                    floatingPad = ((android.view.ViewGroup) host.getChildAt(0)).getChildAt(0);
                    tap(floatingPad, 20, 20);
                    tap(viewport.video, 160, 180);
                });
                Thread.sleep(android.view.ViewConfiguration.getDoubleTapTimeout() + 150);
                runOnMainSync(() -> tap(viewport.video, 480, 180));
                waitFor(() -> session.diagnostics().contains("控制连接往返延迟 401 ms"));
                runOnMainSync(() -> {
                    tap(floatingPad, 20, 20);
                    hover(160);
                });
                Thread.sleep(android.view.ViewConfiguration.getDoubleTapTimeout() + 150);
                runOnMainSync(() -> hover(480));
                waitFor(() -> session.diagnostics().contains("控制连接往返延迟 403 ms"));
                runOnMainSync(() -> {
                    pointer.trackpad(true);
                    session.peerInfo = session.peerInfo.toBuilder().addDisplays(
                            hbb.MessageOuterClass.DisplayInfo.newBuilder().setName("pattern")).build();
                    viewport.restorePosition(new DesktopViewport.Position(0, "pattern", 2f, 0, 0), session);
                    if (viewport.picture.getScaleX() != 2f) throw new AssertionError("zoom failed");
                    stroke(false, true);
                });
                Thread.sleep(90);
                runOnMainSync(() -> stroke(false));
                waitFor(() -> session.diagnostics().contains("控制连接往返延迟 402 ms"));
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
