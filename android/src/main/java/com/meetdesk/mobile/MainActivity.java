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
    private HostPasswordDialog hostPassword;
    private WirelessDisplayView receiver;
    private WirelessDisplay.Invitation pendingDisplay;
    private AlertDialog displayInvite;
    private long invitationGeneration;
    private final Runnable expireInvitation = this::dismissInvitation;
    private boolean resumed;
    private final java.util.Map<String, Dialog> tunnelDialogs = new java.util.HashMap<>();
    private Dialog terminalDialog, retainedTerminal;
    private TextView retainedTerminalStatus;
    private boolean terminalVisible;
    private Button returnToTerminal;
    private String terminalDevice;
    private DesktopKeyboard desktopKeyboard;
    private Runnable refreshKeyboardSetting;
    private DesktopPointer desktopPointer;
    private GamepadMapping gamepad;
    private DesktopOutput desktopOutput;

    void chooseDesktopOutput(DesktopSession active) {
        if (session == active && desktopOutput != null) desktopOutput.choose();
    }

    private View sessionBar, toolbarHandle, desktopInput;
    private PictureInPictureParams desktopPipParams = new PictureInPictureParams.Builder().build();
    private DisplaySwitcher displaySwitcher;
    private Button desktopUnlock;
    private Dialog detailsDialog;
    private String returnToDevice;
    private java.util.function.Consumer<JSONArray> retryAvailability;
    private boolean autoHideToolbar;
    private final ToolbarIdle toolbarIdle = new ToolbarIdle();
    private boolean pictureVisible;
    private final Runnable hideToolbar = this::hideIdleToolbar;

    private void hideIdleToolbar() {
        boolean held = (desktopPointer != null && desktopPointer.buttonHeld())
                || (gamepad != null && gamepad.editingLayout());
        long wait = toolbarIdle.remaining(SystemClock.uptimeMillis(), held);
        if (wait > 0) {
            main.postDelayed(hideToolbar, wait);
            return;
        }
        if (sessionBar == null || toolbarHandle == null || sessionBar.hasFocus()
                || (displaySwitcher != null && displaySwitcher.hasFocus()) || isInPictureInPictureMode())
            return;
        sessionBar.setVisibility(View.GONE);
        toolbarHandle.setVisibility(View.VISIBLE);
        refreshDisplaySwitcher();
    }

    private void stopToolbarTimer() {
        main.removeCallbacks(hideToolbar);
        toolbarIdle.clear();
    }

    private void refreshUnlock() {
        if (desktopUnlock != null)
            desktopUnlock.setVisibility(session != null && session.logonScreen && session.supportsUnlock()
                    && pictureVisible && !isInPictureInPictureMode() ? View.VISIBLE : View.GONE);
    }

    private void refreshDisplaySwitcher() {
        refreshUnlock();
        if (displaySwitcher != null)
            displaySwitcher.refresh(sessionBar != null && sessionBar.getVisibility() == View.VISIBLE
                    && !isInPictureInPictureMode());
    }

    private void resetToolbarTimer() {
        if (sessionBar == null || !autoHideToolbar || !pictureVisible || !hasWindowFocus()
                || sessionBar.getVisibility() != View.VISIBLE) return;
        if (toolbarIdle.restart(SystemClock.uptimeMillis()))
            main.postDelayed(hideToolbar, ToolbarIdle.TIMEOUT);
    }

    @Override
    public void onUserInteraction() {
        super.onUserInteraction();
        resetToolbarTimer();
    }

    private java.util.function.BiConsumer<DesktopSession.PlaybackSettings, DesktopViewport.Position> reconnectDesktop;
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
    private ClientLockStore lockStore;
    private ClientLockScreen lockScreen;
    private AlertDialog lockPrompt;
    private boolean locking, updatingLock;
    private Account pendingUnlock;
    private LinearLayout page, list;
    private TextView note;
    private Button sharing;
    private TextView sharingStatus;
    private Button disableSharedInput;
    private boolean profilePage, onlineOnly;
    private String devicesShown;
    private SearchView deviceSearch;
    private Button availability;
    private int deviceListPreviousImeMode;
    private String deviceQuery = "", savedDeviceSearch = "";
    private String savedDeviceFocus;
    private final android.util.LruCache<String, android.graphics.Bitmap> wallpapers = new android.util.LruCache<>(4);
    private final ExecutorService wallpaperIo = Executors.newFixedThreadPool(2);
    private final java.util.Set<String> pendingWallpapers = new java.util.HashSet<>();
    private DeviceWallpaper detailsCover;
    private String detailsDevice, coverVersion;
    private JSONArray listedDevices = new JSONArray();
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
        savedLogin = new EncryptedPassword(this, "account-login", "MeetDesk.AccountLogin");
        lockStore = new ClientLockStore(this, prefs);
        if (lockStore.required()) {
            lockScreen = new ClientLockScreen(this, lockStore, io, unlocked -> {
                pendingUnlock = unlocked;
                resumeUnlocked();
            });
            return;
        }
        if (state != null && state.getString("download") != null) {
            pendingDownload =
                    new File(getCacheDir(), new File(state.getString("download")).getName());
            pendingHistoryKey = state.getString("historyKey");
            pendingFileName = state.getString("fileName");
            pickingFile = true;
        }
        loginPage(true);
        io.execute(() -> {
            try {
                if (!HostPassword.discardLegacy(this)) return;
                main.post(() -> Toast.makeText(this, "旧版电脑解锁密码已清除，请在安全设置中重新保存",
                        Toast.LENGTH_LONG).show());
            } catch (Exception failed) {
                main.post(() -> Toast.makeText(this, "未能清除旧版电脑解锁密码，请重启应用重试",
                        Toast.LENGTH_LONG).show());
            }
        });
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
        page(title, null);
    }

    private void page(String title, ScrollView scroll) {
        if (deviceSearch != null) {
            if (Build.VERSION.SDK_INT < 35) getWindow().setSoftInputMode(deviceListPreviousImeMode);
            savedDeviceSearch = deviceSearch.getQuery().toString();
            View focused = list.isInTouchMode() ? null : list.findFocus();
            savedDeviceFocus = focused != null && focused.getTag() instanceof String
                    ? (String) focused.getTag() : null;
        }
        deviceSearch = null;
        availability = null;
        refreshKeyboardSetting = null;
        sharing = null;
        sharingStatus = null;
        disableSharedInput = null;
        stopClipboard();
        if (gamepad != null) gamepad.close();
        gamepad = null;
        stopToolbarTimer();
        pictureVisible = false;
        if (desktopOutput != null) desktopOutput.stop();
        desktopOutput = null;
        sessionBar = null;
        desktopInput = null;
        desktopPipParams = new PictureInPictureParams.Builder().build();
        displaySwitcher = null;
        desktopUnlock = null;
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
        View root = page;
        if (scroll != null) {
            scroll.setFillViewport(true);
            scroll.setBackgroundColor(0xfff2f5f8);
            scroll.addView(page);
            root = scroll;
        }
        setContentView(root);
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
            root.setOnApplyWindowInsetsListener(
                    (v, insets) -> {
                        if (scroll != null) {
                            android.graphics.Insets area = insets.getInsets(WindowInsets.Type.systemBars()
                                    | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
                            v.setPadding(area.left, area.top, area.right, area.bottom);
                            return insets;
                        }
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
        if (action != null) b.setOnClickListener(v -> action.run());
        return b;
    }

    GradientDrawable rounded(int color, int radius) {
        GradientDrawable bg = new GradientDrawable();
        bg.setColor(color);
        bg.setCornerRadius(dp(radius));
        return bg;
    }

    private EditText loginField(String hint, String initial, int type, int action) {
        EditText e = new EditText(this);
        e.setSingleLine();
        e.setInputType(type);
        e.setImeOptions(action | android.view.inputmethod.EditorInfo.IME_FLAG_NO_EXTRACT_UI
                | android.view.inputmethod.EditorInfo.IME_FLAG_NO_FULLSCREEN);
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
        if (blocked()) { out.clear(); return; }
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

    private boolean pickingFile, shareTools, shareAudio, shareInput, shareRoot;
    private Account pendingShareOwner;
    private final Runnable refreshSharing = () -> {
        if (sharing == null) return;
        String status = ShareService.sharingStatus();
        boolean active = !status.isEmpty();
        disableSharedInput.setVisibility(active && ShareService.canDisableInput() ? View.VISIBLE : View.GONE);
        sharing.setText(active ? "停止共享" : "共享本机屏幕");
        sharing.setTextColor(active ? 0xffa52b28 : Color.WHITE);
        sharing.setBackgroundTintList(android.content.res.ColorStateList.valueOf(active ? 0xfffcebe9 : TEAL));
        sharingStatus.setVisibility(active ? View.VISIBLE : View.GONE);
        if (!status.contentEquals(sharingStatus.getText())) sharingStatus.setText(status);
    };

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
        if (blocked()) return;
        if (request == 904) {
            Account owner = scanningAccount;
            scanningAccount = null;
            if (owner == null || owner != account || result != RESULT_OK || data == null) return;
            String raw = data.getStringExtra("SCAN_RESULT");
            if (raw == null || !raw.matches("meetdesk:login:[A-Za-z0-9_-]{43}")) {
                Toast.makeText(this, "请扫描 MeetDesk 电脑登录二维码", Toast.LENGTH_LONG).show();
                return;
            }
            scanLogin(owner, raw.substring("meetdesk:login:".length()), "preview");
            return;
        }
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
        if (request == 2 || request == 7) {
            Account owner = pendingShareOwner;
            pendingShareOwner = null;
            if (owner == null || account != owner || !profilePage || ShareService.owner != null) return;
            if (request == 2 && result == RESULT_OK && data != null) {
                ShareService.owner = account;
                try {
                    startForegroundService(new android.content.Intent(this, ShareService.class)
                            .putExtra("projection", data)
                            .putExtra("audio", shareAudio)
                            .putExtra("inputChoice", shareInput)
                            .putExtra("input", shareInput && TouchService.active != null)
                            .putExtra("tools", shareTools));
                } catch (IllegalStateException | SecurityException failure) {
                    ShareService.owner = null;
                    Toast.makeText(this, "系统无法启动屏幕共享，请重新授权", Toast.LENGTH_LONG).show();
                    showShareOptions();
                }
                refreshSharing.run();
            } else {
                showShareOptions();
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
        if (blocked()) return;
        wallpapers.evictAll();
        pendingWallpapers.clear();
        ScrollView form = new ScrollView(this);
        page("MeetDesk", form);
        savedDeviceSearch = deviceQuery = "";
        savedDeviceFocus = null;
        note.setText("登录自托管账号服务");
        EditText server = loginField("账号服务地址", prefs.getString("server", ""),
                android.text.InputType.TYPE_CLASS_TEXT | android.text.InputType.TYPE_TEXT_VARIATION_URI,
                android.view.inputmethod.EditorInfo.IME_ACTION_NEXT);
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
        EditText username = loginField("账号", prefs.getString("user", ""),
                android.text.InputType.TYPE_CLASS_TEXT | android.text.InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS,
                android.view.inputmethod.EditorInfo.IME_ACTION_NEXT);
        EditText password = loginField("密码", "",
                android.text.InputType.TYPE_CLASS_TEXT | android.text.InputType.TYPE_TEXT_VARIATION_PASSWORD,
                android.view.inputmethod.EditorInfo.IME_ACTION_DONE);
        Button retry = button("重试自动登录", () -> {});
        retry.setVisibility(View.GONE);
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
        submit.setTextColor(Color.WHITE);
        submit.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x44ffffff), rounded(TEAL, 10), null));
        submitOnDone(password, submit);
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
                byte[] ca = privateCa;
                retry.setVisibility(View.GONE);
                View[] fields = {server, username, password, caButton, submit};
                for (View field : fields) field.setEnabled(false);
                if (!automatic) getSystemService(android.view.inputmethod.InputMethodManager.class)
                        .hideSoftInputFromWindow(password.getWindowToken(), 0);
                form.smoothScrollTo(0, 0);
                note.setText(automatic ? "正在自动登录…" : "正在登录…");
                io.execute(() -> {
                    try {
                        Account next = new Account(address, ca);

                        if (automatic) {
                            String id, secret;
                            try {
                                JSONObject stored = new JSONObject(savedLogin.read());
                                if (!next.base.equals(stored.getString("server"))
                                        || !user.equals(stored.getString("user")))
                                    throw new IOException();
                                id = stored.getString("deviceId");
                                secret = stored.getString("refreshToken");
                            } catch (Exception invalid) {
                                throw new UnreadableSavedLogin();
                            }
                            next.resume(id, secret);
                        } else next.login(user, entered, key);
                        main.post(() -> {
                            if (isDestroyed() || isFinishing()) {
                                new Thread(() -> disconnect(next)).start();
                                return;
                            }
                            prefs.edit().putString("server", next.base).putString("user", user)
                                    .putString("ca", ca == null ? null : Base64.getEncoder().encodeToString(ca))
                                    .apply();
                            acceptAccount(next);
                        });
                    } catch (Exception error) {
                        main.post(() -> {
                            if (isDestroyed() || isFinishing()) return;
                            if (automatic && (error instanceof Account.InvalidCredentials
                                    || unauthorized(error) || error instanceof UnreadableSavedLogin)) {
                                forgetSavedLogin();
                            } else if (automatic && savedLogin.enabled()) {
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
        if (autoLogin && savedLogin.enabled()) login.start(true);
    }

    private void forgetSavedLogin() {
        try {
            savedLogin.forget();
        } catch (Exception error) {
            Toast.makeText(this, "清理本机登录密钥失败", Toast.LENGTH_LONG).show();
        }
    }

    private boolean blocked() {
        return locking || lockScreen != null || (account != null && account.clientLock.state().locked);
    }

    private void resumeUnlocked() {
        if (!resumed || pendingUnlock == null) return;
        Account next = pendingUnlock;
        pendingUnlock = null;
        lockScreen = null;
        getWindow().clearFlags(WindowManager.LayoutParams.FLAG_SECURE);
        getWindow().setStatusBarColor(INK);
        getWindow().setNavigationBarColor(Color.BLACK);
        getWindow().getDecorView().setSystemUiVisibility(0);
        acceptAccount(next);
    }

    private static boolean unauthorized(Exception error) {
        return error instanceof Account.ServiceError && ((Account.ServiceError) error).code == 401;
    }

    private void acceptAccount(Account current) {
        if (current.refreshToken != null) {
            try {
                savedLogin.save(new JSONObject().put("server", current.base)
                        .put("user", prefs.getString("user", "")).put("deviceId", current.device)
                        .put("refreshToken", current.refreshToken).toString());
            } catch (Exception e) {
                forgetSavedLogin();
                Toast.makeText(this, "已登录，但未能保存登录令牌", Toast.LENGTH_LONG).show();
            }
        }
        account = current;
        current.cacheShareOptions(prefs);
        current.clientLock.observe(() -> {
            lockStore.mark(current, false);
            main.post(() -> enterLock(current, false, null));
        });
        if (current.clientLock.state().locked) enterLock(current, false, null);
        else devicesPage();
    }

    private void clientLockAction(boolean lock) {
        Account owner = account;
        if (owner == null || blocked() || updatingLock) return;
        ClientLock.State state = owner.clientLock.state();
        if (!state.supported) {
            Toast.makeText(this, ClientLock.UPGRADE, Toast.LENGTH_LONG).show();
            return;
        }
        if (lock && state.configured) {
            enterLock(owner, true, null);
            return;
        }
        lockPrompt = ClientLockScreen.ask(this, lock ? "设置密码并锁定本机"
                        : state.configured ? "修改锁定密码" : "设置锁定密码",
                "请设置 8–128 个字符的独立密码。锁定后需要此密码才能使用本机客户端。",
                "新的锁定密码", true, state.configured, (password, previous) -> {
                    if (account != owner || blocked() || updatingLock) {
                        ClientLockScreen.wipe(password);
                        ClientLockScreen.wipe(previous);
                        return;
                    }
                    if (lock) {
                        enterLock(owner, true, password);
                        return;
                    }
                    updatingLock = true;
                    io.execute(() -> {
                        String result;
                        try {
                            owner.lockRequest("setPassword", password, previous);
                            result = "本机锁定密码已更新";
                        } catch (Exception failure) {
                            result = ClientLockScreen.error(failure);
                        } finally {
                            ClientLockScreen.wipe(password);
                            ClientLockScreen.wipe(previous);
                        }
                        String message = result;
                        main.post(() -> {
                            updatingLock = false;
                            if (account != owner || blocked() || isDestroyed() || isFinishing()) return;
                            Toast.makeText(this, message, Toast.LENGTH_LONG).show();
                            if (profilePage && session == null && filePage == null) profilePage();
                        });
                    });
                });
    }

    // Recreate after detaching the old controller UI. This also drops any
    // nested dialogs and their callbacks, without stopping the incoming host.
    private void enterLock(Account current, boolean request, char[] password) {
        if (locking || account != current || isFinishing() || isDestroyed()) {
            ClientLockScreen.wipe(password);
            return;
        }
        if (!lockStore.mark(current, request) && request) {
            ClientLockScreen.wipe(password);
            Toast.makeText(this, "无法保存锁定状态，请检查本机存储", Toast.LENGTH_LONG).show();
            return;
        }
        locking = true;
        dismissInvitation();
        if (receiver != null) receiver.disconnect(null);
        receiver = null;
        current.clientLock.observe(null);
        account = null;
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        main.removeCallbacks(heartbeat);
        cancelHostPassword(null);
        if (scanApproval != null) scanApproval.dismiss();
        if (lockPrompt != null) lockPrompt.dismiss();
        if (detailsDialog != null) detailsDialog.dismiss();
        for (Dialog dialog : desktopDialogs) dialog.dismiss();
        desktopDialogs.clear();
        releaseRetainedTerminal();
        if (terminalDialog != null) terminalDialog.dismiss();
        terminalDialog = null;
        closeTunnelDialogs();
        reconnectDesktop = null;
        returnFileLocation = null;
        resumeDesktopAfterFiles = null;
        pendingShareOwner = null;
        if (filePage != null) detachFilePage();
        if (pendingDownload != null) pendingDownload.delete();
        pendingDownload = null;
        session = toolSession = terminalSession = null;
        current.clientLock.update(current.clientLock.generation(), ClientLock.State.LOCKED);
        page("MeetDesk");
        note.setText("正在锁定客户端…");
        wallpapers.evictAll();
        listedDevices = new JSONArray();
        io.execute(() -> {
            lockStore.save(current);
            try {
                if (request && current.lockRequest("lock", password, null).locked)
                    lockStore.mark(current, false);
            } catch (Exception failure) {
                String message = ClientLockScreen.error(failure);
                main.post(() -> Toast.makeText(this, message, Toast.LENGTH_LONG).show());
                // The request may have reached the server. Only an authenticated
                // status response may resolve this pending journal entry.
            } finally {
                ClientLockScreen.wipe(password);
                main.post(() -> {
                    if (!isDestroyed() && !isFinishing()) recreate();
                });
            }
        });
    }

    private void devicesPage() {
        if (blocked()) return;
        setRequestedOrientation(android.content.pm.ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED);
        profilePage = false;
        devicesShown = null;
        listedDevices = new JSONArray();
        page("可控设备");
        note.setText("正在读取设备…");
        TextView heading = (TextView) page.getChildAt(0);
        page.removeView(heading);
        LinearLayout filters = new LinearLayout(this);
        LinearLayout row = new LinearLayout(this) {
            @Override protected void onMeasure(int widthSpec, int heightSpec) {
                int natural = MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED);
                filters.measure(natural, natural);
                int titleWidth = (int) Math.ceil(heading.getPaint().measureText(heading.getText().toString()));
                boolean stacked = MeasureSpec.getSize(widthSpec) < titleWidth + dp(12) + filters.getMeasuredWidth();
                int orientation = stacked ? VERTICAL : HORIZONTAL;
                if (getOrientation() != orientation) {
                    setOrientation(orientation);
                    heading.setLayoutParams(stacked ? new LinearLayout.LayoutParams(-1, -2)
                            : new LinearLayout.LayoutParams(0, -2, 1));
                }
                super.onMeasure(widthSpec, heightSpec);
            }
        };
        row.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
        row.addView(heading, new LinearLayout.LayoutParams(0, -2, 1));
        row.addView(filters, new LinearLayout.LayoutParams(-2, -2));
        availability = button(onlineOnly ? "在线设备" : "全部设备", null);
        availability.setOnClickListener(v -> options("显示设备", new String[]{"全部设备", "在线设备"},
                index -> filterDevices(index == 1)));
        availability.setStateListAnimator(null);
        availability.setTextSize(14);
        availability.setTextColor(0xff33445b);
        availability.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x22486791), rounded(0xffe5ebf3, 24), null));
        filters.addView(availability);
        ImageButton refreshButton = new ImageButton(this);
        refreshButton.setImageResource(R.drawable.device_refresh);
        refreshButton.setContentDescription("刷新设备列表");
        refreshButton.setTooltipText("刷新设备列表");
        refreshButton.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x22486791), rounded(Color.WHITE, 24), null));
        refreshButton.setOnClickListener(v -> {
            devicesShown = null;
            refresh();
        });
        LinearLayout.LayoutParams refreshSize = new LinearLayout.LayoutParams(dp(48), dp(48));
        refreshSize.setMarginStart(dp(6));
        filters.addView(refreshButton, refreshSize);
        ImageButton lock = new ImageButton(this);
        lock.setImageResource(R.drawable.client_lock);
        lock.setContentDescription("锁定本机客户端");
        lock.setTooltipText("锁定本机客户端");
        lock.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x22275edf), rounded(Color.WHITE, 24), null));
        lock.setOnClickListener(v -> clientLockAction(true));
        filters.addView(lock, new LinearLayout.LayoutParams(refreshSize));
        LinearLayout.LayoutParams headerSize = new LinearLayout.LayoutParams(-1, -2);
        headerSize.bottomMargin = dp(8);
        page.addView(row, 0, headerSize);
        ScrollView scroll = new ScrollView(this);
        list = new LinearLayout(this);
        list.setOrientation(LinearLayout.VERTICAL);
        scroll.addView(list);
        LinearLayout searchArea = new LinearLayout(this);
        searchArea.setOrientation(LinearLayout.VERTICAL);
        page.addView(searchArea, new LinearLayout.LayoutParams(-1, 0, 1));
        deviceSearch = new SearchView(this) {
            @Override public boolean dispatchKeyEvent(KeyEvent event) {
                KeyEvent.DispatcherState state = getKeyDispatcherState();
                if (event.getKeyCode() == KeyEvent.KEYCODE_ESCAPE && state != null
                        && findFocus() instanceof EditText && event.hasNoModifiers()) {
                    if (event.getAction() == KeyEvent.ACTION_DOWN && getQuery().length() > 0) {
                        if (event.getRepeatCount() == 0) state.startTracking(event, this);
                        return true;
                    }
                    if (event.getAction() == KeyEvent.ACTION_UP && state.isTracking(event)) {
                        state.handleUpEvent(event);
                        if (!event.isCanceled()) setQuery("", false);
                        return true;
                    }
                }
                return super.dispatchKeyEvent(event);
            }
        };
        deviceSearch.setIconifiedByDefault(false);
        deviceSearch.setImeOptions(deviceSearch.getImeOptions()
                | android.view.inputmethod.EditorInfo.IME_FLAG_NO_EXTRACT_UI
                | android.view.inputmethod.EditorInfo.IME_FLAG_NO_FULLSCREEN);
        deviceSearch.setQueryHint("查找设备名称或 ID");
        deviceSearch.setBackground(rounded(Color.WHITE, 16));
        View plate = deviceSearch.findViewById(getResources().getIdentifier("search_plate", "id", "android"));
        if (plate != null) plate.setBackgroundColor(Color.TRANSPARENT);
        searchArea.addView(deviceSearch, new LinearLayout.LayoutParams(-1, -2));
        LinearLayout results = new LinearLayout(this);
        results.setOrientation(LinearLayout.VERTICAL);
        page.removeView(note);
        results.addView(note);
        results.addView(scroll, new LinearLayout.LayoutParams(-1, 0, 1));
        searchArea.addView(results, new LinearLayout.LayoutParams(-1, 0, 1));
        deviceSearch.setQuery(savedDeviceSearch, false);
        deviceSearch.setOnQueryTextListener(new SearchView.OnQueryTextListener() {
            public boolean onQueryTextSubmit(String query) {
                java.util.ArrayList<View> candidates = new java.util.ArrayList<>();
                list.addFocusables(candidates, View.FOCUS_FORWARD, View.FOCUSABLES_ALL);
                for (View candidate : candidates) {
                    // Actionable cards carry device IDs. Group headings carry booleans.
                    if (candidate.getTag() instanceof String && candidate.requestFocusFromTouch())
                        return false; // Let SearchView close the IME.
                }
                return true; // Keep the query editable when there is no selectable match.
            }
            public boolean onQueryTextChange(String query) {
                savedDeviceFocus = null;
                deviceQuery = query.trim().toLowerCase(java.util.Locale.ROOT);
                if (account != null && (devicesShown != null || listedDevices.length() > 0))
                    showDeviceGroups(account, listedDevices);
                return true;
            }
        });
        View tabs = navigation();
        java.util.function.Consumer<Boolean> arrange = compact -> {
            boolean sideBySide = compact && getResources().getConfiguration().screenWidthDp >= 600;
            int direction = sideBySide ? LinearLayout.HORIZONTAL : LinearLayout.VERTICAL;
            if (searchArea.getOrientation() != direction) {
                searchArea.setOrientation(direction);
                searchArea.getChildAt(0).setLayoutParams(sideBySide
                        ? new LinearLayout.LayoutParams(0, -2, 1)
                        : new LinearLayout.LayoutParams(-1, -2));
                results.setLayoutParams(sideBySide ? new LinearLayout.LayoutParams(0, -1, 2)
                        : new LinearLayout.LayoutParams(-1, 0, 1));
            }
            row.setVisibility(compact ? View.GONE : View.VISIBLE);
            tabs.setVisibility(compact ? View.GONE : View.VISIBLE);
        };
        if (Build.VERSION.SDK_INT >= 35) {
            page.setOnApplyWindowInsetsListener((v, insets) -> {
                android.graphics.Insets area = insets.getInsets(WindowInsets.Type.systemBars()
                        | WindowInsets.Type.displayCutout() | WindowInsets.Type.ime());
                int availableHeight = getWindowManager().getCurrentWindowMetrics().getBounds().height()
                        - area.top - area.bottom;
                boolean compact = insets.isVisible(WindowInsets.Type.ime()) && availableHeight < dp(300);
                arrange.accept(compact);
                v.setPadding(area.left + dp(16), area.top + dp(compact ? 2 : 18),
                        area.right + dp(16), area.bottom + dp(compact ? 2 : 10));
                return insets;
            });
            page.requestApplyInsets();
        } else {
            deviceListPreviousImeMode = getWindow().getAttributes().softInputMode;
            getWindow().setSoftInputMode((deviceListPreviousImeMode & ~WindowManager.LayoutParams.SOFT_INPUT_MASK_ADJUST)
                    | WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE);
            page.addOnLayoutChangeListener((v, left, top, right, bottom, oldL, oldT, oldR, oldB) -> {
                int height = bottom - top;
                boolean keyboard;
                if (Build.VERSION.SDK_INT >= 30 && v.getRootWindowInsets() != null) {
                    keyboard = v.getRootWindowInsets().isVisible(WindowInsets.Type.ime());
                } else {
                    android.graphics.Rect visible = new android.graphics.Rect();
                    v.getWindowVisibleDisplayFrame(visible);
                    keyboard = v.getRootView().getHeight() - visible.bottom > dp(80);
                }
                boolean compact = keyboard && height < dp(300);
                arrange.accept(compact);
                v.setPadding(dp(16), dp(compact ? 2 : 18), dp(16), dp(compact ? 2 : 10));
            });
        }
        refresh();
    }

    private View navigation() {
        LinearLayout nav = new LinearLayout(this);
        nav.setBackground(rounded(Color.WHITE, 24));
        nav.setPadding(dp(5), dp(4), dp(5), dp(4));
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
            tab.setStateListAnimator(null);
            tab.setBackground(new android.graphics.drawable.RippleDrawable(
                    android.content.res.ColorStateList.valueOf(0x22265edf),
                    rounded(selected ? 0xffeaf0ff : Color.WHITE, 20), null));
            tab.setGravity(Gravity.CENTER);
            tab.setPadding(0, dp(4), 0, dp(3));
            tab.setTextSize(13);
            tab.setTextColor(color);
            tab.setSelected(selected);
        }
        nav.addView(devices, new LinearLayout.LayoutParams(0, -2, 1));
        nav.addView(profile, new LinearLayout.LayoutParams(0, -2, 1));
        page.addView(nav);
        return nav;
    }

    private Account scanningAccount;
    private AlertDialog scanApproval;

    private void scanLogin(Account owner, String code, String action) {
        if (blocked() || owner != account) return;
        io.execute(() -> {
            try {
                JSONObject reply = new JSONObject(owner.call("POST", "qr/scan",
                        new JSONObject().put("code", code).put("action", action)));
                main.post(() -> {
                    if (isDestroyed() || isFinishing() || blocked() || owner != account) return;
                    if (!action.equals("preview")) {
                        if (action.equals("approve")) Toast.makeText(this, "已授权，请在电脑上确认账号", Toast.LENGTH_LONG).show();
                        return;
                    }
                    String text = prefs.getString("user", "") + " · " + owner.base
                            + "\n\n" + reply.optString("name") + " (" + reply.optString("platform") + ")"
                            + "\n核对码  " + code.substring(0, 6)
                            + "\n\n请核对电脑上的核对码。只授权你正在操作的电脑，切勿扫描他人发来的二维码。";
                    scanApproval = new AlertDialog.Builder(this)
                            .setTitle("允许这台电脑登录？").setMessage(text)
                            .setNegativeButton("拒绝", (d, w) -> scanLogin(owner, code, "reject"))
                            .setPositiveButton("确认登录", (d, w) -> scanLogin(owner, code, "approve"))
                            .show();
                });
            } catch (Exception e) {
                main.post(() -> {
                    if (owner == account && !blocked() && !isDestroyed())
                        Toast.makeText(this, e.getMessage(), Toast.LENGTH_LONG).show();
                });
            }
        });
    }

    private void profilePage() {
        if (blocked()) return;
        returnToDevice = null;
        profilePage = true;
        page("我的");
        note.setVisibility(View.GONE);
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.VERTICAL);
        ScrollView settings = new ScrollView(this);
        settings.addView(row);
        page.addView(settings, new LinearLayout.LayoutParams(-1, 0, 1));
        row.setPadding(0, dp(16), 0, dp(12));
        LinearLayout identity = new LinearLayout(this);
        identity.setGravity(Gravity.CENTER_VERTICAL);
        identity.setPadding(dp(18), dp(22), dp(18), dp(22));
        GradientDrawable accountBackground = new GradientDrawable(GradientDrawable.Orientation.TL_BR,
                new int[]{0xff182942, 0xff304d70});
        accountBackground.setCornerRadius(dp(18));
        identity.setBackground(accountBackground);
        row.addView(identity);
        ImageView avatar = new ImageView(this);
        avatar.setImageResource(R.drawable.navigation_profile);
        avatar.setColorFilter(Color.WHITE);
        avatar.setBackground(rounded(0xff405c7d, 24));
        avatar.setPadding(dp(10), dp(10), dp(10), dp(10));
        identity.addView(avatar, new LinearLayout.LayoutParams(dp(46), dp(46)));
        LinearLayout accountInfo = new LinearLayout(this);
        accountInfo.setOrientation(LinearLayout.VERTICAL);
        accountInfo.setPaddingRelative(dp(12), 0, 0, 0);
        identity.addView(accountInfo, new LinearLayout.LayoutParams(0, -2, 1));
        TextView user = label(prefs.getString("user", ""), 20, true);
        user.setTextColor(Color.WHITE);
        accountInfo.addView(user);
        TextView server = label(account.base, 13, false);
        server.setTextColor(0xffcfdeed);
        server.setPadding(0, dp(3), 0, 0);
        accountInfo.addView(server);

        Button scan = button("扫码登录电脑", () -> {
            if (blocked() || account == null) return;
            scanningAccount = account;
            android.content.Intent intent = new android.content.Intent(this,
                    com.journeyapps.barcodescanner.CaptureActivity.class);
            intent.setAction("com.google.zxing.client.android.SCAN");
            intent.putExtra("SCAN_FORMATS", "QR_CODE");
            intent.putExtra("PROMPT_MESSAGE", "请扫描电脑上的 MeetDesk 登录二维码");
            intent.putExtra("BEEP_ENABLED", false);
            startActivityForResult(intent, 904);
        });
        LinearLayout.LayoutParams scanSize = new LinearLayout.LayoutParams(-1, -2);
        scanSize.topMargin = dp(12);
        row.addView(scan, scanSize);

        sharing = button("共享本机屏幕", this::toggleSharing);
        sharing.setStateListAnimator(null);
        LinearLayout.LayoutParams shareSize = new LinearLayout.LayoutParams(-1, -2);
        shareSize.topMargin = dp(12);
        row.addView(sharing, shareSize);
        disableSharedInput = button("关闭远程输入", () ->
                startService(new android.content.Intent(this, ShareService.class).setAction("viewOnly")));
        row.addView(disableSharedInput);
        sharingStatus = label("", 15, false);
        sharingStatus.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        sharingStatus.setPadding(dp(14), dp(8), dp(14), dp(12));
        row.addView(sharingStatus);
        refreshSharing.run();
        TextView preferences = label("远控设置", 16, true);
        preferences.setPaddingRelative(dp(2), dp(22), 0, dp(9));
        row.addView(preferences);
        LinearLayout choices = new LinearLayout(this);
        choices.setOrientation(LinearLayout.VERTICAL);
        choices.setBackground(rounded(Color.WHITE, 16));
        choices.setClipToOutline(true);
        row.addView(choices);
        profileChoice(choices, "画质", () -> videoProfile().title, this::profileQualityDialog);
        View divider = new View(this);
        divider.setBackgroundColor(0xffe9edf2);
        LinearLayout.LayoutParams rule = new LinearLayout.LayoutParams(-1, dp(1));
        rule.setMarginStart(dp(16));
        choices.addView(divider, rule);
        profileChoice(choices, "解码方式", () -> prefs.getBoolean("softwareDecode", false) ? "软件解码" : "自动选择",
                () -> decoderOptions(null));
        View keyboardDivider = new View(this);
        keyboardDivider.setBackgroundColor(0xffe9edf2);
        choices.addView(keyboardDivider, new LinearLayout.LayoutParams(rule));
        refreshKeyboardSetting = profileChoice(choices, "键盘外设", this::keyboardPeripheralStatus,
                this::keyboardPeripheralSettings);
        TextView protection = label("客户端安全", 16, true);
        protection.setPaddingRelative(dp(2), dp(22), 0, dp(9));
        row.addView(protection);
        Button lock = button("锁定本机客户端", () -> clientLockAction(true));
        row.addView(lock);
        Button change = button(account.clientLock.state().configured ? "修改锁定密码" : "设置锁定密码",
                () -> clientLockAction(false));
        row.addView(change);
        TextView description = label(account.clientLock.state().supported
                ? "只锁定这台设备，已开启的本机共享不受影响。" : ClientLock.UPGRADE, 14, false);
        description.setTextColor(0xff536273);
        description.setPadding(dp(12), dp(9), dp(12), dp(4));
        row.addView(description);
        Button logoutButton = button(
                        "退出登录",
                        () -> {
                            if (blocked() || updatingLock || account == null) return;
                            stopSharing();
                            closeTunnelDialogs();
                            Account old = account;
                            old.clientLock.observe(null);
                            account = null;
                            main.removeCallbacks(heartbeat);
                            io.execute(() -> logout(old));
                            if (savedLogin.enabled()) forgetSavedLogin();
                            loginPage(false);
                        });
        logoutButton.setTextColor(0xff93514f);
        logoutButton.setStateListAnimator(null);
        logoutButton.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x2293514f), null, rounded(Color.WHITE, 14)));
        LinearLayout.LayoutParams logoutSize = new LinearLayout.LayoutParams(-1, -2);
        logoutSize.topMargin = dp(16);
        row.addView(logoutButton, logoutSize);

        navigation();
        refresh();
    }

    private Runnable profileChoice(LinearLayout row, String title, java.util.function.Supplier<String> value,
            java.util.function.Supplier<AlertDialog> open) {
        LinearLayout choice = new LinearLayout(this);
        choice.setGravity(Gravity.CENTER_VERTICAL);
        choice.setMinimumHeight(dp(56));
        choice.setPaddingRelative(dp(16), dp(8), dp(14), dp(8));
        choice.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x22275edf), null, rounded(Color.WHITE, 0)));
        TextView name = label(title, 16, false);
        choice.addView(name, new LinearLayout.LayoutParams(0, -2, 1));
        TextView current = label(value.get(), 14, false);
        current.setTextColor(0xff536273);
        choice.addView(current);
        ImageView arrow = new ImageView(this);
        arrow.setImageResource(R.drawable.file_page_next);
        LinearLayout.LayoutParams end = new LinearLayout.LayoutParams(dp(14), dp(14));
        end.setMarginStart(dp(8));
        choice.addView(arrow, end);
        Runnable update = () -> {
            current.setText(value.get());
            choice.setContentDescription(title + " · " + current.getText());
        };
        update.run();
        choice.setFocusable(true);
        choice.setOnClickListener(v -> open.get().setOnDismissListener(d -> update.run()));
        row.addView(choice);
        return update;
    }

    private AlertDialog profileQualityDialog() {
        DesktopSession.VideoProfile[] profiles = DesktopSession.VideoProfile.values();
        String[] labels = new String[profiles.length];
        for (int i = 0; i < profiles.length; i++) labels[i] = profiles[i].title;
        return new AlertDialog.Builder(this)
                .setTitle("远控与观看画质")
                .setSingleChoiceItems(labels, videoProfile().ordinal(), (dialog, index) -> {
                    prefs.edit().putString("videoProfile", profiles[index].name()).apply();
                    dialog.dismiss();
                })
                .setNegativeButton("取消", null)
                .show();
    }

    private static void disconnect(Account old) {
        try { old.call("POST", "disconnect", null); } catch (Exception ignored) {}
    }

    private static void logout(Account old) {
        try {
            old.call("POST", "logout", null);
        } catch (Exception ignored) {
        }
    }

    private boolean canReceiveDisplay() {
        return foreground && resumed && !isFinishing() && !isDestroyed() && !blocked() && !updatingLock
                && account != null && !profilePage && !isInPictureInPictureMode() && !pickingFile
                && ShareService.owner == null && session == null && filePage == null && toolSession == null
                && terminalDialog == null && terminalSession == null && tunnelDialogs.isEmpty() && detailsDialog == null
                && pendingShareOwner == null && !getSystemService(KeyguardManager.class).isDeviceLocked()
                && (hasWindowFocus() || (displayInvite != null && displayInvite.isShowing()));
    }

    private void dismissInvitation() {
        invitationGeneration++;
        main.removeCallbacks(expireInvitation);
        if (displayInvite != null) displayInvite.dismiss();
        displayInvite = null;
        pendingDisplay = null;
    }

    private void declineDisplay(Account owner, WirelessDisplay.Invitation invite) {
        io.execute(() -> {
            try { owner.wirelessDisplay("decline", invite.id); } catch (Exception ignored) {}
        });
    }

    private void offerDisplay(Account owner, long generation, WirelessDisplay.Invitation invite) {
        if (generation != invitationGeneration || account != owner) return;
        if (invite == null || !canReceiveDisplay() || invite.device.equals(owner.device)) {
            if (displayInvite != null) dismissInvitation();
            return;
        }
        if (invite.same(pendingDisplay)) return;
        dismissInvitation();
        pendingDisplay = invite;
        Runnable decline = () -> {
            if (pendingDisplay != invite) return;
            dismissInvitation();
            declineDisplay(owner, invite);
        };
        displayInvite = new AlertDialog.Builder(this)
                .setIcon(R.drawable.desktop_device)
                .setTitle("用本机作无线副屏？")
                .setMessage(invite.name + " · " + platformLabel(invite.platform)
                        + "\n设备 ID  " + invite.device.substring(0, 8) + "…" + invite.device.substring(56)
                        + "\n\n接受后，本机会显示这台同账号电脑的扩展屏。可直接点按和拖动，离开应用即断开。")
                .setNegativeButton("拒绝", (d, w) -> decline.run())
                .setOnCancelListener(d -> decline.run())
                .setPositiveButton("接受并连接", (d, w) -> {
                    if (pendingDisplay != invite || account != owner || !canReceiveDisplay()) return;
                    dismissInvitation();
                    receiveDisplay(owner, invite);
                }).create();
        displayInvite.setCanceledOnTouchOutside(false);
        displayInvite.show();
        Button accept = displayInvite.getButton(AlertDialog.BUTTON_POSITIVE);
        accept.setFilterTouchesWhenObscured(true);
        accept.setTextColor(TEAL);
        displayInvite.getButton(AlertDialog.BUTTON_NEGATIVE).setTextColor(INK);
        main.postDelayed(expireInvitation, 45_000);
    }

    private void receiveDisplay(Account owner, WirelessDisplay.Invitation invite) {
        main.removeCallbacks(heartbeat);
        page("无线副屏");
        page.removeAllViews();
        page.setOnApplyWindowInsetsListener(null);
        page.setPadding(0, 0, 0, 0);
        page.setBackgroundColor(Color.BLACK);
        if (Build.VERSION.SDK_INT >= 30 && getWindow().getInsetsController() != null) {
            WindowInsetsController bars = getWindow().getInsetsController();
            bars.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
            bars.hide(WindowInsets.Type.systemBars());
        }
        receiver = new WirelessDisplayView(this, owner, invite, (active, reason) -> {
            if (isFinishing() || isDestroyed() || blocked() || account != owner || session != active) return;
            if (!receiver.started()) declineDisplay(owner, invite);
            receiver = null;
            session = null;
            devicesPage();
            if (foreground && reason != null && !reason.isEmpty() && !"会话已结束".equals(reason))
                Toast.makeText(this, "无线副屏 · " + reason, Toast.LENGTH_LONG).show();
        });
        session = receiver.session;
        session.videoProfile = videoProfile();
        session.softwareDecode = prefs.getBoolean("softwareDecode", false);
        page.addView(receiver, new LinearLayout.LayoutParams(-1, -1));
    }

    private void refresh() {
        main.removeCallbacks(heartbeat);
        Account current = account;
        if (!foreground || blocked() || loading || current == null || session != null) return;
        boolean available = canReceiveDisplay();
        long generation = invitationGeneration;
        loading = true;
        io.execute(
                () -> {
                    try {
                        if (ShareService.owner != current) {
                            WirelessDisplay.Invitation invite = current.pulse(false, available);
                            main.post(() -> offerDisplay(current, generation, invite));
                        }
                        JSONArray devices = new JSONArray(current.call("GET", "devices", null));
                        main.post(
                                () -> {
                                    if (blocked() || account != current || session != null) return;
                                    if (profilePage) return;
                                    showDeviceGroups(current, devices);
                                });
                    } catch (Exception e) {
                        if (unauthorized(e) && current.refreshToken != null) {
                            try {
                                current.resume(current.device, current.refreshToken);
                                return;
                            } catch (Exception failure) {
                                if (!unauthorized(failure)) return;
                            }
                        }
                        main.post(
                                () -> {
                                    if (account == current && session == null) {
                                        if (unauthorized(e)) {
                                            stopSharing();
                                            closeTunnelDialogs();
                                            current.clientLock.observe(null);
                                            account = null;
                                            forgetSavedLogin();
                                            loginPage(false);
                                            note.setText("登录已失效，请重新登录");
                                            return;
                                        }
                                        if (generation == invitationGeneration) dismissInvitation();
                                        returnToDevice = null;
                                        if (retryAvailability != null) retryAvailability.accept(null);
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

    private void filterDevices(boolean onlyOnline) {
        onlineOnly = onlyOnline;
        availability.setText(onlyOnline ? "在线设备" : "全部设备");
        if (devicesShown != null || listedDevices.length() > 0) showDeviceGroups(account, listedDevices);
    }

    private void showDeviceGroups(Account current, JSONArray devices) {
        listedDevices = devices;
        if (retryAvailability != null) retryAvailability.accept(devices);
        java.util.List<JSONObject> online = new java.util.ArrayList<>();
        java.util.List<JSONObject> offline = new java.util.ArrayList<>();
        java.util.HashMap<String, Integer> nameCounts = new java.util.HashMap<>();
        JSONArray signature = new JSONArray().put(deviceQuery);
        int hiddenOffline = 0;
        JSONObject openDevice = null;
        for (int i = 0; i < devices.length(); i++) {
            JSONObject device = devices.optJSONObject(i);
            if (device == null || current.device.equals(device.optString("id"))) continue;
            boolean connected = device.optBoolean("online");
            if (device.optString("id").equals(detailsDevice)) openDevice = device;
            if (!deviceQuery.isEmpty()
                    && !device.optString("name").toLowerCase(java.util.Locale.ROOT).contains(deviceQuery)
                    && !device.optString("id").toLowerCase(java.util.Locale.ROOT).contains(deviceQuery)) continue;
            if (!connected && onlineOnly) {
                hiddenOffline++;
                continue;
            }
            (connected ? online : offline).add(device);
            nameCounts.merge(device.optString("name"), 1, Integer::sum);
            signature.put(
                    new JSONArray()
                            .put(device.optString("id"))
                            .put(device.optString("name"))
                            .put(device.optString("platform"))
                            .put(device.optString("wallpaperVersion"))
                            .put(connected)
                            .put(device.optBoolean("sharing")));
        }
        if (detailsDialog != null && detailsDialog.isShowing()) {
            if (openDevice != null && openDevice.optBoolean("online") && openDevice.optBoolean("sharing")) {
                updateWallpaper(openDevice);
            } else {
                String reason = "设备已从列表中移除";
                if (openDevice != null) {
                    reason = openDevice.optString("name") +
                            (openDevice.optBoolean("online") ? " 已停止共享" : " 已离线");
                }
                detailsDialog.dismiss();
                Toast.makeText(this, reason, Toast.LENGTH_SHORT).show();
            }
        }
        int count = online.size() + offline.size();
        boolean revealOffline = count == 0 && hiddenOffline > 0;
        boolean noMatch = count == 0 && !revealOffline && !deviceQuery.isEmpty();
        note.setVisibility(count == 0 && !noMatch ? View.VISIBLE : View.GONE);
        if (count == 0 && !noMatch) {
            String message;
            if (revealOffline) message = deviceQuery.isEmpty() ? "当前设备均已离线" : "匹配的设备均已离线";
            else message = onlineOnly ? "暂无在线设备" : "在另一台设备登录同一账号后，设备会显示在这里。";
            note.setText(message);
        }
        signature.put(revealOffline ? hiddenOffline : 0);
        if (returnToDevice != null) {
            String id = returnToDevice;
            returnToDevice = null;
            for (JSONObject device : online) {
                if (foreground && id.equals(device.optString("id")) && device.optBoolean("sharing")) {
                    deviceActions(device);
                    break;
                }
            }
        }
        String snapshot = signature.toString();
        if (snapshot.equals(devicesShown)) return;
        devicesShown = snapshot;
        View focused = list.isInTouchMode() ? null : list.findFocus();
        Object focusTag = focused == null ? savedDeviceFocus : focused.getTag();
        savedDeviceFocus = null;
        list.removeAllViews();
        deviceGroup(online, true, nameCounts);
        deviceGroup(offline, false, nameCounts);
        if (noMatch) {
            LinearLayout empty = new LinearLayout(this);
            empty.setOrientation(LinearLayout.VERTICAL);
            empty.setGravity(Gravity.CENTER);
            empty.setBackground(rounded(Color.WHITE, 16));
            empty.setPadding(dp(16), dp(22), dp(16), dp(18));
            empty.addView(label("没有匹配的设备", 18, true));
            TextView hint = label("可以输入部分设备名称或 ID。", 14, false);
            hint.setTextColor(0xff536273);
            hint.setGravity(Gravity.START);
            hint.setPadding(0, dp(4), 0, dp(10));
            empty.addView(hint);
            Button clear = button("清除搜索", () -> {
                deviceSearch.requestFocus();
                deviceSearch.setQuery("", false);
            });
            clear.setStateListAnimator(null);
            clear.setTextColor(0xff2457af);
            clear.setBackground(new android.graphics.drawable.RippleDrawable(
                    android.content.res.ColorStateList.valueOf(0x22275edf), rounded(0xffedf2ff, 12), null));
            empty.addView(clear);
            LinearLayout.LayoutParams bounds = new LinearLayout.LayoutParams(-1, -2);
            bounds.topMargin = dp(10);
            list.addView(empty, bounds);
        }
        if (revealOffline) {
            list.addView(button("显示离线设备（" + hiddenOffline + "）", () -> {
                boolean keyboardFocus = !list.isInTouchMode() && list.hasFocus();
                if (deviceQuery.isEmpty()) offlineExpanded = true;
                filterDevices(false);
                if (keyboardFocus && list.getChildCount() > 0) list.getChildAt(0).requestFocus();
            }));
        }
        if (focusTag != null && list.getChildCount() > 0) {
            View target = list.findViewWithTag(focusTag);
            // If the device disappeared or no longer accepts input, focus a group
            // heading so that Enter cannot accidentally open a different host.
            if (target == null || !target.isShown() || !target.requestFocus())
                list.getChildAt(0).requestFocus();
        }
    }

    private void deviceGroup(java.util.List<JSONObject> devices, boolean online, java.util.Map<String, Integer> nameCounts) {
        if (devices.isEmpty()) return;
        LinearLayout rows = new LinearLayout(this);
        rows.setOrientation(LinearLayout.VERTICAL);
        String title = (online ? "在线设备" : "离线设备") + " · " + devices.size();
        boolean expanded = !deviceQuery.isEmpty() || (online ? onlineExpanded : offlineExpanded);
        Button toggle = new Button(this);
        toggle.setTag(online);
        toggle.setTextColor(0xff44546a);
        toggle.setTextSize(14);
        toggle.setPaddingRelative(dp(2), 0, dp(4), 0);
        toggle.setStateListAnimator(null);
        toggle.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
        toggle.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x33265edf), null, rounded(Color.WHITE, 8)));
        java.util.function.Consumer<Boolean> setExpanded = open -> {
            rows.setVisibility(open ? View.VISIBLE : View.GONE);
            toggle.setText(title + (open ? "  ▾" : "  ▸"));
            toggle.setContentDescription(title + (open ? "，已展开" : "，已收起"));
            if (deviceQuery.isEmpty()) {
                if (online) onlineExpanded = open;
                else offlineExpanded = open;
            }
        };
        setExpanded.accept(expanded);
        toggle.setOnClickListener(v -> setExpanded.accept(rows.getVisibility() != View.VISIBLE));
        list.addView(toggle);
        list.addView(rows);
        for (JSONObject device : devices) card(rows, device, nameCounts.get(device.optString("name")) > 1);
        View.OnKeyListener groupNavigation = (view, code, event) -> {
            if (!event.hasNoModifiers() || (code != KeyEvent.KEYCODE_DPAD_LEFT
                    && code != KeyEvent.KEYCODE_DPAD_RIGHT)) return false;
            boolean forward = (code == KeyEvent.KEYCODE_DPAD_RIGHT)
                    != (view.getLayoutDirection() == View.LAYOUT_DIRECTION_RTL);
            if (view != toggle && forward) return false;
            if (event.getAction() == KeyEvent.ACTION_UP && !event.isCanceled()) {
                if (view != toggle) {
                    toggle.requestFocus();
                } else if (forward != (rows.getVisibility() == View.VISIBLE)) {
                    toggle.performClick();
                } else if (forward) {
                    for (int i = 0; i < rows.getChildCount(); i++) {
                        if (rows.getChildAt(i).requestFocus()) break;
                    }
                }
            }
            return true;
        };
        toggle.setOnKeyListener(groupNavigation);
        for (int i = 0; i < rows.getChildCount(); i++) {
            View row = rows.getChildAt(i);
            if (row.isFocusable()) row.setOnKeyListener(groupNavigation);
        }
    }

    private void stopSharing() {
        if (ShareService.owner != null)
            stopService(new android.content.Intent(this, ShareService.class));
    }

    private void toggleSharing() {
        if (blocked() || account == null) return;
        if (ShareService.owner != null) {
            stopSharing();
            return;
        }
        String key = account.sharingPreferenceKey();
        shareAudio = Build.VERSION.SDK_INT >= 29 && prefs.getBoolean(key + "audio", false);
        shareTools = prefs.getBoolean(key + "tools", true);
        shareInput = prefs.getBoolean(key + "input", true);
        shareRoot = prefs.getBoolean(key + "root", false);
        showShareOptions();
    }

    private void showShareOptions() {
        if (blocked() || account == null) return;
        Account owner = account;
        CheckBox rootBox = new CheckBox(this);
        rootBox.setText("使用 Root 权限共享（绕过系统弹窗与防截屏限制）");
        rootBox.setChecked(shareRoot);
        CheckBox toolsBox = new CheckBox(this);
        toolsBox.setText("允许文件访问、端口映射和隔离终端");
        toolsBox.setChecked(shareTools);
        CheckBox audioBox = new CheckBox(this);
        audioBox.setText("共享设备播放的声音");
        audioBox.setChecked(shareAudio);
        LinearLayout choices = new LinearLayout(this);
        choices.setOrientation(LinearLayout.VERTICAL);
        choices.setPadding(dp(20), dp(8), dp(20), dp(4));
        rootBox.setMinHeight(dp(48));
        toolsBox.setMinHeight(dp(48));
        audioBox.setMinHeight(dp(48));
        boolean touchServiceEnabled = TouchService.active != null;
        TextView summary = label("同账号设备可以观看此屏幕。你可以随时在「我的」页停止共享。", 14, false);
        summary.setTextColor(0xff334c67);
        summary.setPadding(dp(12), dp(10), dp(12), dp(10));
        summary.setBackground(rounded(0xffeef3fa, 12));
        choices.addView(summary);
        TextView permissionHeading = label("共享权限", 15, true);
        permissionHeading.setPadding(0, dp(16), 0, dp(4));
        choices.addView(permissionHeading);
        choices.addView(rootBox);
        CheckBox inputBox = new CheckBox(this);
        inputBox.setText(Build.VERSION.SDK_INT >= 33 ? "允许远端触控和键盘输入" : "允许远端触控");
        inputBox.setChecked(shareInput);
        inputBox.setMinHeight(dp(48));
        choices.addView(inputBox);
        inputBox.setOnCheckedChangeListener((button, checked) -> shareInput = checked);
        if (Build.VERSION.SDK_INT >= 29) choices.addView(audioBox);
        choices.addView(toolsBox);
        ScrollView scroll = new ScrollView(this);
        scroll.addView(choices);
        AlertDialog.Builder dialog =
                new AlertDialog.Builder(this)
                        .setTitle("共享本机屏幕")
                        .setView(scroll)
                        .setPositiveButton(
                                shareRoot ? "以 Root 权限开始共享" : "选择共享屏幕",
                                (d, w) -> {
                                    if (blocked() || owner != account) return;
                                    pendingShareOwner = owner;
                                    shareRoot = rootBox.isChecked();
                                    shareTools = toolsBox.isChecked();
                                    shareAudio = !shareRoot && audioBox.isChecked();
                                    java.util.ArrayList<String> permissions =
                                            new java.util.ArrayList<>();
                                    if (!shareRoot
                                            && shareAudio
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
                                    if (permissions.isEmpty()) {
                                        if (shareRoot) startRootSharing();
                                        else requestProjection();
                                    } else {
                                        requestPermissions(permissions.toArray(new String[0]), 5);
                                    }
                                })
                        .setNegativeButton("取消", null);
        AlertDialog shareDialog = dialog.create();
        Button enableAccessibility = null;
        if (!touchServiceEnabled) {
            enableAccessibility = button("启用远端触控…", () -> {
                pendingShareOwner = account;
                shareRoot = rootBox.isChecked();
                shareTools = toolsBox.isChecked();
                shareAudio = audioBox.isChecked();
                shareDialog.dismiss();
                startActivityForResult(new android.content.Intent(
                        android.provider.Settings.ACTION_ACCESSIBILITY_SETTINGS), 7);
            });
            enableAccessibility.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
            enableAccessibility.setStateListAnimator(null);
            enableAccessibility.setTooltipText("打开系统无障碍设置");
            choices.addView(enableAccessibility, choices.indexOfChild(inputBox));
        }
        final Button accessibilityButton = enableAccessibility;
        Runnable syncRootUi = () -> {
            boolean useRoot = rootBox.isChecked();
            inputBox.setVisibility(useRoot || touchServiceEnabled ? View.VISIBLE : View.GONE);
            inputBox.setText(
                    useRoot || Build.VERSION.SDK_INT >= 33
                            ? "允许远端触控和键盘输入"
                            : "允许远端触控");
            if (accessibilityButton != null) {
                accessibilityButton.setVisibility(useRoot ? View.GONE : View.VISIBLE);
            }
            audioBox.setEnabled(!useRoot);
            audioBox.setChecked(!useRoot && shareAudio);
            audioBox.setText(useRoot ? "共享设备播放的声音（Root 模式暂不支持）" : "共享设备播放的声音");
            Button positive = shareDialog.getButton(AlertDialog.BUTTON_POSITIVE);
            if (positive != null) {
                positive.setText(useRoot ? "以 Root 权限开始共享" : "选择共享屏幕");
            }
        };
        rootBox.setOnCheckedChangeListener((button, checked) -> {
            if (checked) shareAudio = audioBox.isChecked();
            shareRoot = checked;
            syncRootUi.run();
        });
        shareDialog.show();
        syncRootUi.run();
    }

    @Override
    public void onRequestPermissionsResult(int request, String[] permissions, int[] result) {
        super.onRequestPermissionsResult(request, permissions, result);
        if (blocked()) return;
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
        if (request == 5 && account != null && account == pendingShareOwner) {
            if (shareRoot) {
                startRootSharing();
                return;
            }
            if (shareAudio
                    && checkSelfPermission(android.Manifest.permission.RECORD_AUDIO)
                            != android.content.pm.PackageManager.PERMISSION_GRANTED) {
                shareAudio = false;
                Toast.makeText(this, "未授权共享声音，将仅共享画面", Toast.LENGTH_LONG).show();
            }
            requestProjection();
        }
    }

    private void startRootSharing() {
        Account owner = pendingShareOwner;
        pendingShareOwner = null;
        if (owner == null || account != owner || ShareService.owner != null) return;
        ShareService.owner = account;
        try {
            startForegroundService(new android.content.Intent(this, ShareService.class)
                    .putExtra("root", true)
                    .putExtra("input", shareInput)
                    .putExtra("tools", shareTools));
        } catch (IllegalStateException | SecurityException failure) {
            ShareService.owner = null;
            Toast.makeText(this, "无法启动 Root 屏幕共享：" + failure.getMessage(), Toast.LENGTH_LONG).show();
            showShareOptions();
        }
        refreshSharing.run();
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
        FrameLayout box = new FrameLayout(this);
        box.setBackground(rounded(online ? 0xff203149 : Color.WHITE, 18));
        box.setClipToOutline(true);
        box.setMinimumHeight(dp(online ? 122 : 70));
        LinearLayout.LayoutParams size = new LinearLayout.LayoutParams(-1, -2);
        size.bottomMargin = dp(8);
        group.addView(box, size);

        String version = device.optString("wallpaperVersion"), platform = device.optString("platform");
        ImageView icon = new ImageView(this) {
            @Override protected void onMeasure(int widthSpec, int heightSpec) {
                // A cover fills the card after its text is measured. Its bitmap
                // dimensions must not change the height of a scrolling list row.
                if (online && MeasureSpec.getMode(heightSpec) != MeasureSpec.EXACTLY)
                    heightSpec = MeasureSpec.makeMeasureSpec(0, MeasureSpec.EXACTLY);
                super.onMeasure(widthSpec, heightSpec);
            }
        };
        icon.setTag(id + ":" + version);
        boolean mobile = "android".equalsIgnoreCase(platform) || "ios".equalsIgnoreCase(platform);
        icon.setImageResource(mobile ? R.drawable.phone_device : R.drawable.desktop_device);
        icon.setPadding(dp(12), dp(12), dp(12), dp(12));
        icon.setBackground(rounded(online ? 0xff344f72 : 0xffe9eef4, 10));
        icon.setClipToOutline(true);
        FrameLayout.LayoutParams imageBounds = online ? new FrameLayout.LayoutParams(-1, -1)
                : new FrameLayout.LayoutParams(dp(56), dp(48), Gravity.START | Gravity.CENTER_VERTICAL);
        if (!online) imageBounds.setMarginStart(dp(10));
        box.addView(icon, imageBounds);
        android.graphics.Bitmap thumbnail = wallpapers.get(version);
        if (thumbnail != null) showThumbnail(icon, thumbnail);
        else requestWallpaper(id, version);
        if (online) {
            View shade = new View(this);
            shade.setBackground(new GradientDrawable(getResources().getConfiguration().getLayoutDirection() == View.LAYOUT_DIRECTION_RTL
                    ? GradientDrawable.Orientation.RIGHT_LEFT : GradientDrawable.Orientation.LEFT_RIGHT,
                    new int[]{0xf0112033, 0xcb112037, 0x40132036}));
            box.addView(shade, new FrameLayout.LayoutParams(-1, -1));
        }
        LinearLayout text = new LinearLayout(this);
        text.setOrientation(LinearLayout.VERTICAL);
        text.setGravity(Gravity.CENTER_VERTICAL);
        text.setPaddingRelative(dp(online ? 18 : 78), dp(10), dp(46), dp(10));
        TextView state = label(online ? "在线" : "离线", 11, true);
        if (online) {
            state.setTextColor(0xffb2f3dd);
            state.setBackground(rounded(0xdc214b49, 20));
            state.setPaddingRelative(dp(8), dp(2), dp(8), dp(2));
            text.addView(state, new LinearLayout.LayoutParams(-2, -2));
        }
        TextView title = label(name, online ? 21 : 16, true);
        title.setTextColor(online ? Color.WHITE : INK);
        title.setMaxLines(2);
        title.setEllipsize(android.text.TextUtils.TruncateAt.END);
        if (online) title.setPadding(0, dp(6), 0, 0);
        text.addView(title);
        TextView detail = label(platformLabel(platform), 13, false);
        if (online && !shared) detail.append(" · 未开启共享");
        if (sameName) detail.append(" · ID " + id.substring(Math.max(0, id.length() - 6)));
        detail.setTextColor(online ? 0xffe4edf9 : 0xff536273);
        text.addView(detail);
        box.addView(text, new FrameLayout.LayoutParams(-1, -2, Gravity.CENTER_VERTICAL));
        box.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_YES);
        icon.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS);
        text.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS);
        String description = name + "，" + state.getText() + "，" + detail.getText();
        if (online && shared) description += "，已开启共享";
        box.setContentDescription(description);
        if (online && shared) {
            ImageView arrow = new ImageView(this);
            arrow.setImageResource(R.drawable.file_page_next);
            arrow.setColorFilter(Color.WHITE);
            arrow.setPadding(dp(8), dp(8), dp(8), dp(8));
            arrow.setBackground(rounded(0x70314259, 18));
            int edge = dp(32);
            FrameLayout.LayoutParams end = new FrameLayout.LayoutParams(edge, edge, Gravity.END | Gravity.CENTER_VERTICAL);
            end.setMarginEnd(dp(12));
            box.addView(arrow, end);
            box.setForeground(new android.graphics.drawable.RippleDrawable(
                    android.content.res.ColorStateList.valueOf(0x33265edf), null, null));
            box.setAccessibilityDelegate(new View.AccessibilityDelegate() {
                @Override public void onInitializeAccessibilityNodeInfo(View host,
                        android.view.accessibility.AccessibilityNodeInfo info) {
                    super.onInitializeAccessibilityNodeInfo(host, info);
                    info.addAction(new android.view.accessibility.AccessibilityNodeInfo.AccessibilityAction(
                            android.view.accessibility.AccessibilityNodeInfo.ACTION_CLICK,
                            "打开设备操作"));
                }
            });
            box.setTag(id);
            box.setFocusable(true);
            box.setOnClickListener(v -> deviceActions(device));
        }
    }

    private static String platformLabel(String platform) {
        switch (platform.toLowerCase(java.util.Locale.ROOT)) {
            case "windows": return "Windows";
            case "mac os":
            case "macos": return "macOS";
            case "linux": return "Linux";
            case "linux-headless": return "Linux Headless";
            case "macos-headless": return "macOS Headless";
            case "windows-headless": return "Windows Headless";
            case "android": return "Android";
            case "ios": return "iOS";
            default: return platform;
        }
    }

    private void showThumbnail(ImageView icon, android.graphics.Bitmap bitmap) {
        icon.setPadding(0, 0, 0, 0);
        icon.setScaleType(ImageView.ScaleType.CENTER_CROP);
        icon.setImageBitmap(bitmap);
        icon.setContentDescription("设备壁纸");
    }

    private void updateWallpaper(JSONObject device) {
        String version = device.optString("wallpaperVersion");
        if (version.equals(coverVersion)) return;
        coverVersion = version;
        android.graphics.Bitmap cached = wallpapers.get(version);
        detailsCover.setWallpaper(cached);
        if (cached == null) requestWallpaper(detailsDevice, version);
    }

    private void requestWallpaper(String id, String version) {
        requestWallpaper(id, version, true);
    }

    private void requestWallpaper(String id, String version, boolean retry) {
        if (version.isEmpty()) return;
        String key = id + ":" + version;
        if (!pendingWallpapers.add(key)) return;
        Account owner = account;
        wallpaperIo.execute(() -> {
            android.graphics.Bitmap bitmap = null;
            try {
                bitmap = DeviceWallpaper.fetch(owner, id, version);
            } catch (Exception ignored) {
                // Keep the platform icon while the request is unavailable.
            }
            android.graphics.Bitmap image = bitmap;
            main.post(() -> {
                if (account != owner) return;
                if (image == null && retry) {
                    main.postDelayed(() -> {
                        if (account != owner) return;
                        pendingWallpapers.remove(key);
                        boolean cardShown = list != null && list.isShown() && list.findViewWithTag(key) != null;
                        boolean coverShown = id.equals(detailsDevice) && version.equals(coverVersion);
                        if (cardShown || coverShown) requestWallpaper(id, version, false);
                    }, 1500);
                    return;
                }
                pendingWallpapers.remove(key);
                if (image == null) return;
                wallpapers.put(version, image);
                ImageView icon = list == null ? null : list.findViewWithTag(key);
                if (icon != null) showThumbnail(icon, image);
                if (id.equals(detailsDevice) && version.equals(coverVersion))
                    detailsCover.setWallpaper(image);
            });
        });
    }

    private void leaveDesktop(DesktopSession active) {
        if (session != active) return;
        if (foreground && terminalDialog == null) returnToDevice = active.target;
        active.close();
    }

    private JSONObject listedDevice(String id) {
        for (int i = 0; i < listedDevices.length(); i++) {
            JSONObject device = listedDevices.optJSONObject(i);
            if (device != null && id.equals(device.optString("id"))) return device;
        }
        return new JSONObject();
    }

    private void deviceActions(JSONObject device) {
        if (blocked() || account == null) return;
        String id = device.optString("id"), name = device.optString("name"), platform = device.optString("platform");
        returnToDevice = null;
        Dialog sheet = new Dialog(this);
        sheet.requestWindowFeature(Window.FEATURE_NO_TITLE);
        sheet.getWindow().setBackgroundDrawable(new android.graphics.drawable.ColorDrawable(0xfff2f5f8));
        LinearLayout panel = new LinearLayout(this);
        panel.setOrientation(LinearLayout.VERTICAL);
        panel.setPadding(dp(18), dp(18), dp(18), dp(12));
        panel.setBackgroundColor(0xfff2f5f8);
        Button back = button("‹", sheet::dismiss);
        back.setStateListAnimator(null);
        back.setBackground(rounded(Color.WHITE, 24));
        back.setPadding(0, 0, 0, 0);
        back.setGravity(Gravity.CENTER);
        LinearLayout navigation = new LinearLayout(this);
        navigation.setGravity(Gravity.CENTER_VERTICAL);
        back.setTextSize(android.util.TypedValue.COMPLEX_UNIT_DIP, 28);
        back.setContentDescription("返回我的设备");
        navigation.addView(back, new LinearLayout.LayoutParams(dp(48), dp(48)));
        TextView deviceName = label(name, 21, true);
        deviceName.setPaddingRelative(dp(8), 0, dp(8), 0);
        navigation.addView(deviceName, new LinearLayout.LayoutParams(0, -2, 1));
        TextView online = label("在线", 14, true);
        online.setTextColor(0xff176b51);
        online.setBackground(rounded(0xffdef2e8, 8));
        online.setPaddingRelative(dp(8), dp(3), dp(8), dp(3));
        navigation.addView(online);
        panel.addView(navigation);
        navigation.setPadding(0, 0, 0, dp(12));
        DeviceWallpaper cover = new DeviceWallpaper(this, () -> {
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
        boolean headless = platform.endsWith("-headless");
        if (!headless) content.addView(cover, new LinearLayout.LayoutParams(-1, -2));
        content.addView(actions, new LinearLayout.LayoutParams(-1, -2));
        panel.addView(content);
        detailsDialog = sheet;
        detailsCover = cover;
        detailsDevice = id;
        coverVersion = null;
        updateWallpaper(device);
        sheet.setOnDismissListener(
                d -> {
                    if (detailsDialog == sheet) {
                        detailsDialog = null;
                        detailsCover = null;
                        detailsDevice = null;
                    }
                });
        String deviceKey = account.base + "|" + prefs.getString("user", "") + "|" + id;
        DeviceTools shortcuts = new DeviceTools(this, deviceKey, headless, action -> {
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
        shortcutRow.topMargin = dp(14);
        actions.addView(shortcuts, shortcutRow);
        if ("windows".equalsIgnoreCase(platform)) quickLaunch(actions, sheet, id, name);
        ScrollView details = new ScrollView(this);
        details.setBackgroundColor(0xfff2f5f8);
        details.addView(panel);
        sheet.setContentView(details);
        sheet.show();
        Window window = sheet.getWindow();
        window.clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND);
        window.addFlags(WindowManager.LayoutParams.FLAG_DRAWS_SYSTEM_BAR_BACKGROUNDS);
        window.setStatusBarColor(0xfff2f5f8);
        window.setNavigationBarColor(0xfff2f5f8);
        window.getDecorView().setSystemUiVisibility(View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR
                | View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR);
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
        LinearLayout section = new LinearLayout(this);
        section.setGravity(Gravity.CENTER_VERTICAL);
        section.setPadding(0, dp(8), 0, dp(2));
        section.addView(title, new LinearLayout.LayoutParams(0, -2, 1));
        panel.addView(section);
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
        Button add = button("从主机添加应用", () -> catalog.edit(account, id, sheet, render));
        add.setStateListAnimator(null);
        add.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
        add.setPaddingRelative(dp(16), 0, dp(16), 0);
        add.setText("＋   从主机添加应用");
        add.setContentDescription("从主机添加应用");
        add.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x22275edf), rounded(Color.WHITE, 14), null));
        panel.addView(add);
        Button edit = button(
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
                        });
        edit.setStateListAnimator(null);
        edit.setText("编辑");
        edit.setTextSize(14);
        edit.setContentDescription("编辑快速启动");
        edit.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x22275edf), null, rounded(Color.WHITE, 12)));
        section.addView(edit);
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
        if (blocked() || account == null) return;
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

                            public void terminalChallenge(DesktopSession owner) {
                                main.post(() -> {
                                    status.setText("等待验证电脑密码");
                                    showHostPassword(owner, false);
                                });
                            }

                            public void terminalAccepted(DesktopSession owner) {
                                main.post(() -> {
                                    if (hostPassword != null && hostPassword.session == owner) {
                                        if (resumed && terminalSession == owner) hostPassword.commit();
                                        cancelHostPassword(owner);
                                    }
                                });
                            }

                            public void display(int w, int h) {}

                            public void ended(String reason) {
                                main.post(
                                        () -> {
                                            if (terminal) {
                                                if (terminalDialog != dialog) return;
                                                cancelHostPassword(terminalSession);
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
            active.expectedPlatform = listedDevice(id).optString("platform");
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
                cancelHostPassword(active);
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
        if (blocked() || account == null) return;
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
                else reconnectDesktop = (settings, position) -> resume.run();
            } else if (foreground && session == null) {
                returnToDevice = device;
                refresh();
            } else if (foreground && desktopInput != null && !isInPictureInPictureMode()) {
                desktopInput.requestFocus();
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
        desktop(id, name, control, shortcut, relayOnly, appId, resumePlayback, null);
    }

    private void desktop(String id, String name, boolean control, int shortcut, boolean relayOnly, String appId,
            DesktopSession.PlaybackSettings resumePlayback, DesktopViewport.Position retryPosition) {
        if (blocked() || account == null) return;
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
        note.setVisibility(View.GONE);
        note.setTextSize(12);
        note.setTextColor(Color.WHITE);
        note.setBackgroundColor(0x99000000);
        note.setPadding(dp(8), dp(3), dp(8), dp(3));
        FrameLayout canvas = new FrameLayout(this);
        canvas.setBackgroundColor(Color.BLACK);
        page.addView(canvas, new LinearLayout.LayoutParams(-1, 0, 1));
        DesktopViewport viewport = new DesktopViewport(this);
        canvas.addView(viewport, new FrameLayout.LayoutParams(-1, -1));
        if (!control) viewport.enableWatchNavigation();
        SurfaceView video = viewport.video;
        desktopInput = control ? video : viewport;
        video.setKeepScreenOn(true);
        DesktopCursor cursor = new DesktopCursor(this, video);
        viewport.picture.addView(cursor, new FrameLayout.LayoutParams(-1, -1));
        canvas.addView(
                note,
                new FrameLayout.LayoutParams(-2, -2, Gravity.TOP | Gravity.CENTER_HORIZONTAL));
        LinearLayout connecting = new LinearLayout(this);
        connecting.setOrientation(LinearLayout.VERTICAL);
        connecting.setGravity(Gravity.CENTER);
        connecting.setPadding(dp(16), dp(12), dp(16), dp(12));
        ProgressBar progress = new ProgressBar(this);
        progress.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        connecting.addView(progress, new LinearLayout.LayoutParams(dp(28), dp(28)));
        TextView peerName = label(name, 18, true);
        peerName.setGravity(Gravity.CENTER);
        peerName.setTextColor(Color.WHITE);
        peerName.setMaxLines(2);
        peerName.setEllipsize(android.text.TextUtils.TruncateAt.END);
        peerName.setPadding(0, dp(8), 0, dp(4));
        connecting.addView(peerName);
        TextView phase = label(control ? "正在连接远控桌面" : "正在连接观看会话", 14, false);
        phase.setTextColor(0xffc9d2de);
        phase.setGravity(Gravity.CENTER);
        phase.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        connecting.addView(phase);
        Button recoverScreen = new Button(this);
        recoverScreen.setText("连接可用显示屏");
        recoverScreen.setVisibility(View.GONE);
        connecting.addView(recoverScreen);
        Button cancelConnection = new Button(this);
        cancelConnection.setText("取消连接");
        cancelConnection.setTextSize(14);
        cancelConnection.setTextColor(Color.WHITE);
        cancelConnection.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x44ffffff), rounded(0xff34414f, 24), null));
        cancelConnection.setPadding(dp(16), 0, dp(16), 0);
        LinearLayout.LayoutParams cancelBounds = new LinearLayout.LayoutParams(-2, -2);
        cancelBounds.topMargin = dp(8);
        connecting.addView(cancelConnection, cancelBounds);
        canvas.addView(connecting, new FrameLayout.LayoutParams(-2, -2, Gravity.CENTER));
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
                                    if (refreshNetwork != null) refreshNetwork.run();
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

                            public void logonScreen(DesktopSession owner) {
                                main.post(() -> {
                                    if (page != canvas.getParent() || session != owner) return;
                                    if (!owner.logonScreen) cancelHostPassword(owner);
                                    refreshUnlock();
                                });
                            }

                            public void displayRecovery(String message, boolean retry) {
                                main.post(() -> {
                                    if (page != canvas.getParent() || !cancelConnection.isEnabled()) return;
                                    pictureVisible = message.isEmpty();
                                    refreshUnlock();
                                    if (pictureVisible) {
                                        resetToolbarTimer();
                                        canvas.removeView(connecting);
                                        return;
                                    }
                                    if (desktopKeyboard != null) desktopKeyboard.release();
                                    if (desktopPointer != null) desktopPointer.suspendInput();
                                    stopToolbarTimer();
                                    // Cover the stale buffer without destroying the decoder surface.
                                    connecting.setBackgroundColor(Color.BLACK);
                                    if (connecting.getParent() == null)
                                        canvas.addView(connecting, 1, new FrameLayout.LayoutParams(-1, -1));
                                    else connecting.setLayoutParams(new FrameLayout.LayoutParams(-1, -1));
                                    phase.setText(message);
                                    recoverScreen.setVisibility(retry ? View.VISIBLE : View.GONE);
                                });
                            }

                            public void screensChanged(boolean switched) {
                                main.post(() -> {
                                    if (page != canvas.getParent() || displaySwitcher == null) return;
                                    if (switched) viewport.resetZoom();
                                    displayMenus.refresh();
                                    kernelMenu.refresh();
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

                            public void firstFrame() {
                                main.post(() -> {
                                    if (page != canvas.getParent() || !cancelConnection.isEnabled() || session == null) return;
                                    if (session.pictureObscured()) return;
                                    pictureVisible = true;
                                    refreshUnlock();
                                    resetToolbarTimer();
                                    if (retryPosition != null) viewport.restorePosition(retryPosition, session);
                                    canvas.removeView(connecting);
                                });
                            }

                            public void status(String s) {
                                main.post(
                                        () -> {
                                            if (page == canvas.getParent()) {
                                                note.setVisibility(View.VISIBLE);
                                                note.setText(control && session != null && !session.hostInputEnabled
                                                        ? "仅观看 · " + s : s);
                                                if (refreshNetwork != null) refreshNetwork.run();
                                                kernelMenu.refresh();
                                            }
                                        });
                            }

                            public void display(int w, int h) {
                                main.post(
                                        () -> {
                                            if (page != canvas.getParent() || w <= 0 || h <= 0) return;
                                            if (connecting.getParent() != null && cancelConnection.isEnabled() && extent[0] == 0)
                                                phase.setText("已连接，正在等待首帧");
                                            android.util.Rational aspect = new android.util.Rational(w, h);
                                            if (w * 100L > h * 239L) aspect = new android.util.Rational(239, 100);
                                            if (h * 100L > w * 239L) aspect = new android.util.Rational(100, 239);
                                            desktopPipParams = new PictureInPictureParams.Builder().setAspectRatio(aspect).build();
                                            if (isInPictureInPictureMode()) setPictureInPictureParams(desktopPipParams);
                                            extent[0] = w;
                                            extent[1] = h;
                                            if (desktopOutput != null) desktopOutput.fit();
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
                                            if (isDestroyed() || blocked()
                                                    || isFinishing()
                                                    || page != canvas.getParent()) return;
                                            DesktopSession.PlaybackSettings playbackSettings = session.playbackSettings();
                                            DesktopViewport.Position position = connecting.getParent() == null
                                                    ? viewport.position(session) : retryPosition;
                                            cancelHostPassword(session);
                                            session = null;
                                            for (Dialog dialog : desktopDialogs) dialog.dismiss();
                                            desktopDialogs.clear();
                                            java.util.function.BiConsumer<DesktopSession.PlaybackSettings, DesktopViewport.Position> reconnect = reconnectDesktop;
                                            reconnectDesktop = null;
                                            if (reconnect != null && foreground) {
                                                reconnect.accept(playbackSettings, position);
                                                return;
                                            }
                                            boolean interrupted = foreground && returnToDevice == null
                                                    && !"会话已结束".equals(reason);
                                            int sessionOrientation = getRequestedOrientation();
                                            devicesPage();
                                            if (interrupted) {
                                                String message = "MeetDesk session authorization expired".equals(reason)
                                                        ? "会话授权已过期" : reason;
                                                AlertDialog.Builder prompt = new AlertDialog.Builder(MainActivity.this)
                                                        .setTitle(name + (extent[0] > 0 ? " · 连接已断开" : " · 未能连接"))
                                                        .setMessage(message)
                                                        .setPositiveButton(control ? "重新控制" : "重新观看", (d, w) -> {
                                                            setRequestedOrientation(sessionOrientation);
                                                            desktop(id, name, control, -1, relayOnly, null, playbackSettings, position);
                                                        })
                                                        .setNegativeButton("返回设备列表", null);
                                                if (terminalDialog != null && id.equals(terminalDevice)) {
                                                    prompt.setNeutralButton("返回终端", (d, w) -> {
                                                        if (terminalDialog != null) terminalDialog.show();
                                                    });
                                                }
                                                AlertDialog retry = prompt.show();
                                                retry.setCanceledOnTouchOutside(false);
                                                watchRetryAvailability(retry, id, message);
                                            } else if (foreground && id.equals(terminalDevice) && terminalDialog != null) {
                                                terminalDialog.show();
                                            }
                                        });
                            }
                        });
        recoverScreen.setOnClickListener(v -> active.retryDisplay());
        cancelConnection.setOnClickListener(v -> {
            cancelConnection.setEnabled(false);
            phase.setText("正在取消连接");
            leaveDesktop(active);
        });
        active.expectedPlatform = listedDevice(id).optString("platform");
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
        displaySwitcher.setOnFocusChangeListener((v, focused) -> resetToolbarTimer());
        FrameLayout.LayoutParams switchBounds = new FrameLayout.LayoutParams(dp(48), dp(48),
                Gravity.START | Gravity.CENTER_VERTICAL);
        switchBounds.setMarginStart(dp(6));
        canvas.addView(displaySwitcher, switchBounds);
        desktopUnlock = button("验证本机身份解锁电脑", () -> showHostPassword(active, true));
        desktopUnlock.setVisibility(View.GONE);
        desktopUnlock.setTextColor(Color.WHITE);
        desktopUnlock.setPadding(dp(20), 0, dp(20), 0);
        desktopUnlock.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x44ffffff), rounded(0xf2595a5c, 24), null));
        FrameLayout.LayoutParams unlockBounds = new FrameLayout.LayoutParams(-2, dp(48),
                Gravity.BOTTOM | Gravity.CENTER_HORIZONTAL);
        unlockBounds.bottomMargin = dp(68);
        canvas.addView(desktopUnlock, unlockBounds);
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
                                            if (session == active) active.setHdrDisplay(desktopOutput == null
                                                    ? video.getDisplay() : desktopOutput.display());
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
                                    DesktopViewport.Position position = connecting.getParent() == null
                                            ? viewport.position(active) : retryPosition;
                                    int orientation = getRequestedOrientation();
                                    resumeDesktopAfterFiles = () -> {
                                        setRequestedOrientation(orientation);
                                        desktop(id, name, control, -1, relayOnly, null, playback, position);
                                    };
                                }
                                active.close();
                            }
                        });
        LinearLayout canvasActions = new LinearLayout(this);
        canvasActions.setOrientation(LinearLayout.VERTICAL);
        FrameLayout.LayoutParams actionBounds = new FrameLayout.LayoutParams(-2, -2,
                Gravity.START | Gravity.BOTTOM);
        actionBounds.setMarginStart(dp(8));
        actionBounds.bottomMargin = dp(8);
        canvas.addView(canvasActions, actionBounds);
        Button fitDesktop = canvasAction(canvasActions, "适应屏幕", viewport::resetZoom);
        if (!control) fitDesktop.setTooltipText("按住鼠标左键或用方向键平移，按 0 适应屏幕");
        viewport.zoomChanged = scale -> {
            if (scale > 1) {
                fitDesktop.setText(Math.round(scale * 100) + "% · 适应屏幕");
                fitDesktop.setVisibility(View.VISIBLE);
            } else {
                boolean restoreFocus = fitDesktop.hasFocus();
                fitDesktop.setVisibility(View.GONE);
                if (restoreFocus) (control && active.hostInputEnabled ? video : viewport).requestFocus();
            }
        };
        DesktopPointer pointer = new DesktopPointer(active, viewport);
        if (control) {
            addCancelTextAction(canvasActions, active, video);
            desktopPointer = pointer;
            desktopOutput = new DesktopOutput(this, active, pointer, viewport, extent);
            pointer.captureActivity = this::resetToolbarTimer;
            pointer.trackpad(prefs.getBoolean("trackpad", false));
            Button releaseMouse = canvasAction(canvasActions, "释放鼠标 · Esc", video::releasePointerCapture);
            pointer.attach(video, captured -> releaseMouse.setVisibility(captured ? View.VISIBLE : View.GONE));
            pointer.setMousePadLeft(prefs.getBoolean("virtualMouseLeft", false));
            if (prefs.getBoolean("showVirtualMouse", false)) pointer.toggleMousePad(canvas);
            gamepad = new GamepadMapping(this, active, pointer);
        }
        LinearLayout bar = new LinearLayout(this);
        bar.setBaselineAligned(false);
        bar.setBackgroundColor(0xff101925);
        bar.setPadding(dp(3), dp(3), dp(3), dp(3));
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
            Button mode = toolbarAction(bar, pointer.modeName(), R.drawable.toolbar_pointer,
                    () -> togglePointerMode(pointer));
            pointer.modeChanged = () -> {
                toolbarTitle(mode, pointer.modeName());
                setToolbarIcon(mode, pointer.trackpad ? R.drawable.toolbar_pointer : R.drawable.toolbar_touch,
                        0xffb8d6ff);
                String next = pointer.trackpad ? "屏幕触控" : "鼠标指针";
                mode.setContentDescription(pointer.modeName() + "，点按切换到" + next);
                mode.setTooltipText("切换到" + next);
            };
            pointer.modeChanged.run();
            Button windows = toolbarAction(bar, "展示所有窗口", R.drawable.toolbar_windows, () -> systemAction(active, 1));
            Button desktop = toolbarAction(bar, "显示桌面", R.drawable.toolbar_desktop, () -> systemAction(active, 0));
            Button back = toolbarAction(bar, "远端返回", R.drawable.toolbar_back,
                    () -> active.key(hbb.MessageOuterClass.ControlKey.Escape));
            Button keyboard = toolbarAction(bar, "键盘", R.drawable.toolbar_keyboard, () -> new ScreenKeyboard(this, active, viewport));
            kernelMenu.watch(bar, () -> {
                String platform = active.peerInfo.getPlatform();
                boolean android = "Android".equalsIgnoreCase(platform);
                int computerAction = !platform.isEmpty() && !android ? View.VISIBLE : View.GONE;
                windows.setVisibility(computerAction);
                desktop.setVisibility(computerAction);
                boolean enabled = active.hostInputEnabled;
                View target = enabled ? video : viewport;
                if (desktopInput != target) {
                    if (!enabled) {
                        if (desktopOutput != null) desktopOutput.stop();
                        pointer.suspendInput();
                        gamepad.focusLost();
                    }
                    boolean showOverlay = enabled && !isInPictureInPictureMode();
                    pointer.showInputOverlay(showOverlay);
                    gamepad.showInputOverlay(showOverlay);
                    viewport.setWatchNavigation(!enabled);
                    desktopInput = target;
                    if (desktopKeyboard != null) desktopKeyboard.updatePeripheral();
                }
                int inputAction = enabled ? View.VISIBLE : View.GONE;
                back.setVisibility(android ? inputAction : View.GONE);
                mode.setVisibility(inputAction);
                keyboard.setVisibility(inputAction);
            });
        }
        returnToTerminal = toolbarAction(bar, "终端", R.drawable.toolbar_terminal, () -> {
            if (id.equals(terminalDevice)) terminalDialog.show();
        });
        returnToTerminal.setVisibility(id.equals(terminalDevice) ? View.VISIBLE : View.GONE);
        toolbarAction(bar, "操作", R.drawable.toolbar_controls, () -> sessionOptions(active, id, name, pointer, canvas));
        Runnable focusToolbar = () -> {
            if (control) pointer.suspendInput();
            if (!bar.isShown()) handle.performClick();
            for (int index = 0; index < bar.getChildCount(); index++) {
                View action = bar.getChildAt(index);
                if (action.isShown() && action.requestFocusFromTouch()) break;
            }
        };
        if (control) {
            desktopKeyboard = new DesktopKeyboard(active, video, focusToolbar);
            pointer.keyboard = desktopKeyboard;
        }
        viewport.focusToolbar = focusToolbar;
        View.OnKeyListener returnToPicture = (v, code, event) -> {
            if (code != KeyEvent.KEYCODE_ESCAPE) return false;
            if (event.getAction() == KeyEvent.ACTION_UP && !event.isCanceled()) {
                (control && active.hostInputEnabled ? video : viewport).requestFocus();
                resetToolbarTimer();
            }
            return true;
        };
        handle.setOnKeyListener(returnToPicture);
        displaySwitcher.setOnKeyListener(returnToPicture);
        for (int index = 0; index < bar.getChildCount(); index++)
            bar.getChildAt(index).setOnKeyListener(returnToPicture);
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
                Button button = (Button) bar.getChildAt(i);
                toolbarTitle(button, (String) button.getTag());
                button.setLayoutParams(new LinearLayout.LayoutParams(side ? -1 : 0, side ? 0 : toolbarButtonHeight(), 1));
                bar.bringChildToFront(button);
            }
        });
    }

    private void watchRetryAvailability(AlertDialog retry, String id, String reason) {
        TextView message = retry.findViewById(android.R.id.message);
        java.util.function.Consumer<JSONArray> update = devices -> {
            String status = "";
            if (devices != null) {
                status = "设备已从列表中移除";
                for (int i = 0; i < devices.length(); i++) {
                    JSONObject device = devices.optJSONObject(i);
                    if (device == null || !id.equals(device.optString("id"))) continue;
                    if (!device.optBoolean("online")) status = "设备当前离线";
                    else if (!device.optBoolean("sharing")) status = "设备当前未开启共享";
                    else status = "";
                    break;
                }
            }
            String text = status.isEmpty() ? reason : reason + "\n\n" + status;
            if (!android.text.TextUtils.equals(text, message.getText())) retry.setMessage(text);
            retry.getButton(AlertDialog.BUTTON_POSITIVE).setEnabled(status.isEmpty());
        };
        retryAvailability = update;
        retry.setOnDismissListener(d -> {
            if (retryAvailability == update) retryAvailability = null;
        });
    }

    private void addCancelTextAction(LinearLayout actions, DesktopSession active, View video) {
        Button stop = canvasAction(actions, "停止发送文字", active::cancelText);
        stop.setTooltipText("按 Esc 或点击远端画面也可停止发送");
        Runnable show = () -> stop.setVisibility(View.VISIBLE);
        active.textSendingChanged = sending -> {
            if (sending) {
                // Short messages finish before a stop control would be useful.
                stop.postDelayed(show, 250);
            } else {
                stop.removeCallbacks(show);
                boolean restoreFocus = stop.hasFocus();
                stop.setVisibility(View.GONE);
                if (restoreFocus) video.requestFocus();
            }
        };
    }

    private Button canvasAction(LinearLayout actions, String title, Runnable action) {
        Button button = button(title, action);
        button.setVisibility(View.GONE);
        button.setTextSize(14);
        button.setTextColor(Color.WHITE);
        button.setPadding(dp(16), 0, dp(16), 0);
        button.setBackground(new android.graphics.drawable.RippleDrawable(
                android.content.res.ColorStateList.valueOf(0x44ffffff), rounded(0xe634414f, 24), null));
        LinearLayout.LayoutParams bounds = new LinearLayout.LayoutParams(-2, -2);
        bounds.topMargin = dp(4);
        actions.addView(button, bounds);
        return button;
    }

    private void togglePointerMode(DesktopPointer pointer) {
        pointer.trackpad(!pointer.trackpad);
        prefs.edit().putBoolean("trackpad", pointer.trackpad).apply();
        String hint = pointer.trackpad ? "单指移动指针，双指滚动" : pointer.windowGestureHint();
        Toast.makeText(this, hint, Toast.LENGTH_SHORT).show();
    }

    private void toolbarTitle(Button button, String title) {
        button.setTag(title);
        String label = title.equals("展示所有窗口") ? "窗口总览" : title;
        android.content.res.Configuration config = getResources().getConfiguration();
        boolean shortRail = config.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE
                && config.screenHeightDp < 320;
        boolean narrowCell = button.getWidth() > 0 && button.getWidth() < dp(56);
        if (shortRail || config.fontScale > 1.15f || narrowCell) {
            switch (title) {
                case "展示所有窗口": label = "窗口"; break;
                case "显示桌面": label = "桌面"; break;
                case "屏幕触控": label = "触控"; break;
                case "鼠标指针": label = "指针"; break;
                case "多点触控": label = "多点"; break;
                case "远端返回": label = "返回"; break;
            }
        }
        if (!label.contentEquals(button.getText())) button.setText(label);
    }

    private int toolbarButtonHeight() {
        android.content.res.Configuration config = getResources().getConfiguration();
        if (config.fontScale <= 1.15f && config.screenWidthDp >= 340) return dp(52);
        android.graphics.Paint text = new android.graphics.Paint();
        text.setTextSize(android.util.TypedValue.applyDimension(android.util.TypedValue.COMPLEX_UNIT_SP,
                12, getResources().getDisplayMetrics()));
        android.graphics.Paint.FontMetricsInt metrics = text.getFontMetricsInt();
        return Math.max(dp(52), dp(32) + 2 * (metrics.bottom - metrics.top));
    }

    private Button toolbarAction(LinearLayout bar, String title, int icon, Runnable action) {
        Button button = button(title, action);
        toolbarTitle(button, title);
        button.setContentDescription(title);
        button.setTooltipText(title);
        android.graphics.drawable.StateListDrawable focus = new android.graphics.drawable.StateListDrawable();
        boolean menu = icon == R.drawable.toolbar_controls;
        boolean mode = icon == R.drawable.toolbar_pointer;
        GradientDrawable focused = rounded(0xff324d6b, 12);
        focused.setStroke(dp(2), 0xffa7ceff);
        focus.addState(new int[]{android.R.attr.state_focused}, focused);
        focus.addState(new int[0], rounded(menu ? 0xff315bb1 : mode ? 0xff293d54 : 0xff1c2939, 12));
        button.setStateListAnimator(null);
        button.setBackground(new android.graphics.drawable.InsetDrawable(
                new android.graphics.drawable.RippleDrawable(
                        android.content.res.ColorStateList.valueOf(0x44ffffff), focus, null),
                dp(2), dp(1), dp(2), dp(1)));
        button.setTextColor(menu ? Color.WHITE : 0xffe2ebf5);
        button.setMinWidth(0);
        button.setMaxLines(2);
        button.setGravity(Gravity.CENTER);
        button.setTextSize(12);
        button.setAutoSizeTextTypeUniformWithConfiguration(10, 12, 1, android.util.TypedValue.COMPLEX_UNIT_SP);
        int cellHeight = toolbarButtonHeight();
        button.setPadding(dp(2), dp(4), dp(2), dp(2));
        button.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> {
            if (r - l != or - ol) toolbarTitle(button, (String) button.getTag());
            if (b - t == ob - ot) return;
            int inset = Math.max(0, (b - t - toolbarButtonHeight()) / 2);
            button.setPadding(dp(2), inset + dp(4), dp(2), inset + dp(2));
        });
        setToolbarIcon(button, icon, mode ? 0xffb8d6ff : menu ? Color.WHITE : 0xffd6e3f2);
        bar.addView(button, new LinearLayout.LayoutParams(0, cellHeight, 1));
        return button;
    }

    private void setToolbarIcon(Button button, int icon, int tint) {
        android.graphics.drawable.Drawable glyph = getDrawable(icon).mutate();
        glyph.setTint(tint);
        glyph.setBounds(0, 0, dp(21), dp(21));
        button.setCompoundDrawables(null, glyph, null, null);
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
        if (focused) resetToolbarTimer();
        else stopToolbarTimer();
        if (!focused && session != null) session.cancelText();
        if (desktopKeyboard != null) {
            if (!focused) desktopKeyboard.release();
            desktopKeyboard.updatePeripheral();
        }
        if (!focused && gamepad != null) gamepad.focusLost();
        if (focused && refreshKeyboardSetting != null) refreshKeyboardSetting.run();
        if (focused) sendLocalClipboard();
    }

    @Override
    public boolean dispatchTouchEvent(MotionEvent event) {
        DesktopPointer pointer = desktopPointer;
        int action = event.getActionMasked();
        if (sessionBar != null) {
            toolbarIdle.touch(action);
            if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL)
                resetToolbarTimer();
        }
        if (pointer == null || (event.getFlags() & MotionEvent.FLAG_CANCELED) == 0
                || (action != MotionEvent.ACTION_UP && action != MotionEvent.ACTION_POINTER_UP))
            return super.dispatchTouchEvent(event);
        // Splitting a MotionEvent between child views can drop FLAG_CANCELED.
        pointer.canceledFinger = event.getPointerId(event.getActionIndex());
        try {
            return super.dispatchTouchEvent(event);
        } finally {
            pointer.canceledFinger = -1;
        }
    }

    @Override
    public boolean onKeyShortcut(int keyCode, KeyEvent event) {
        if (deviceSearch != null && deviceSearch.isShown() && keyCode == KeyEvent.KEYCODE_F
                && event.hasModifiers(KeyEvent.META_CTRL_ON)) {
            deviceSearch.requestFocus();
            View editor = deviceSearch.findFocus();
            if (editor instanceof EditText) ((EditText) editor).selectAll();
            return true;
        }
        return super.onKeyShortcut(keyCode, event);
    }

    @Override
    public void onProvideKeyboardShortcuts(java.util.List<KeyboardShortcutGroup> groups, Menu menu, int deviceId) {
        super.onProvideKeyboardShortcuts(groups, menu, deviceId);
        if (deviceSearch != null && deviceSearch.isShown()) {
            KeyboardShortcutGroup devices = new KeyboardShortcutGroup("我的设备");
            devices.addItem(new KeyboardShortcutInfo("查找设备", KeyEvent.KEYCODE_F, KeyEvent.META_CTRL_ON));
            if (deviceSearch.findFocus() instanceof EditText && deviceSearch.getQuery().length() > 0)
                devices.addItem(new KeyboardShortcutInfo("清空设备搜索", KeyEvent.KEYCODE_ESCAPE, 0));
            groups.add(devices);
        }
        View focus = getCurrentFocus();
        if (session == null || focus == null || filePage != null) return;
        if (focus == displaySwitcher) {
            KeyboardShortcutGroup monitors = new KeyboardShortcutGroup("切换显示屏");
            monitors.addItem(new KeyboardShortcutInfo("上一块显示屏", KeyEvent.KEYCODE_PAGE_UP, 0));
            monitors.addItem(new KeyboardShortcutInfo("下一块显示屏", KeyEvent.KEYCODE_PAGE_DOWN, 0));
            monitors.addItem(new KeyboardShortcutInfo("返回画面", KeyEvent.KEYCODE_ESCAPE, 0));
            groups.add(monitors);
            return;
        }
        boolean controlling = session.control && session.hostInputEnabled;
        if (focus == toolbarHandle || (sessionBar != null && focus.getParent() == sessionBar)) {
            KeyboardShortcutGroup toolbar = new KeyboardShortcutGroup(controlling ? "远程控制" : "观看模式");
            toolbar.addItem(new KeyboardShortcutInfo(controlling ? "返回远控画面" : "返回观看画面",
                    KeyEvent.KEYCODE_ESCAPE, 0));
            groups.add(toolbar);
            return;
        }
        if (controlling) {
            KeyboardShortcutGroup controls = new KeyboardShortcutGroup("远程控制");
            if (focus instanceof SurfaceView) {
                controls.addItem(new KeyboardShortcutInfo("进入工具栏", KeyEvent.KEYCODE_F6,
                        DesktopKeyboard.TOOLBAR_MODIFIERS));
                if (session.isSendingText())
                    controls.addItem(new KeyboardShortcutInfo("停止发送文字", KeyEvent.KEYCODE_ESCAPE, 0));
                else if (focus.hasPointerCapture())
                    controls.addItem(new KeyboardShortcutInfo("释放鼠标", KeyEvent.KEYCODE_ESCAPE, 0));
            }
            if (!controls.getItems().isEmpty()) groups.add(controls);
            return;
        }
        if (!(focus instanceof DesktopViewport)) return;
        KeyboardShortcutGroup navigation = new KeyboardShortcutGroup("观看模式");
        navigation.addItem(new KeyboardShortcutInfo("进入工具栏", KeyEvent.KEYCODE_F6, 0));
        navigation.addItem(new KeyboardShortcutInfo("放大画面", KeyEvent.KEYCODE_EQUALS, 0));
        navigation.addItem(new KeyboardShortcutInfo("缩小画面", KeyEvent.KEYCODE_MINUS, 0));
        navigation.addItem(new KeyboardShortcutInfo("适应屏幕", KeyEvent.KEYCODE_0, 0));
        navigation.addItem(new KeyboardShortcutInfo("放大后向左查看", KeyEvent.KEYCODE_DPAD_LEFT, 0));
        navigation.addItem(new KeyboardShortcutInfo("放大后向右查看", KeyEvent.KEYCODE_DPAD_RIGHT, 0));
        navigation.addItem(new KeyboardShortcutInfo("放大后向上查看", KeyEvent.KEYCODE_DPAD_UP, 0));
        navigation.addItem(new KeyboardShortcutInfo("放大后向下查看", KeyEvent.KEYCODE_DPAD_DOWN, 0));
        groups.add(navigation);
    }

    @Override
    public boolean dispatchKeyEvent(android.view.KeyEvent event) {
        if (filePage == null && gamepad != null && session != null && session.hostInputEnabled
                && hasWindowFocus() && gamepad.button(event)) return true;
        return super.dispatchKeyEvent(event);
    }

    @Override
    public boolean dispatchGenericMotionEvent(MotionEvent event) {
        if (filePage == null && gamepad != null && session != null && session.hostInputEnabled
                && hasWindowFocus() && gamepad.motion(event)) return true;
        return super.dispatchGenericMotionEvent(event);
    }

    private String keyboardPeripheralStatus() {
        android.view.accessibility.AccessibilityManager manager =
                getSystemService(android.view.accessibility.AccessibilityManager.class);
        android.content.ComponentName keyboard = new android.content.ComponentName(this, KeyboardPeripheralService.class);
        for (android.accessibilityservice.AccessibilityServiceInfo service :
                manager.getEnabledAccessibilityServiceList(android.accessibilityservice.AccessibilityServiceInfo.FEEDBACK_ALL_MASK)) {
            if (keyboard.equals(android.content.ComponentName.unflattenFromString(service.getId()))) return "已开启";
        }
        return "未开启";
    }

    AlertDialog keyboardPeripheralSettings() {
        return new AlertDialog.Builder(this)
                .setTitle(R.string.keyboard_peripheral_name)
                .setMessage(R.string.keyboard_peripheral_description)
                .setNegativeButton("取消", null)
                .setPositiveButton("打开无障碍设置", (dialog, which) -> startActivity(
                        new android.content.Intent(android.provider.Settings.ACTION_ACCESSIBILITY_SETTINGS)))
                .show();
    }

    private void peripherals(DesktopSession active, DesktopPointer pointer) {
        if (session != active || gamepad == null) return;
        Runnable parent = optionsParent;
        Runnable reopen = () -> withOptionsParent(parent, () -> peripherals(active, pointer));
        PeripheralDialog.show(this, page, main, gamepad, pointer,
                () -> withOptionsParent(reopen, () -> microphoneOptions(active)),
                () -> { if (session == active && parent != null) parent.run(); });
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
                        if (!active.control || !active.hostInputEnabled) guide = "双指张开或捏合可缩放画面。放大后，单指拖动画面即可查看其他区域。使用外接触控板时，用双指滑动。\n\n使用鼠标时，滚动滚轮可在指针位置缩放，按住左键拖动可平移画面。点「适应屏幕」恢复全景。\n\n键盘按 + 或 − 缩放，方向键移动视野，0 恢复全景。F6 进入工具栏，Esc 返回画面。";
                        else if (pointer.tablet) guide = "每个触点都会传给远端。用一根或多根手指操作，手势效果由远端应用决定。";
                        else if (pointer.trackpad) guide = "单指滑动移动指针，轻点左击，长按右击。\n\n" + pointer.windowGestureHint() + "抬手松开窗口。原地快速点两下是双击。\n\n长距离拖动时，打开「虚拟鼠标」，一指按住「左键」，另一指可在画面上反复滑动。松开左键即可放下窗口。\n\n双指同向滑动可滚动页面。";
                        else guide = pointer.windowGestureHint() + "\n\n双指张开或捏合可缩放画面，放大后双指同向滑动可移动视野。";
                        if (active.displayCount > 1) guide += "\n\n在左侧屏幕编号上向上滑动可切到下一屏，向下滑动可切到上一屏，轻点可选择显示屏。";
                        trackDesktopDialog(withDisplayBack(new AlertDialog.Builder(this)
                                .setTitle("手势指南").setMessage(guide), active).show());
                        return;
                    }
                    if (index == (active.control ? 14 : 6)) {
                        stopToolbarTimer();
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
                            reconnectDesktop = (settings, position) -> desktop(id, name, !active.control, -1,
                                    active.forceRelay, null, settings, position);
                            active.close();
                            break;
                        case 5:
                            if (!active.control) {
                                leaveDesktop(active);
                                break;
                            }
                            togglePointerMode(pointer);
                            break;
                        case 6:
                            peripherals(active, pointer);
                            break;
                        case 7:
                            securityOptions(active);
                            break;
                        case 8:
                            if ("Android".equalsIgnoreCase(active.peerInfo.getPlatform())) {
                                options("系统快捷操作", new String[] {"远端返回"},
                                        n -> active.key(hbb.MessageOuterClass.ControlKey.Escape));
                                break;
                            }
                            if (active.peerInfo.getPlatform().isEmpty()) {
                                Toast.makeText(this, "正在获取主机信息", Toast.LENGTH_SHORT).show();
                                break;
                            }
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
                            boolean windows = "Windows".equalsIgnoreCase(active.peerInfo.getPlatform());
                            if (windows) actions.add(0, "打开运行窗口 · Win + R");
                            options(
                                    "系统快捷操作",
                                    actions.toArray(new String[0]),
                                    n -> {
                                        if (windows && n == 0) {
                                            active.shortcut(hbb.MessageOuterClass.KeyEvent.newBuilder().setChr('r'),
                                                    hbb.MessageOuterClass.ControlKey.Meta);
                                        } else {
                                            systemAction(active, windows ? n - 1 : n);
                                        }
                                    });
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

    private AlertDialog decoderOptions(DesktopSession active) {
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
        return dialog;
    }

    private void chooseDisplay(DesktopSession active) {
        DisplaySwitcher.Choices choices = new DisplaySwitcher.Choices(active);
        AlertDialog picker = withDisplayBack(new AlertDialog.Builder(this)
                .setTitle("显示屏").setAdapter(choices, null), active).create();
        showSessionMenu(picker);
        trackDesktopDialog(picker);
        ListView list = picker.getListView();
        displayMenus.watch(list, choices::refresh);
        list.setOnItemClickListener((parent, row, index, itemId) -> {
            if (session != active || displaySwitcher == null) return;
            java.util.List<hbb.MessageOuterClass.DisplayInfo> latest = active.peerInfo.getDisplaysList();
            if (index < 0 || index >= latest.size() || !latest.get(index).equals(row.getTag())) {
                choices.refresh();
                Toast.makeText(this, "显示器列表已更新，请重新选择", Toast.LENGTH_SHORT).show();
                return;
            }
            picker.dismiss();
            displaySwitcher.requestDisplay(index);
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
                        reconnectDesktop = (settings, position) -> desktop(id, name, active.control, -1,
                                !active.forceRelay, null, settings, position);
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
                                    if (n == 1 && active.streamStarting()) return "正在连接";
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

    private void cancelHostPassword(DesktopSession owner) {
        if (hostPassword == null || (owner != null && hostPassword.session != owner)) return;
        hostPassword.cancel();
        hostPassword = null;
    }

    private void showHostPassword(DesktopSession owner, boolean fromLockScreen) {
        boolean terminal = "terminal".equals(owner.mode);
        Account current = account;
        java.util.function.BooleanSupplier valid = () ->
                current != null && current == account && resumed && !isFinishing() && !isDestroyed()
                        && !isInPictureInPictureMode() && (terminal
                        ? owner == terminalSession && terminalDialog != null && terminalDialog.isShowing()
                                && owner.waitingForPassword()
                        : owner == session && filePage == null && !terminalVisible && owner.supportsUnlock()
                                && (!fromLockScreen || owner.logonScreen));
        if (!valid.getAsBoolean()) {
            if (terminal) owner.replyHostPassword(null);
            return;
        }
        cancelHostPassword(null);
        try {
            String user = prefs.getString("user", "");
            HostPassword password = new HostPassword(this, current, user, owner, privateCa);
            String name = listedDevice(owner.target).optString("name").replaceAll("[\\p{C}\\p{Zl}\\p{Zp}]", "");
            if (name.length() > 48) name = name.substring(0, 48) + "…";
            String target = name + " · " + platformLabel(owner.expectedPlatform)
                    + "\n设备 ID  " + owner.target + "\n" + user + " · " + current.base;
            hostPassword = new HostPasswordDialog(this, owner, password, target, valid);
            hostPassword.show(fromLockScreen);
        } catch (java.security.GeneralSecurityException unavailable) {
            if (terminal) owner.replyHostPassword(null);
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
        if (active.supportsUnlock()) items.add("电脑登录密码与解锁");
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
                            if ("电脑登录密码与解锁".equals(items.get(index))) showHostPassword(active, false);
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
        if (small && desktopOutput != null) desktopOutput.stop();
        if (small) cancelHostPassword(null);
        if (session != null && sessionBar != null) {
            stopToolbarTimer();
            if (desktopPointer != null) {
                if (small) desktopPointer.suspendInput();
                desktopPointer.showInputOverlay(!small && session.hostInputEnabled);
            }
            if (gamepad != null) {
                if (small) gamepad.focusLost();
                gamepad.showInputOverlay(!small && session.hostInputEnabled);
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
        ShareService.observe(refreshSharing);
        refresh();
    }

    @Override
    protected void onResume() {
        super.onResume();
        resumed = true;
        resumeUnlocked();
    }

    @Override
    protected void onPause() {
        resumed = false;
        dismissInvitation();
        if (receiver != null) receiver.disconnect(null);
        if (scanApproval != null) scanApproval.dismiss();
        if (lockPrompt != null) lockPrompt.dismiss();
        if (lockScreen != null) lockScreen.pause();
        cancelHostPassword(null);
        super.onPause();
    }

    @Override
    protected void onStop() {
        if (desktopOutput != null) desktopOutput.stop();
        foreground = false;
        ShareService.removeObserver(refreshSharing);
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
        if (blocked()) { moveTaskToBack(true); return; }
        if (receiver != null) { receiver.disconnect(null); return; }
        if (filePage != null) backFromFiles();
        else if (session != null) leaveDesktop(session);
        else if (account != null && profilePage) devicesPage();
        else super.onBackPressed();
    }

    @Override
    protected void onDestroy() {
        cancelHostPassword(null);
        releaseRetainedTerminal();
        closeTunnelDialogs();
        if (terminalDialog != null) terminalDialog.dismiss();
        if (terminalSession != null) terminalSession.close();
        if (toolSession != null) toolSession.close();
        if (session != null) session.close();
        Account old = account;
        if (old != null) old.clientLock.observe(null);
        if (!blocked() && !lockStore.required()) {
            stopSharing();
            if (old != null) io.execute(() -> disconnect(old));
        }
        account = null;
        wallpaperIo.shutdownNow();
        io.shutdown();
        stopClipboard();
        if (gamepad != null) gamepad.close();
        if (desktopKeyboard != null) desktopKeyboard.close();
        super.onDestroy();
    }
}
