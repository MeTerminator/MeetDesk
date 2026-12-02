package com.meetdesk.mobile;

import android.widget.*;

import hbb.MessageOuterClass.*;

import java.io.IOException;

final class TunnelTool implements DesktopSession.Tool {
    private final MainActivity ui;
    private final LinearLayout entries;
    private final Button add;
    private final java.util.function.Consumer<String> status;
    private DesktopSession parent;
    private String path;
    private org.json.JSONObject grant;
    private final java.util.Set<DesktopSession> mappings = new java.util.HashSet<>();

    TunnelTool(MainActivity ui, LinearLayout body, java.util.function.Consumer<String> status) {
        this.status = status;
        this.ui = ui;
        EditText local = field(body, "本机监听端口（0 表示自动）", "0", 2);
        EditText host = field(body, "远端目标主机", "localhost", 1);
        EditText port = field(body, "远端目标端口", "", 2);
        add =
                ui.button(
                        "添加映射",
                        () -> {
                            try {
                                int p = Integer.parseInt(port.getText().toString());
                                int l = Integer.parseInt(local.getText().toString());
                                String addr = host.getText().toString().trim();
                                if (p <= 0 || p > 65535 || l < 0 || l > 65535 || addr.isEmpty())
                                    throw new IllegalArgumentException();
                                addEntry(l, addr, p);
                            } catch (Exception e) {
                                status.accept("端口无效或监听失败");
                            }
                        });
        add.setEnabled(false);
        body.addView(add);
        ScrollView scroll = new ScrollView(ui);
        body.addView(scroll);
        entries = new LinearLayout(ui);
        entries.setOrientation(LinearLayout.VERTICAL);
        scroll.addView(entries);
    }

    private EditText field(LinearLayout body, String hint, String value, int type) {
        EditText field = new EditText(ui);
        field.setSingleLine();
        field.setInputType(type);
        field.setHint(hint);
        field.setText(value);
        body.addView(field);
        return field;
    }

    void authorized(DesktopSession parent, String path, org.json.JSONObject grant) {
        ui.runOnUiThread(
                () -> {
                    this.parent = parent;
                    this.path = path;
                    this.grant = grant;
                    add.setEnabled(true);
                    status.accept("选择远端目标后添加映射");
                });
    }

    private void addEntry(int local, String host, int port) {
        if (mappings.size() >= 16) {
            status.accept("最多可添加 16 个映射");
            return;
        }
        Button remove = ui.button("正在连接 " + host + ":" + port, () -> {});
        entries.addView(remove);
        PortForward target =
                PortForward.newBuilder().setHost(host).setPort(port).setMultiplex(true).build();
        DesktopSession.Tool handler =
                new DesktopSession.Tool() {
                    Channels channels;

                    public void connected(Wire wire, PeerInfo info) throws IOException {
                        if (!info.getFeatures().getPortForwardMux())
                            throw new IOException("远端不支持端口映射");
                        channels = new Channels(wire, null, status);
                        int bound = channels.map(local, host, port);
                        ui.runOnUiThread(
                                () ->
                                        remove.setText(
                                                "127.0.0.1:"
                                                        + bound
                                                        + " → "
                                                        + host
                                                        + ":"
                                                        + port
                                                        + "　移除"));
                    }

                    public void handle(Message msg) throws IOException {
                        if (msg.hasPortForwardChannel())
                            channels.handle(msg.getPortForwardChannel());
                    }

                    public void close() {
                        if (channels != null) channels.close();
                    }
                };
        DesktopSession child =
                parent.mapping(
                        path,
                        grant,
                        target,
                        handler,
                        new DesktopSession.Listener() {
                            public void display(int w, int h) {}

                            public void status(String s) {
                                status.accept(s);
                            }

                            public void ended(String s) {
                                ui.runOnUiThread(
                                        () -> {
                                            mappings.remove(remove.getTag());
                                            entries.removeView(remove);
                                            if (s != null) status.accept(s);
                                        });
                            }
                        });
        mappings.add(child);
        remove.setTag(child);
        remove.setOnClickListener(v -> child.close());
    }

    public void connected(Wire wire, PeerInfo info) {}

    public void handle(Message msg) {}

    public void close() {
        ui.runOnUiThread(
                () -> {
                    add.setEnabled(false);
                    for (DesktopSession child : mappings) child.close();
                });
    }
}
