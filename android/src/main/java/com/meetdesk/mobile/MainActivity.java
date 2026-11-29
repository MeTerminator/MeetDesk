package com.meetdesk.mobile;

import android.app.*;
import android.content.SharedPreferences;
import android.graphics.Color;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.net.wifi.WifiManager;
import android.os.*;
import android.view.*;
import android.widget.*;

import org.json.*;

import java.io.File;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.file.Files;
import java.security.SecureRandom;
import java.util.Base64;
import java.util.concurrent.*;

public final class MainActivity extends Activity {
    private final ExecutorService io = Executors.newSingleThreadExecutor();
    private final Handler main = new Handler(Looper.getMainLooper());
    private Account account;
    private DesktopSession session, toolSession;
    private TextView toolNote;
    private SharedPreferences prefs;
    private LinearLayout page, list;
    private TextView note;
    private Button sharing;
    private boolean foreground, loading;
    private static final int INK = Color.rgb(25, 46, 54), TEAL = Color.rgb(13, 99, 109);
    private final Runnable heartbeat = this::refresh;

    @Override
    public void onCreate(Bundle state) {
        super.onCreate(state);
        prefs = getSharedPreferences("console", MODE_PRIVATE);
        String ca = prefs.getString("ca", null);
        if (ca != null) privateCa = Base64.getDecoder().decode(ca);
        getWindow().setStatusBarColor(INK);
        if (state != null && state.getString("download") != null) {
            pendingDownload =
                    new File(getCacheDir(), new File(state.getString("download")).getName());
            pickingFile = true;
        }
        loginPage();
    }

    private int dp(float n) {
        return Math.round(n * getResources().getDisplayMetrics().density);
    }

    private TextView label(String text, int size, boolean bold) {
        TextView t = new TextView(this);
        t.setText(text);
        t.setTextSize(size);
        t.setTextColor(INK);
        if (bold) t.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
        return t;
    }

    private void page(String title) {
        page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        page.setPadding(dp(16), dp(18), dp(16), dp(10));
        page.setBackgroundColor(Color.rgb(246, 249, 249));
        page.addView(label(title, 26, true));
        note = label("", 14, false);
        note.setPadding(0, dp(6), 0, dp(10));
        page.addView(note);
        setContentView(page);
        if (Build.VERSION.SDK_INT >= 35)
            page.setOnApplyWindowInsetsListener(
                    (v, insets) -> {
                        android.graphics.Insets bars =
                                insets.getInsets(WindowInsets.Type.systemBars());
                        v.setPadding(
                                bars.left + dp(16),
                                bars.top + dp(18),
                                bars.right + dp(16),
                                bars.bottom + dp(10));
                        return insets;
                    });
    }

    Button button(String title, Runnable action) {
        Button b = new Button(this);
        b.setText(title);
        b.setTextColor(TEAL);
        b.setAllCaps(false);
        b.setOnClickListener(v -> action.run());
        return b;
    }

    private EditText field(String hint, String initial, int type) {
        EditText e = new EditText(this);
        e.setSingleLine();
        e.setInputType(type);
        e.setHint(hint);
        e.setText(initial);
        e.setMinHeight(dp(52));
        page.addView(e);
        return e;
    }

    private String installKey() {
        String key = prefs.getString("install", null);
        if (key == null) {
            byte[] bytes = new byte[32];
            new SecureRandom().nextBytes(bytes);
            key = Base64.getUrlEncoder().withoutPadding().encodeToString(bytes);
            prefs.edit().putString("install", key).apply();
        }
        return key;
    }

    static final class FileLocation {
        final String device, name, path;
        android.net.Uri selection;

        FileLocation(String device, String name, String path) {
            this.device = device;
            this.name = name;
            this.path = path;
        }
    }

    private FileLocation uploadLocation;

    private void chooseUpload(String id, String name, String path) {
        uploadLocation = new FileLocation(id, name, path);
        pickFile(
                new android.content.Intent(android.content.Intent.ACTION_OPEN_DOCUMENT)
                        .addCategory(android.content.Intent.CATEGORY_OPENABLE)
                        .setType("*/*"),
                3);
        // Android can suspend the network while DocumentsUI is in the foreground.
        if (pickingFile) toolSession.close();
        else uploadLocation = null;
    }

    private void resumeFileBrowser() {
        if (pickingFile || uploadLocation == null || toolSession != null || account == null) return;
        FileLocation location = uploadLocation;
        uploadLocation = null;
        tool(location.device, location.name, "files", location);
    }

    private File pendingDownload;

    void saveDownload(File file, String name) {
        if (isFinishing() || isDestroyed() || pickingFile) {
            file.delete();
            return;
        }
        pendingDownload = file;
        pickFile(
                new android.content.Intent(android.content.Intent.ACTION_CREATE_DOCUMENT)
                        .addCategory(android.content.Intent.CATEGORY_OPENABLE)
                        .setType("application/octet-stream")
                        .putExtra(android.content.Intent.EXTRA_TITLE, name),
                4);
        if (!pickingFile) {
            file.delete();
            pendingDownload = null;
        }
    }

    @Override
    protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        if (pendingDownload != null) out.putString("download", pendingDownload.getName());
    }

    private void finishDownload(android.net.Uri uri) {
        File file = pendingDownload;
        pendingDownload = null;
        if (file == null) return;
        if (uri == null) {
            file.delete();
            return;
        }
        io.execute(
                () -> {
                    String result;
                    try (OutputStream out = getContentResolver().openOutputStream(uri, "wt")) {
                        if (out == null) throw new IOException("无法打开所选文件");
                        Files.copy(file.toPath(), out);
                        result = "文件已保存";
                    } catch (IOException | RuntimeException e) {
                        result = "保存失败 · " + e.getMessage();
                    } finally {
                        file.delete();
                    }
                    String message = result;
                    main.post(() -> Toast.makeText(this, message, Toast.LENGTH_LONG).show());
                });
    }

    private boolean pickingFile, shareTools, shareAudio;

    void pickFile(android.content.Intent intent, int request) {
        pickingFile = true;
        try {
            startActivityForResult(intent, request);
        } catch (RuntimeException error) {
            pickingFile = false;
            toolStatus("无法打开系统文件选择器");
        }
    }

    void toolStatus(String message) {
        runOnUiThread(
                () -> {
                    if (toolNote != null) toolNote.setText(message);
                });
    }

    private byte[] privateCa;
    private Button caButton;

    @Override
    protected void onActivityResult(int request, int result, android.content.Intent data) {
        super.onActivityResult(request, result, data);
        if (request == 3 || request == 4) {
            pickingFile = false;
            if (request == 4) {
                finishDownload(result == RESULT_OK && data != null ? data.getData() : null);
            } else if (uploadLocation != null) {
                uploadLocation.selection =
                        result == RESULT_OK && data != null ? data.getData() : null;
                resumeFileBrowser();
            }
            return;
        }
        if (request == 2) {
            if (result == RESULT_OK && data != null && account != null) {
                ShareService.owner = account;
                startForegroundService(
                        new android.content.Intent(this, ShareService.class)
                                .putExtra("projection", data)
                                .putExtra("audio", shareAudio)
                                .putExtra("tools", shareTools));
            }
            return;
        }
        if (request != 1 || result != RESULT_OK || data == null || data.getData() == null) return;
        try (java.io.InputStream in = getContentResolver().openInputStream(data.getData())) {
            java.security.cert.Certificate cert =
                    java.security.cert.CertificateFactory.getInstance("X.509")
                            .generateCertificate(in);
            privateCa = cert.getEncoded();
            caButton.setText("移除私有 CA");
        } catch (Exception e) {
            note.setText("无法读取 CA 证书");
        }
    }

    private void loginPage() {
        page("MeetDesk");
        note.setText("登录自托管账号服务");
        EditText server = field("HTTPS 服务器地址", prefs.getString("server", ""), 17);
        server.addTextChangedListener(
                new android.text.TextWatcher() {
                    public void beforeTextChanged(
                            CharSequence s, int start, int count, int after) {}

                    public void onTextChanged(CharSequence s, int start, int before, int count) {
                        privateCa = null;
                        if (caButton != null) caButton.setText("选用私有 CA");
                    }

                    public void afterTextChanged(android.text.Editable s) {}
                });
        EditText username = field("账号", prefs.getString("user", ""), 1);
        EditText password = field("密码", "", 129);
        caButton =
                button(
                        privateCa == null ? "选用私有 CA" : "移除私有 CA",
                        () -> {
                            if (privateCa != null) {
                                privateCa = null;
                                caButton.setText("选用私有 CA");
                            } else {
                                android.content.Intent pick =
                                        new android.content.Intent(
                                                android.content.Intent.ACTION_OPEN_DOCUMENT);
                                pick.addCategory(android.content.Intent.CATEGORY_OPENABLE);
                                pick.setType("*/*");
                                startActivityForResult(pick, 1);
                            }
                        });
        Button submit = button("登录", () -> {});
        page.addView(submit);
        page.addView(caButton);
        submit.setOnClickListener(
                v -> {
                    String address = server.getText().toString(),
                            user = username.getText().toString().trim();
                    String pass = password.getText().toString(), key = installKey();
                    byte[] ca = privateCa;
                    submit.setEnabled(false);
                    note.setText("正在登录…");
                    io.execute(
                            () -> {
                                try {
                                    Account next = new Account(address, ca);
                                    next.login(user, pass, key);
                                    main.post(
                                            () -> {
                                                if (isDestroyed() || isFinishing()) {
                                                    new Thread(() -> logout(next)).start();
                                                    return;
                                                }
                                                account = next;
                                                prefs.edit()
                                                        .putString("server", next.base)
                                                        .putString("user", user)
                                                        .putString(
                                                                "ca",
                                                                ca == null
                                                                        ? null
                                                                        : Base64.getEncoder()
                                                                                .encodeToString(ca))
                                                        .apply();
                                                devicesPage();
                                            });
                                } catch (Exception e) {
                                    main.post(
                                            () -> {
                                                note.setText(e.getMessage());
                                                submit.setEnabled(true);
                                            });
                                }
                            });
                });
    }

    private void devicesPage() {
        page("我的设备");
        LinearLayout row = new LinearLayout(this);
        row.addView(button("刷新", this::refresh));
        row.addView(
                button(
                        "画质",
                        () -> {
                            DesktopSession.VideoProfile[] profiles =
                                    DesktopSession.VideoProfile.values();
                            String[] labels = new String[profiles.length];
                            for (int i = 0; i < profiles.length; i++) labels[i] = profiles[i].title;
                            new AlertDialog.Builder(this)
                                    .setTitle("远控与观看画质")
                                    .setSingleChoiceItems(
                                            labels,
                                            videoProfile().ordinal(),
                                            (dialog, index) -> {
                                                prefs.edit()
                                                        .putString(
                                                                "videoProfile",
                                                                profiles[index].name())
                                                        .apply();
                                                dialog.dismiss();
                                            })
                                    .setNegativeButton("取消", null)
                                    .show();
                        }));
        row.addView(
                button(
                        "退出登录",
                        () -> {
                            stopSharing();
                            Account old = account;
                            account = null;
                            main.removeCallbacks(heartbeat);
                            io.execute(() -> logout(old));
                            loginPage();
                        }));
        page.addView(row);
        sharing = button("共享本机屏幕", this::toggleSharing);
        page.addView(sharing);
        ScrollView scroll = new ScrollView(this);
        list = new LinearLayout(this);
        list.setOrientation(LinearLayout.VERTICAL);
        scroll.addView(list);
        page.addView(scroll);
        refresh();
    }

    private static void logout(Account old) {
        try {
            old.call("POST", "logout", null);
        } catch (Exception ignored) {
        }
    }

    private void refresh() {
        main.removeCallbacks(heartbeat);
        Account current = account;
        if (!foreground || loading || current == null || session != null) return;
        loading = true;
        io.execute(
                () -> {
                    try {
                        if (ShareService.owner != current) current.pulse();
                        JSONArray devices = new JSONArray(current.call("GET", "devices", null));
                        main.post(
                                () -> {
                                    if (account != current || session != null) return;
                                    sharing.setText(
                                            ShareService.owner == current
                                                    ? ShareService.state + " · 停止共享"
                                                    : "共享本机屏幕");
                                    list.removeAllViews();
                                    for (int i = 0; i < devices.length(); i++) {
                                        JSONObject d = devices.optJSONObject(i);
                                        if (d != null && !current.device.equals(d.optString("id")))
                                            card(d);
                                    }
                                    note.setText(
                                            list.getChildCount() == 0
                                                    ? "在另一台电脑登录同一账号后，设备会显示在这里。"
                                                    : "共 " + list.getChildCount() + " 台其他设备");
                                });
                    } catch (Exception e) {
                        main.post(
                                () -> {
                                    if (account == current && session == null)
                                        note.setText(e.getMessage());
                                });
                    } finally {
                        main.post(
                                () -> {
                                    loading = false;
                                    if (foreground && account != null && session == null)
                                        main.postDelayed(heartbeat, 4000);
                                });
                    }
                });
    }

    private void stopSharing() {
        if (ShareService.owner != null)
            stopService(new android.content.Intent(this, ShareService.class));
    }

    private void toggleSharing() {
        if (ShareService.owner != null) {
            stopSharing();
            return;
        }
        CheckBox toolsBox = new CheckBox(this);
        toolsBox.setText("同时开放文件、端口映射和隔离终端");
        CheckBox audioBox = new CheckBox(this);
        audioBox.setText("共享设备播放的声音");
        LinearLayout choices = new LinearLayout(this);
        choices.setOrientation(LinearLayout.VERTICAL);
        if (Build.VERSION.SDK_INT >= 29) choices.addView(audioBox);
        choices.addView(toolsBox);
        AlertDialog.Builder dialog =
                new AlertDialog.Builder(this)
                        .setTitle("共享本机屏幕")
                        .setView(choices)
                        .setMessage("同账号设备可以观看屏幕。开启 MeetDesk 触屏控制后，也可以点击和拖动。你可以从此页或系统通知停止共享。")
                        .setPositiveButton(
                                "选择共享屏幕",
                                (d, w) -> {
                                    shareTools = toolsBox.isChecked();
                                    shareAudio = audioBox.isChecked();
                                    java.util.ArrayList<String> permissions =
                                            new java.util.ArrayList<>();
                                    if (shareAudio
                                            && checkSelfPermission(
                                                            android.Manifest.permission
                                                                    .RECORD_AUDIO)
                                                    != android.content.pm.PackageManager
                                                            .PERMISSION_GRANTED)
                                        permissions.add(android.Manifest.permission.RECORD_AUDIO);
                                    if (Build.VERSION.SDK_INT >= 33
                                            && checkSelfPermission(
                                                            android.Manifest.permission
                                                                    .POST_NOTIFICATIONS)
                                                    != android.content.pm.PackageManager
                                                            .PERMISSION_GRANTED) {
                                        permissions.add(
                                                android.Manifest.permission.POST_NOTIFICATIONS);
                                    }
                                    if (permissions.isEmpty()) requestProjection();
                                    else requestPermissions(permissions.toArray(new String[0]), 5);
                                })
                        .setNegativeButton("取消", null);
        if (TouchService.active == null)
            dialog.setNeutralButton(
                    "启用触屏控制",
                    (d, w) ->
                            startActivity(
                                    new android.content.Intent(
                                            android.provider.Settings
                                                    .ACTION_ACCESSIBILITY_SETTINGS)));
        dialog.show();
    }

    @Override
    public void onRequestPermissionsResult(int request, String[] permissions, int[] result) {
        super.onRequestPermissionsResult(request, permissions, result);
        if (request == 5 && account != null) {
            if (shareAudio
                    && checkSelfPermission(android.Manifest.permission.RECORD_AUDIO)
                            != android.content.pm.PackageManager.PERMISSION_GRANTED) {
                shareAudio = false;
                Toast.makeText(this, "未授权共享声音，将仅共享画面", Toast.LENGTH_LONG).show();
            }
            requestProjection();
        }
    }

    private void requestProjection() {
        android.media.projection.MediaProjectionManager manager =
                getSystemService(android.media.projection.MediaProjectionManager.class);
        android.content.Intent request =
                Build.VERSION.SDK_INT >= 34
                        ? manager.createScreenCaptureIntent(
                                android.media.projection.MediaProjectionConfig
                                        .createConfigForDefaultDisplay())
                        : manager.createScreenCaptureIntent();
        startActivityForResult(request, 2);
    }

    private void card(JSONObject device) {
        String name = device.optString("name"), id = device.optString("id");
        boolean online = device.optBoolean("online"), shared = device.optBoolean("sharing");
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(Color.WHITE);
        bg.setCornerRadius(dp(12));
        box.setBackground(bg);
        box.setPadding(dp(14), dp(12), dp(14), dp(10));
        LinearLayout.LayoutParams size = new LinearLayout.LayoutParams(-1, -2);
        size.topMargin = dp(8);
        list.addView(box, size);
        box.addView(label(name, 19, true));
        box.addView(
                label(
                        device.optString("platform")
                                + " · "
                                + (!online ? "离线" : shared ? "在线 · 已允许访问" : "在线 · 未开启共享"),
                        14,
                        false));
        if (online && shared) {
            LinearLayout row = new LinearLayout(this);
            row.addView(button("进入桌面", () -> desktop(id, name, true)));
            row.addView(button("观看", () -> desktop(id, name, false)));
            box.addView(row);
            LinearLayout tools = new LinearLayout(this);
            tools.addView(button("文件", () -> tool(id, name, "files")));
            tools.addView(button("映射", () -> tool(id, name, "tunnel")));
            tools.addView(button("终端", () -> tool(id, name, "terminal")));
            box.addView(tools);
        }
    }

    private void tool(String id, String name, String mode) {
        tool(id, name, mode, null);
    }

    private void tool(String id, String name, String mode, FileLocation location) {
        if (toolSession != null) return;
        Dialog dialog = new Dialog(this);
        String title = mode.equals("files") ? "文件传输" : mode.equals("terminal") ? "远程终端" : "端口映射";
        dialog.setTitle(title + " · " + name);
        LinearLayout panel = new LinearLayout(this);
        panel.setPadding(dp(12), dp(8), dp(12), dp(8));
        panel.setOrientation(LinearLayout.VERTICAL);
        TextView status = label("正在连接…", 14, false);
        toolNote = status;
        panel.addView(status);
        LinearLayout body = new LinearLayout(this);
        body.setOrientation(LinearLayout.VERTICAL);
        panel.addView(body, new LinearLayout.LayoutParams(-1, 0, 1));
        DesktopSession.Tool controller;
        switch (mode) {
            case "files":
                controller =
                        new FilesTool(this, body, path -> chooseUpload(id, name, path), location);
                break;
            case "terminal":
                controller = new TerminalTool(this, body);
                break;
            default:
                controller = new TunnelTool(this, body);
        }
        DesktopSession active =
                new DesktopSession(
                        account,
                        id,
                        mode,
                        controller,
                        new DesktopSession.Listener() {
                            public void status(String text) {
                                main.post(() -> status.setText(text));
                            }

                            public void display(int w, int h) {}

                            public void ended(String reason) {
                                main.post(
                                        () -> {
                                            if (toolNote != status) return;
                                            toolSession = null;
                                            toolNote = null;
                                            if (isDestroyed() || isFinishing()) return;
                                            dialog.dismiss();
                                            if (uploadLocation != null) {
                                                resumeFileBrowser();
                                                return;
                                            }
                                            Toast.makeText(
                                                            MainActivity.this,
                                                            reason,
                                                            Toast.LENGTH_SHORT)
                                                    .show();
                                        });
                            }
                        });
        toolSession = active;
        panel.addView(button("断开", active::close));
        dialog.setContentView(panel);
        dialog.setOnDismissListener(d -> active.close());
        dialog.show();
        dialog.getWindow()
                .setLayout(-1, Math.round(getResources().getDisplayMetrics().heightPixels * .80f));
        active.start(null);
    }

    private DesktopSession.VideoProfile videoProfile() {
        return DesktopSession.VideoProfile.from(prefs.getString("videoProfile", ""));
    }

    private void desktop(String id, String name, boolean control) {
        main.removeCallbacks(heartbeat);
        page(name);
        note.setText("正在连接…");
        FrameLayout canvas = new FrameLayout(this);
        canvas.setBackgroundColor(Color.BLACK);
        page.addView(canvas, new LinearLayout.LayoutParams(-1, 0, 1));
        SurfaceView video = new SurfaceView(this);
        video.setKeepScreenOn(true);
        canvas.addView(video, new FrameLayout.LayoutParams(-1, -1, Gravity.CENTER));
        int[] extent = {0, 0};
        Runnable fit =
                () -> {
                    if (extent[0] <= 0 || canvas.getWidth() <= 0 || canvas.getHeight() <= 0) return;
                    float scale =
                            Math.min(
                                    (float) canvas.getWidth() / extent[0],
                                    (float) canvas.getHeight() / extent[1]);
                    video.setLayoutParams(
                            new FrameLayout.LayoutParams(
                                    Math.max(1, Math.round(extent[0] * scale)),
                                    Math.max(1, Math.round(extent[1] * scale)),
                                    Gravity.CENTER));
                };
        canvas.addOnLayoutChangeListener(
                (v, l, t, r, b, ol, ot, or, ob) -> {
                    if (r - l != or - ol || b - t != ob - ot) fit.run();
                });
        DesktopSession active =
                new DesktopSession(
                        account,
                        id,
                        control ? "control" : "view",
                        null,
                        new DesktopSession.Listener() {
                            public void status(String s) {
                                main.post(
                                        () -> {
                                            if (page == canvas.getParent()) note.setText(s);
                                        });
                            }

                            public void display(int w, int h) {
                                main.post(
                                        () -> {
                                            extent[0] = w;
                                            extent[1] = h;
                                            fit.run();
                                        });
                            }

                            public void ended(String reason) {
                                main.post(
                                        () -> {
                                            if (isDestroyed()
                                                    || isFinishing()
                                                    || page != canvas.getParent()) return;
                                            session = null;
                                            Toast.makeText(
                                                            MainActivity.this,
                                                            reason,
                                                            Toast.LENGTH_LONG)
                                                    .show();
                                            devicesPage();
                                        });
                            }
                        });
        active.videoProfile = videoProfile();
        session = active;
        video.getHolder()
                .addCallback(
                        new SurfaceHolder.Callback() {
                            private WifiManager.WifiLock radio;

                            public void surfaceCreated(SurfaceHolder holder) {
                                if (session != active) return;
                                if (Build.VERSION.SDK_INT >= 29) {
                                    WifiManager wifi =
                                            getApplicationContext()
                                                    .getSystemService(WifiManager.class);
                                    if (wifi != null) {
                                        radio =
                                                wifi.createWifiLock(
                                                        WifiManager.WIFI_MODE_FULL_LOW_LATENCY,
                                                        "MeetDesk:video");
                                        radio.acquire();
                                    }
                                }
                                if (Build.VERSION.SDK_INT >= 30) {
                                    holder.getSurface()
                                            .setFrameRate(
                                                    active.videoProfile.fps,
                                                    Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE);
                                }
                                active.start(holder.getSurface());
                            }

                            public void surfaceChanged(
                                    SurfaceHolder h, int format, int w, int height) {}

                            public void surfaceDestroyed(SurfaceHolder holder) {
                                if (radio != null && radio.isHeld()) radio.release();
                                active.close();
                            }
                        });
        if (control)
            video.setOnTouchListener(
                    (v, event) -> {
                        float u = Math.max(0, Math.min(1, event.getX() / v.getWidth()));
                        float f = Math.max(0, Math.min(1, event.getY() / v.getHeight()));
                        switch (event.getActionMasked()) {
                            case MotionEvent.ACTION_DOWN:
                                active.pointer(0, u, f);
                                active.pointer(9, u, f);
                                break;
                            case MotionEvent.ACTION_MOVE:
                                active.pointer(0, u, f);
                                break;
                            case MotionEvent.ACTION_CANCEL:
                            case MotionEvent.ACTION_UP:
                                active.pointer(10, u, f);
                                break;
                        }
                        return true;
                    });
        LinearLayout bar = new LinearLayout(this);
        HorizontalScrollView actions = new HorizontalScrollView(this);
        actions.setHorizontalScrollBarEnabled(false);
        actions.addView(bar);
        page.addView(actions);
        if (control)
            bar.addView(
                    button(
                            "输入文字",
                            () -> {
                                EditText text = new EditText(this);
                                new AlertDialog.Builder(this)
                                        .setTitle("发送到远程桌面")
                                        .setView(text)
                                        .setPositiveButton(
                                                "发送",
                                                (d, w) -> active.text(text.getText().toString()))
                                        .setNegativeButton("取消", null)
                                        .show();
                            }));
        if (control)
            bar.addView(
                    button(
                            "按键",
                            () -> {
                                String[] labels = {"回车", "退格", "Esc", "Tab", "↑", "↓", "←", "→"};
                                hbb.MessageOuterClass.ControlKey[] keys = {
                                    hbb.MessageOuterClass.ControlKey.Return,
                                    hbb.MessageOuterClass.ControlKey.Backspace,
                                    hbb.MessageOuterClass.ControlKey.Escape,
                                    hbb.MessageOuterClass.ControlKey.Tab,
                                    hbb.MessageOuterClass.ControlKey.UpArrow,
                                    hbb.MessageOuterClass.ControlKey.DownArrow,
                                    hbb.MessageOuterClass.ControlKey.LeftArrow,
                                    hbb.MessageOuterClass.ControlKey.RightArrow
                                };
                                new AlertDialog.Builder(this)
                                        .setItems(labels, (d, n) -> active.key(keys[n]))
                                        .show();
                            }));
        if (control)
            bar.addView(
                    button(
                            "工具",
                            () ->
                                    new AlertDialog.Builder(this)
                                            .setTitle("会话工具")
                                            .setItems(
                                                    new String[] {"文件传输", "远程终端", "端口映射"},
                                                    (dialog, which) ->
                                                            tool(
                                                                    id,
                                                                    name,
                                                                    new String[] {
                                                                                "files",
                                                                                "terminal",
                                                                                "tunnel"
                                                                            }
                                                                            [which]))
                                            .show()));
        bar.addView(button("断开", active::close));
    }

    @Override
    protected void onStart() {
        super.onStart();
        foreground = true;
        refresh();
    }

    @Override
    protected void onStop() {
        foreground = false;
        main.removeCallbacks(heartbeat);
        if (session != null && !pickingFile) session.close();
        if (toolSession != null && !pickingFile && !toolSession.mode.equals("tunnel"))
            toolSession.close();
        super.onStop();
    }

    @Override
    public void onBackPressed() {
        if (session != null) session.close();
        else super.onBackPressed();
    }

    @Override
    protected void onDestroy() {
        if (toolSession != null) toolSession.close();
        if (session != null) session.close();
        Account old = account;
        account = null;
        stopSharing();
        if (old != null) io.execute(() -> logout(old));
        io.shutdown();
        super.onDestroy();
    }
}
