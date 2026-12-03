package com.meetdesk.mobile;

import android.view.KeyEvent;
import android.webkit.*;
import android.widget.LinearLayout;

import com.google.protobuf.ByteString;

import hbb.MessageOuterClass.*;

import java.io.IOException;
import java.util.Base64;
import java.util.concurrent.*;

final class TerminalTool implements DesktopSession.Tool {
    private final MainActivity ui;
    private final WebView terminal;
    private final LinearLayout keys, controlKeys;
    private LinearLayout compactKeys;
    private final java.util.function.Consumer<String> status;
    private final java.util.function.Consumer<String> openResult;
    private final ExecutorService sender = Executors.newSingleThreadExecutor();
    private volatile Wire wire;
    private volatile int cols = 80, rows = 24;
    private static final int[] FONT_SIZES = {12, 14, 16, 18, 20, 24};
    private int fontSize;
    private static final String PAGE = "file:///android_asset/terminal/index.html";
    private volatile boolean closed;
    private boolean loaded, started, destroyed;
    private final java.util.LinkedHashSet<Integer> sessions = new java.util.LinkedHashSet<>();
    private final android.widget.Button sessionPicker;
    private int selected = 1, nextId = 2;
    private boolean resumable;
    private final java.util.Map<Integer, String> titles = new java.util.HashMap<>();
    private final java.util.Map<Integer, String> connectionStates = new java.util.HashMap<>();
    private final java.util.Map<Integer, Integer> pids = new java.util.HashMap<>();
    private android.widget.Button disconnect;
    private android.app.AlertDialog composer, outputDialog, fontDialog;
    private final android.content.SharedPreferences preferences;
    private final String selectedKey;
    private final java.util.HashSet<Integer> pendingReplay = new java.util.HashSet<>();

    TerminalTool(MainActivity ui, LinearLayout body, String selectedKey, java.util.function.Consumer<String> status,
            java.util.function.Consumer<String> openResult) {
        this.ui = ui;
        this.status = status;
        this.openResult = openResult;
        this.selectedKey = selectedKey;
        preferences = ui.getSharedPreferences("terminal-tabs", 0);
        fontSize = preferences.getInt("fontSize", 14);
        int previous = preferences.getInt(selectedKey, 1);
        selected = previous > 0 && previous < Integer.MAX_VALUE ? previous : 1;
        nextId = selected + 1;
        terminal = new WebView(ui) {
            @Override
            public boolean dispatchKeyEventPreIme(KeyEvent event) {
                return hardwareCharacter(event) || super.dispatchKeyEventPreIme(event);
            }
        };
        terminal.getSettings().setJavaScriptEnabled(true);
        terminal.getSettings().setAllowContentAccess(false);
        terminal.getSettings().setAllowFileAccess(false);
        terminal.getSettings().setBlockNetworkLoads(true);
        terminal.setWebViewClient(
                new WebViewClient() {
                    @Override
                    public void onPageFinished(WebView view, String url) {
                        if (!PAGE.equals(url) || closed) return;
                        loaded = true;
                        script("setTerminalFont(" + fontSize + ")");
                        select(selected);
                        startWhenReady();
                    }

                    @Override
                    public boolean shouldOverrideUrlLoading(
                            WebView view, WebResourceRequest request) {
                        return true;
                    }
                });
        terminal.addJavascriptInterface(
                new Object() {
                    @JavascriptInterface
                    public void input(int id, String text) {
                        TerminalTool.this.input(id, text);
                    }

                    @JavascriptInterface
                    public void resize(int id, int c, int r) {
                        cols = Math.max(10, Math.min(c, 500));
                        rows = Math.max(2, Math.min(r, 300));
                        send(
                                TerminalAction.newBuilder()
                                        .setResize(
                                                ResizeTerminal.newBuilder()
                                                        .setTerminalId(id)
                                                        .setRows(rows)
                                                        .setCols(cols)));
                    }
                },
                "Phone");
        body.addView(terminal, new LinearLayout.LayoutParams(-1, 0, 1));
        terminal.setOnKeyListener((view, key, event) -> hardwareCharacter(event));
        terminal.loadUrl(PAGE);
        keys = new LinearLayout(ui);
        body.addView(keys);
        sessions.add(selected);
        sessionPicker = ui.button("会话 " + selected, this::pickSession);
        addToolbarButton(sessionPicker);
        addToolbarButton(ui.button("输入行", this::compose));
        addToolbarButton(ui.button("复制输出", this::showOutput));
        addToolbarButton(ui.button("更多", () -> new android.app.AlertDialog.Builder(ui)
                .setTitle("终端工具")
                .setItems(new String[]{"Esc", "Tab", "更多按键", "字号"}, (d, i) -> {
                    switch (i) {
                        case 0: input("\u001b"); break;
                        case 1: input("\t"); break;
                        case 2: extraKeys(); break;
                        case 3: chooseFontSize(); break;
                    }
                }).setNegativeButton("取消", null).show()));
        controlKeys = new LinearLayout(ui);
        body.addView(controlKeys);
        String[] arrows = {"↑", "↓", "→", "←"};
        String[] cursors = {"A", "B", "C", "D"};
        for (int i = 0; i < arrows.length; i++) {
            String cursor = cursors[i];
            controlKey(arrows[i], () -> cursorKey(cursor));
        }
        controlKey("Ctrl+C", () -> input("\u0003"));
        controlKey("Ctrl+V", this::pasteClipboard);
        controlKey("Ctrl+Z", () -> input("\u001a"));
    }

    private void addToolbarButton(android.widget.Button button) {
        button.setSingleLine();
        button.setEllipsize(android.text.TextUtils.TruncateAt.END);
        button.setMinWidth(0);
        button.setMinimumWidth(0);
        button.setPadding(ui.dp(2), 0, ui.dp(2), 0);
        keys.addView(button, new LinearLayout.LayoutParams(0, -2, 1));
    }

    private void chooseFontSize() {
        if (destroyed || fontDialog != null) return;
        String[] labels = new String[FONT_SIZES.length];
        int current = -1;
        for (int i = 0; i < FONT_SIZES.length; i++) {
            labels[i] = String.valueOf(FONT_SIZES[i]);
            if (FONT_SIZES[i] == fontSize) current = i;
        }
        fontDialog = new android.app.AlertDialog.Builder(ui).setTitle("终端字号")
                .setSingleChoiceItems(labels, current, (dialog, choice) -> {
                    fontSize = FONT_SIZES[choice];
                    preferences.edit().putInt("fontSize", fontSize).apply();
                    script("setTerminalFont(" + fontSize + ")");
                    dialog.dismiss();
                }).setNegativeButton("取消", null).create();
        fontDialog.setOnDismissListener(d -> fontDialog = null);
        fontDialog.show();
    }

    private void showOutput() {
        int id = selected;
        if (id == 0 || !loaded || destroyed) return;
        terminal.evaluateJavascript("readableOutput(" + id + ")", value -> {
            if (id != selected || destroyed || ui.isFinishing() || ui.isDestroyed() || outputDialog != null) return;
            org.json.JSONObject snapshot;
            try {
                snapshot = new org.json.JSONObject(value);
            } catch (org.json.JSONException unavailable) {
                status.accept("当前会话暂无可复制的输出");
                return;
            }
            String text = snapshot.optString("text");
            if (text.isEmpty()) {
                status.accept("当前会话暂无可复制的输出");
                return;
            }
            android.widget.TextView content = new android.widget.TextView(ui);
            content.setTextIsSelectable(true);
            content.setTypeface(android.graphics.Typeface.MONOSPACE);
            content.setPadding(ui.dp(16), ui.dp(8), ui.dp(16), ui.dp(8));
            content.setText(text);
            android.widget.ScrollView scroll = new android.widget.ScrollView(ui);
            scroll.addView(content);
            LinearLayout panel = new LinearLayout(ui);
            panel.setOrientation(LinearLayout.VERTICAL);
            panel.setFocusableInTouchMode(true);
            panel.addView(new OutputSearch(ui, content, scroll));
            panel.addView(scroll, new LinearLayout.LayoutParams(-1, -2, 1));
            outputDialog = new android.app.AlertDialog.Builder(ui)
                    .setTitle(title(id) + (snapshot.optBoolean("truncated") ? " · 最近输出" : " · 输出"))
                    .setView(panel)
                    .setPositiveButton("复制全部", (d, w) -> {
                        android.content.ClipboardManager manager = ui.getSystemService(android.content.ClipboardManager.class);
                        manager.setPrimaryClip(android.content.ClipData.newPlainText("终端输出", text));
                    })
                    .setNegativeButton("关闭", null).create();
            outputDialog.setOnDismissListener(d -> { if (outputDialog == d) outputDialog = null; });
            outputDialog.show();
            scroll.post(() -> scroll.scrollTo(0, content.getBottom()));
        });
    }

    private void compose() {
        int id = selected;
        if (closed || !pids.containsKey(id)) return;
        android.widget.EditText text = new android.widget.EditText(ui);
        text.setInputType(android.text.InputType.TYPE_CLASS_TEXT | android.text.InputType.TYPE_TEXT_FLAG_MULTI_LINE
                | android.text.InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        text.setMinLines(2);
        text.setMaxLines(8);
        text.setGravity(android.view.Gravity.TOP | android.view.Gravity.START);
        android.app.AlertDialog dialog = new android.app.AlertDialog.Builder(ui)
                .setTitle("终端输入 · " + title(id))
                .setView(text)
                .setPositiveButton("发送", (d, w) -> paste(id, text.getText().toString(), true))
                .setNeutralButton("仅粘贴", (d, w) -> paste(id, text.getText().toString(), false))
                .setNegativeButton("取消", null).create();
        composer = dialog;
        dialog.setOnDismissListener(d -> { if (composer == dialog) composer = null; });
        dialog.show();
    }

    private void paste(int id, String text, boolean enter) {
        if (closed || id != selected || !pids.containsKey(id)) return;
        String base64 = Base64.getEncoder().encodeToString(text.getBytes(java.nio.charset.StandardCharsets.UTF_8));
        script("pasteText(" + id + ", '" + base64 + "', " + enter + ")");
    }

    private void pasteClipboard() {
        android.content.ClipboardManager clipboard = ui.getSystemService(android.content.ClipboardManager.class);
        android.content.ClipData clip = clipboard.getPrimaryClip();
        if (clip == null || clip.getItemCount() == 0) return;
        CharSequence value = clip.getItemAt(0).getText();
        if (value == null || value.length() > 1024 * 1024) return;
        paste(selected, value.toString(), false);
    }

    private void controlKey(String label, Runnable action) {
        android.widget.Button button = ui.button(label, action);
        button.setSingleLine();
        button.setPadding(0, 0, 0, 0);
        button.setMinWidth(0);
        button.setMinimumWidth(0);
        button.setTextSize(13);
        controlKeys.addView(button, new LinearLayout.LayoutParams(0, -2, 1));
    }

    void addDisconnectButton(LinearLayout actions, Runnable dismiss) {
        disconnect = ui.button("断开", dismiss);
        actions.addView(disconnect, new LinearLayout.LayoutParams(0, -2, 1));
    }

    void adaptControls(LinearLayout panel, LinearLayout body, LinearLayout actions, LinearLayout header) {
        LinearLayout sidebar = new LinearLayout(ui);
        sidebar.setOrientation(LinearLayout.VERTICAL);
        sidebar.setGravity(android.view.Gravity.CENTER_VERTICAL);
        LinearLayout expanded = new LinearLayout(ui);
        expanded.setOrientation(LinearLayout.VERTICAL);
        sidebar.addView(expanded);
        android.widget.Button expand = new android.widget.Button(ui);
        expand.setText("展开");
        expand.setContentDescription("展开终端工具栏");
        expand.setPadding(0, 0, 0, 0);
        expand.setOnClickListener(v -> setSidebarCollapsed(sidebar, expanded, expand, false));
        expand.setVisibility(android.view.View.GONE);
        sidebar.addView(expand, new LinearLayout.LayoutParams(-1, -2));
        android.widget.Button compactMenu = ui.button("操作", () -> {
            java.util.ArrayList<android.widget.Button> items = new java.util.ArrayList<>();
            for (LinearLayout group : new LinearLayout[] {keys, controlKeys, actions})
                for (int i = 0; i < group.getChildCount(); i++)
                    items.add((android.widget.Button) group.getChildAt(i));
            String[] labels = new String[items.size()];
            for (int i = 0; i < items.size(); i++) labels[i] = items.get(i).getText().toString();
            new android.app.AlertDialog.Builder(ui)
                    .setTitle("终端操作")
                    .setItems(labels, (dialog, index) -> items.get(index).performClick())
                    .setNegativeButton("取消", null)
                    .show();
        });
        LinearLayout compactBar = new LinearLayout(ui);
        compactBar.setGravity(android.view.Gravity.CENTER_VERTICAL);
        compactKeys = new LinearLayout(ui);
        android.widget.Button history = ui.button("↑", () -> cursorKey("A"));
        history.setContentDescription("上一条命令");
        android.widget.Button interrupt = ui.button("Ctrl+C", () -> input("\u0003"));
        for (android.widget.Button key : new android.widget.Button[]{history, interrupt}) {
            key.setSingleLine();
            key.setPadding(0, 0, 0, 0);
            compactKeys.addView(key, new LinearLayout.LayoutParams(ui.dp(52), -2));
        }
        compactBar.addView(compactKeys);
        compactMenu.setContentDescription("终端操作");
        android.widget.Button collapse = ui.button("收起", () -> setSidebarCollapsed(sidebar, expanded, expand, true));
        collapse.setContentDescription("收起终端工具栏");
        for (android.widget.Button option : new android.widget.Button[]{compactMenu, collapse}) {
            option.setPadding(0, 0, 0, 0);
            option.setSingleLine();
            compactBar.addView(option, new LinearLayout.LayoutParams(ui.dp(48), -2));
        }
        expanded.addView(compactBar);
        sidebar.setVisibility(android.view.View.GONE);
        body.addView(sidebar, new LinearLayout.LayoutParams(ui.dp(200), -1));
        panel.addOnLayoutChangeListener((v, l, t, r, b, ol, ot, or, ob) -> {
            boolean compact = b - t < ui.dp(230) && r - l > ui.dp(420);
            if (compact == (body.getOrientation() == LinearLayout.HORIZONTAL)) return;
            body.setOrientation(compact ? LinearLayout.HORIZONTAL : LinearLayout.VERTICAL);
            terminal.setLayoutParams(new LinearLayout.LayoutParams(
                    compact ? 0 : -1, compact ? -1 : 0, 1));
            keys.setVisibility(compact ? android.view.View.GONE : android.view.View.VISIBLE);
            controlKeys.setVisibility(compact || closed ? android.view.View.GONE : android.view.View.VISIBLE);
            actions.setVisibility(compact ? android.view.View.GONE : android.view.View.VISIBLE);
            ((LinearLayout) header.getParent()).removeView(header);
            if (!compact) setSidebarCollapsed(sidebar, expanded, expand, false);
            (compact ? expanded : panel).addView(header, 0, new LinearLayout.LayoutParams(-1, -2));
            sidebar.setVisibility(compact ? android.view.View.VISIBLE : android.view.View.GONE);
        });
    }

    private void setSidebarCollapsed(LinearLayout sidebar, LinearLayout expanded, android.widget.Button expand,
                                     boolean collapsed) {
        expanded.setVisibility(collapsed ? android.view.View.GONE : android.view.View.VISIBLE);
        expand.setVisibility(collapsed ? android.view.View.VISIBLE : android.view.View.GONE);
        LinearLayout.LayoutParams size = (LinearLayout.LayoutParams) sidebar.getLayoutParams();
        size.width = ui.dp(collapsed ? 48 : 200);
        sidebar.setLayoutParams(size);
    }

    // Let xterm process navigation and shortcuts, and the IME handle composed text.
    // Consume printable key events before the IME can commit a second copy.
    private boolean hardwareCharacter(KeyEvent event) {
        if (selected == 0 || (event.getFlags() & KeyEvent.FLAG_SOFT_KEYBOARD) != 0
                || event.isCtrlPressed() || event.isAltPressed() || event.isMetaPressed())
            return false;
        int code = event.getUnicodeChar();
        if (!Character.isValidCodePoint(code) || Character.isISOControl(code)
                || event.getAction() == KeyEvent.ACTION_MULTIPLE) return false;
        if (event.getAction() == KeyEvent.ACTION_DOWN) input(new String(Character.toChars(code)));
        return true;
    }

    private void cursorKey(String cursor) {
        script("cursorKey(" + selected + ", '" + cursor + "')");
    }

    private void extraKeys() {
        String[] labels = {"Home", "End", "Page Up", "Page Down", "Insert", "Delete",
                "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12"};
        String[] sequences = {"H", "F", "[5~", "[6~", "[2~", "[3~", "OP", "OQ", "OR", "OS",
                "[15~", "[17~", "[18~", "[19~", "[20~", "[21~", "[23~", "[24~"};
        new android.app.AlertDialog.Builder(ui)
                .setTitle("更多按键")
                .setItems(labels, (dialog, index) -> {
                    if (index < 2) cursorKey(sequences[index]);
                    else input("\u001b" + sequences[index]);
                })
                .setNegativeButton("取消", null)
                .show();
    }

    private String title(int id) {
        return titles.getOrDefault(id, "会话 " + id);
    }

    private String titleKey(int id) {
        return selectedKey + "|title|" + id;
    }

    private void renameSession(int id) {
        android.widget.EditText name = new android.widget.EditText(ui);
        name.setSingleLine();
        name.setText(title(id));
        name.selectAll();
        new android.app.AlertDialog.Builder(ui)
                .setTitle("重命名会话")
                .setView(name)
                .setPositiveButton("保存", (dialog, which) -> {
                    String value = name.getText().toString().trim();
                    if (closed || !sessions.contains(id) || value.isEmpty()) return;
                    titles.put(id, value);
                    Integer pid = pids.get(id);
                    if (resumable && pid != null && pid != 0) {
                        String key = titleKey(id);
                        preferences.edit().putInt(key + "|pid", pid).putString(key, value).apply();
                    }
                    if (selected == id) sessionPicker.setText(value);
                })
                .setNegativeButton("取消", null)
                .show();
    }

    private void select(int id) {
        if (selected != id && composer != null) composer.dismiss();
        if (selected != id && outputDialog != null) outputDialog.dismiss();
        selected = id;
        if (resumable && !closed) preferences.edit().putInt(selectedKey, id == 0 ? 1 : id).apply();
        sessionPicker.setText(id == 0 ? "新建会话" : title(id));
        if (id != 0) {
            android.content.res.Configuration config = ui.getResources().getConfiguration();
            boolean keyboard = !closed && config.keyboard == android.content.res.Configuration.KEYBOARD_QWERTY
                    && config.hardKeyboardHidden != android.content.res.Configuration.HARDKEYBOARDHIDDEN_YES;
            if (keyboard) terminal.requestFocus();
            script("selectSession(" + id + ", " + keyboard + ")");
        }
    }

    private void pickSession() {
        Integer[] ids = sessions.toArray(new Integer[0]);
        java.util.ArrayList<String> labels = new java.util.ArrayList<>();
        for (int id : ids) {
            String state = closed ? "只读记录" : connectionStates.getOrDefault(id, "正在连接");
            int pid = pids.getOrDefault(id, 0);
            labels.add(title(id) + (id == selected ? " · 当前" : "") + "\n" + state
                    + (pid > 0 ? " · PID " + pid : ""));
        }
        if (!closed && sessions.size() < 8) labels.add("新建会话");
        if (!closed && pids.containsKey(selected)) labels.add("重命名会话");
        if (!closed && selected != 0) labels.add("关闭当前会话");
        new android.app.AlertDialog.Builder(ui)
                .setTitle("终端会话")
                .setItems(
                        labels.toArray(new String[0]),
                        (dialog, index) -> {
                            if (index < ids.length) select(ids[index]);
                            else if (labels.get(index).equals("新建会话")) {
                                if (!started) return;
                                int id = nextId++;
                                sessions.add(id);
                                select(id);
                                open(id);
                            } else if (labels.get(index).equals("重命名会话")) {
                                renameSession(selected);
                            } else {
                                int id = selected;
                                new android.app.AlertDialog.Builder(ui)
                                        .setMessage("结束「" + title(id) + "」中的终端进程？")
                                        .setNegativeButton("取消", null)
                                        .setPositiveButton(
                                                "结束",
                                                (d, w) ->
                                                        send(
                                                                TerminalAction.newBuilder()
                                                                        .setClose(
                                                                                CloseTerminal
                                                                                        .newBuilder()
                                                                                        .setTerminalId(
                                                                                                id))))
                                        .show();
                            }
                        })
                .show();
    }

    private void finished(int id, String message) {
        if (closed || !sessions.remove(id)) return;
        titles.remove(id);
        boolean hadOpened = pids.remove(id) != null;
        connectionStates.remove(id);
        String key = titleKey(id);
        if (hadOpened) preferences.edit().remove(key).remove(key + "|pid").apply();
        script("removeSession(" + id + ")");
        if (id == selected) select(sessions.isEmpty() ? 0 : sessions.iterator().next());
        status.accept(message);
    }

    void input(String text) {
        input(selected, text);
    }

    private void input(int id, String text) {
        if (id == 0) return;
        send(
                TerminalAction.newBuilder()
                        .setData(
                                TerminalData.newBuilder()
                                        .setTerminalId(id)
                                        .setData(ByteString.copyFromUtf8(text))));
    }

    private void send(TerminalAction.Builder action) {
        Wire w = wire;
        if (w == null || closed) return;
        try {
            sender.execute(
                    () -> {
                        try {
                            w.send(Message.newBuilder().setTerminalAction(action).build());
                        } catch (IOException e) {
                            w.close();
                        }
                    });
        } catch (RejectedExecutionException ignored) {
        }
    }

    public void connected(Wire stream, PeerInfo info) {
        wire = stream;
        ui.runOnUiThread(this::startWhenReady);
    }

    private void startWhenReady() {
        if (closed || started || !loaded || wire == null) return;
        started = true;
        open(selected);
    }

    private void open(int id) {
        send(
                TerminalAction.newBuilder()
                        .setOpen(
                                OpenTerminal.newBuilder()
                                        .setTerminalId(id)
                                        .setRows(rows)
                                        .setCols(cols)));
    }

    private void script(String command) {
        if (loaded && !destroyed) terminal.evaluateJavascript(command, null);
    }

    public void handle(Message msg) throws IOException {
        TerminalResponse res = msg.getTerminalResponse();
        if (res.hasData()) {
            TerminalData data = res.getData();
            String encoded =
                    Base64.getEncoder()
                            .encodeToString(ToolData.decode(data.getData(), data.getCompressed()));
            int id = data.getTerminalId();
            boolean replay = pendingReplay.remove(id);
            ui.runOnUiThread(() -> script("output(" + id + ",'" + encoded + "'," + replay + ")"));
        } else if (res.hasError()) {
            status.accept(res.getError().getMessage());
        } else if (res.hasOpened() && !res.getOpened().getSuccess()) {
            ui.runOnUiThread(() -> {
                if (destroyed) return;
                String reason = res.getOpened().getMessage();
                openResult.accept(reason.isEmpty() ? "主机未能打开终端" : reason);
                finished(res.getOpened().getTerminalId(), reason);
            });
        } else if (res.hasOpened()) {
            TerminalOpened opened = res.getOpened();
            if (opened.getReplayTerminalOutput()) pendingReplay.add(opened.getTerminalId());
            ui.runOnUiThread(() -> {
                if (destroyed) return;
                openResult.accept(null);
                resumable = opened.getServiceId().startsWith("mdterm1-");
                int openedId = opened.getTerminalId();
                pids.put(openedId, opened.getPid());
                String state = "已连接";
                if (opened.getReplayTerminalOutput() || opened.getMessage().startsWith("Reconnected to existing terminal"))
                    state = "已接回原进程";
                else if (opened.getMessage().startsWith("Terminal opened"))
                    state = "新建进程";
                connectionStates.put(openedId, state);
                String key = titleKey(openedId);
                if (resumable && opened.getPid() != 0 && opened.getPid() == preferences.getInt(key + "|pid", 0)) {
                    String saved = preferences.getString(key, null);
                    if (saved != null) titles.put(openedId, saved);
                } else {
                    preferences.edit().remove(key).remove(key + "|pid").apply();
                }
                if (selected == openedId) sessionPicker.setText(title(openedId));
                if (disconnect != null) disconnect.setText(resumable ? "保留会话并断开" : "断开");
                if (resumable && selected == opened.getTerminalId())
                    preferences.edit().putInt(selectedKey, selected).apply();
                else if (!resumable) preferences.edit().remove(selectedKey).apply();
                for (int id : opened.getPersistentSessionsList()) {
                    if (id < 1 || id == Integer.MAX_VALUE || sessions.size() >= 8 || !sessions.add(id)) continue;
                    nextId = Math.max(nextId, id + 1);
                    script("ensureSession(" + id + ")");
                    open(id);
                }
            });
        } else if (res.hasClosed()) {
            ui.runOnUiThread(
                    () ->
                            finished(
                                    res.getClosed().getTerminalId(),
                                    "会话 "
                                            + res.getClosed().getTerminalId()
                                            + " 已退出 · "
                                            + res.getClosed().getExitCode()));
        }
    }

    public void close() {
        closed = true;
        sender.shutdownNow();
    }

    void showTranscript(LinearLayout actions, Runnable reconnect, Runnable dismiss) {
        if (composer != null) composer.dismiss();
        if (loaded) terminal.evaluateJavascript("freezeSessions()", null);
        keys.removeAllViews();
        if (compactKeys != null) compactKeys.setVisibility(android.view.View.GONE);
        controlKeys.removeAllViews();
        controlKeys.setVisibility(android.view.View.GONE);
        addToolbarButton(sessionPicker);
        sessionPicker.setEnabled(!sessions.isEmpty());
        addToolbarButton(ui.button("复制输出", this::showOutput));
        addToolbarButton(ui.button("字号", this::chooseFontSize));
        actions.removeAllViews();
        actions.addView(ui.button(resumable ? "重新连接终端" : "新建终端连接", reconnect), new LinearLayout.LayoutParams(0, -2, 1));
        actions.addView(ui.button("关闭", dismiss), new LinearLayout.LayoutParams(0, -2, 1));
    }

    void destroy() {
        if (destroyed) return;
        destroyed = true;
        if (fontDialog != null) fontDialog.dismiss();
        if (outputDialog != null) outputDialog.dismiss();
        if (composer != null) composer.dismiss();
        if (terminal.getParent() instanceof android.view.ViewGroup)
            ((android.view.ViewGroup) terminal.getParent()).removeView(terminal);
        terminal.removeJavascriptInterface("Phone");
        terminal.destroy();
    }
}
