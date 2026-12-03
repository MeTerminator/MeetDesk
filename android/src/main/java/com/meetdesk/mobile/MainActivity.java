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
    private DesktopSession session, toolSession, terminalSession;
    private final java.util.Map<String, Dialog> tunnelDialogs = new java.util.HashMap<>();
    private Dialog terminalDialog, retainedTerminal;
    private TextView retainedTerminalStatus;
    private boolean terminalVisible;
    private Button returnToTerminal;
    private String terminalDevice;
    private DesktopKeyboard desktopKeyboard;
    private DesktopPointer desktopPointer;
    private GamepadMapping gamepad;
    private View sessionBar, toolbarHandle;
    private PictureInPictureParams desktopPipParams = new PictureInPictureParams.Builder().build();
    private DisplaySwitcher displaySwitcher;
    private Dialog detailsDialog;
    private String returnToDevice;
    private boolean autoHideToolbar;
    private final Runnable hideToolbar =
            () -> {
                if (sessionBar == null || toolbarHandle == null || isInPictureInPictureMode())
                    return;
                sessionBar.setVisibility(View.GONE);
                toolbarHandle.setVisibility(View.VISIBLE);
                refreshDisplaySwitcher();
            };

    private void refreshDisplaySwitcher() {
        if (displaySwitcher != null)
            displaySwitcher.refresh(sessionBar != null && sessionBar.getVisibility() == View.VISIBLE
                    && !isInPictureInPictureMode());
    }

    private void resetToolbarTimer() {
        main.removeCallbacks(hideToolbar);
        if (sessionBar != null && autoHideToolbar && sessionBar.getVisibility() == View.VISIBLE)
            main.postDelayed(hideToolbar, 5500);
    }

    @Override
    public void onUserInteraction() {
        super.onUserInteraction();
        resetToolbarTimer();
    }

    private java.util.function.Consumer<DesktopSession.PlaybackSettings> reconnectDesktop;
    private DesktopSession microphonePermission;
    final KernelMenu kernelMenu = new KernelMenu();
    private final KernelMenu displayMenus = new KernelMenu();
    private Runnable refreshMicrophone, refreshNetwork;
    private android.content.ClipboardManager clipboard;
    private String lastClip;
    private final android.content.ClipboardManager.OnPrimaryClipChangedListener clipListener =
            this::sendLocalClipboard;

    private void sendLocalClipboard() {
        if (clipboard == null || session == null || !session.clipboardEnabled || !hasWindowFocus())
            return;
        android.content.ClipData clip = clipboard.getPrimaryClip();
        if (clip == null || clip.getItemCount() == 0 || clip.getItemAt(0).getText() == null) return;
        String value = clip.getItemAt(0).getText().toString();
        if (!value.equals(lastClip)) {
            lastClip = value;
            session.clipboard(value);
        }
    }

    private void stopClipboard() {
        if (clipboard != null) clipboard.removePrimaryClipChangedListener(clipListener);
        clipboard = null;
        lastClip = null;
    }

    private TextView toolNote;
    private LinearLayout filePage;
    private FilesTool fileBrowser;
    private Runnable leaveDisconnectedFiles;
    private SharedPreferences prefs;
    private EncryptedPassword savedLogin;
    private LinearLayout page, list;
    private TextView note;
    private Button sharing;
    private boolean profilePage, onlineOnly;
    private String devicesShown;
    private final android.util.LruCache<String, android.graphics.Bitmap> thumbnails = new android.util.LruCache<>(16);
    private JSONArray wakeDevices = new JSONArray();
    private boolean onlineExpanded = true, offlineExpanded = true;
    private boolean foreground, loading;
    private static final int INK = Color.rgb(27, 31, 37), TEAL = Color.rgb(39, 94, 223);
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
            pendingHistoryKey = state.getString("historyKey");
            pendingFileName = state.getString("fileName");
            pickingFile = true;
        }
        savedLogin = new EncryptedPassword(this, "account-login", "MeetDesk.AccountLogin");
        loginPage(true);
    }

    int dp(float n) {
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
        stopClipboard();
        if (gamepad != null) gamepad.close();
        gamepad = null;
        main.removeCallbacks(hideToolbar);
        sessionBar = null;
        desktopPipParams = new PictureInPictureParams.Builder().build();
        displaySwitcher = null;
        returnToTerminal = null;
        toolbarHandle = null;
        if (desktopKeyboard != null) desktopKeyboard.close();
        desktopKeyboard = null;
        desktopPointer = null;
        page = new LinearLayout(this);
        page.setOrientation(LinearLayout.VERTICAL);
        page.setPadding(dp(16), dp(18), dp(16), dp(10));
        page.setBackgroundColor(Color.rgb(242, 245, 248));
        page.addView(label(title, 26, true));
        note = label("", 14, false);
        note.setPadding(0, dp(6), 0, dp(10));
        page.addView(note);
        setContentView(page);
        if (filePage != null) attachFilePage();
        if (Build.VERSION.SDK_INT >= 30 && getWindow().getInsetsController() != null) {
            WindowInsetsController bars = getWindow().getInsetsController();
            bars.show(WindowInsets.Type.systemBars());
            if (Build.VERSION.SDK_INT >= 35) {
                bars.setSystemBarsAppearance(WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS,
                        WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS);
            }
        }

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

    static void submitOnDone(EditText field, Button confirm) {
        field.setOnEditorActionListener((v, action, event) -> {
            boolean enter = event != null && (event.getKeyCode() == KeyEvent.KEYCODE_ENTER
                    || event.getKeyCode() == KeyEvent.KEYCODE_NUMPAD_ENTER);
            if (!enter && action != android.view.inputmethod.EditorInfo.IME_ACTION_DONE) return false;
            if (confirm.isEnabled() && (event == null || event.getAction() == KeyEvent.ACTION_UP))
                confirm.performClick();
            return true;
        });
    }

    Button button(String title, Runnable action) {
        Button b = new Button(this);
        b.setText(title);
        b.setTextColor(TEAL);
        b.setAllCaps(false);
        b.setTextSize(15);
        b.setElevation(0);
        b.setMinWidth(dp(64));
        b.setMinimumHeight(dp(48));
        b.setBackground(
                new android.graphics.drawable.RippleDrawable(
                        android.content.res.ColorStateList.valueOf(0x22275edf),
                        rounded(Color.WHITE, 10),
                        null));
        b.setOnClickListener(v -> action.run());
        return b;
    }

    GradientDrawable rounded(int color, int radius) {
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(color);
        bg.setCornerRadius(dp(radius));
        return bg;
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

    private FileLocation returnFileLocation;
    private Runnable resumeDesktopAfterFiles;

    private void chooseUpload(FileLocation location, boolean media) {
        returnFileLocation = location;
        android.content.Intent picker =
                new android.content.Intent(android.content.Intent.ACTION_OPEN_DOCUMENT)
                        .addCategory(android.content.Intent.CATEGORY_OPENABLE)
                        .setType("*/*")
                        .putExtra(android.content.Intent.EXTRA_ALLOW_MULTIPLE, true);
        if (media)
            picker.putExtra(
                    android.content.Intent.EXTRA_MIME_TYPES, new String[] {"image/*", "video/*"});
        pickFile(picker, 3);
        // Android can suspend the network while DocumentsUI is in the foreground.
        if (pickingFile) toolSession.close();
        else returnFileLocation = null;
    }

    private void resumeFileBrowser() {
        if (pickingFile || returnFileLocation == null || toolSession != null || account == null) return;
        FileLocation location = returnFileLocation;
        returnFileLocation = null;
        tool(location.device, location.name, "files", location);
    }

    void chooseDownloadFolder(FileLocation location) {
        returnFileLocation = location;
        pickFile(new android.content.Intent(android.content.Intent.ACTION_OPEN_DOCUMENT_TREE), 5);
        if (pickingFile) toolSession.close();
        else returnFileLocation = null;
    }

    void openReceived(android.net.Uri uri, String mime, FileLocation location) {
        if (pickingFile || isFinishing() || isDestroyed() || !foreground) return;
        try {
            android.content.Intent view = new android.content.Intent(android.content.Intent.ACTION_VIEW)
                    .setDataAndType(uri, mime == null ? "application/octet-stream" : mime)
                    .addFlags(android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION);
            returnFileLocation = location;
            pickingFile = true;
            startActivityForResult(view, 6);
        } catch (android.content.ActivityNotFoundException | SecurityException error) {
            pickingFile = false;
            returnFileLocation = null;
            toolStatus(error instanceof SecurityException ? "文件读取权限已失效" : "手机上没有可打开此文件的应用");
        }
    }

    private File pendingDownload;
    private String pendingHistoryKey, pendingFileName;

    void saveDownload(File file, String name, TransferHistory history, FileLocation location) {
        if (isFinishing() || isDestroyed() || pickingFile) {
            file.delete();
            return;
        }
        pendingDownload = file;
        pendingHistoryKey = history.key;
        pendingFileName = name;
        returnFileLocation = location;
        pickFile(
                new android.content.Intent(android.content.Intent.ACTION_CREATE_DOCUMENT)
                        .addCategory(android.content.Intent.CATEGORY_OPENABLE)
                        .setType("application/octet-stream")
                        .putExtra(android.content.Intent.EXTRA_TITLE, name),
                4);
        if (pickingFile) {
            if (toolSession != null) toolSession.close();
        } else {
            returnFileLocation = null;
            file.delete();
            pendingDownload = null;
        }
    }

    @Override
    protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        if (pendingDownload != null) {
            out.putString("download", pendingDownload.getName());
            out.putString("historyKey", pendingHistoryKey);
            out.putString("fileName", pendingFileName);
        }
    }

    private void finishDownload(android.net.Uri uri) {
        String historyKey = pendingHistoryKey, name = pendingFileName;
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
                    try {
                        try (OutputStream out = getContentResolver().openOutputStream(uri, "wt")) {
                            if (out == null) throw new IOException("无法打开所选文件");
                            Files.copy(file.toPath(), out);
                        }
                        if (historyKey != null && name != null)
                            new TransferHistory(this, historyKey)
                                    .recordReceived(name, file.length(), uri, uri);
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
        if (request == 6) {
            pickingFile = false;
            if (toolSession != null) returnFileLocation = null;
            else resumeFileBrowser();
            return;
        }
        if (request == 5) {
            pickingFile = false;
            if (returnFileLocation != null) {
                if (result == RESULT_OK && data != null && data.getData() != null)
                    returnFileLocation.downloadFolder = data.getData();
                else {
                    for (hbb.MessageOuterClass.FileEntry entry : returnFileLocation.downloads)
                        returnFileLocation.checkedDownloads.add(entry.getName());
                    returnFileLocation.downloads.clear();
                }
                resumeFileBrowser();
            }
            return;
        }
        if (request == 3 || request == 4) {
            pickingFile = false;
            if (request == 4) {
                finishDownload(result == RESULT_OK && data != null ? data.getData() : null);
                resumeFileBrowser();
            } else if (returnFileLocation != null) {
                if (result == RESULT_OK && data != null) {
                    android.content.ClipData clips = data.getClipData();
                    if (clips != null) {
                        for (int i = 0; i < clips.getItemCount(); i++) {
                            android.net.Uri uri = clips.getItemAt(i).getUri();
                            if (uri != null) returnFileLocation.selections.add(uri);
                        }
                    } else if (data.getData() != null)
                        returnFileLocation.selections.add(data.getData());
                }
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

    private void loginPage(boolean autoLogin) {
        thumbnails.evictAll();
        page("MeetDesk");
        note.setText("登录自托管账号服务");
        EditText server = field("账号服务地址", prefs.getString("server", ""), 17);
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
        CheckBox remember = new CheckBox(this);
        remember.setText("保存密码，下次自动登录");
        remember.setChecked(savedLogin.enabled());
        page.addView(remember);
        Button retry = button("使用已保存密码重试", () -> {});
        retry.setVisibility(View.GONE);
        remember.setOnCheckedChangeListener((box, checked) -> {
            if (!checked) {
                retry.setVisibility(View.GONE);
                forgetSavedLogin();
            }
        });
        caButton =
                button(
                        privateCa == null ? "选用私有 CA" : "移除私有 CA",
                        () -> {
                            retry.setVisibility(View.GONE);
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
        page.addView(retry);
        page.addView(submit);
        page.addView(caButton);
        class UnreadableSavedLogin extends IOException {
            UnreadableSavedLogin() { super("请重新输入密码"); }
        }
        class Login {
            void start(boolean automatic) {
                String address = server.getText().toString();
                String user = username.getText().toString().trim();
                String entered = password.getText().toString();
                String key = installKey();
                boolean save = remember.isChecked();
                byte[] ca = privateCa;
                retry.setVisibility(View.GONE);
                View[] fields = {server, username, password, remember, caButton, submit};
                for (View field : fields) field.setEnabled(false);
                note.setText(automatic ? "正在自动登录…" : "正在登录…");
                io.execute(() -> {
                    try {
                        Account next = new Account(address, ca);
                        String pass = entered;
                        if (automatic) {
                            try {
                                JSONObject stored = new JSONObject(savedLogin.read());
                                if (!next.base.equals(stored.getString("server"))
                                        || !user.equals(stored.getString("user")))
                                    throw new IOException();
                                pass = stored.getString("password");
                            } catch (Exception invalid) {
                                throw new UnreadableSavedLogin();
                            }
                        }
                        next.login(user, pass, key);
                        main.post(() -> {
                            if (isDestroyed() || isFinishing()) {
                                new Thread(() -> logout(next)).start();
                                return;
                            }
                            if (save && !automatic) {
                                try {
                                    savedLogin.save(new JSONObject().put("server", next.base)
                                            .put("user", user).put("password", entered).toString());
                                } catch (Exception e) {
                                    forgetSavedLogin();
                                    Toast.makeText(MainActivity.this, "已登录，但未能保存密码", Toast.LENGTH_LONG).show();
                                }
                            }
                            prefs.edit().putString("server", next.base).putString("user", user)
                                    .putString("ca", ca == null ? null : Base64.getEncoder().encodeToString(ca))
                                    .apply();
                            account = next;
                            devicesPage();
                        });
                    } catch (Exception error) {
                        main.post(() -> {
                            if (isDestroyed() || isFinishing()) return;
                            if (automatic && (error instanceof Account.InvalidCredentials
                                    || error instanceof UnreadableSavedLogin)) {
                                remember.setChecked(false);
                            } else if (automatic && remember.isChecked()) {
                                retry.setVisibility(View.VISIBLE);
                            }
                            for (View field : fields) field.setEnabled(true);
                            note.setText(error.getMessage());
                        });
                    }
                });
            }
        }
        Login login = new Login();
        android.text.TextWatcher edited = new android.text.TextWatcher() {
            public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            public void onTextChanged(CharSequence s, int start, int before, int count) {
                retry.setVisibility(View.GONE);
            }
            public void afterTextChanged(android.text.Editable s) {}
        };
        for (EditText field : new EditText[]{server, username, password}) field.addTextChangedListener(edited);
        retry.setOnClickListener(v -> login.start(true));
        submit.setOnClickListener(v -> login.start(false));
        if (autoLogin && remember.isChecked()) login.start(true);
    }

    private void forgetSavedLogin() {
        try {
            savedLogin.forget();
        } catch (Exception error) {
            Toast.makeText(this, "清理本机登录密钥失败", Toast.LENGTH_LONG).show();
        }
    }

    private void devicesPage() {
        setRequestedOrientation(android.content.pm.ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED);
        profilePage = false;
        devicesShown = null;
        wakeDevices = new JSONArray();
        sharing = null;
        page("可控设备");
        note.setText("正在读取设备…");
        LinearLayout row = new LinearLayout(this);
        row.setGravity(Gravity.CENTER_VERTICAL);
        View heading = page.getChildAt(0);
        page.removeView(heading);
        row.addView(heading, new LinearLayout.LayoutParams(0, -2, 1));
        row.addView(
                button(
                        onlineOnly ? "在线设备" : "全部设备",
                        () ->
                                options(
                                        "显示设备",
                                        new String[] {"全部设备", "在线设备"},
                                        index -> {
                                            onlineOnly = index == 1;
                                            devicesPage();
                                        })));
        Button refreshButton = button("刷新", this::refresh);
        refreshButton.setMinWidth(dp(48));
        row.addView(refreshButton);
        page.addView(row, 0);
        ScrollView scroll = new ScrollView(this);
        list = new LinearLayout(this);
        list.setOrientation(LinearLayout.VERTICAL);
        scroll.addView(list);
        page.addView(scroll, new LinearLayout.LayoutParams(-1, 0, 1));
        navigation();
        refresh();
    }

    private void navigation() {
        LinearLayout nav = new LinearLayout(this);
        nav.setBackground(rounded(Color.WHITE, 12));
        Button devices = button("我的设备", this::devicesPage);
        Button profile = button("我的", this::profilePage);
        for (Button tab : new Button[]{devices, profile}) {
            boolean selected = tab == (profilePage ? profile : devices);
            int color = selected ? TEAL : 0xff536273;
            android.graphics.drawable.Drawable icon = getDrawable(
                    tab == devices ? R.drawable.desktop_device : R.drawable.navigation_profile).mutate();
            icon.setTint(color);
            icon.setBounds(0, 0, dp(21), dp(21));
            tab.setCompoundDrawablesRelative(null, icon, null, null);
            tab.setGravity(Gravity.CENTER);
            tab.setPadding(0, dp(4), 0, dp(3));
            tab.setTextSize(13);
            tab.setTextColor(color);
            tab.setSelected(selected);
        }
        nav.addView(devices, new LinearLayout.LayoutParams(0, -2, 1));
        nav.addView(profile, new LinearLayout.LayoutParams(0, -2, 1));
        page.addView(nav);
    }

    private void profilePage() {
        returnToDevice = null;
        profilePage = true;
        page("我的");
        note.setText(prefs.getString("user", "") + "  ·  " + account.base);
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.VERTICAL);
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
        row.addView(button("解码方式", () -> decoderOptions(null)));
        row.addView(
                button(
                        "退出登录",
                        () -> {
                            stopSharing();
                            closeTunnelDialogs();
                            Account old = account;
                            account = null;
                            main.removeCallbacks(heartbeat);
                            io.execute(() -> logout(old));
                            if (savedLogin.enabled()) forgetSavedLogin();
                            loginPage(false);
                        }));
        page.addView(row);
        sharing = button("共享本机屏幕", this::toggleSharing);
        page.addView(sharing);
        page.addView(new View(this), new LinearLayout.LayoutParams(1, 0, 1));
        navigation();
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
                                    if (sharing != null)
                                        sharing.setText(
                                                ShareService.owner == current
                                                        ? ShareService.state + " · 停止共享"
                                                        : "共享本机屏幕");
                                    if (profilePage) return;
                                    showDeviceGroups(current, devices);
                                });
                    } catch (Exception e) {
                        main.post(
                                () -> {
                                    if (account == current && session == null) {
                                        returnToDevice = null;
                                        note.setVisibility(View.VISIBLE);
                                        note.setText(e.getMessage());
                                    }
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

    private void showDeviceGroups(Account current, JSONArray devices) {
        wakeDevices = devices;
        java.util.List<JSONObject> online = new java.util.ArrayList<>();
        java.util.List<JSONObject> offline = new java.util.ArrayList<>();
        java.util.HashMap<String, Integer> nameCounts = new java.util.HashMap<>();
        java.util.HashSet<String> viewable = new java.util.HashSet<>();
        JSONArray signature = new JSONArray();
        for (int i = 0; i < devices.length(); i++) {
            JSONObject device = devices.optJSONObject(i);
            if (device == null || current.device.equals(device.optString("id"))) continue;
            boolean connected = device.optBoolean("online");
            if (connected && device.optBoolean("sharing")) viewable.add(device.optString("id"));
            if (!connected && onlineOnly) continue;
            (connected ? online : offline).add(device);
            nameCounts.merge(device.optString("name"), 1, Integer::sum);
            signature.put(
                    new JSONArray()
                            .put(device.optString("id"))
                            .put(device.optString("name"))
                            .put(device.optString("platform"))
                            .put(connected)
                            .put(device.optBoolean("sharing")));
        }
        for (String id : thumbnails.snapshot().keySet())
            if (!viewable.contains(id)) thumbnails.remove(id);
        int count = online.size() + offline.size();
        note.setVisibility(count == 0 ? View.VISIBLE : View.GONE);
        if (count == 0) note.setText(onlineOnly ? "暂无在线设备" : "在另一台电脑登录同一账号后，设备会显示在这里。");
        if (returnToDevice != null) {
            String id = returnToDevice;
            returnToDevice = null;
            for (JSONObject device : online) {
                if (foreground && id.equals(device.optString("id")) && device.optBoolean("sharing")) {
                    deviceActions(id, device.optString("name"), device.optString("platform"));
                    break;
                }
            }
        }
        String snapshot = signature.toString();
        if (snapshot.equals(devicesShown)) return;
        devicesShown = snapshot;
        list.removeAllViews();
        deviceGroup(online, true, nameCounts);
        deviceGroup(offline, false, nameCounts);
    }

    private void deviceGroup(java.util.List<JSONObject> devices, boolean online, java.util.Map<String, Integer> nameCounts) {
        if (devices.isEmpty()) return;
        LinearLayout rows = new LinearLayout(this);
        rows.setOrientation(LinearLayout.VERTICAL);
        String title = (online ? "在线设备" : "离线设备") + " · " + devices.size();
        boolean expanded = online ? onlineExpanded : offlineExpanded;
        Button toggle = new Button(this);
        toggle.setTextColor(INK);
        toggle.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
        toggle.setBackgroundColor(Color.TRANSPARENT);
        toggle.setText((expanded ? "▾  " : "▸  ") + title);
        toggle.setOnClickListener(
                v -> {
                    boolean open = rows.getVisibility() != View.VISIBLE;
                    rows.setVisibility(open ? View.VISIBLE : View.GONE);
                    toggle.setText((open ? "▾  " : "▸  ") + title);
                    if (online) onlineExpanded = open;
                    else offlineExpanded = open;
                });
        list.addView(toggle);
        list.addView(rows);
        for (JSONObject device : devices) card(rows, device, nameCounts.get(device.optString("name")) > 1);
        rows.setVisibility(expanded ? View.VISIBLE : View.GONE);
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
        if (request == 6) {
            DesktopSession pending = microphonePermission;
            microphonePermission = null;
            if (session != null
                    && session == pending
                    && result.length > 0
                    && result[0] == android.content.pm.PackageManager.PERMISSION_GRANTED)
                pending.setVoice(true);
            else if (pending != null && session == pending)
                Toast.makeText(this, "未获得录音权限，麦克风保持关闭", Toast.LENGTH_LONG).show();
            return;
        }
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

    private void card(LinearLayout group, JSONObject device, boolean sameName) {
        String name = device.optString("name"), id = device.optString("id");
        boolean online = device.optBoolean("online"), shared = device.optBoolean("sharing");
        LinearLayout box = new LinearLayout(this);
        box.setGravity(Gravity.CENTER_VERTICAL);
        box.setBackground(rounded(Color.WHITE, 12));
        box.setClipToOutline(true);
        box.setMinimumHeight(dp(72));
        LinearLayout.LayoutParams size = new LinearLayout.LayoutParams(-1, -2);
        size.topMargin = dp(8);
        group.addView(box, size);

        FrameLayout preview = new FrameLayout(this);
        preview.setBackgroundColor(online ? 0xffe7eefa : 0xffeff0f2);
        box.addView(preview, new LinearLayout.LayoutParams(dp(116), -1));
        ImageView icon = new ImageView(this);
        icon.setTag(id);
        String platform = device.optString("platform");
        boolean mobile = "android".equalsIgnoreCase(platform) || "ios".equalsIgnoreCase(platform);
        icon.setImageResource(mobile ? R.drawable.phone_device : R.drawable.desktop_device);
        icon.setPadding(dp(16), dp(16), dp(16), dp(16));
        android.graphics.Bitmap thumbnail = online && shared ? thumbnails.get(id) : null;
        if (thumbnail != null) showThumbnail(icon, thumbnail);
        preview.addView(icon, new FrameLayout.LayoutParams(-1, -1));
        TextView state = label(online ? "在线" : "离线", 11, true);
        state.setTextColor(Color.WHITE);
        state.setBackground(rounded(online ? 0xff276246 : 0xff535c69, 5));
        state.setPadding(dp(5), 0, dp(5), 0);
        FrameLayout.LayoutParams badge = new FrameLayout.LayoutParams(-2, -2, Gravity.TOP | Gravity.START);
        badge.topMargin = dp(4);
        badge.setMarginStart(dp(4));
        preview.addView(state, badge);

        LinearLayout text = new LinearLayout(this);
        text.setOrientation(LinearLayout.VERTICAL);
        text.setPaddingRelative(dp(14), dp(8), dp(8), dp(8));
        TextView title = label(name, 17, true);
        title.setMaxLines(2);
        title.setEllipsize(android.text.TextUtils.TruncateAt.END);
        text.addView(title);
        TextView detail = label(device.optString("platform"), 13, false);
        if (online && !shared) detail.append(" · 未开启共享");
        if (sameName) detail.append(" · ID " + id.substring(Math.max(0, id.length() - 6)));
        detail.setTextColor(0xff536273);
        text.addView(detail);
        box.addView(text, new LinearLayout.LayoutParams(0, -2, 1));
        if (!online || shared) {
            ImageView arrow = new ImageView(this);
            arrow.setImageResource(R.drawable.file_page_next);
            LinearLayout.LayoutParams end = new LinearLayout.LayoutParams(dp(16), dp(16));
            end.setMarginEnd(dp(14));
            box.addView(arrow, end);
            box.setFocusable(true);
            if (online) box.setOnClickListener(v -> deviceActions(id, name, device.optString("platform")));
            else box.setOnClickListener(v -> wakeDevice(id, name));
        }
    }

    private void showThumbnail(ImageView icon, android.graphics.Bitmap bitmap) {
        icon.setPadding(0, 0, 0, 0);
        icon.setScaleType(ImageView.ScaleType.CENTER_CROP);
        icon.setImageBitmap(bitmap);
        icon.setContentDescription("上次桌面预览");
    }

    private void rememberThumbnail(Account owner, String id, android.graphics.Bitmap bitmap) {
        if (account != owner || list == null) return;
        for (int i = 0; i < wakeDevices.length(); i++) {
            JSONObject device = wakeDevices.optJSONObject(i);
            if (device == null || !id.equals(device.optString("id"))) continue;
            if (!device.optBoolean("online") || !device.optBoolean("sharing")) return;
            thumbnails.put(id, bitmap);
            ImageView icon = list.findViewWithTag(id);
            if (icon != null) showThumbnail(icon, bitmap);
            return;
        }
    }

    private void wakeDevice(String id, String name) {
        String key = "wake:" + account.base + "|" + prefs.getString("user", "") + "|" + id;
        EditText address = new EditText(this);
        address.setSingleLine();
        address.setHint("00:11:22:33:44:55");
        address.setText(prefs.getString(key, ""));
        Account current = account;
        java.util.ArrayList<String> names = new java.util.ArrayList<>(), ids = new java.util.ArrayList<>();
        names.add("本手机");
        ids.add("");
        for (int i = 0; i < wakeDevices.length(); i++) {
            JSONObject device = wakeDevices.optJSONObject(i);
            if (device == null || !device.optBoolean("online") || !device.optBoolean("sharing")) continue;
            String senderId = device.optString("id");
            if (senderId.isEmpty() || senderId.equals(id) || senderId.equals(current.device)) continue;
            ids.add(senderId);
            names.add(device.optString("name") + " · " + senderId.substring(Math.max(0, senderId.length() - 6)));
        }
        Spinner sender = new Spinner(this);
        ArrayAdapter<String> adapter = new ArrayAdapter<>(this, android.R.layout.simple_spinner_item, names);
        adapter.setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item);
        sender.setAdapter(adapter);
        LinearLayout fields = new LinearLayout(this);
        fields.setOrientation(LinearLayout.VERTICAL);
        fields.setPadding(dp(22), 0, dp(22), 0);
        fields.addView(address);
        fields.addView(label("从哪台设备发送", 14, true));
        fields.addView(sender);
        TextView status = label("", 14, false);
        fields.addView(status);
        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle("远程开机 · " + name)
                .setMessage("目标电脑需启用网络唤醒。请选择与它处于同一局域网的发送设备。")
                .setView(fields)
                .setNegativeButton("关闭", null)
                .setPositiveButton("发送唤醒包", null)
                .create();
        WakeRelay[] relay = new WakeRelay[1];
        dialog.setOnDismissListener(d -> { if (relay[0] != null) relay[0].cancel(); });
        dialog.setOnShowListener(d -> {
            Button send = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
            send.setOnClickListener(v -> {
                String mac = address.getText().toString().trim();
                byte[] bytes;
                try {
                    bytes = WakeOnLan.macAddress(mac);
                } catch (IllegalArgumentException invalid) {
                    address.setError(invalid.getMessage());
                    return;
                }
                prefs.edit().putString(key, mac).apply();
                int choice = sender.getSelectedItemPosition();
                send.setEnabled(false);
                sender.setEnabled(false);
                address.setEnabled(false);
                status.setText(choice == 0 ? "正在发送…" : "正在连接代发设备…");
                java.util.function.Consumer<String> done = message -> {
                    if (!dialog.isShowing()) return;
                    relay[0] = null;
                    status.setText(message);
                    send.setEnabled(true);
                    sender.setEnabled(true);
                    address.setEnabled(true);
                };
                if (choice != 0) {
                    relay[0] = new WakeRelay(current, ids.get(choice), bytes, done);
                    relay[0].start();
                    return;
                }
                io.execute(() -> {
                    try {
                        WakeOnLan.wake(WakeOnLan.packet(bytes));
                        main.post(() -> done.accept("本手机已发送唤醒包，等待目标上线"));
                    } catch (IOException | RuntimeException error) {
                        main.post(() -> done.accept("发送失败 · " + error.getMessage()));
                    }
                });
            });
        });
        dialog.show();
    }

    private void leaveDesktop(DesktopSession active) {
        if (session != active) return;
        if (foreground && terminalDialog == null) returnToDevice = active.target;
        active.close();
    }

    private void deviceActions(String id, String name, String platform) {
        returnToDevice = null;
        Dialog sheet = new Dialog(this);
        sheet.requestWindowFeature(Window.FEATURE_NO_TITLE);
        sheet.getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(0xfff2f5f8));
        LinearLayout panel = new LinearLayout(this);
        panel.setOrientation(LinearLayout.VERTICAL);
        panel.setPadding(dp(18), dp(18), dp(18), dp(12));
        panel.setBackgroundColor(0xfff2f5f8);
        Button back = button("‹  我的设备", sheet::dismiss);
        back.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
        LinearLayout navigation = new LinearLayout(this);
        navigation.setGravity(Gravity.CENTER_VERTICAL);
        back.setText("‹");
        back.setTextSize(24);
        back.setContentDescription("返回我的设备");
        navigation.addView(back, new LinearLayout.LayoutParams(dp(48), dp(48)));
        TextView deviceName = label(name, 21, true);
        deviceName.setSingleLine();
        deviceName.setEllipsize(android.text.TextUtils.TruncateAt.END);
        navigation.addView(deviceName, new LinearLayout.LayoutParams(0, -2, 1));
        TextView online = label("在线", 14, true);
        online.setTextColor(0xff176b51);
        navigation.addView(online);
        panel.addView(navigation);
        navigation.setPadding(0, 0, 0, dp(12));
        Account owner = account;
        DesktopPreview preview = new DesktopPreview(this, owner, id, bitmap -> rememberThumbnail(owner, id, bitmap), () -> {
            sheet.dismiss();
            desktop(id, name, true);
        });
        LinearLayout actions = new LinearLayout(this);
        actions.setOrientation(LinearLayout.VERTICAL);
        LinearLayout content = new LinearLayout(this) {
            @Override protected void onMeasure(int width, int height) {
                boolean wide = MeasureSpec.getSize(width) >= dp(560)
                        && getResources().getConfiguration().orientation
                                == android.content.res.Configuration.ORIENTATION_LANDSCAPE;
                int orientation = wide ? HORIZONTAL : VERTICAL;
                if (getOrientation() != orientation) {
                    setOrientation(orientation);
                    for (int i = 0; i < getChildCount(); i++) {
                        LayoutParams item = (LayoutParams) getChildAt(i).getLayoutParams();
                        item.width = wide ? 0 : LayoutParams.MATCH_PARENT;
                        item.weight = wide ? 1 : 0;
                        item.setMarginStart(wide && i == 1 ? dp(12) : 0);
                    }
                }
                super.onMeasure(width, height);
            }
        };
        content.setOrientation(LinearLayout.VERTICAL);
        content.setBaselineAligned(false);
        content.addView(preview, new LinearLayout.LayoutParams(-1, -2));
        content.addView(actions, new LinearLayout.LayoutParams(-1, -2));
        panel.addView(content);
        detailsDialog = sheet;
        sheet.setOnDismissListener(
                d -> {
                    preview.dismiss();
                    if (detailsDialog == sheet) detailsDialog = null;
                });
        String deviceKey = account.base + "|" + prefs.getString("user", "") + "|" + id;
        DeviceTools shortcuts = new DeviceTools(this, deviceKey, action -> {
            if (action == DeviceTools.Tool.WAKE) {
                wakeDevice(id, name);
                return;
            }
            if (action == DeviceTools.Tool.RESTART || action == DeviceTools.Tool.SHUTDOWN) {
                devicePower(sheet, id, name, action);
                return;
            }
            sheet.dismiss();
            switch (action) {
                case VIEW: desktop(id, name, false); break;
                case FILES: tool(id, name, "files"); break;
                case TERMINAL: tool(id, name, "terminal"); break;
                case TUNNEL: tool(id, name, "tunnel"); break;
            }
        });
        LinearLayout.LayoutParams shortcutRow = new LinearLayout.LayoutParams(-1, -2);
        shortcutRow.topMargin = dp(8);
        actions.addView(shortcuts, shortcutRow);
        if ("windows".equalsIgnoreCase(platform)) quickLaunch(actions, sheet, id, name);
        ScrollView details = new ScrollView(this);
        details.setBackgroundColor(0xfff2f5f8);
        details.addView(panel);
        details.setOnScrollChangeListener((v, x, y, oldX, oldY) -> preview.viewportChanged());
        details.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> preview.viewportChanged());
        sheet.setContentView(details);
        sheet.show();
        Window window = sheet.getWindow();
        window.setLayout(-1, -1);
    }

    private void devicePower(Dialog details, String id, String name, DeviceTools.Tool action) {
        boolean shutdown = action == DeviceTools.Tool.SHUTDOWN;
        AlertDialog dialog = new AlertDialog.Builder(this)
                .setTitle(action.title + " · " + name)
                .setMessage("正在连接主机…")
                .setNegativeButton("取消", null)
                .setPositiveButton(shutdown ? "关机" : "重启", null)
                .create();
        DesktopSession.Tool command = new DesktopSession.Tool() {
            public void connected(Wire wire, hbb.MessageOuterClass.PeerInfo info) throws IOException {
                if (shutdown && !info.getMeetdeskShutdownSupported())
                    throw new IOException("此主机版本未提供关机功能");
                main.post(() -> {
                    if (!dialog.isShowing() || !details.isShowing()) return;
                    dialog.setMessage("请先保存远端工作。确认后，" + name + " 将" + (shutdown ? "关机。" : "重新启动。"));
                    Button confirm = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
                    confirm.setEnabled(true);
                    confirm.setOnClickListener(v -> {
                        confirm.setEnabled(false);
                        dialog.setMessage("正在发送请求…");
                        io.execute(() -> {
                            try {
                                wire.send(DesktopSession.powerRequest(shutdown));
                                main.post(() -> {
                                    if (dialog.isShowing()) {
                                        dialog.dismiss();
                                        Toast.makeText(MainActivity.this, "已发送" + action.title + "请求", Toast.LENGTH_SHORT).show();
                                    }
                                });
                            } catch (IOException error) {
                                main.post(() -> {
                                    if (dialog.isShowing()) dialog.setMessage("发送失败，请关闭后重试");
                                });
                            }
                        });
                    });
                });
            }

            public void handle(hbb.MessageOuterClass.Message ignored) {}
            public void close() {}
        };
        DesktopSession power = new DesktopSession(account, id, "control", command, new DesktopSession.Listener() {
            public void display(int w, int h) {}
            public void status(String message) {}
            public void ended(String reason) {
                main.post(() -> {
                    if (dialog.isShowing()) {
                        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setEnabled(false);
                        dialog.setMessage(reason);
                    }
                });
            }
        });
        View owner = details.getWindow().getDecorView();
        View.OnAttachStateChangeListener lifecycle = WindowsApps.dismissWithOwner(dialog);
        owner.addOnAttachStateChangeListener(lifecycle);
        dialog.setOnDismissListener(d -> {
            owner.removeOnAttachStateChangeListener(lifecycle);
            power.close();
        });
        dialog.show();
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setEnabled(false);
        power.start(null);
    }

    private String shortcutsKey(String id) {
        return "shortcuts:" + account.base + "|" + prefs.getString("user", "") + "|" + id;
    }

    private WindowsApps sessionApps;

    private void quickLaunch(LinearLayout panel, Dialog sheet, String id, String name) {
        String[] apps = {"文件资源管理器", "设置", "任务管理器"};
        String key = shortcutsKey(id);
        WindowsApps catalog = new WindowsApps(this, prefs, key);
        boolean[] pinned = new boolean[apps.length];
        int mask = prefs.getInt(key, 0);
        LinearLayout list = new LinearLayout(this);
        list.setOrientation(LinearLayout.VERTICAL);
        TextView title = label("快速启动", 18, true);
        title.setPadding(0, dp(16), 0, dp(6));
        panel.addView(title);
        panel.addView(list);
        Runnable render =
                () -> {
                    list.removeAllViews();
                    for (int i = 0; i < apps.length; i++) {
                        if (!pinned[i]) continue;
                        final int which = i;
                        list.addView(
                                button(
                                        apps[i],
                                        () -> {
                                            sheet.dismiss();
                                            desktop(id, name, true, which);
                                        }));
                    }
                    for (java.util.Map.Entry<String, String> app : catalog.pinned().entrySet()) {
                        String appId = app.getKey();
                        list.addView(button(app.getValue(), () -> {
                            sheet.dismiss();
                            desktop(id, name, true, -1, false, appId, null);
                        }));
                    }
                };
        for (int i = 0; i < apps.length; i++) pinned[i] = (mask & (1 << i)) != 0;
        render.run();
        panel.addView(button("从主机添加应用", () -> catalog.edit(account, id, sheet, render)));
        panel.addView(
                button(
                        "编辑快速启动",
                        () -> {
                            boolean[] changes = pinned.clone();
                            new AlertDialog.Builder(this)
                                    .setTitle("选择 Windows 快捷应用")
                                    .setMultiChoiceItems(
                                            apps, changes, (d, n, checked) -> changes[n] = checked)
                                    .setNegativeButton("取消", null)
                                    .setPositiveButton(
                                            "保存",
                                            (d, w) -> {
                                                int selected = 0;
                                                for (int i = 0; i < apps.length; i++) {
                                                    pinned[i] = changes[i];
                                                    if (changes[i]) selected |= 1 << i;
                                                }
                                                prefs.edit().putInt(key, selected).apply();
                                                render.run();
                                            })
                                    .show();
                        }));
    }

    private void releaseRetainedTerminal() {
        if (retainedTerminal != null) retainedTerminal.dismiss();
        retainedTerminal = null;
        retainedTerminalStatus = null;
    }

    private boolean restoreTerminalTranscript(Dialog attempt, String reason) {
        if (retainedTerminal == null || terminalDialog != attempt || !foreground || isFinishing() || isDestroyed()) return false;
        terminalDialog = retainedTerminal;
        terminalSession = null;
        retainedTerminalStatus.setText("上次输出只读 · " + reason);
        retainedTerminal = null;
        retainedTerminalStatus = null;
        attempt.dismiss();
        terminalDialog.show();
        return true;
    }

    private void tool(String id, String name, String mode) {
        tool(id, name, mode, null);
    }

    private void tool(String id, String name, String mode, FileLocation location) {
        if (mode.equals("files")) {
            openFilePage(location == null ? new FileLocation(id, name, "") : location);
            return;
        }
        boolean terminal = mode.equals("terminal");
        boolean tunnel = mode.equals("tunnel");
        if (tunnel && tunnelDialogs.containsKey(id)) {
            tunnelDialogs.get(id).show();
            return;
        }
        if (terminal && terminalDialog != null) {
            if (id.equals(terminalDevice)) terminalDialog.show();
            return;
        }
        Dialog dialog = new Dialog(this);
        String title = terminal ? "远程终端" : "端口映射";
        if (terminal) {
            dialog.requestWindowFeature(Window.FEATURE_NO_TITLE);
            dialog.getWindow().setBackgroundDrawable(rounded(Color.WHITE, 10));
        }
        dialog.setTitle(title + " · " + name);
        LinearLayout panel = terminal ? new LinearLayout(this) {
            @Override public void onVisibilityAggregated(boolean visible) {
                super.onVisibilityAggregated(visible);
                if (terminalDialog == dialog) {
                    terminalVisible = visible;
                    updateDesktopStreamCoverage();
                }
            }
        } : new LinearLayout(this);
        panel.setPadding(dp(12), dp(8), dp(12), dp(8));
        panel.setOrientation(LinearLayout.VERTICAL);
        TextView status = label("正在连接…", 14, false);
        LinearLayout terminalHeader = terminal ? new LinearLayout(this) : null;
        if (terminal) {
            TextView host = label(title + " · " + name, 15, true);
            host.setSingleLine();
            host.setEllipsize(android.text.TextUtils.TruncateAt.END);
            terminalHeader.setGravity(Gravity.CENTER_VERTICAL);
            terminalHeader.addView(host, new LinearLayout.LayoutParams(0, -2, 1));
            status.setMaxWidth(dp(160));
            status.setMaxLines(2);
            status.setEllipsize(android.text.TextUtils.TruncateAt.END);
            terminalHeader.addView(status);
            panel.addView(terminalHeader);
        } else {
            panel.addView(status);
        }
        LinearLayout body = new LinearLayout(this);
        body.setOrientation(LinearLayout.VERTICAL);
        panel.addView(body, new LinearLayout.LayoutParams(-1, 0, 1));
        LinearLayout terminalActions = terminal ? new LinearLayout(this) : null;
        DesktopSession.Tool controller;
        switch (mode) {
            case "terminal":
                controller = new TerminalTool(this, body, account.base + "|" + account.device + "|" + id,
                        message -> runOnUiThread(() -> Toast.makeText(this, message, Toast.LENGTH_LONG).show()),
                        error -> {
                            if (terminalDialog != dialog) return;
                            if (error == null) releaseRetainedTerminal();
                            else restoreTerminalTranscript(dialog, error);
                        });
                break;
            default:
                controller = new TunnelTool(this, body, message -> runOnUiThread(() -> status.setText(message)));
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
                                            if (terminal) {
                                                if (terminalDialog != dialog) return;
                                                terminalSession = null;
                                                if (foreground && !isFinishing() && !isDestroyed()) {
                                                    String cause = reason == null || reason.isEmpty() || "会话已结束".equals(reason)
                                                            ? "连接已结束" : reason;
                                                    if (restoreTerminalTranscript(dialog, cause)) return;
                                                    status.setMaxLines(3);
                                                    status.setText("上次输出只读 · " + cause);
                                                    ((TerminalTool) controller).showTranscript(terminalActions,
                                                            () -> {
                                                                retainedTerminal = dialog;
                                                                retainedTerminalStatus = status;
                                                                dialog.hide();
                                                                terminalDialog = null;
                                                                tool(id, name, "terminal");
                                                            }, dialog::dismiss);
                                                    return;
                                                }
                                            } else {
                                                if (!tunnelDialogs.remove(id, dialog)) return;
                                            }
                                            if (isDestroyed() || isFinishing()) return;
                                            dialog.dismiss();
                                            Toast.makeText(
                                                            MainActivity.this,
                                                            reason,
                                                            Toast.LENGTH_SHORT)
                                                    .show();
                                        });
                            }
                        });
        if (terminal) {
            terminalDialog = dialog;
            terminalDevice = id;
            terminalSession = active;
            if (returnToTerminal != null) returnToTerminal.setVisibility(View.VISIBLE);
            LinearLayout actions = terminalActions;
            actions.addView(button("桌面", () -> {
                dialog.hide();
                if (session == null) desktop(id, name, true);
            }), new LinearLayout.LayoutParams(0, -2, 1));
            ((TerminalTool) controller).addDisconnectButton(actions, dialog::dismiss);
            panel.addView(actions);
            ((TerminalTool) controller).adaptControls(panel, body, actions, terminalHeader);
        } else if (tunnel) {
            tunnelDialogs.put(id, dialog);
            LinearLayout actions = new LinearLayout(this);
            actions.addView(button("收起", dialog::hide), new LinearLayout.LayoutParams(0, -2, 1));
            actions.addView(button("断开", active::close), new LinearLayout.LayoutParams(0, -2, 1));
            panel.addView(actions);
        }
        dialog.setContentView(panel);
        dialog.setOnDismissListener(d -> {
            active.close();
            if (tunnel) tunnelDialogs.remove(id, dialog);
            if (terminal) {
                ((TerminalTool) controller).destroy();
                if (terminalDialog == dialog) {
                    if (restoreTerminalTranscript(dialog, "已取消重连")) return;
                    terminalDialog = null;
                    terminalVisible = false;
                    updateDesktopStreamCoverage();
                    terminalSession = null;
                    terminalDevice = null;
                    if (returnToTerminal != null) returnToTerminal.setVisibility(View.GONE);
                }
            }
        });
        showToolDialog(dialog);
        active.start(null);
    }

    private void updateDesktopStreamCoverage() {
        if (session != null) session.setVideoCovered(terminalVisible || filePage != null || returnFileLocation != null);
    }

    private void attachFilePage() {
        if (session == null) page.setVisibility(View.INVISIBLE);
        updateDesktopStreamCoverage();
        page.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS);
        page.setDescendantFocusability(ViewGroup.FOCUS_BLOCK_DESCENDANTS);
        addContentView(filePage, new ViewGroup.LayoutParams(-1, -1));
        filePage.requestFocus();
        filePage.requestApplyInsets();
    }

    private void openFilePage(FileLocation location) {
        if (filePage != null || toolSession != null) return;
        LinearLayout panel = new LinearLayout(this);
        panel.setOrientation(LinearLayout.VERTICAL);
        panel.setBackgroundColor(0xfff3f5f8);
        panel.setClickable(true);
        panel.setFocusableInTouchMode(true);
        panel.setPadding(dp(16), dp(10), dp(16), dp(8));
        if (Build.VERSION.SDK_INT >= 35) panel.setOnApplyWindowInsetsListener((v, insets) -> {
            android.graphics.Insets bars = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
            v.setPadding(dp(16) + bars.left, dp(10) + bars.top, dp(16) + bars.right, dp(8) + bars.bottom);
            return insets;
        });
        LinearLayout header = new LinearLayout(this);
        header.setGravity(Gravity.CENTER_VERTICAL);
        Button back = button("‹", this::backFromFiles);
        back.setContentDescription("返回");
        back.setTextSize(24);
        header.addView(back, new LinearLayout.LayoutParams(dp(48), dp(48)));
        TextView title = label("文件传输", 22, true);
        title.setPadding(dp(8), 0, 0, 0);
        header.addView(title, new LinearLayout.LayoutParams(0, -2, 1));
        TextView device = label(location.name, 15, false);
        device.setMaxLines(1);
        device.setEllipsize(android.text.TextUtils.TruncateAt.END);
        device.setMaxWidth(dp(140));
        header.addView(device);
        FilesTool.FileControls heading = new FilesTool.FileControls(this);
        heading.setGravity(Gravity.CENTER_VERTICAL);
        heading.addView(header);
        TextView status = label("正在连接…", 14, false);
        status.setPadding(0, dp(6), 0, dp(8));
        heading.addView(status);
        panel.addView(heading);
        LinearLayout body = new LinearLayout(this);
        body.setOrientation(LinearLayout.VERTICAL);
        panel.addView(body, new LinearLayout.LayoutParams(-1, 0, 1));
        fileBrowser = new FilesTool(this, body, heading, this::chooseUpload, location,
                new TransferHistory(this, account.base + "|" + prefs.getString("user", "") + "|" + location.device));
        filePage = panel;
        toolNote = status;
        if (gamepad != null) gamepad.focusLost();
        if (desktopKeyboard != null) desktopKeyboard.release();
        if (desktopPointer != null) desktopPointer.suspendInput();
        attachFilePage();
        toolSession = new DesktopSession(account, location.device, "files", fileBrowser, new DesktopSession.Listener() {
            public void display(int width, int height) {}
            public void status(String text) { main.post(() -> status.setText(text)); }
            public void ended(String reason) {
                main.post(() -> {
                    if (filePage != panel) return;
                    toolSession = null;
                    toolNote = null;
                    if (foreground && returnFileLocation == null && reason != null && !"会话已结束".equals(reason)
                            && !isFinishing() && !isDestroyed()) {
                        FileLocation resume = fileBrowser.reconnectLocation();
                        FileLocation unfinished = fileBrowser.unfinishedDownloadSelection();
                        FileLocation uploads = fileBrowser.unfinishedUploads();
                        String summary = fileBrowser.interruptedSummary();
                        if (uploads != null) summary += "\n\n电脑接收目录 · " + uploads.path;
                        fileBrowser = null;
                        heading.setVisibility(View.VISIBLE);
                        status.setText("文件连接已断开 · " + reason);
                        body.removeAllViews();
                        ScrollView details = new ScrollView(MainActivity.this);
                        details.addView(label(summary, 16, false));
                        body.addView(details, new LinearLayout.LayoutParams(-1, 0, 1));
                        if (unfinished != null) {
                            String review = "重选未完成下载 · " + unfinished.checkedDownloads.size() + " 项";
                            body.addView(button(review, () -> reconnectFiles(unfinished)));
                        }
                        if (uploads != null) {
                            String retry = "重试未完成上传 · " + uploads.selections.size() + " 项";
                            body.addView(button(retry, () -> reconnectFiles(uploads)));
                        }
                        body.addView(button("重新连接", () -> reconnectFiles(resume)));
                        leaveDisconnectedFiles = () -> finishFilePage(location.device);
                    } else finishFilePage(location.device);
                });
            }
        });
        toolSession.start(null);
    }

    private void reconnectFiles(FileLocation location) {
        detachFilePage();
        openFilePage(location);
    }

    private void detachFilePage() {
        if (filePage.getParent() instanceof ViewGroup) ((ViewGroup) filePage.getParent()).removeView(filePage);
        filePage = null;
        fileBrowser = null;
        leaveDisconnectedFiles = null;
        page.setVisibility(View.VISIBLE);
        page.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_AUTO);
        page.setDescendantFocusability(ViewGroup.FOCUS_BEFORE_DESCENDANTS);
    }

    private void finishFilePage(String device) {
        detachFilePage();
        if (isFinishing() || isDestroyed()) return;
        if (returnFileLocation != null) resumeFileBrowser();
        else {
            updateDesktopStreamCoverage();
            Runnable resume = resumeDesktopAfterFiles;
            resumeDesktopAfterFiles = null;
            if (foreground && resume != null) {
                if (session == null) resume.run();
                else reconnectDesktop = ignored -> resume.run();
            } else if (foreground && session == null) {
                returnToDevice = device;
                refresh();
            }
        }
    }

    private void backFromFiles() {
        if (leaveDisconnectedFiles != null) leaveDisconnectedFiles.run();
        else if (fileBrowser != null && !fileBrowser.navigateBack()) fileBrowser.requestExit(toolSession::close);
    }

    private void closeTunnelDialogs() {
        for (Dialog dialog : new java.util.ArrayList<>(tunnelDialogs.values())) dialog.dismiss();
        tunnelDialogs.clear();
    }

    void showToolDialog(Dialog dialog) {
        showToolDialog(dialog, false);
    }

    void showSessionMenu(Dialog dialog) {
        showToolDialog(dialog, true);
    }

    private void showToolDialog(Dialog dialog, boolean sessionMenu) {
        float fraction = sessionMenu ? .67f : .8f;
        View owner = getWindow().getDecorView();
        Window window = dialog.getWindow();
        View decor = window.getDecorView();
        android.graphics.Rect visible = new android.graphics.Rect();
        ViewTreeObserver.OnGlobalLayoutListener resize = () -> {
            decor.getWindowVisibleDisplayFrame(visible);
            boolean side = sessionMenu && owner.getWidth() > owner.getHeight();
            int width = side ? Math.min(owner.getWidth() / 2,
                    Math.max(dp(300), Math.min(dp(420), Math.round(owner.getWidth() * .36f)))) : -1;
            int preferred = side ? owner.getHeight() : Math.round(owner.getHeight() * fraction);
            int available = visible.isEmpty() ? owner.getHeight() : visible.height();
            if (Build.VERSION.SDK_INT >= 30 && decor.getRootWindowInsets() != null
                    && !decor.getRootWindowInsets().isVisible(WindowInsets.Type.ime())) {
                // A floating dialog can keep reporting its old, IME-clipped visible frame.
                android.view.WindowMetrics metrics = getWindowManager().getCurrentWindowMetrics();
                android.graphics.Insets bars = metrics.getWindowInsets().getInsets(
                        WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                available = metrics.getBounds().height() - bars.top - bars.bottom;
            }
            int height = Math.min(preferred, available);
            WindowManager.LayoutParams attrs = window.getAttributes();
            int gravity = sessionMenu ? (side ? Gravity.RIGHT | Gravity.CENTER_VERTICAL : Gravity.BOTTOM) : attrs.gravity;
            if (height > 0 && (attrs.width != width || attrs.height != height || attrs.gravity != gravity)) {
                attrs.width = width;
                attrs.height = height;
                attrs.gravity = gravity;
                window.setAttributes(attrs);
            }
        };
        if (Build.VERSION.SDK_INT >= 30) {
            decor.setWindowInsetsAnimationCallback(new WindowInsetsAnimation.Callback(
                    WindowInsetsAnimation.Callback.DISPATCH_MODE_CONTINUE_ON_SUBTREE) {
                @Override public WindowInsets onProgress(WindowInsets insets,
                        java.util.List<WindowInsetsAnimation> animations) {
                    return insets;
                }

                @Override public void onEnd(WindowInsetsAnimation animation) {
                    if ((animation.getTypeMask() & WindowInsets.Type.ime()) != 0)
                        decor.post(resize::onGlobalLayout);
                }
            });
        }
        decor.addOnAttachStateChangeListener(new View.OnAttachStateChangeListener() {
            public void onViewAttachedToWindow(View v) {
                decor.getViewTreeObserver().addOnGlobalLayoutListener(resize);
                owner.getViewTreeObserver().addOnGlobalLayoutListener(resize);
            }

            public void onViewDetachedFromWindow(View v) {
                if (decor.getViewTreeObserver().isAlive())
                    decor.getViewTreeObserver().removeOnGlobalLayoutListener(resize);
                if (owner.getViewTreeObserver().isAlive())
                    owner.getViewTreeObserver().removeOnGlobalLayoutListener(resize);
            }
        });
        window.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
        window.setLayout(-1, Math.round(owner.getHeight() * fraction));
        if (sessionMenu) resize.onGlobalLayout();
        dialog.show();
    }

    private DesktopSession.VideoProfile videoProfile() {
        return DesktopSession.VideoProfile.from(prefs.getString("videoProfile", ""));
    }

    private void desktop(String id, String name, boolean control) {
        desktop(id, name, control, -1);
    }

    private void desktop(String id, String name, boolean control, int shortcut) {
        desktop(id, name, control, shortcut, false, null, null);
    }

    private void desktop(String id, String name, boolean control, int shortcut, boolean relayOnly, String appId,
            DesktopSession.PlaybackSettings resumePlayback) {
        main.removeCallbacks(heartbeat);
        page(name);
        page.removeAllViews();
        page.setOnApplyWindowInsetsListener(null);
        page.setPadding(0, 0, 0, 0);
        page.setBackgroundColor(Color.BLACK);
        if (Build.VERSION.SDK_INT >= 30 && getWindow().getInsetsController() != null) {
            WindowInsetsController bars = getWindow().getInsetsController();
            bars.setSystemBarsBehavior(
                    WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
            bars.hide(WindowInsets.Type.systemBars());
        }
        note.setText("正在连接 " + name);
        note.setTextSize(12);
        note.setTextColor(Color.WHITE);
        note.setBackgroundColor(0x99000000);
        note.setPadding(dp(8), dp(3), dp(8), dp(3));
        FrameLayout canvas = new FrameLayout(this);
        canvas.setBackgroundColor(Color.BLACK);
        page.addView(canvas, new LinearLayout.LayoutParams(-1, 0, 1));
        DesktopViewport viewport = new DesktopViewport(this);
        canvas.addView(viewport, new FrameLayout.LayoutParams(-1, -1));
        SurfaceView video = viewport.video;
        video.setKeepScreenOn(true);
        DesktopCursor cursor = new DesktopCursor(this, video);
        viewport.picture.addView(cursor, new FrameLayout.LayoutParams(-1, -1));
        canvas.addView(
                note,
                new FrameLayout.LayoutParams(-2, -2, Gravity.TOP | Gravity.CENTER_HORIZONTAL));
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
                            public void hostMuteResult(String message) {
                                main.post(() -> {
                                    if (foreground && page == canvas.getParent())
                                        Toast.makeText(MainActivity.this, message, Toast.LENGTH_SHORT).show();
                                });
                            }

                            public void kernelChanged() {
                                main.post(() -> {
                                    kernelMenu.refresh();
                                    displayMenus.refresh();
                                });
                            }

                            public void gamepadsReady() {
                                main.post(() -> {
                                    if (page == canvas.getParent() && gamepad != null) gamepad.connectDevices();
                                });
                            }

                            public void voiceChanged() {
                                main.post(() -> {
                                    if (page == canvas.getParent() && refreshMicrophone != null)
                                        refreshMicrophone.run();
                                });
                            }

                            public void windowsSignInReady() {
                                main.post(() -> {
                                    if (!foreground || page != canvas.getParent() || session == null
                                            || !session.supportsWindowsUnlock()) return;
                                    try {
                                        WindowsUnlock unlock = unlockFor(session);
                                        if (unlock.enabled()) session.requestWindowsUnlock(unlock.read());
                                    } catch (Exception error) {
                                        Toast.makeText(MainActivity.this, "无法读取解锁密码，请在安全设置中重新保存", Toast.LENGTH_LONG).show();
                                    }
                                });
                            }

                            public void screensChanged(boolean switched) {
                                main.post(() -> {
                                    if (page != canvas.getParent() || displaySwitcher == null) return;
                                    if (switched) viewport.resetZoom();
                                    refreshDisplaySwitcher();
                                });
                            }

                            public void displayError(String message) {
                                main.post(() -> {
                                    if (page != canvas.getParent() || !foreground || isFinishing() || isDestroyed()) return;
                                    trackDesktopDialog(new AlertDialog.Builder(MainActivity.this)
                                            .setTitle("显示器设置失败")
                                            .setMessage(message)
                                            .setPositiveButton("关闭", null)
                                            .show());
                                });
                            }

                            public void startMenu(String reply) {
                                main.post(() -> {
                                    if (page != canvas.getParent()) return;
                                    if (session != null) sessionApps.sessionReply(reply, session);
                                });
                            }

                            public void status(String s) {
                                main.post(
                                        () -> {
                                            if (page == canvas.getParent()) {
                                                note.setText(s);
                                                if (refreshNetwork != null) refreshNetwork.run();
                                                kernelMenu.refresh();
                                            }
                                        });
                            }

                            public void display(int w, int h) {
                                main.post(
                                        () -> {
                                            if (page != canvas.getParent() || w <= 0 || h <= 0) return;
                                            android.util.Rational aspect = new android.util.Rational(w, h);
                                            if (w * 100L > h * 239L) aspect = new android.util.Rational(239, 100);
                                            if (h * 100L > w * 239L) aspect = new android.util.Rational(100, 239);
                                            desktopPipParams = new PictureInPictureParams.Builder().setAspectRatio(aspect).build();
                                            if (isInPictureInPictureMode()) setPictureInPictureParams(desktopPipParams);
                                            extent[0] = w;
                                            extent[1] = h;
                                            fit.run();
                                            displayMenus.refresh();
                                        });
                            }

                            public void fps(int rate) {
                                Surface surface = video.getHolder().getSurface();
                                if (Build.VERSION.SDK_INT >= 30 && surface.isValid())
                                    surface.setFrameRate(
                                            rate, Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE);
                            }

                            public void clipboard(String value) {
                                main.post(
                                        () -> {
                                            if (page != canvas.getParent()
                                                    || clipboard == null
                                                    || session == null
                                                    || !session.clipboardEnabled
                                                    || !foreground
                                                    || value.equals(lastClip)) return;
                                            lastClip = value;
                                            clipboard.setPrimaryClip(
                                                    android.content.ClipData.newPlainText(
                                                            "MeetDesk", value));
                                        });
                            }

                            public void ended(String reason) {
                                main.post(
                                        () -> {
                                            if (isDestroyed()
                                                    || isFinishing()
                                                    || page != canvas.getParent()) return;
                                            DesktopSession.PlaybackSettings playbackSettings = session.playbackSettings();
                                            session = null;
                                            for (Dialog dialog : desktopDialogs) dialog.dismiss();
                                            desktopDialogs.clear();
                                            java.util.function.Consumer<DesktopSession.PlaybackSettings> reconnect = reconnectDesktop;
                                            reconnectDesktop = null;
                                            if (reconnect != null && foreground) {
                                                reconnect.accept(playbackSettings);
                                                return;
                                            }
                                            boolean interrupted = foreground && returnToDevice == null
                                                    && !"会话已结束".equals(reason);
                                            devicesPage();
                                            if (interrupted) {
                                                String message = "MeetDesk session authorization expired".equals(reason)
                                                        ? "会话授权已过期" : reason;
                                                AlertDialog.Builder prompt = new AlertDialog.Builder(MainActivity.this)
                                                        .setTitle(name + " · 连接已断开")
                                                        .setMessage(message)
                                                        .setPositiveButton("重新连接", (d, w) ->
                                                                desktop(id, name, control, -1, relayOnly, null, playbackSettings))
                                                        .setNegativeButton("返回设备列表", null);
                                                if (terminalDialog != null && id.equals(terminalDevice)) {
                                                    prompt.setNeutralButton("返回终端", (d, w) -> {
                                                        if (terminalDialog != null) terminalDialog.show();
                                                    });
                                                }
                                                prompt.show().setCanceledOnTouchOutside(false);
                                            } else if (foreground && id.equals(terminalDevice) && terminalDialog != null) {
                                                terminalDialog.show();
                                            }
                                        });
                            }
                        });
        active.forceRelay = relayOnly;
        active.launchShortcut = shortcut;
        active.launchApp = appId;
        sessionApps = new WindowsApps(this, prefs, shortcutsKey(id));
        active.cursor = cursor;
        if (resumePlayback == null) active.videoProfile = videoProfile();
        else active.restorePlaybackSettings(resumePlayback);
        active.preferHdr = prefs.getBoolean("sunshineHdr", false);
        active.trueColor = prefs.getBoolean("sunshineTrueColor", false);
        active.softwareDecode = prefs.getBoolean("softwareDecode", false);
        session = active;
        updateDesktopStreamCoverage();
        displaySwitcher = new DisplaySwitcher(this, active, () -> chooseDisplay(active));
        FrameLayout.LayoutParams switchBounds = new FrameLayout.LayoutParams(dp(48), dp(48),
                Gravity.START | Gravity.CENTER_VERTICAL);
        switchBounds.setMarginStart(dp(6));
        canvas.addView(displaySwitcher, switchBounds);
        video.getHolder()
                .addCallback(
                        new SurfaceHolder.Callback() {
                            private WifiManager.WifiLock radio;
                            private final android.hardware.display.DisplayManager displays = getSystemService(android.hardware.display.DisplayManager.class);
                            private final android.hardware.display.DisplayManager.DisplayListener displayListener =
                                    new android.hardware.display.DisplayManager.DisplayListener() {
                                        public void onDisplayAdded(int id) {}
                                        public void onDisplayRemoved(int id) { refreshDisplay(); }
                                        public void onDisplayChanged(int id) { refreshDisplay(); }
                                        private void refreshDisplay() {
                                            if (session == active) active.setHdrDisplay(video.getDisplay());
                                        }
                                    };

                            public void surfaceCreated(SurfaceHolder holder) {
                                if (session != active) return;
                                active.setHdrDisplay(video.getDisplay());
                                displays.registerDisplayListener(displayListener, main);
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
                                                    active.surfaceFps(),
                                                    Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE);
                                }
                                active.start(holder.getSurface());
                            }

                            public void surfaceChanged(
                                    SurfaceHolder h, int format, int w, int height) {}

                            public void surfaceDestroyed(SurfaceHolder holder) {
                                displays.unregisterDisplayListener(displayListener);
                                if (radio != null && radio.isHeld()) radio.release();
                                if (session == active && pickingFile && returnFileLocation != null) {
                                    DesktopSession.PlaybackSettings playback = active.playbackSettings();
                                    resumeDesktopAfterFiles = () -> desktop(id, name, control, -1, relayOnly, null, playback);
                                }
                                active.close();
                            }
                        });
        DesktopPointer pointer = new DesktopPointer(active, viewport);
        if (control) {
            desktopPointer = pointer;
            pointer.trackpad(prefs.getBoolean("trackpad", false));
            pointer.attach(video);
            pointer.setMousePadLeft(prefs.getBoolean("virtualMouseLeft", false));
            if (prefs.getBoolean("showVirtualMouse", false)) pointer.toggleMousePad(canvas);
            desktopKeyboard = new DesktopKeyboard(active, video);
            gamepad = new GamepadMapping(this, active, pointer);
        }
        LinearLayout bar = new LinearLayout(this);
        bar.setBackgroundColor(0xff22262d);
        page.addView(bar);
        sessionBar = bar;
        Button handle =
                button(
                        "工具栏",
                        () -> {
                            bar.setVisibility(View.VISIBLE);
                            refreshDisplaySwitcher();
                            toolbarHandle.setVisibility(View.GONE);
                            resetToolbarTimer();
                        });
        toolbarHandle = handle;
        handle.setVisibility(View.GONE);
        canvas.addView(handle, new FrameLayout.LayoutParams(-2, -2, Gravity.BOTTOM | Gravity.END));
        autoHideToolbar = prefs.getBoolean("autoHideToolbar", false);
        resetToolbarTimer();
        if (control) {
            toolbarAction(bar, "展示所有窗口", R.drawable.toolbar_windows, () -> systemAction(active, 1));
            toolbarAction(bar, "显示桌面", R.drawable.toolbar_desktop, () -> systemAction(active, 0));
            toolbarAction(bar, "键盘", R.drawable.toolbar_keyboard, () -> new ScreenKeyboard(this, active));
        }
        returnToTerminal = toolbarAction(bar, "终端", R.drawable.toolbar_terminal, () -> {
            if (id.equals(terminalDevice)) terminalDialog.show();
        });
        returnToTerminal.setVisibility(id.equals(terminalDevice) ? View.VISIBLE : View.GONE);
        toolbarAction(bar, "操作", R.drawable.toolbar_controls, () -> sessionOptions(active, id, name, pointer, canvas));
        LinearLayout desktopPage = page;
        desktopPage.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> {
            boolean side = getResources().getConfiguration().orientation
                    == android.content.res.Configuration.ORIENTATION_LANDSCAPE;
            int orientation = side ? LinearLayout.HORIZONTAL : LinearLayout.VERTICAL;
            if (desktopPage.getOrientation() == orientation) return;
            desktopPage.setOrientation(orientation);
            canvas.setLayoutParams(new LinearLayout.LayoutParams(side ? 0 : -1, side ? -1 : 0, 1));
            bar.setOrientation(side ? LinearLayout.VERTICAL : LinearLayout.HORIZONTAL);
            bar.setLayoutParams(new LinearLayout.LayoutParams(side ? dp(80) : -1, side ? -1 : -2));
            // In portrait, actions run left to right. The side rail starts with the control menu.
            for (int i = bar.getChildCount() - 1; i >= 0; i--) {
                View button = bar.getChildAt(i);
                button.setLayoutParams(new LinearLayout.LayoutParams(side ? -1 : 0, side ? 0 : dp(52), 1));
                bar.bringChildToFront(button);
            }
        });
    }

    private Button toolbarAction(LinearLayout bar, String title, int icon, Runnable action) {
        Button button = button(title, action);
        button.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x33ffffff), null, null));
        button.setTextColor(Color.WHITE);
        button.setMinWidth(0);
        button.setSingleLine();
        button.setTextSize(12);
        button.setAutoSizeTextTypeUniformWithConfiguration(10, 12, 1, android.util.TypedValue.COMPLEX_UNIT_SP);
        button.setPadding(0, dp(4), 0, dp(2));
        button.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> {
            if (b - t == ob - ot) return;
            int inset = Math.max(0, (b - t - dp(52)) / 2);
            button.setPadding(0, inset + dp(4), 0, inset + dp(2));
        });
        button.setCompoundDrawablesWithIntrinsicBounds(0, icon, 0, 0);
        bar.addView(button, new LinearLayout.LayoutParams(0, dp(52), 1));
        return button;
    }

    private void systemAction(DesktopSession active, int index) {
        hbb.MessageOuterClass.KeyEvent.Builder key = hbb.MessageOuterClass.KeyEvent.newBuilder();
        boolean mac =
                active.peerInfo.getPlatform().toLowerCase(java.util.Locale.ROOT).contains("mac");
        switch (index) {
            case 0:
                if (mac) active.key(hbb.MessageOuterClass.ControlKey.F11);
                else active.shortcut(key.setChr('d'), hbb.MessageOuterClass.ControlKey.Meta);
                break;
            case 1:
                if (mac)
                    active.shortcut(
                            key.setControlKey(hbb.MessageOuterClass.ControlKey.UpArrow),
                            hbb.MessageOuterClass.ControlKey.Control);
                else
                    active.shortcut(
                            key.setControlKey(hbb.MessageOuterClass.ControlKey.Tab),
                            hbb.MessageOuterClass.ControlKey.Meta);
                break;
            case 2:
                active.shortcut(
                        key.setControlKey(hbb.MessageOuterClass.ControlKey.Escape),
                        hbb.MessageOuterClass.ControlKey.Control,
                        hbb.MessageOuterClass.ControlKey.Shift);
                break;
            case 3:
                active.key(hbb.MessageOuterClass.ControlKey.LockScreen);
                break;
            case 4:
                active.key(hbb.MessageOuterClass.ControlKey.CtrlAltDel);
                break;
            case 6:
                trackDesktopDialog(new AlertDialog.Builder(this)
                        .setTitle("关闭远程电脑？")
                        .setMessage("远程电脑将关机，当前会话会断开。请先保存远端工作。")
                        .setNegativeButton("取消", null)
                        .setPositiveButton("关机", (dialog, which) -> active.shutDownHost())
                        .show());
                break;
            case 5:
                trackDesktopDialog(new AlertDialog.Builder(this)
                        .setTitle("重启远程电脑？")
                        .setMessage("远程电脑将重新启动，当前会话会断开。请先保存远端工作。")
                        .setNegativeButton("取消", null)
                        .setPositiveButton("重启", (dialog, which) -> active.restartHost())
                        .show());
                break;
        }
    }

    @Override
    public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        if (!focused && desktopKeyboard != null) desktopKeyboard.release();
        if (!focused && gamepad != null) gamepad.focusLost();
        if (focused) sendLocalClipboard();
    }

    @Override
    public boolean dispatchKeyEvent(android.view.KeyEvent event) {
        if (filePage == null && gamepad != null && hasWindowFocus() && gamepad.button(event)) return true;
        return super.dispatchKeyEvent(event);
    }

    @Override
    public boolean dispatchGenericMotionEvent(MotionEvent event) {
        if (filePage == null && gamepad != null && hasWindowFocus() && gamepad.motion(event)) return true;
        return super.dispatchGenericMotionEvent(event);
    }

    private void peripherals() {
        GamepadMapping mapping = gamepad;
        if (mapping == null) return;
        PeripheralDialog.show(this, page, main, mapping, () -> {
            if (gamepad == mapping) mapping.settings();
        });
    }

    private final java.util.ArrayList<Dialog> desktopDialogs = new java.util.ArrayList<>();

    void trackDesktopDialog(Dialog dialog) {
        desktopDialogs.removeIf(previous -> !previous.isShowing());
        desktopDialogs.add(dialog);
    }

    private Runnable optionsParent;

    private void withOptionsParent(Runnable parent, Runnable action) {
        Runnable previous = optionsParent;
        optionsParent = parent;
        try {
            action.run();
        } finally {
            optionsParent = previous;
        }
    }

    private AlertDialog.Builder withDisplayBack(AlertDialog.Builder dialog, DesktopSession active) {
        Runnable parent = optionsParent;
        if (parent != null && active != null) {
            Runnable back = () -> {
                if (session == active) parent.run();
            };
            dialog.setNegativeButton("返回", (d, w) -> back.run());
            dialog.setOnCancelListener(d -> back.run());
        }
        return dialog;
    }

    private void options(String title, String[] items, java.util.function.IntConsumer selection) {
        options(title, items, null, selection);
    }

    private AlertDialog options(String title, String[] items, java.util.function.IntFunction<String> reason,
            java.util.function.IntConsumer selection) {
        Runnable parent = optionsParent;
        DesktopSession owner = session;
        Runnable back = () -> {
            if (parent != null && owner != null && owner == session) parent.run();
        };
        AlertDialog.Builder builder = new AlertDialog.Builder(this).setTitle(title);
        android.content.DialogInterface.OnClickListener click = (dialog, index) -> {
            if (reason != null && !reason.apply(index).isEmpty()) return;
            if (parent == null) selection.accept(index);
            else if (session == owner) {
                Runnable reopen = () -> withOptionsParent(parent, () -> options(title, items, reason, selection));
                withOptionsParent(reopen, () -> selection.accept(index));
            }
        };
        KernelMenu.Options adapter = reason == null ? null : new KernelMenu.Options(this, items, reason);
        if (adapter == null) builder.setItems(items, click);
        else builder.setAdapter(adapter, click);
        if (parent != null) builder.setNeutralButton("返回", (d, w) -> back.run());
        AlertDialog menu = builder.create();
        if (parent != null) menu.setOnCancelListener(d -> back.run());
        if (owner != null) {
            showSessionMenu(menu);
            trackDesktopDialog(menu);
        } else {
            menu.show();
            Window window = menu.getWindow();
            window.setGravity(Gravity.BOTTOM);
            window.setLayout(-1, -2);
        }
        if (adapter != null) kernelMenu.watch(menu.getListView(), adapter::refresh);
        return menu;
    }

    private void sessionOptions(
            DesktopSession active,
            String id,
            String name,
            DesktopPointer pointer,
            FrameLayout canvas) {
        boolean startMicrophone = !active.voiceRequested();
        String[] items =
                active.control
                        ? new String[] {
                            "显示",
                            "旋转屏幕",
                            "小窗模式",
                            active.muted ? "开启声音" : "静音",
                            "仅观看",
                            pointer.trackpad ? "切换到屏幕触控" : "切换到鼠标指针",
                            "外设",
                            "安全",
                            "系统快捷操作",
                            gamepad.overlayVisible() ? "隐藏屏幕按键" : "显示屏幕按键",
                            "会话工具",
                            "退出远控",
                            pointer.tablet ? "退出平板触控" : "平板多点触控",
                            pointer.mousePadVisible() ? "隐藏虚拟鼠标" : "显示虚拟鼠标",
                            autoHideToolbar ? "保持工具栏展开" : "自动隐藏工具栏",
                            startMicrophone ? "开启麦克风" : "关闭麦克风",
                            "文件传输", "远程终端", gamepad.toggleLabel(), "端口映射", "手势指南", "屏幕按键布局",
                            gamepad.swipePadEnabled() ? "切换为四枚方向键" : "切换为八向方向盘", "屏幕快捷键", "屏幕按键方案"
                        }
                        : new String[] {
                            "显示",
                            "旋转屏幕",
                            "小窗模式",
                            active.muted ? "开启声音" : "静音",
                            "进入控制模式",
                            "退出观看",
                            autoHideToolbar ? "保持工具栏展开" : "自动隐藏工具栏", "手势指南"
                        };
        if (active.control && active.peerInfo.getMeetdeskStartMenuSupported()) {
            items = java.util.Arrays.copyOf(items, items.length + 1);
            items[items.length - 1] = "启动 Windows 应用";
        }
        SessionMenu.show(this, prefs, active, items, pointer, gamepad,
                () -> pointer.tablet ? "" : active.touchRequirement(),
                index -> withOptionsParent(() -> sessionOptions(active, id, name, pointer, canvas), () -> {
                    if (session != active) return;
                    if (index == (active.control ? 20 : 7)) {
                        String guide;
                        if (!active.control) guide = "双指张开或捏合可缩放画面。放大后，双指同向滑动可查看其他区域。";
                        else if (pointer.tablet) guide = "每个触点都会传给远端。用一根或多根手指操作，手势效果由远端应用决定。";
                        else if (pointer.trackpad) guide = "单指滑动移动指针，轻点左击，长按右击。\n\n" + pointer.windowGestureHint() + "抬手松开窗口。原地快速点两下是双击。\n\n长距离拖动时，打开「虚拟鼠标」，一指按住「左键」，另一指可在画面上反复滑动。松开左键即可放下窗口。\n\n双指同向滑动可滚动页面。";
                        else guide = "轻点可在该位置左击，按住并移动可拖拽。\n\n双指张开或捏合可缩放画面，放大后双指同向滑动可移动视野。";
                        if (active.displayCount > 1) guide += "\n\n在左侧屏幕编号上向上滑动可切到下一屏，向下滑动可切到上一屏，轻点可选择显示屏。";
                        trackDesktopDialog(withDisplayBack(new AlertDialog.Builder(this)
                                .setTitle("手势指南").setMessage(guide), active).show());
                        return;
                    }
                    if (index == (active.control ? 14 : 6)) {
                        autoHideToolbar = !autoHideToolbar;
                        prefs.edit().putBoolean("autoHideToolbar", autoHideToolbar).apply();
                        resetToolbarTimer();
                        return;
                    }
                    switch (index) {
                        case 0:
                            displayOptions(active, id, name);
                            break;
                        case 1:
                            boolean portrait =
                                    getResources().getConfiguration().orientation
                                            == android.content.res.Configuration
                                                    .ORIENTATION_PORTRAIT;
                            setRequestedOrientation(
                                    portrait
                                            ? android.content.pm.ActivityInfo
                                                    .SCREEN_ORIENTATION_SENSOR_LANDSCAPE
                                            : android.content.pm.ActivityInfo
                                                    .SCREEN_ORIENTATION_SENSOR_PORTRAIT);
                            break;
                        case 2:
                            if (getPackageManager()
                                    .hasSystemFeature(
                                            android.content.pm.PackageManager
                                                    .FEATURE_PICTURE_IN_PICTURE)) {
                                enterPictureInPictureMode(desktopPipParams);
                            } else Toast.makeText(this, "此设备不支持小窗模式", Toast.LENGTH_SHORT).show();
                            break;
                        case 3:
                            active.setMuted(!active.muted);
                            break;
                        case 4:
                            reconnectDesktop = settings -> desktop(id, name, !active.control, -1,
                                    active.forceRelay, null, settings);
                            active.close();
                            break;
                        case 5:
                            if (!active.control) {
                                leaveDesktop(active);
                                break;
                            }
                            pointer.trackpad(!pointer.trackpad);
                            prefs.edit().putBoolean("trackpad", pointer.trackpad).apply();
                            if (pointer.trackpad)
                                Toast.makeText(this, "单指移动，双指滚动，双击按住可拖拽", Toast.LENGTH_LONG)
                                        .show();
                            break;
                        case 6:
                            options(
                                    "外设",
                                    pointer.supportsCapture()
                                            ? new String[] {"连接的设备与手柄映射", "麦克风", "捕获外接鼠标（Esc 释放）"}
                                            : new String[] {"连接的设备与手柄映射", "麦克风"},
                                    n -> {
                                        if (n == 0) peripherals();
                                        else if (n == 1) microphoneOptions(active);
                                        else pointer.capture();
                                    });
                            break;
                        case 7:
                            securityOptions(active);
                            break;
                        case 8:
                            java.util.ArrayList<String> actions =
                                    new java.util.ArrayList<>(
                                            java.util.Arrays.asList(
                                                    "显示桌面",
                                                    "展示所有窗口",
                                                    "任务管理器",
                                                    "锁定远程桌面",
                                                    "发送 Ctrl+Alt+Del",
                                                    "重启远程电脑"));
                            if (active.peerInfo.getMeetdeskShutdownSupported())
                                actions.add("关闭远程电脑");
                            options(
                                    "系统快捷操作",
                                    actions.toArray(new String[0]),
                                    n -> systemAction(active, n));
                            break;
                        case 24:
                            gamepad.selectLayout(canvas);
                            break;
                        case 25:
                            sessionApps.openInSession(active);
                            break;
                        case 23:
                            gamepad.selectShortcuts(canvas);
                            break;
                        case 22:
                            gamepad.toggleSwipePad(canvas);
                            break;
                        case 21:
                            gamepad.editOverlay(canvas);
                            break;
                        case 9:
                            gamepad.toggleOverlay(canvas);
                            break;
                        case 10:
                            options(
                                    "会话工具",
                                    new String[] {"文件传输", "远程终端", "端口映射"},
                                    n ->
                                            tool(
                                                    id,
                                                    name,
                                                    new String[] {"files", "terminal", "tunnel"}
                                                            [n]));
                            break;
                        case SessionMenu.MICROPHONE:
                            setMicrophone(active, startMicrophone);
                            break;
                        case 16:
                            tool(id, name, "files");
                            break;
                        case 19:
                            tool(id, name, "tunnel");
                            break;
                        case 18:
                            gamepad.toggleMapping();
                            Toast.makeText(this, gamepad.status(), Toast.LENGTH_SHORT).show();
                            break;
                        case 17:
                            tool(id, name, "terminal");
                            break;
                        case 11:
                            leaveDesktop(active);
                            break;
                        case 13:
                            pointer.toggleMousePad(canvas);
                            prefs.edit().putBoolean("showVirtualMouse", pointer.mousePadVisible()).apply();
                            break;
                        case 12:
                            if (!pointer.tablet(!pointer.tablet))
                                Toast.makeText(this, "当前主机或串流内核不支持原生多点触控", Toast.LENGTH_LONG)
                                        .show();
                            break;
                    }
                }));
    }

    private void microphoneOptions(DesktopSession active) {
        Runnable parent = optionsParent;
        CheckBox pin = new CheckBox(this);
        pin.setText("加入操作面板快捷栏");
        pin.setChecked(SessionMenu.microphonePinned(prefs));
        pin.setOnCheckedChangeListener((v, checked) -> SessionMenu.pinMicrophone(prefs, checked));
        AlertDialog dialog = new AlertDialog.Builder(this).setTitle("麦克风").setMessage(active.voiceStatus)
                .setView(pin).setPositiveButton("开启麦克风", null)
                .setNegativeButton("返回", (d, w) -> { if (session == active && parent != null) parent.run(); }).create();
        dialog.setOnCancelListener(d -> { if (session == active && parent != null) parent.run(); });
        dialog.show();
        Runnable refresh = () -> {
            boolean start = !active.voiceRequested();
            dialog.setMessage(active.voiceStatus);
            Button action = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
            action.setText(start ? "开启麦克风" : "关闭麦克风");
            action.setOnClickListener(v -> setMicrophone(active, start));
        };
        refreshMicrophone = refresh;
        dialog.setOnDismissListener(d -> { if (refreshMicrophone == refresh) refreshMicrophone = null; });
        refresh.run();
        trackDesktopDialog(dialog);
    }

    private void setMicrophone(DesktopSession active, boolean start) {
        if (session != active || active.voiceRequested() == start) return;
        if (start
                && checkSelfPermission(android.Manifest.permission.RECORD_AUDIO)
                        != android.content.pm.PackageManager.PERMISSION_GRANTED) {
            microphonePermission = active;
            requestPermissions(new String[] {android.Manifest.permission.RECORD_AUDIO}, 6);
        } else active.setVoice(start);
    }

    private static String hourlyVideoUsage(double mbps) {
        return String.format(java.util.Locale.ROOT, "约 %.2f GB/小时", mbps * 0.45);
    }

    private void bitrateOptions(DesktopSession active) {
        Runnable parent = optionsParent;
        int[] rates = {0, 8, 14, 30, 80};
        String[] names = {"自动 · 跟随画质与分辨率", "高清", "超清", "原画", "高细节", "输入自定义码率"};
        ArrayAdapter<String> rows = new ArrayAdapter<>(this, android.R.layout.select_dialog_item);
        AlertDialog dialog = withDisplayBack(new AlertDialog.Builder(this)
                .setTitle(active.videoBudgetTitle())
                .setAdapter(rows, (d, index) -> {
                    if (session != active) return;
                    if (index < rates.length) active.bitrateMbps(rates[index]);
                    else withOptionsParent(() -> withOptionsParent(parent, () -> bitrateOptions(active)),
                            () -> customVideoBitrate(active));
                }), active).create();
        showSessionMenu(dialog);
        trackDesktopDialog(dialog);
        displayMenus.watch(dialog.getListView(), () -> {
            int budget = active.selectedVideoBudget();
            String current = budget > 0 ? DesktopSession.formatBitrate(budget) : "自动";
            dialog.setTitle(active.videoBudgetTitle() + " · 当前 " + current);
            boolean presetSelected = false;
            rows.setNotifyOnChange(false);
            rows.clear();
            for (int i = 0; i < rates.length; i++) {
                int rate = i == 0 ? active.automaticVideoBudget() : rates[i] * 1000;
                String label = names[i];
                if (rate > 0) label += " · " + DesktopSession.formatBitrate(rate)
                        + "（" + hourlyVideoUsage(rate / 1000.0) + "）";
                boolean selected = active.automaticBitrate() ? i == 0 : i > 0 && rate == budget;
                if (selected) presetSelected = true;
                rows.add(selected ? label + " · 当前" : label);
            }
            rows.add(names[rates.length] + (presetSelected ? "" : " · " + current + " · 当前"));
            rows.notifyDataSetChanged();
        });
    }

    private void customVideoBitrate(DesktopSession active) {
        LinearLayout content = new LinearLayout(this);
        content.setOrientation(LinearLayout.VERTICAL);
        content.setPadding(dp(24), 0, dp(24), 0);
        EditText rate = new EditText(this);
        rate.setSingleLine(true);
        rate.setImeOptions(android.view.inputmethod.EditorInfo.IME_ACTION_DONE
                | android.view.inputmethod.EditorInfo.IME_FLAG_NO_FULLSCREEN
                | android.view.inputmethod.EditorInfo.IME_FLAG_NO_EXTRACT_UI);
        rate.setImeActionLabel("应用", android.view.inputmethod.EditorInfo.IME_ACTION_DONE);
        rate.setInputType(android.text.InputType.TYPE_CLASS_NUMBER | android.text.InputType.TYPE_NUMBER_FLAG_DECIMAL);
        int budget = active.selectedVideoBudget();
        rate.setHint("0.5–500 Mbps");
        if (budget > 0) rate.setText(java.math.BigDecimal.valueOf(budget, 3).stripTrailingZeros().toPlainString());
        rate.selectAll();
        content.addView(rate);
        TextView estimate = label("", 14, false);
        content.addView(estimate);
        content.setGravity(Gravity.CENTER_VERTICAL);
        content.addOnLayoutChangeListener((v, l, t, r, b, oldL, oldT, oldR, oldB) -> {
            boolean landscape = getResources().getConfiguration().orientation
                    == android.content.res.Configuration.ORIENTATION_LANDSCAPE;
            int orientation = landscape ? LinearLayout.HORIZONTAL : LinearLayout.VERTICAL;
            if (content.getOrientation() == orientation) return;
            content.setOrientation(orientation);
            rate.setLayoutParams(new LinearLayout.LayoutParams(landscape ? dp(102) : -1, -2));
            estimate.setPaddingRelative(landscape ? dp(8) : 0, 0, 0, 0);
            estimate.setLayoutParams(new LinearLayout.LayoutParams(landscape ? 0 : -1, -2, landscape ? 1f : 0f));
        });
        AlertDialog dialog = withDisplayBack(new AlertDialog.Builder(this)
                .setTitle(active.videoBudgetTitle() + " · 0.5–500 Mbps")
                .setView(content)
                .setPositiveButton("应用", (d, w) -> active.setBitrateKbps(DesktopSession.parseCustomMbps(rate.getText().toString())))
                .setNegativeButton("取消", null), active).create();
        showSessionMenu(dialog);
        trackDesktopDialog(dialog);
        displayMenus.watch(rate, () -> dialog.setTitle(active.videoBudgetTitle() + " · 0.5–500 Mbps"));
        Button apply = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
        submitOnDone(rate, apply);
        Runnable update = () -> {
            int kbps = DesktopSession.parseCustomMbps(rate.getText().toString());
            apply.setEnabled(kbps > 0);
            estimate.setText(kbps > 0 ? "预计视频流量 · " + hourlyVideoUsage(kbps / 1000.0)
                    : "请输入 0.5 至 500 Mbps，最多三位小数");
        };
        rate.addTextChangedListener(new android.text.TextWatcher() {
            public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            public void onTextChanged(CharSequence s, int start, int before, int count) { update.run(); }
            public void afterTextChanged(android.text.Editable s) {}
        });
        update.run();
    }

    private void decoderOptions(DesktopSession active) {
        boolean current = active == null ? prefs.getBoolean("softwareDecode", false) : active.softwareDecode;
        AlertDialog dialog = withDisplayBack(new AlertDialog.Builder(this)
                .setTitle("解码方式")
                .setSingleChoiceItems(new String[]{"自动选择", "软件解码"}, current ? 1 : 0, (picker, index) -> {
                    boolean software = index == 1;
                    if (active == null || active.setSoftwareDecode(software))
                        prefs.edit().putBoolean("softwareDecode", software).apply();
                    else Toast.makeText(this, "本机没有可用的软件视频解码器", Toast.LENGTH_LONG).show();
                    picker.dismiss();
                }), active).show();
        if (active != null) trackDesktopDialog(dialog);
    }

    private void chooseDisplay(DesktopSession active) {
        java.util.List<hbb.MessageOuterClass.DisplayInfo> screens =
                active.peerInfo.getDisplaysList();
        String[] displays = new String[screens.size()];
        for (int i = 0; i < displays.length; i++) {
            hbb.MessageOuterClass.DisplayInfo screen = screens.get(i);
            displays[i] =
                    "显示屏 "
                            + (i + 1)
                            + " · "
                            + screen.getWidth()
                            + " × "
                            + screen.getHeight()
                            + (screen.getMeetdeskRefreshRate() > 0 ? " · " + screen.getMeetdeskRefreshRate() + " Hz" : "")
                            + (i == active.currentDisplay ? " · 当前" : "");
            if (!screen.getFriendlyName().isEmpty())
                displays[i] += "\n" + screen.getFriendlyName();
        }
        options("显示屏", displays, indexToSelect -> {
            java.util.List<hbb.MessageOuterClass.DisplayInfo> latest = active.peerInfo.getDisplaysList();
            if (!screens.equals(latest)) {
                Toast.makeText(this, "显示器列表已更新，请重新选择", Toast.LENGTH_SHORT).show();
                return;
            }
            if (indexToSelect != active.currentDisplay) active.selectDisplay(indexToSelect);
        });
    }

    private void networkStatus(DesktopSession active, String id, String name) {
        AlertDialog.Builder network =
                new AlertDialog.Builder(this)
                        .setTitle("网络状态")
                        .setMessage(active.diagnostics())
                        .setPositiveButton("关闭", null);
        if (!account.transport.optBoolean("forceRelay"))
            network.setNeutralButton(
                    active.forceRelay ? "恢复自动连接" : "本次仅使用中继",
                    (d, w) -> {
                        reconnectDesktop = settings -> desktop(id, name, active.control, -1,
                                !active.forceRelay, null, settings);
                        active.close();
                    });
        AlertDialog dialog = withDisplayBack(network, active).create();
        // Leave the exposed desktop at its normal brightness while comparing video quality.
        dialog.getWindow().setDimAmount(0f);
        showSessionMenu(dialog);
        Button action = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
        TextView details = dialog.findViewById(android.R.id.message);
        Runnable refresh = () -> {
            String sample = active.diagnostics();
            if (!android.text.TextUtils.equals(details.getText(), sample)) details.setText(sample);
            String label = active.canRetryStream() ? "重试 Sunshine" : "关闭";
            if (!android.text.TextUtils.equals(action.getText(), label)) action.setText(label);
        };
        action.setOnClickListener(v -> {
            if (active.canRetryStream()) {
                active.retryFailedStream();
                refresh.run();
            } else dialog.dismiss();
        });
        refresh.run();
        refreshNetwork = refresh;
        dialog.setOnDismissListener(d -> {
            if (refreshNetwork == refresh) refreshNetwork = null;
        });
        trackDesktopDialog(dialog);
    }

    private void displayOptions(DesktopSession active, String id, String name) {
        String[] items =
                active.control
                        ? new String[] {"画质与帧率", "显示屏", "串流内核", "自定义码率", "网络状态", "解码方式", "Sunshine 色彩采样", "HDR", "分辨率", "虚拟显示屏"}
                        : new String[] {"画质与帧率", "显示屏", "串流内核", "自定义码率", "网络状态", "解码方式", "Sunshine 色彩采样", "HDR"};
        options(
                "显示",
                items,
                index -> index == 6 || index == 7 ? active.streamRequirement() : "",
                index -> {
                    if (index == 0) {
                        DesktopSession.VideoProfile[] profiles =
                                DesktopSession.VideoProfile.values();
                        ArrayAdapter<DesktopSession.VideoProfile> choices = new ArrayAdapter<DesktopSession.VideoProfile>(
                                this, android.R.layout.select_dialog_singlechoice, profiles) {
                            @Override public View getView(int position, View recycled, ViewGroup parent) {
                                TextView row = (TextView) super.getView(position, recycled, parent);
                                row.setText(active.profileChoice(getItem(position)));
                                return row;
                            }
                        };
                        AlertDialog quality = withDisplayBack(new AlertDialog.Builder(this)
                                .setTitle("画质与帧率")
                                .setSingleChoiceItems(
                                        choices,
                                        active.videoProfile.ordinal(),
                                        (d, n) -> {
                                            active.setProfile(profiles[n]);
                                            d.dismiss();
                                        }), active).create();
                        showSessionMenu(quality);
                        trackDesktopDialog(quality);
                        displayMenus.watch(quality.getListView(), choices::notifyDataSetChanged);
                    } else if (index == 1) {
                        chooseDisplay(active);
                    } else if (index == 2) {
                        AlertDialog kernels = options(
                                "串流内核",
                                new String[] {"使用 RustDesk", "连接 Sunshine"},
                                n -> {
                                    if (active.kernelSelected(n == 1)) return "当前";
                                    return n == 1 ? active.streamStartRequirement() : "";
                                },
                                n -> active.selectKernel(n == 1));
                        kernelMenu.watch(kernels.getListView(), () -> {
                            String title = active.kernel();
                            if (!active.streamDetails().isEmpty())
                                title += " · " + active.streamDetails();
                            if (!active.peerInfo.getMeetdeskEmbeddedStream())
                                title += " · 主机未提供 Sunshine";
                            kernels.setTitle(title);
                        });
                    } else if (index == 3) {
                        bitrateOptions(active);
                    } else if (index == 4) {
                        networkStatus(active, id, name);
                    } else if (index == 5) {
                        decoderOptions(active);
                    } else if (index == 6 || index == 7) {
                        boolean hdr = index == 7;
                        boolean preferred = hdr ? active.preferHdr : active.trueColor;
                        String[] choices = hdr
                                ? new String[]{"标准（SDR）", "优先 HDR10（设备和主机支持时）"}
                                : new String[]{"标准（4:2:0）", "优先真彩（双方支持时使用 4:4:4）"};
                        choices[preferred ? 1 : 0] += " · 当前";
                        options(hdr ? "Sunshine 动态范围" : "Sunshine 色彩采样", choices,
                                choice -> active.streamRequirement(), choice -> {
                                    boolean enabled = choice == 1;
                                    prefs.edit().putBoolean(hdr ? "sunshineHdr" : "sunshineTrueColor", enabled).apply();
                                    if (hdr) active.setPreferHdr(enabled);
                                    else active.setTrueColor(enabled);
                                });
                    } else if (index == 9) {
                        if (!active.virtualScreens) {
                            Toast.makeText(this, "被控端未提供虚拟显示屏", Toast.LENGTH_SHORT).show();
                            return;
                        }
                        int selectedKey = active.selectedOwnedDisplayKey();
                        java.util.ArrayList<String> actions = new java.util.ArrayList<>();
                        actions.add("添加扩展屏");
                        if (selectedKey > 0) actions.add("移除当前扩展屏");
                        if (active.extended) actions.add("移除本会话的扩展屏");
                        options("虚拟显示屏", actions.toArray(new String[0]), n -> {
                            if (selectedKey > 0 && n == 1) {
                                if (active.selectedOwnedDisplayKey() == selectedKey) {
                                    active.virtualDisplay(-3 - selectedKey, false);
                                } else {
                                    Toast.makeText(this, "显示器列表已更新，请重新选择", Toast.LENGTH_SHORT).show();
                                }
                            } else {
                                active.virtualDisplay(0, n == 0);
                            }
                        });
                    } else {
                        resolutionOptions(active);
                    }
                });
    }

    private void resolutionOptions(DesktopSession active) {
        if (active.resolutions.getResolutionsCount() == 0) {
            hbb.MessageOuterClass.Resolution current = active.desktopResolution();
            Toast.makeText(this, "当前 " + current.getWidth() + " × " + current.getHeight()
                    + "，主机没有报告可切换的分辨率", Toast.LENGTH_LONG).show();
            return;
        }
        java.util.List<hbb.MessageOuterClass.Resolution> modes = new java.util.ArrayList<>();
        ArrayAdapter<String> labels = new ArrayAdapter<>(this, android.R.layout.select_dialog_singlechoice);
        AlertDialog dialog = withDisplayBack(new AlertDialog.Builder(this)
                .setTitle("分辨率")
                .setSingleChoiceItems(labels, -1, (picker, index) -> {
                    hbb.MessageOuterClass.Resolution chosen = modes.get(index);
                    if (session == active && active.resolutions.getResolutionsList().contains(chosen)
                            && !active.desktopResolution().equals(chosen)) active.resolution(chosen);
                    picker.dismiss();
                }), active).create();
        showSessionMenu(dialog);
        trackDesktopDialog(dialog);
        ListView list = dialog.getListView();
        displayMenus.watch(list, () -> {
            java.util.List<hbb.MessageOuterClass.Resolution> reported = active.resolutions.getResolutionsList();
            if (!modes.equals(reported)) {
                modes.clear();
                modes.addAll(reported);
                labels.setNotifyOnChange(false);
                labels.clear();
                for (hbb.MessageOuterClass.Resolution size : modes)
                    labels.add(size.getWidth() + " × " + size.getHeight());
                labels.notifyDataSetChanged();
            }
            hbb.MessageOuterClass.Resolution current = active.desktopResolution();
            int selected = modes.indexOf(current);
            int previous = list.getCheckedItemPosition();
            if (selected != previous) {
                if (selected >= 0) list.setItemChecked(selected, true);
                else list.setItemChecked(previous, false);
            }
            dialog.setTitle(selected >= 0 ? "分辨率" : "分辨率 · 当前 " + current.getWidth() + " × " + current.getHeight());
        });
        if (list.getCheckedItemPosition() >= 0) list.setSelection(list.getCheckedItemPosition());
    }

    private WindowsUnlock unlockFor(DesktopSession active) throws java.security.GeneralSecurityException {
        return new WindowsUnlock(this, account.base, prefs.getString("user", ""), active.target);
    }

    private void windowsUnlockOptions(DesktopSession active) {
        try {
            WindowsUnlock unlock = unlockFor(active);
            EditText password = new EditText(this);
            password.setSingleLine();
            password.setInputType(android.text.InputType.TYPE_CLASS_TEXT | android.text.InputType.TYPE_TEXT_VARIATION_PASSWORD);
            password.setImportantForAutofill(View.IMPORTANT_FOR_AUTOFILL_NO);
            password.setSaveEnabled(false);
            password.setHint(unlock.enabled() ? "输入新的 Windows 密码" : "Windows 登录密码");
            AlertDialog.Builder builder = new AlertDialog.Builder(this)
                    .setTitle("自动解锁")
                    .setMessage("密码加密保存在本机。连接这台电脑的控制桌面时，Windows 主机会检查登录状态并尝试解锁。")
                    .setView(password)
                    .setPositiveButton("保存并启用", null)
                    .setNegativeButton("取消", null);
            if (unlock.enabled()) builder.setNeutralButton("关闭并清除", (d, w) -> {
                try { unlock.forget(); }
                catch (Exception error) { Toast.makeText(this, "清除解锁密码失败", Toast.LENGTH_LONG).show(); }
            });
            AlertDialog dialog = builder.create();
            dialog.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
            dialog.show();
            dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
                if (password.length() == 0) { password.setError("请输入 Windows 登录密码"); return; }
                try {
                    unlock.save(password.getText().toString());
                    password.getText().clear();
                    dialog.dismiss();
                    Toast.makeText(this, "已启用，下次连接控制桌面时生效", Toast.LENGTH_SHORT).show();
                } catch (Exception error) { password.setError("无法加密保存密码"); }
            });
            trackDesktopDialog(dialog);
        } catch (java.security.GeneralSecurityException error) {
            Toast.makeText(this, "本机无法使用加密存储", Toast.LENGTH_LONG).show();
        }
    }

    private void securityOptions(DesktopSession active) {
        java.util.ArrayList<String> items = new java.util.ArrayList<>();
        java.util.Collections.addAll(
                items,
                active.clipboardEnabled ? "关闭文字剪贴板同步" : "同步文字剪贴板",
                active.autoLock ? "关闭断开后锁屏" : "断开后锁屏",
                active.blockedInput ? "恢复被控端本地输入" : "阻止被控端本地输入");
        boolean mute = !active.hostMuted;
        String muteAction = mute ? "被控端静音" : "恢复被控端声音";
        if (active.hostMuteAvailable) items.add(muteAction);
        if (active.privacyAvailable) items.add(active.privacy ? "关闭防窥模式" : "开启防窥模式");
        if (active.supportsWindowsUnlock()) items.add("自动解锁");
        options(
                "安全",
                items.toArray(new String[0]),
                index -> {
                    switch (index) {
                        case 0:
                            if (active.clipboardEnabled) {
                                active.shareClipboard(false);
                                stopClipboard();
                            } else {
                                clipboard =
                                        getSystemService(android.content.ClipboardManager.class);
                                clipboard.addPrimaryClipChangedListener(clipListener);
                                active.shareClipboard(true);
                            }
                            break;
                        case 1:
                            active.setAutoLock(!active.autoLock);
                            break;
                        case 2:
                            active.setBlockedInput(!active.blockedInput);
                            break;
                        default:
                            if ("自动解锁".equals(items.get(index))) windowsUnlockOptions(active);
                            else if (muteAction.equals(items.get(index)))
                                active.setHostMuted(mute);
                            else active.virtualDisplay(-2, !active.privacy);
                            break;
                    }
                });
    }

    @Override
    public void onPictureInPictureModeChanged(
            boolean small, android.content.res.Configuration config) {
        super.onPictureInPictureModeChanged(small, config);
        if (session != null && sessionBar != null) {
            main.removeCallbacks(hideToolbar);
            if (desktopPointer != null) {
                if (small) desktopPointer.suspendInput();
                desktopPointer.showInputOverlay(!small);
            }
            if (gamepad != null) {
                if (small) gamepad.focusLost();
                gamepad.showInputOverlay(!small);
            }
            toolbarHandle.setVisibility(View.GONE);
            sessionBar.setVisibility(small ? View.GONE : View.VISIBLE);
            refreshDisplaySwitcher();
            if (!small) resetToolbarTimer();
            note.setVisibility(small ? View.GONE : View.VISIBLE);
        }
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
        if (!pickingFile) resumeDesktopAfterFiles = null;
        returnToDevice = null;
        if (detailsDialog != null) detailsDialog.dismiss();
        main.removeCallbacks(heartbeat);
        if (session != null && !pickingFile) session.close();
        releaseRetainedTerminal();
        if (terminalDialog != null && terminalSession == null) terminalDialog.dismiss();
        if (terminalSession != null && !pickingFile) terminalSession.close();
        if (toolSession != null && !pickingFile)
            toolSession.close();
        super.onStop();
    }

    @Override
    public void onBackPressed() {
        if (filePage != null) backFromFiles();
        else if (session != null) leaveDesktop(session);
        else if (account != null && profilePage) devicesPage();
        else super.onBackPressed();
    }

    @Override
    protected void onDestroy() {
        releaseRetainedTerminal();
        closeTunnelDialogs();
        if (terminalDialog != null) terminalDialog.dismiss();
        if (terminalSession != null) terminalSession.close();
        if (toolSession != null) toolSession.close();
        if (session != null) session.close();
        Account old = account;
        account = null;
        stopSharing();
        if (old != null) io.execute(() -> logout(old));
        io.shutdown();
        stopClipboard();
        if (gamepad != null) gamepad.close();
        if (desktopKeyboard != null) desktopKeyboard.close();
        super.onDestroy();
    }
}
