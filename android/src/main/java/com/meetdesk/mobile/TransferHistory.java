package com.meetdesk.mobile;

import android.widget.*;
import android.content.Context;
import android.content.SharedPreferences;
import android.text.format.Formatter;

import org.json.*;

import java.text.DateFormat;
import java.util.Date;

final class TransferHistory {
    final String key;
    private final SharedPreferences prefs;
    private final Context context;

    TransferHistory(Context context, String key) {
        this.context = context;
        this.key = key;
        prefs = context.getSharedPreferences("transfer-history", Context.MODE_PRIVATE);
    }

    private JSONArray read() {
        try {
            return new JSONArray(prefs.getString(key, "[]"));
        } catch (JSONException invalid) {
            return new JSONArray();
        }
    }

    void recordReceived(String remoteName, long size, android.net.Uri file, android.net.Uri grant) {
        String name = remoteName;
        try (android.database.Cursor cursor = context.getContentResolver().query(file,
                new String[] {android.provider.OpenableColumns.DISPLAY_NAME}, null, null, null)) {
            if (cursor != null && cursor.moveToFirst() && !cursor.isNull(0)) name = cursor.getString(0);
        } catch (RuntimeException ignored) {
            // The provider can finish writing before its metadata is available.
        }
        try {
            if (grant != null) context.getContentResolver().takePersistableUriPermission(grant,
                    android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION);
        } catch (SecurityException ignored) {
            // Some providers only grant access for the current task.
        }
        record(false, name, size, file.toString());
    }

    void recordSent(String name, long size, String directory) {
        record(true, name, size, directory);
    }

    private void record(boolean sent, String name, long size, String location) {
        synchronized (TransferHistory.class) {
            JSONArray previous = read(), next = new JSONArray();
            JSONArray item = new JSONArray().put(sent).put(name).put(size).put(System.currentTimeMillis());
            if (location != null) item.put(location);
            next.put(item);
            for (int i = 0; i < Math.min(99, previous.length()); i++) next.put(previous.opt(i));
            prefs.edit().putString(key, next.toString()).apply();
        }
    }

    void bindCounts(android.widget.Button sent, android.widget.Button received) {
        Runnable refresh = () -> {
            JSONArray log = read();
            int uploads = 0, downloads = 0;
            for (int i = 0; i < log.length(); i++) {
                JSONArray entry = log.optJSONArray(i);
                if (entry == null) continue;
                if (entry.optBoolean(0)) uploads++;
                else downloads++;
            }
            sent.setText("已发送 · " + uploads);
            received.setText("已接收 · " + downloads);
        };
        SharedPreferences.OnSharedPreferenceChangeListener listener = (store, changed) -> {
            if (key.equals(changed)) refresh.run();
        };
        android.view.View.OnAttachStateChangeListener binding = new android.view.View.OnAttachStateChangeListener() {
            public void onViewAttachedToWindow(android.view.View view) {
                prefs.registerOnSharedPreferenceChangeListener(listener);
                refresh.run();
            }
            public void onViewDetachedFromWindow(android.view.View view) {
                prefs.unregisterOnSharedPreferenceChangeListener(listener);
            }
        };
        sent.addOnAttachStateChangeListener(binding);
        if (sent.isAttachedToWindow()) binding.onViewAttachedToWindow(sent);
    }

    void show(LinearLayout page, boolean sent, java.util.function.BiConsumer<String, String> open) {
        JSONArray log = read();
        java.util.ArrayList<String> rows = new java.util.ArrayList<>();
        java.util.ArrayList<JSONArray> records = new java.util.ArrayList<>();
        for (int i = 0; i < log.length(); i++) {
            JSONArray entry = log.optJSONArray(i);
            if (entry == null || entry.optBoolean(0) != sent) continue;
            String location = entry.optString(4);
            records.add(entry);
            rows.add(
                    entry.optString(1)
                            + "\n"
                            + Formatter.formatShortFileSize(context, entry.optLong(2))
                            + " · "
                            + DateFormat.getDateTimeInstance().format(new Date(entry.optLong(3)))
                            + (sent && !location.isEmpty() ? "\n" + location : ""));
        }
        if (rows.isEmpty()) {
            TextView empty = new TextView(context);
            empty.setText("暂无传输记录");
            page.addView(empty);
            return;
        }
        ListView list = new ListView(context);
        list.setAdapter(new ArrayAdapter<>(context, android.R.layout.simple_list_item_1, rows));
        page.addView(list, new LinearLayout.LayoutParams(-1, 0, 1));
        list.setOnItemClickListener((parent, view, position, id) -> {
            JSONArray record = records.get(position);
            String file = record.optString(4);
            if (file.isEmpty()) android.widget.Toast.makeText(context, "此记录未保存文件位置",
                    android.widget.Toast.LENGTH_SHORT).show();
            else open.accept(file, record.optString(1));
        });
    }
}
