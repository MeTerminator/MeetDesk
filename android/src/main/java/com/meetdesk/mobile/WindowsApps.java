package com.meetdesk.mobile;

import android.app.AlertDialog;
import android.app.Dialog;
import android.content.SharedPreferences;
import android.os.Handler;
import android.os.Looper;
import android.text.Editable;
import android.text.TextWatcher;
import android.view.View;
import android.widget.ArrayAdapter;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ListView;
import android.widget.Toast;

import hbb.MessageOuterClass.*;

import org.json.*;

import java.io.IOException;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

/** Windows Shell applications pinned for one signed-in account and host. */
final class WindowsApps {
    private final MainActivity ui;
    private final SharedPreferences prefs;
    private final String key;
    private final LinkedHashMap<String, String> pins = new LinkedHashMap<>();

    WindowsApps(MainActivity ui, SharedPreferences prefs, String key) {
        this.ui = ui;
        this.prefs = prefs;
        this.key = "windows-apps:" + key;
        try {
            readApps(new JSONArray(prefs.getString(this.key, "[]")), pins);
        } catch (JSONException ignored) {
        }
    }

    private AlertDialog sessionQuery;
    private boolean listing;

    void openInSession(DesktopSession session) {
        requestInSession(session, "list", null);
    }

    private void requestInSession(DesktopSession session, String request, String name) {
        if (sessionQuery != null && sessionQuery.isShowing()) return;
        boolean list = name == null;
        AlertDialog loading = new AlertDialog.Builder(ui)
                .setTitle("启动 Windows 应用")
                .setMessage(list ? "正在读取主机开始菜单…" : "正在启动 " + name + "…")
                .setNegativeButton(list ? "取消" : "返回桌面", null).create();
        Handler main = new Handler(Looper.getMainLooper());
        Runnable timeout = () -> {
            if (loading.isShowing()) {
                loading.dismiss();
                Toast.makeText(ui, list ? "主机未返回应用目录，请重试" : "主机未确认启动 " + name,
                        Toast.LENGTH_LONG).show();
            }
        };
        listing = list;
        sessionQuery = loading;
        long ticket = session.startMenuRequest(request);
        loading.setOnDismissListener(d -> {
            session.cancelStartMenu(ticket);
            main.removeCallbacks(timeout);
            if (sessionQuery == loading) sessionQuery = null;
        });
        loading.show();
        ui.trackDesktopDialog(loading);
        main.postDelayed(timeout, StartMenuRequests.TIMEOUT_MS);
    }

    void sessionReply(String reply, DesktopSession session) {
        try {
            JSONObject result = new JSONObject(reply);
            if (result.has("error")) {
                if (sessionQuery != null) sessionQuery.dismiss();
                Toast.makeText(ui, result.getString("error"), Toast.LENGTH_LONG).show();
            } else if (sessionQuery == null || !sessionQuery.isShowing()) {
                return;
            } else if (!listing && result.optBoolean("launched")) {
                sessionQuery.dismiss();
            } else if (listing && result.has("apps")) {
                LinkedHashMap<String, String> apps = new LinkedHashMap<>();
                readApps(result.getJSONArray("apps"), apps);
                LinkedHashMap<String, String> ordered = new LinkedHashMap<>();
                for (String id : pins.keySet())
                    if (apps.containsKey(id)) ordered.put(id, apps.get(id));
                ordered.putAll(apps);
                sessionQuery.dismiss();
                choose(ordered, null, null, session);
            }
        } catch (JSONException e) {
            if (sessionQuery != null && sessionQuery.isShowing()) {
                sessionQuery.dismiss();
                Toast.makeText(ui, "无法读取主机回复", Toast.LENGTH_LONG).show();
            }
        }
    }

    Map<String, String> pinned() {
        return pins;
    }

    private static void readApps(JSONArray array, Map<String, String> into) throws JSONException {
        for (int i = 0; i < array.length(); i++) {
            JSONObject item = array.getJSONObject(i);
            String id = item.getString("id"), name = item.getString("name");
            if (id.matches("[0-9a-f]{64}") && !name.isEmpty()) into.put(id, name);
        }
    }

    void edit(Account account, String device, Dialog details, Runnable render) {
        AlertDialog loading =
                new AlertDialog.Builder(ui)
                        .setTitle("Windows 应用")
                        .setMessage("正在读取主机开始菜单…")
                        .setNegativeButton("取消", null)
                        .create();
        Handler main = new Handler(Looper.getMainLooper());
        Runnable timeout =
                () -> {
                    if (loading.isShowing()) {
                        loading.dismiss();
                        if (details.isShowing())
                            Toast.makeText(ui, "主机未返回应用目录，请重试", Toast.LENGTH_LONG).show();
                    }
                };
        DesktopSession.Tool query =
                new DesktopSession.Tool() {
                    public void connected(Wire wire, PeerInfo info) throws Exception {
                        if (!info.getMeetdeskStartMenuSupported())
                            throw new IOException("此主机版本未提供应用目录");
                        wire.send(request("list"));
                    }

                    public void handle(Message ignored) {}

                    public void secureDesktop() throws IOException {
                        throw new IOException(StartMenuRequests.SECURE);
                    }

                    public void close() {}
                };
        DesktopSession session =
                new DesktopSession(
                        account,
                        device,
                        "control",
                        query,
                        new DesktopSession.Listener() {
                            public void display(int w, int h) {}

                            public void status(String text) {}

                            public void startMenu(String reply) {
                                main.post(
                                        () -> {
                                            if (!loading.isShowing() || !details.isShowing())
                                                return;
                                            loading.dismiss();
                                            try {
                                                JSONObject result = new JSONObject(reply);
                                                LinkedHashMap<String, String> apps =
                                                        new LinkedHashMap<>();
                                                readApps(result.getJSONArray("apps"), apps);
                                                choose(apps, details, render, null);
                                            } catch (JSONException e) {
                                                Toast.makeText(ui, "无法读取主机应用目录", Toast.LENGTH_LONG)
                                                        .show();
                                            }
                                        });
                            }

                            public void ended(String reason) {
                                main.post(
                                        () -> {
                                            if (loading.isShowing()) {
                                                loading.dismiss();
                                                if (details.isShowing())
                                                    Toast.makeText(ui, reason, Toast.LENGTH_LONG)
                                                            .show();
                                            }
                                        });
                            }
                        });
        View owner = details.getWindow().getDecorView();
        View.OnAttachStateChangeListener lifecycle = dismissWithOwner(loading);
        owner.addOnAttachStateChangeListener(lifecycle);
        loading.setOnDismissListener(
                d -> {
                    owner.removeOnAttachStateChangeListener(lifecycle);
                    main.removeCallbacks(timeout);
                    session.close();
                });
        loading.show();
        main.postDelayed(timeout, StartMenuRequests.TIMEOUT_MS);
        session.start(null);
    }

    static Message request(String value) {
        return Message.newBuilder()
                .setMisc(Misc.newBuilder().setMeetdeskStartMenuRequest(value))
                .build();
    }

    static View.OnAttachStateChangeListener dismissWithOwner(Dialog dialog) {
        return new View.OnAttachStateChangeListener() {
            public void onViewAttachedToWindow(View view) {}

            public void onViewDetachedFromWindow(View view) {
                dialog.dismiss();
            }
        };
    }

    private void choose(LinkedHashMap<String, String> apps, Dialog details, Runnable render, DesktopSession session) {
        if (session == null) {
            for (Map.Entry<String, String> old : pins.entrySet())
                apps.putIfAbsent(old.getKey(), old.getValue());
        }
        Set<String> selected = new HashSet<>(pins.keySet());
        LinearLayout panel = new LinearLayout(ui);
        panel.setOrientation(LinearLayout.VERTICAL);
        EditText search = new EditText(ui);
        search.setSingleLine(true);
        search.setHint("搜索主机应用");
        panel.setFocusableInTouchMode(true);
        panel.addView(search);
        ListView list = new ListView(ui);
        if (session == null) list.setChoiceMode(ListView.CHOICE_MODE_MULTIPLE);
        panel.addView(list, new LinearLayout.LayoutParams(-1, 0, 1));
        ArrayList<String> visible = new ArrayList<>();
        Runnable filter =
                () -> {
                    String term = search.getText().toString().trim().toLowerCase(Locale.ROOT);
                    visible.clear();
                    ArrayList<String> labels = new ArrayList<>();
                    for (Map.Entry<String, String> item : apps.entrySet()) {
                        if (item.getValue().toLowerCase(Locale.ROOT).contains(term)) {
                            visible.add(item.getKey());
                            labels.add(item.getValue());
                        }
                    }
                    list.clearChoices();
                    list.setAdapter(
                            new ArrayAdapter<>(
                                    ui, session == null ? android.R.layout.simple_list_item_multiple_choice
                                            : android.R.layout.simple_list_item_1, labels));
                    if (session == null) {
                        for (int i = 0; i < visible.size(); i++)
                            list.setItemChecked(i, selected.contains(visible.get(i)));
                    }
                };
        search.addTextChangedListener(
                new TextWatcher() {
                    public void beforeTextChanged(
                            CharSequence s, int start, int count, int after) {}

                    public void onTextChanged(CharSequence s, int start, int before, int count) {
                        filter.run();
                    }

                    public void afterTextChanged(Editable text) {}
                });
        filter.run();
        AlertDialog.Builder builder = new AlertDialog.Builder(ui)
                .setTitle(session == null ? "固定 Windows 应用" : "启动 Windows 应用")
                .setView(panel).setNegativeButton("取消", null);
        if (session != null) {
            android.widget.TextView empty = new android.widget.TextView(ui);
            empty.setText("没有匹配的应用");
            empty.setGravity(android.view.Gravity.CENTER);
            panel.addView(empty, new LinearLayout.LayoutParams(-1, 0, 1));
            list.setEmptyView(empty);
            AlertDialog picker = builder.create();
            list.setOnItemClickListener((parent, row, index, rowId) -> {
                String id = visible.get(index);
                picker.dismiss();
                requestInSession(session, id, apps.get(id));
            });
            ui.showToolDialog(picker);
            ui.trackDesktopDialog(picker);
            return;
        }
        list.setOnItemClickListener(
                (parent, row, index, rowId) -> {
                    String id = visible.get(index);
                    if (list.isItemChecked(index)) selected.add(id);
                    else selected.remove(id);
                });
        AlertDialog picker = builder
                        .setPositiveButton(
                                "保存",
                                (dialog, which) -> {
                                    JSONArray saved = new JSONArray();
                                    pins.clear();
                                    for (Map.Entry<String, String> app : apps.entrySet()) {
                                        if (!selected.contains(app.getKey())) continue;
                                        pins.put(app.getKey(), app.getValue());
                                        HashMap<String, String> entry = new HashMap<>();
                                        entry.put("id", app.getKey());
                                        entry.put("name", app.getValue());
                                        saved.put(new JSONObject(entry));
                                    }
                                    prefs.edit().putString(key, saved.toString()).apply();
                                    render.run();
                                })
                        .create();
        View owner = details.getWindow().getDecorView();
        View.OnAttachStateChangeListener lifecycle = dismissWithOwner(picker);
        owner.addOnAttachStateChangeListener(lifecycle);
        picker.setOnDismissListener(d -> owner.removeOnAttachStateChangeListener(lifecycle));
        ui.showToolDialog(picker);
    }
}
