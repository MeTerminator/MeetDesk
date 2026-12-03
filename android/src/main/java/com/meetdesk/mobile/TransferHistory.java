package com.meetdesk.mobile;

import android.widget.*;
import android.content.Context;
import android.content.ContentResolver;
import android.database.Cursor;
import android.net.Uri;
import android.provider.DocumentsContract;
import android.provider.MediaStore;
import android.provider.OpenableColumns;
import android.view.LayoutInflater;
import android.view.View;
import android.view.ViewGroup;
import android.content.SharedPreferences;
import android.text.format.Formatter;

import org.json.*;

import java.text.DateFormat;
import java.util.Date;
import java.util.Locale;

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

    String recordReceived(String remoteName, long size, Uri file, Uri grant) {
        ContentResolver resolver = context.getContentResolver();
        String name = remoteName;
        String folder = "";
        boolean mediaFile = android.os.Build.VERSION.SDK_INT >= 29
                && MediaStore.AUTHORITY.equals(file.getAuthority());
        String[] columns = mediaFile
                ? new String[]{OpenableColumns.DISPLAY_NAME, MediaStore.MediaColumns.RELATIVE_PATH}
                : new String[]{OpenableColumns.DISPLAY_NAME};
        try (Cursor cursor = resolver.query(file, columns, null, null, null)) {
            if (cursor != null && cursor.moveToFirst()) {
                if (!cursor.isNull(0)) name = cursor.getString(0);
                if (mediaFile && cursor.getColumnCount() > 1 && !cursor.isNull(1)) folder = cursor.getString(1);
            }
        } catch (RuntimeException ignored) {
            // The provider may finish writing before its metadata is available.
        }
        if (folder.isEmpty() && grant != null && !file.equals(grant) && DocumentsContract.isTreeUri(grant)) {
            try {
                Uri parent = DocumentsContract.buildDocumentUriUsingTree(grant, DocumentsContract.getTreeDocumentId(grant));
                try (Cursor cursor = resolver.query(parent, new String[]{OpenableColumns.DISPLAY_NAME}, null, null, null)) {
                    if (cursor != null && cursor.moveToFirst() && !cursor.isNull(0)) folder = cursor.getString(0);
                }
            } catch (RuntimeException ignored) {
                // A provider can grant write access without exposing the folder name.
            }
        }
        try {
            if (grant != null) resolver.takePersistableUriPermission(grant,
                    android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION);
        } catch (SecurityException ignored) {
            // Some providers only grant access for the current task.
        }
        record(false, name, size, file.toString(), folder);
        return name;
    }

    void recordSent(String name, long size, String directory) {
        record(true, name, size, directory, "");
    }

    private void record(boolean sent, String name, long size, String location, String folder) {
        synchronized (TransferHistory.class) {
            JSONArray previous = read(), next = new JSONArray();
            JSONArray item = new JSONArray().put(sent).put(name).put(size).put(System.currentTimeMillis());
            if (location != null) item.put(location);
            if (!folder.isEmpty()) item.put(folder);
            next.put(item);
            for (int i = 0; i < Math.min(99, previous.length()); i++) next.put(previous.opt(i));
            prefs.edit().putString(key, next.toString()).apply();
        }
    }

    void watchCounts(View owner, java.util.function.BiConsumer<Integer, Integer> counts) {
        watch(owner, () -> {
            JSONArray log = read();
            int uploads = 0, downloads = 0;
            for (int i = 0; i < log.length(); i++) {
                JSONArray entry = log.optJSONArray(i);
                if (entry == null) continue;
                if (entry.optBoolean(0)) uploads++;
                else downloads++;
            }
            counts.accept(uploads, downloads);
        });
    }

    private void watch(View view, Runnable refresh) {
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
        view.addOnAttachStateChangeListener(binding);
        if (view.isAttachedToWindow()) binding.onViewAttachedToWindow(view);
    }

    static final class Position {
        final boolean sent;
        final String query;
        final int row, offset;

        Position(boolean sent, SearchView search, ListView list) {
            this.sent = sent;
            query = search.getQuery().toString();
            row = list.getFirstVisiblePosition();
            offset = list.getChildCount() == 0 ? 0 : list.getChildAt(0).getTop();
        }
    }

    interface OpenRecord {
        void open(String file, String name, Position position);
    }

    private static String searchablePath(String value) {
        return value.replace('\\', '/').toLowerCase(Locale.ROOT);
    }

    java.util.function.Supplier<Position> show(LinearLayout page, boolean sent, Position restore, OpenRecord open) {
        DateFormat date = DateFormat.getDateTimeInstance();
        ArrayAdapter<JSONArray> rows = new ArrayAdapter<JSONArray>(context, R.layout.transfer_history_row) {
            @Override public View getView(int position, View view, ViewGroup parent) {
                if (view == null) view = LayoutInflater.from(context).inflate(R.layout.transfer_history_row, parent, false);
                JSONArray entry = getItem(position);
                TextView name = view.findViewById(android.R.id.text1);
                name.setText(entry.optString(1));
                TextView details = view.findViewById(android.R.id.text2);
                details.setText(Formatter.formatShortFileSize(context, entry.optLong(2))
                        + " · " + date.format(new Date(entry.optLong(3))));
                String folder = entry.optString(sent ? 4 : 5);
                TextView path = view.findViewById(R.id.history_folder);
                path.setVisibility(folder.isEmpty() ? View.GONE : View.VISIBLE);
                path.setText(folder.isEmpty() ? "" : (sent ? "电脑目录 · " : "保存位置 · ") + folder);
                return view;
            }
        };
        SearchView search = new SearchView(context);
        search.setIconifiedByDefault(false);
        search.setQueryHint("按文件名或路径筛选");
        page.setFocusableInTouchMode(true);
        page.requestFocus();
        LinearLayout picker = new LinearLayout(context);
        picker.setOrientation(LinearLayout.VERTICAL);
        page.addView(picker, new LinearLayout.LayoutParams(-1, 0, 1));
        picker.addView(search);
        if (restore != null) search.setQuery(restore.query, false);
        TextView empty = new TextView(context);
        FrameLayout results = new FrameLayout(context);
        picker.addView(results, new LinearLayout.LayoutParams(-1, 0, 1));
        ListView list = new ListView(context);
        list.setAdapter(rows);
        results.addView(list);
        results.addView(empty, new FrameLayout.LayoutParams(-1, -2));
        FileFilterLayout.arrange(picker, search, results, page.getChildAt(0));
        list.setEmptyView(empty);
        java.util.function.Supplier<Position> positionNow = () -> new Position(sent, search, list);
        list.setOnItemClickListener((parent, view, position, id) -> {
            JSONArray record = rows.getItem(position);
            String file = record.optString(4);
            if (file.isEmpty()) Toast.makeText(context, "此记录未保存文件位置", Toast.LENGTH_SHORT).show();
            else {
                context.getSystemService(android.view.inputmethod.InputMethodManager.class)
                        .hideSoftInputFromWindow(search.getWindowToken(), 0);
                open.open(file, record.optString(1), positionNow.get());
            }
        });
        Runnable refresh = () -> {
            String query = searchablePath(search.getQuery().toString().trim());
            int total = 0;
            rows.setNotifyOnChange(false);
            rows.clear();
            JSONArray log = read();
            for (int i = 0; i < log.length(); i++) {
                JSONArray entry = log.optJSONArray(i);
                if (entry == null || entry.optBoolean(0) != sent) continue;
                total++;
                String name = entry.optString(1);
                String folder = entry.optString(sent ? 4 : 5);
                String path = searchablePath(folder);
                if (!path.isEmpty() && !path.endsWith("/")) path += "/";
                if ((path + searchablePath(name)).contains(query)) rows.add(entry);
            }
            search.setVisibility(total == 0 && query.isEmpty() ? View.GONE : View.VISIBLE);
            empty.setText(total == 0 ? "暂无传输记录" : "没有匹配的传输记录");
            rows.notifyDataSetChanged();
        };
        search.setOnQueryTextListener(new SearchView.OnQueryTextListener() {
            public boolean onQueryTextChange(String text) {
                refresh.run();
                list.setSelection(0);
                return true;
            }

            public boolean onQueryTextSubmit(String text) {
                search.clearFocus();
                return true;
            }
        });
        boolean[] restored = {false};
        watch(list, () -> {
            refresh.run();
            if (restore != null && !restored[0]) {
                list.setSelectionFromTop(restore.row, restore.offset);
                restored[0] = true;
            }
        });
        return positionNow;
    }
}
