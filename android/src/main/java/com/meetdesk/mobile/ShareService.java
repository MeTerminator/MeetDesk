package com.meetdesk.mobile;

import android.accessibilityservice.AccessibilityService.GestureResultCallback;
import android.accessibilityservice.GestureDescription;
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
    private static ShareService current;

    static boolean canDisableInput() {
        return current != null && current.acceptsInput();
    }
    private static String state = "";
    // Service lifecycle callbacks and UI observers run on the main thread.
    private static final java.util.Set<Runnable> observers = new java.util.HashSet<>();

    static void observe(Runnable observer) {
        observers.add(observer);
        observer.run();
    }

    static void removeObserver(Runnable observer) {
        observers.remove(observer);
    }

    static String sharingStatus() {
        if (owner == null) return "";
        if (state.isEmpty()) return "正在启动共享";
        return current != null && !current.inputEnabled ? HostTransport.SharingStatus.withoutInput(state) : state;
    }

    private static void setState(String status) {
        state = status;
        for (Runnable observer : observers) observer.run();
    }

    private final Handler main = new Handler(Looper.getMainLooper());
    private MediaProjection projection;
    private final MediaProjection.Callback projectionCallback = new MediaProjection.Callback() {
        @Override public void onStop() {
            finishSharing("系统已结束屏幕录制，共享已停止");
        }
    };
    private VirtualDisplay display;
    private Surface surface;
    private volatile MediaCodec encoder;
    private volatile HostTransport host;
    private volatile boolean rootMode;
    private volatile boolean privacyActive;
    private volatile RootCaptureClient rootClient;
    private PowerManager.WakeLock wakeLock;
    private BroadcastReceiver screenReceiver;
    private volatile boolean stopped;
    private int width, height;
    private boolean toolsEnabled, shareAudio;
    private org.json.JSONObject shareOptions;

    @Override
    public org.json.JSONObject shareOptions() {
        return shareOptions;
    }

    private volatile boolean inputEnabled;
    private Thread audioThread;
    private float x, y, startX, startY;
    private long pressed;
    private Object pointerConnection;
    private boolean hasPointerPosition;
    private static final int SCROLL_STOP_MASK = 0x106;
    private boolean trackpadDrag;
    private boolean primaryDrag;
    private final PhoneScroll scroll = new PhoneScroll();
    private final Runnable flushScroll = this::flushScroll;
    private boolean scrollScheduled;
    private RootCaptureClient scrollingClient;
    private TouchService scrollingService;
    private GestureDescription.StrokeDescription scrollStroke;
    private int scrollGeneration;
    private long lastScrollMove;
    private Point scrollSize;

    private Notification notification() {
        String status = sharingStatus();
        NotificationManager manager = getSystemService(NotificationManager.class);
        manager.createNotificationChannel(
                new NotificationChannel("sharing", "屏幕共享", NotificationManager.IMPORTANCE_LOW));
        PendingIntent stop =
                PendingIntent.getService(
                        this,
                        1,
                        new Intent(this, ShareService.class).setAction("stop"),
                        PendingIntent.FLAG_IMMUTABLE);
        Notification.Builder notice = new Notification.Builder(this, "sharing")
                .setContentIntent(PendingIntent.getActivity(this, 0,
                        new Intent(this, SharingActivity.class).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
                        PendingIntent.FLAG_IMMUTABLE))
                .setContentTitle(rootMode ? "MeetDesk 屏幕共享 (Root)" : "MeetDesk 屏幕共享")
                .setContentText(status)
                .setStyle(new Notification.BigTextStyle().bigText(status))
                .setOnlyAlertOnce(true)
                .setSmallIcon(android.R.drawable.ic_menu_view)
                .setOngoing(true);
        if (rootMode) {
            PendingIntent togglePrivacy =
                    PendingIntent.getService(
                            this,
                            3,
                            new Intent(this, ShareService.class).setAction("privacy"),
                            PendingIntent.FLAG_IMMUTABLE);
            notice.addAction(
                    new Notification.Action.Builder(
                                    null, privacyActive ? "关闭防窥" : "开启防窥", togglePrivacy)
                            .build());
        }
        if (inputEnabled) {
            PendingIntent viewOnly = PendingIntent.getService(this, 2,
                    new Intent(this, ShareService.class).setAction("viewOnly"), PendingIntent.FLAG_IMMUTABLE);
            notice.addAction(new Notification.Action.Builder(null, "关闭远程输入", viewOnly).build());
        }
        return notice.addAction(new Notification.Action.Builder(null, "停止共享", stop).build())
                .build();
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent == null || "stop".equals(intent.getAction()) || owner == null) {
            finishSharing(null);
            return START_NOT_STICKY;
        }
        if ("viewOnly".equals(intent.getAction())) {
            synchronized (this) {
                inputEnabled = false;
                endPointerInput();
            }
            setState(state);
            getSystemService(NotificationManager.class).notify(1, notification());
            return START_NOT_STICKY;
        }
        if ("privacy".equals(intent.getAction())) {
            if (rootMode && !stopped) {
                requestPrivacy(!privacyActive);
            }
            return rootMode ? START_REDELIVER_INTENT : START_NOT_STICKY;
        }
        if (projection != null || rootClient != null)
            return rootMode ? START_REDELIVER_INTENT : START_NOT_STICKY;
        try {
            rootMode = intent.getBooleanExtra("root", false);
            shareAudio = !rootMode && intent.getBooleanExtra("audio", false);
            inputEnabled = intent.getBooleanExtra("input", false);
            toolsEnabled = intent.getBooleanExtra("tools", false);
            // Dialog defaults only. Keep the effective input grant tied to this capture.
            boolean audioChoice = rootMode
                    ? getSharedPreferences("console", MODE_PRIVATE)
                            .getBoolean(ShareService.owner.sharingPreferenceKey() + "audio", false)
                    : shareAudio;
            shareOptions = new org.json.JSONObject().put("root", rootMode).put("audio", audioChoice)
                    .put("input", intent.getBooleanExtra("inputChoice", inputEnabled))
                    .put("tools", toolsEnabled);
            current = this;
            setState(rootMode ? "正在请求 Root 权限" : "正在连接信令服务");
            if (rootMode) {
                if (Build.VERSION.SDK_INT >= 34)
                    startForeground(
                            1,
                            notification(),
                            ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
                else startForeground(1, notification());
                acquireRootWakeLock();
                registerScreenWakeReceiver();
                Point size = realSize();
                float scale = Math.min(1f, 1600f / Math.max(size.x, size.y));
                width = Math.max(2, Math.round(size.x * scale) & ~1);
                height = Math.max(2, Math.round(size.y * scale) & ~1);
                int dpi = getResources().getDisplayMetrics().densityDpi;
                rootClient = new RootCaptureClient(this, width, height, dpi);
                Account activeAccount = owner;
                String install =
                        getSharedPreferences("console", MODE_PRIVATE).getString("install", "");
                new Thread(() -> captureRoot(activeAccount, install, dpi), "meetdesk-root-capture")
                        .start();
                return START_REDELIVER_INTENT;
            }
            if (Build.VERSION.SDK_INT >= 29)
                startForeground(
                        1,
                        notification(),
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION);
            else startForeground(1, notification());
            MediaProjectionManager manager = getSystemService(MediaProjectionManager.class);
            projection =
                    manager.getMediaProjection(
                            Activity.RESULT_OK, intent.getParcelableExtra("projection"));
            projection.registerCallback(projectionCallback, main);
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

    private void acquireRootWakeLock() {
        if (wakeLock != null) return;
        PowerManager pm = getSystemService(PowerManager.class);
        if (pm == null) return;
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "MeetDesk:RootShare");
        wakeLock.setReferenceCounted(false);
        wakeLock.acquire();
    }

    private void registerScreenWakeReceiver() {
        if (screenReceiver != null) return;
        screenReceiver =
                new BroadcastReceiver() {
                    @Override
                    public void onReceive(Context context, Intent intent) {
                        if (stopped || !rootMode) return;
                        RootCaptureClient client = rootClient;
                        if (client != null) client.requestRefreshCapture();
                    }
                };
        IntentFilter filter = new IntentFilter();
        filter.addAction(Intent.ACTION_SCREEN_ON);
        filter.addAction(Intent.ACTION_USER_PRESENT);
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(screenReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
        } else {
            registerReceiver(screenReceiver, filter);
        }
    }

    private void captureRoot(Account current, String install, int dpi) {
        final HostTransport[] holder = new HostTransport[1];
        final boolean[] everReady = new boolean[1];
        RootCaptureClient client = rootClient;
        try {
            while (!stopped) {
                if (client == null) {
                    try {
                        client = new RootCaptureClient(this, width, height, dpi);
                        rootClient = client;
                    } catch (Exception e) {
                        if (!everReady[0]) {
                            if (!stopped) fail(e);
                            return;
                        }
                        SystemClock.sleep(1500);
                        continue;
                    }
                }
                final RootCaptureClient activeClient = client;
                final String[] errorHolder = new String[1];
                activeClient.runLoop(
                        new RootCaptureClient.Listener() {
                            @Override
                            public void onReady(
                                    int actualWidth, int actualHeight, String backend) {
                                if (stopped) return;
                                everReady[0] = true;
                                width = actualWidth;
                                height = actualHeight;
                                if (holder[0] != null) return;
                                try {
                                    HostTransport transport =
                                            new HostTransport(
                                                    current,
                                                    install,
                                                    ShareService.this,
                                                    ShareService.this,
                                                    toolsEnabled);
                                    synchronized (ShareService.this) {
                                        if (stopped) {
                                            transport.close();
                                            return;
                                        }
                                        holder[0] = transport;
                                        host = transport;
                                        transport.start();
                                    }
                                } catch (Exception e) {
                                    if (!stopped) fail(e);
                                    activeClient.close();
                                }
                            }

                            @Override
                            public void onFrame(byte[] data, long ptsMs, boolean key) {
                                HostTransport transport = holder[0];
                                if (transport != null && !stopped) {
                                    transport.frame(data, ptsMs, key);
                                }
                            }

                            @Override
                            public void onError(String message) {
                                errorHolder[0] = message;
                            }

                            @Override
                            public void onPrivacyState(boolean active, String error) {
                                privacyActive = active;
                                HostTransport transport = holder[0];
                                if (transport != null && !stopped) {
                                    transport.notifyPrivacyState(active, error);
                                }
                                main.post(
                                        () -> {
                                            if (stopped) return;
                                            getSystemService(NotificationManager.class)
                                                    .notify(1, notification());
                                            if (error != null && !error.isEmpty()) {
                                                android.widget.Toast.makeText(
                                                                ShareService.this,
                                                                "防窥模式切换失败：" + error,
                                                                android.widget.Toast.LENGTH_LONG)
                                                        .show();
                                            }
                                        });
                            }
                        });
                activeClient.close();
                if (rootClient == activeClient) rootClient = null;
                client = null;
                if (stopped) break;
                if (!everReady[0]) {
                    String msg = errorHolder[0] != null ? errorHolder[0] : "Root 守护进程未能启动";
                    stop("无法共享屏幕 · " + msg);
                    return;
                }
                // Daemon exited unexpectedly after sharing started; respawn unless user stopped.
                SystemClock.sleep(1000);
            }
        } finally {
            HostTransport transport = holder[0];
            if (transport != null) transport.close();
            if (client != null) client.close();
        }
    }

    private void fail(Exception error) {
        stop("无法共享屏幕 · " + error.getMessage());
    }

    private synchronized void finishSharing(String reason) {
        if (stopped) return;
        stopped = true;
        HostTransport transport = host;
        if (transport != null) transport.close();
        if (reason != null) android.widget.Toast.makeText(this, reason, android.widget.Toast.LENGTH_LONG).show();
        stopSelf();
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
        if (rootMode) {
            RootCaptureClient client = rootClient;
            if (client != null) client.requestKeyframe();
            return;
        }
        MediaCodec codec = encoder;
        if (codec == null) return;
        Bundle params = new Bundle();
        params.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0);
        try {
            codec.setParameters(params);
        } catch (IllegalStateException ignored) {
        }
    }

    public boolean acceptsInput() {
        return inputEnabled && !stopped;
    }

    @Override
    public boolean privacySupported() {
        return rootMode && rootClient != null && !stopped;
    }

    @Override
    public boolean privacyActive() {
        return privacyActive;
    }

    @Override
    public void requestPrivacy(boolean enabled) {
        if (!rootMode) return;
        RootCaptureClient client = rootClient;
        if (client != null) client.setPrivacy(enabled);
    }

    public synchronized void key(hbb.MessageOuterClass.KeyEvent event) {
        if (!acceptsInput()) return;
        if (rootMode) {
            RootCaptureClient client = rootClient;
            if (client == null) return;
            if (!event.hasSeq() && !event.getPress() && !event.getDown()) return;
            if (event.hasControlKey()
                    && event.getControlKey() == hbb.MessageOuterClass.ControlKey.Escape) {
                client.sendKey(android.view.KeyEvent.KEYCODE_BACK, 0);
                return;
            }
            String text = TouchService.editorText(event);
            if (text != null) {
                client.sendText(text);
                return;
            }
            int keyCode = TouchService.editorKey(event);
            if (keyCode != android.view.KeyEvent.KEYCODE_UNKNOWN) {
                client.sendKey(keyCode, TouchService.editorModifiers(event));
            }
            return;
        }
        TouchService service = TouchService.active;
        if (service != null) service.key(event);
    }

    public synchronized void pointer(MouseEvent event) {
        if (!acceptsInput()) return;
        RootCaptureClient client = rootMode ? rootClient : null;
        TouchService input = rootMode ? null : TouchService.active;
        Object connection = rootMode ? client : input == null ? null : input.connectionToken;
        if (pointerConnection != connection) {
            endPointerInput();
            pointerConnection = connection;
        }
        if (connection == null) return;
        int mask = event.getMask();
        if (mask == 3 || mask == 4) {
            if (pressed != 0 || (event.getX() == 0 && event.getY() == 0)) return;
            if (primaryDrag || (scrollScheduled && trackpadDrag != (mask == 4))) resetScroll();
            trackpadDrag = mask == 4;
            if (!scrollScheduled) scrollSize = realSize();
            ViewConfiguration config = ViewConfiguration.get(this);
            float scale = Math.min((float) width / scrollSize.x, (float) height / scrollSize.y);
            if (scale <= 0) return;
            float dx = event.getX() * (trackpadDrag ? 1 / scale : config.getScaledHorizontalScrollFactor());
            float dy = event.getY() * (trackpadDrag ? 1 / scale : config.getScaledVerticalScrollFactor());
            scroll.add(dx, dy, SystemClock.uptimeMillis());
            if (trackpadDrag || scroll.ready(config.getScaledTouchSlop())) scheduleScroll();
            return;
        }
        if (mask == SCROLL_STOP_MASK) {
            if (pressed != 0) return;
            resetScroll();
            Point size = realSize();
            float scale = Math.min((float) width / size.x, (float) height / size.y);
            if (scale <= 0) return;
            float tx = displayCoordinate(event.getX(), width, size.x, scale);
            float ty = displayCoordinate(event.getY(), height, size.y, scale);
            if (client != null) {
                // DOWN stops the fling. CANCEL avoids a click or long press on a stationary view.
                client.sendTouch(MotionEvent.ACTION_DOWN, tx, ty);
                client.sendTouch(MotionEvent.ACTION_CANCEL, tx, ty);
            } else if (input.isViewScrolling()) {
                input.gesture(tx, ty, tx, ty, 40);
            }
            return;
        }
        // Button packets can omit coordinates and reuse the most recent pointer position.
        if (mask != 0 && mask != 9 && mask != 10) return;
        if (mask == 0 || event.getX() != 0 || event.getY() != 0) {
            hasPointerPosition = true;
            Point size = realSize();
            float scale = Math.min((float) width / size.x, (float) height / size.y);
            x = displayCoordinate(event.getX(), width, size.x, scale);
            y = displayCoordinate(event.getY(), height, size.y, scale);
        }
        if (mask == 9) {
            resetScroll();
            startX = x;
            startY = y;
            pressed = SystemClock.elapsedRealtime();
            if (client != null) client.sendTouch(MotionEvent.ACTION_DOWN, x, y);
        } else if (mask == 0 && pressed != 0) {
            if (client != null) {
                client.sendTouch(MotionEvent.ACTION_MOVE, x, y);
            } else if (primaryDrag || x != startX || y != startY) {
                if (!primaryDrag) {
                    scroll.beginAtPointer(startX, startY);
                    scrollSize = realSize();
                    primaryDrag = true;
                }
                scroll.dx = x - scroll.touchX;
                scroll.dy = y - scroll.touchY;
                scheduleScroll();
            }
        } else if (mask == 10 && pressed != 0) {
            if (client != null) client.sendTouch(MotionEvent.ACTION_UP, x, y);
            else if (primaryDrag) {
                scroll.dx = x - scroll.touchX;
                scroll.dy = y - scroll.touchY;
                scheduleScroll();
            } else input.gesture(startX, startY, x, y, SystemClock.elapsedRealtime() - pressed);
            pressed = 0;
        }
    }

    private static float displayCoordinate(int coordinate, int frameSize, int displaySize, float scale) {
        return Math.max(0, Math.min(displaySize - 1, (coordinate - (frameSize - scale * displaySize) / 2) / scale));
    }

    private void scheduleScroll() {
        if (!scrollScheduled) {
            scrollScheduled = true;
            main.post(flushScroll);
        }
    }

    private synchronized void flushScroll() {
        TouchService input = rootMode ? null : TouchService.active;
        RootCaptureClient client = rootMode ? rootClient : null;
        Object connection = rootMode ? client : input == null ? null : input.connectionToken;
        if (!acceptsInput() || connection == null || connection != pointerConnection) {
            resetScroll();
            return;
        }
        Point size = scrollSize;
        if (!scroll.active) {
            if (!trackpadDrag && !scroll.ready(ViewConfiguration.get(this).getScaledTouchSlop())) {
                scrollScheduled = false;
                return;
            }
            float anchorX = hasPointerPosition ? x : size.x / 2f;
            float anchorY = hasPointerPosition ? y : size.y / 2f;
            if (trackpadDrag) scroll.beginAtPointer(anchorX, anchorY);
            else scroll.begin(anchorX, anchorY, size.x, size.y);
            if (client != null) {
                scrollingClient = client;
                client.sendTouch(MotionEvent.ACTION_DOWN, scroll.touchX, scroll.touchY);
            }
        }
        long now = SystemClock.uptimeMillis();
        float fromX = scroll.touchX, fromY = scroll.touchY;
        boolean hasMotion = scroll.dx != 0 || scroll.dy != 0;
        if (trackpadDrag || primaryDrag) scroll.drag(size.x, size.y);
        else scroll.move(size.x, size.y);
        boolean moved = fromX != scroll.touchX || fromY != scroll.touchY;
        if (moved) lastScrollMove = now;
        // A sustained drag can run out of screen. Lift only for fresh input pushing
        // against the edge, then let subsequent packets start the next contact.
        boolean pushingEdge = !trackpadDrag && hasMotion && !moved;
        boolean finish = primaryDrag ? pressed == 0 : (pushingEdge || scroll.idle(now)) && now - lastScrollMove >= 80;
        if (!moved && !finish) {
            if (primaryDrag) scrollScheduled = false;
            else main.postDelayed(flushScroll, 16);
            return;
        }
        if (client != null) {
            client.sendTouch(MotionEvent.ACTION_MOVE, scroll.touchX, scroll.touchY);
            if (finish) {
                // A stationary sample clears the velocity from the last moving sample before lift.
                client.sendTouch(MotionEvent.ACTION_UP, scroll.touchX, scroll.touchY);
                scrollingClient = null;
            }
            scrollSegmentDone(finish);
        } else {
            scrollingService = input;
            int generation = scrollGeneration;
            scrollStroke = input.scrollSegment(scrollStroke, fromX, fromY, scroll.touchX, scroll.touchY, finish,
                    new GestureResultCallback() {
                        @Override public void onCompleted(GestureDescription gesture) {
                            synchronized (ShareService.this) {
                                if (generation == scrollGeneration) scrollSegmentDone(finish);
                            }
                        }
                        @Override public void onCancelled(GestureDescription gesture) {
                            synchronized (ShareService.this) {
                                if (generation == scrollGeneration) {
                                    scrollStroke = null;
                                    resetScroll();
                                }
                            }
                        }
                    });
            if (scrollStroke == null) resetScroll();
            else if (finish) scrollStroke = null;
        }
    }

    private void scrollSegmentDone(boolean finish) {
        if (finish) {
            scroll.active = false;
            scrollingService = null;
            if (primaryDrag || trackpadDrag) {
                primaryDrag = trackpadDrag = scrollScheduled = false;
                return;
            }
        }
        main.postDelayed(flushScroll, rootMode ? 16 : 0);
    }

    private void resetScroll() {
        primaryDrag = trackpadDrag = false;
        scrollGeneration++;
        if (scrollingClient != null) {
            scrollingClient.sendTouch(MotionEvent.ACTION_CANCEL, scroll.touchX, scroll.touchY);
            scrollingClient = null;
        }
        if (scrollStroke != null) {
            scrollingService.scrollSegment(scrollStroke, scroll.touchX, scroll.touchY, scroll.touchX, scroll.touchY,
                    true, null);
            scrollStroke = null;
        }
        scrollingService = null;
        main.removeCallbacks(flushScroll);
        scrollScheduled = false;
        scroll.active = false;
        scroll.clear();
    }

    public synchronized void endPointerInput() {
        resetScroll();
        hasPointerPosition = false;
        if (rootMode && pressed != 0) {
            RootCaptureClient client = rootClient;
            if (client != null) client.sendTouch(MotionEvent.ACTION_CANCEL, x, y);
        }
        pointerConnection = null;
        pressed = 0;
        x = y = 0;
    }

    public void status(String text) {
        main.post(
                () -> {
                    if (!stopped) {
                        setState(text);
                        getSystemService(NotificationManager.class).notify(1, notification());
                    }
                });
    }

    public void stop(String reason) {
        main.post(() -> finishSharing(reason));
    }

    @Override
    public synchronized void onDestroy() {
        stopped = true;
        endPointerInput();
        if (audioThread != null) audioThread.interrupt();
        if (screenReceiver != null) {
            try {
                unregisterReceiver(screenReceiver);
            } catch (IllegalArgumentException ignored) {
            }
            screenReceiver = null;
        }
        if (wakeLock != null) {
            try {
                if (wakeLock.isHeld()) wakeLock.release();
            } catch (RuntimeException ignored) {
            }
            wakeLock = null;
        }
        if (host != null) host.close();
        if (rootClient != null) {
            if (privacyActive) {
                rootClient.setPrivacy(false);
                privacyActive = false;
            }
            rootClient.close();
            rootClient = null;
        }
        if (display != null) display.release();
        if (projection != null) {
            projection.unregisterCallback(projectionCallback);
            projection.stop();
        }
        if (surface != null) surface.release();
        if (encoder != null) {
            encoder.release();
            encoder = null;
        }
        current = null;
        owner = null;
        setState("");
        stopForeground(STOP_FOREGROUND_REMOVE);
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent ignored) {
        return null;
    }
}
