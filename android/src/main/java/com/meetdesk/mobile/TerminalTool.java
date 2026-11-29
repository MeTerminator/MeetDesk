package com.meetdesk.mobile;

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
    private final ExecutorService sender = Executors.newSingleThreadExecutor();
    private volatile Wire wire;
    private volatile int cols = 80, rows = 24;
    private static final String PAGE = "file:///android_asset/terminal/index.html";
    private volatile boolean closed;
    private boolean loaded;
    private final java.util.ArrayDeque<String> pending = new java.util.ArrayDeque<>();

    TerminalTool(MainActivity ui, LinearLayout body) {
        this.ui = ui;
        terminal = new WebView(ui);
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
                        while (!pending.isEmpty()) output(pending.removeFirst());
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
                    public void input(String text) {
                        TerminalTool.this.input(text);
                    }

                    @JavascriptInterface
                    public void resize(int c, int r) {
                        cols = Math.max(10, Math.min(c, 500));
                        rows = Math.max(2, Math.min(r, 300));
                        send(
                                TerminalAction.newBuilder()
                                        .setResize(
                                                ResizeTerminal.newBuilder()
                                                        .setTerminalId(1)
                                                        .setRows(rows)
                                                        .setCols(cols)));
                    }
                },
                "Phone");
        body.addView(terminal, new LinearLayout.LayoutParams(-1, 0, 1));
        terminal.loadUrl(PAGE);
        LinearLayout keys = new LinearLayout(ui);
        body.addView(keys);
        keys.addView(
                ui.button(
                        "输入行",
                        () -> {
                            android.widget.EditText line = new android.widget.EditText(ui);
                            line.setSingleLine();
                            new android.app.AlertDialog.Builder(ui)
                                    .setTitle("终端输入")
                                    .setView(line)
                                    .setPositiveButton(
                                            "发送",
                                            (dialog, which) ->
                                                    input(line.getText().toString() + "\r"))
                                    .setNegativeButton("取消", null)
                                    .show();
                        }));
        keys.addView(ui.button("Esc", () -> input("\u001b")));
        keys.addView(ui.button("Tab", () -> input("\t")));
        keys.addView(ui.button("Ctrl+C", () -> input("\u0003")));
    }

    void input(String text) {
        send(
                TerminalAction.newBuilder()
                        .setData(
                                TerminalData.newBuilder()
                                        .setTerminalId(1)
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
        send(
                TerminalAction.newBuilder()
                        .setOpen(
                                OpenTerminal.newBuilder()
                                        .setTerminalId(1)
                                        .setRows(rows)
                                        .setCols(cols)));
    }

    private void output(String encoded) {
        if (closed) return;
        if (loaded) terminal.evaluateJavascript("output('" + encoded + "')", null);
        else {
            if (pending.size() == 64) pending.removeFirst();
            pending.addLast(encoded);
        }
    }

    public void handle(Message msg) throws IOException {
        TerminalResponse res = msg.getTerminalResponse();
        if (res.hasData()) {
            TerminalData data = res.getData();
            String encoded =
                    Base64.getEncoder()
                            .encodeToString(ToolData.decode(data.getData(), data.getCompressed()));
            ui.runOnUiThread(() -> output(encoded));
        } else if (res.hasError()) throw new IOException(res.getError().getMessage());
        else if (res.hasOpened() && !res.getOpened().getSuccess())
            throw new IOException(res.getOpened().getMessage());
        else if (res.hasClosed()) throw new IOException("终端已退出 · " + res.getClosed().getExitCode());
    }

    public void close() {
        closed = true;
        sender.shutdownNow();
        ui.runOnUiThread(
                () -> {
                    if (terminal.getParent() instanceof android.view.ViewGroup)
                        ((android.view.ViewGroup) terminal.getParent()).removeView(terminal);
                    terminal.removeJavascriptInterface("Phone");
                    terminal.destroy();
                });
    }
}
