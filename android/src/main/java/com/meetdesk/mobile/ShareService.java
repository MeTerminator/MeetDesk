package com.meetdesk.mobile;

import android.app.*;
import android.content.*;
import android.content.pm.ServiceInfo;
import android.graphics.Point;
import android.hardware.display.*;
import android.media.*;
import android.media.projection.*;
import android.os.*;
import android.view.*;

import hbb.MessageOuterClass.MouseEvent;

import java.nio.ByteBuffer;

public final class ShareService extends Service implements HostTransport.Screen {
    static volatile Account owner;
    static volatile String state = "";
    private final Handler main = new Handler(Looper.getMainLooper());
    private MediaProjection projection;
    private VirtualDisplay display;
    private Surface surface;
    private volatile MediaCodec encoder;
    private volatile HostTransport host;
    private volatile boolean stopped;
    private int width, height;
    private boolean toolsEnabled, shareAudio;
    private Thread audioThread;
    private float x, y, startX, startY;
    private long pressed;

    private Notification notification(String status) {
        NotificationManager manager = getSystemService(NotificationManager.class);
        manager.createNotificationChannel(
                new NotificationChannel("sharing", "屏幕共享", NotificationManager.IMPORTANCE_LOW));
        PendingIntent stop =
                PendingIntent.getService(
                        this,
                        1,
                        new Intent(this, ShareService.class).setAction("stop"),
                        PendingIntent.FLAG_IMMUTABLE);
        return new Notification.Builder(this, "sharing")
                .setContentTitle("MeetDesk 屏幕共享")
                .setContentText(status)
                .setSmallIcon(android.R.drawable.ic_menu_view)
                .setOngoing(true)
                .addAction(new Notification.Action.Builder(null, "停止共享", stop).build())
                .build();
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent == null || "stop".equals(intent.getAction()) || owner == null) {
            stopSelf();
            return START_NOT_STICKY;
        }
        if (projection != null) return START_NOT_STICKY;
        try {
            shareAudio = intent.getBooleanExtra("audio", false);
            toolsEnabled = intent.getBooleanExtra("tools", false);
            state = "正在连接信令服务";
            if (Build.VERSION.SDK_INT >= 29)
                startForeground(
                        1,
                        notification(state),
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION);
            else startForeground(1, notification(state));
            MediaProjectionManager manager = getSystemService(MediaProjectionManager.class);
            projection =
                    manager.getMediaProjection(
                            Activity.RESULT_OK, intent.getParcelableExtra("projection"));
            projection.registerCallback(
                    new MediaProjection.Callback() {
                        @Override
                        public void onStop() {
                            stopSelf();
                        }
                    },
                    main);
            Point size = realSize();
            float scale = Math.min(1f, 1600f / Math.max(size.x, size.y));
            width = Math.max(2, Math.round(size.x * scale) & ~1);
            height = Math.max(2, Math.round(size.y * scale) & ~1);
            MediaFormat format =
                    MediaFormat.createVideoFormat("video/x-vnd.on2.vp8", width, height);
            format.setInteger(
                    MediaFormat.KEY_COLOR_FORMAT,
                    MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
            format.setInteger(MediaFormat.KEY_BIT_RATE, 2500000);
            format.setInteger(MediaFormat.KEY_FRAME_RATE, 24);
            format.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2);
            format.setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 300000);
            encoder = MediaCodec.createEncoderByType("video/x-vnd.on2.vp8");
            encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            surface = encoder.createInputSurface();
            encoder.start();
            display =
                    projection.createVirtualDisplay(
                            "MeetDesk",
                            width,
                            height,
                            getResources().getDisplayMetrics().densityDpi,
                            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                            surface,
                            null,
                            main);
            Account current = owner;
            String install = getSharedPreferences("console", MODE_PRIVATE).getString("install", "");
            new Thread(() -> capture(current, install), "meetdesk-capture").start();
        } catch (Exception e) {
            fail(e);
        }
        return START_NOT_STICKY;
    }

    private void capture(Account current, String install) {
        try (HostTransport transport =
                new HostTransport(current, install, this, this, toolsEnabled)) {
            synchronized (this) {
                if (stopped) return;
                host = transport;
                transport.start();
                if (shareAudio && Build.VERSION.SDK_INT >= 29) {
                    audioThread =
                            new Thread(
                                    () ->
                                            PlaybackCapture.run(
                                                    projection,
                                                    transport,
                                                    text ->
                                                            main.post(
                                                                    () -> {
                                                                        if (!stopped)
                                                                            android.widget.Toast
                                                                                    .makeText(
                                                                                            this,
                                                                                            text,
                                                                                            android
                                                                                                    .widget
                                                                                                    .Toast
                                                                                                    .LENGTH_LONG)
                                                                                    .show();
                                                                    })),
                                    "meetdesk-audio-capture");
                    audioThread.start();
                }
            }
            MediaCodec codec = encoder;
            MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
            while (!stopped) {
                int index = codec.dequeueOutputBuffer(info, 100000);
                if (index < 0) continue;
                try {
                    ByteBuffer buffer = codec.getOutputBuffer(index);
                    if (buffer != null
                            && info.size > 0
                            && (info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0) {
                        byte[] data = new byte[info.size];
                        buffer.position(info.offset);
                        buffer.get(data);
                        transport.frame(
                                data,
                                info.presentationTimeUs / 1000,
                                (info.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0);
                    }
                } finally {
                    codec.releaseOutputBuffer(index, false);
                }
            }
        } catch (Exception e) {
            if (!stopped) fail(e);
        }
    }

    private void fail(Exception error) {
        main.post(
                () -> {
                    android.widget.Toast.makeText(
                                    this,
                                    "无法共享屏幕 · " + error.getMessage(),
                                    android.widget.Toast.LENGTH_LONG)
                            .show();
                    stopSelf();
                });
    }

    private Point realSize() {
        Point size = new Point();
        getSystemService(WindowManager.class).getDefaultDisplay().getRealSize(size);
        return size;
    }

    public int width() {
        return width;
    }

    public int height() {
        return height;
    }

    public void keyframe() {
        MediaCodec codec = encoder;
        if (codec == null) return;
        Bundle params = new Bundle();
        params.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0);
        try {
            codec.setParameters(params);
        } catch (IllegalStateException ignored) {
        }
    }

    public void pointer(MouseEvent event) {
        TouchService input = TouchService.active;
        if (input == null || stopped) return;
        int mask = event.getMask();
        if (mask == 0 || event.getX() != 0 || event.getY() != 0) {
            Point size = realSize();
            float scale = Math.min((float) width / size.x, (float) height / size.y);
            x =
                    Math.max(
                            0,
                            Math.min(
                                    size.x - 1,
                                    (event.getX() - (width - scale * size.x) / 2) / scale));
            y =
                    Math.max(
                            0,
                            Math.min(
                                    size.y - 1,
                                    (event.getY() - (height - scale * size.y) / 2) / scale));
        }
        if (mask == 9) {
            startX = x;
            startY = y;
            pressed = SystemClock.elapsedRealtime();
        }
        if (mask == 10 && pressed != 0) {
            input.gesture(startX, startY, x, y, SystemClock.elapsedRealtime() - pressed);
            pressed = 0;
        }
    }

    public void status(String text) {
        main.post(
                () -> {
                    if (!stopped) {
                        state = text;
                        getSystemService(NotificationManager.class).notify(1, notification(text));
                    }
                });
    }

    public void stop() {
        main.post(this::stopSelf);
    }

    @Override
    public synchronized void onDestroy() {
        stopped = true;
        if (audioThread != null) audioThread.interrupt();
        if (host != null) host.close();
        if (display != null) display.release();
        if (projection != null) projection.stop();
        if (surface != null) surface.release();
        if (encoder != null) {
            encoder.release();
            encoder = null;
        }
        owner = null;
        state = "";
        stopForeground(STOP_FOREGROUND_REMOVE);
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent ignored) {
        return null;
    }
}
