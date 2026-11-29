package com.meetdesk.mobile;

import android.app.AlertDialog;
import android.database.Cursor;
import android.net.Uri;
import android.provider.OpenableColumns;
import android.widget.*;

import com.google.protobuf.ByteString;

import hbb.MessageOuterClass.*;

import java.io.*;
import java.util.*;
import java.util.concurrent.*;

final class FilesTool implements DesktopSession.Tool {
    private final MainActivity ui;
    private final LinearLayout entries;
    private final EditText path;
    private final ExecutorService files = Executors.newSingleThreadExecutor();
    private volatile Wire wire;
    private String directory = "", separator = "/";
    private volatile Transfer job;
    private volatile boolean closed;
    private final java.util.concurrent.atomic.AtomicInteger next =
            new java.util.concurrent.atomic.AtomicInteger();

    private static final class Transfer {
        final int id;
        final String name;
        final boolean upload;
        File temp;
        OutputStream out;
        long size, received;
        boolean sending;

        Transfer(int id, String name, boolean upload) {
            this.id = id;
            this.name = name;
            this.upload = upload;
        }

        synchronized void discard() {
            try {
                if (out != null) out.close();
            } catch (IOException ignored) {
            }
            if (temp != null) temp.delete();
        }
    }

    private final MainActivity.FileLocation initial;

    FilesTool(
            MainActivity ui,
            LinearLayout body,
            java.util.function.Consumer<String> chooseUpload,
            MainActivity.FileLocation initial) {
        this.initial = initial;
        this.ui = ui;
        path = new EditText(ui);
        path.setSingleLine();
        path.setHint("远端目录");
        body.addView(path);
        LinearLayout nav = new LinearLayout(ui);
        body.addView(nav);
        Button go = ui.button("前往", () -> browse(path.getText().toString()));
        nav.addView(go);
        nav.addView(
                ui.button(
                        "上级",
                        () -> {
                            String dir = directory;
                            int cut = dir.lastIndexOf(separator);
                            String parent = cut <= 0 ? separator : dir.substring(0, cut);
                            if (parent.length() == 2 && parent.endsWith(":")) parent += separator;
                            browse(parent);
                        }));
        nav.addView(
                ui.button(
                        "上传",
                        () -> {
                            if (!available()) return;
                            chooseUpload.accept(directory);
                        }));
        Button create =
                ui.button(
                        "新建目录",
                        () ->
                                nameDialog(
                                        "新建目录",
                                        "",
                                        name ->
                                                action(
                                                        FileAction.newBuilder()
                                                                .setCreate(
                                                                        FileDirCreate.newBuilder()
                                                                                .setId(
                                                                                        next
                                                                                                .incrementAndGet())
                                                                                .setPath(
                                                                                        child(
                                                                                                name))))));
        body.addView(create);
        ScrollView scroll = new ScrollView(ui);
        body.addView(scroll, new LinearLayout.LayoutParams(-1, 0, 1));
        entries = new LinearLayout(ui);
        entries.setOrientation(LinearLayout.VERTICAL);
        scroll.addView(entries);
    }

    private String child(String name) {
        return directory + (directory.endsWith(separator) ? "" : separator) + name;
    }

    private interface NamedAction {
        void submit(String name) throws Exception;
    }

    private void nameDialog(String title, String initial, NamedAction action) {
        if (!available()) return;
        EditText field = new EditText(ui);
        field.setSingleLine(true);
        field.setText(initial);
        field.selectAll();
        new AlertDialog.Builder(ui)
                .setTitle(title)
                .setView(field)
                .setNegativeButton("取消", null)
                .setPositiveButton(
                        "确定",
                        (d, w) -> {
                            String name = field.getText().toString();
                            if (!validName(name)) {
                                ui.toolStatus("文件名无效");
                                return;
                            }
                            task(() -> action.submit(name));
                        })
                .show();
    }

    private void itemMenu(String full, String name, boolean folder) {
        if (!available()) return;
        new AlertDialog.Builder(ui)
                .setTitle(name)
                .setItems(
                        new String[] {"重命名", "删除"},
                        (d, which) -> {
                            if (which == 0)
                                nameDialog(
                                        "重命名",
                                        name,
                                        n ->
                                                action(
                                                        FileAction.newBuilder()
                                                                .setRename(
                                                                        FileRename.newBuilder()
                                                                                .setId(
                                                                                        next
                                                                                                .incrementAndGet())
                                                                                .setPath(full)
                                                                                .setNewName(n))));
                            else
                                new AlertDialog.Builder(ui)
                                        .setMessage("删除" + name + "？")
                                        .setNegativeButton("取消", null)
                                        .setPositiveButton(
                                                "删除",
                                                (dialog, w) ->
                                                        task(
                                                                () -> {
                                                                    FileAction.Builder a =
                                                                            FileAction.newBuilder();
                                                                    if (folder)
                                                                        a.setRemoveDir(
                                                                                FileRemoveDir
                                                                                        .newBuilder()
                                                                                        .setId(
                                                                                                next
                                                                                                        .incrementAndGet())
                                                                                        .setPath(
                                                                                                full));
                                                                    else
                                                                        a.setRemoveFile(
                                                                                FileRemoveFile
                                                                                        .newBuilder()
                                                                                        .setId(
                                                                                                next
                                                                                                        .incrementAndGet())
                                                                                        .setPath(
                                                                                                full));
                                                                    action(a);
                                                                }))
                                        .show();
                        })
                .show();
    }

    private boolean available() {
        if (wire == null || job != null) {
            ui.toolStatus("请等待当前操作结束");
            return false;
        }
        return true;
    }

    private void task(Work work) {
        if (closed) return;
        try {
            files.execute(
                    () -> {
                        try {
                            if (!closed) work.run();
                        } catch (Exception e) {
                            cancel();
                            ui.toolStatus(e.getMessage());
                        }
                    });
        } catch (RejectedExecutionException ignored) {
        }
    }

    interface Work {
        void run() throws Exception;
    }

    private void browse(String target) {
        if (wire != null)
            task(
                    () ->
                            action(
                                    FileAction.newBuilder()
                                            .setReadDir(ReadDir.newBuilder().setPath(target))));
    }

    public void connected(Wire w, PeerInfo info) throws IOException {
        wire = w;
        separator = info.getPlatform().equalsIgnoreCase("windows") ? "\\" : "/";
        action(
                FileAction.newBuilder()
                        .setReadDir(
                                ReadDir.newBuilder().setPath(initial == null ? "" : initial.path)));
        if (initial != null && initial.selection != null)
            ui.runOnUiThread(() -> picked(initial.selection, initial.path));
    }

    private void action(FileAction.Builder a) throws IOException {
        wire.send(Message.newBuilder().setFileAction(a).build());
    }

    private void response(FileResponse.Builder r) throws IOException {
        wire.send(Message.newBuilder().setFileResponse(r).build());
    }

    private void list(FileDirectory dir) {
        if (closed) return;
        directory = dir.getPath();
        path.setText(directory);
        entries.removeAllViews();
        List<FileEntry> items = new ArrayList<>(dir.getEntriesList());
        items.sort(
                Comparator.comparing((FileEntry e) -> e.getEntryTypeValue() >= 4)
                        .thenComparing(FileEntry::getName, String.CASE_INSENSITIVE_ORDER));
        for (FileEntry entry : items) {
            String name = entry.getName();
            if (entry.getEntryType() != FileType.DirDrive && !validName(name)) continue;
            boolean folder = entry.getEntryTypeValue() < 4;
            String full =
                    entry.getEntryType() == FileType.DirDrive
                            ? name
                            : directory + (directory.endsWith(separator) ? "" : separator) + name;
            Button b =
                    ui.button(
                            (folder ? "▸  " : "↓  ") + name,
                            () -> {
                                if (folder) browse(full);
                                else download(full, entry);
                            });
            if (entry.getEntryType() != FileType.DirDrive)
                b.setOnLongClickListener(
                        v -> {
                            itemMenu(full, name, folder);
                            return true;
                        });
            b.setGravity(android.view.Gravity.START | android.view.Gravity.CENTER_VERTICAL);
            entries.addView(b);
        }
    }

    static boolean validName(String name) {
        return !name.isEmpty()
                && !name.equals(".")
                && !name.equals("..")
                && !name.contains("/")
                && !name.contains("\\")
                && !name.contains("\u0000");
    }

    private void download(String full, FileEntry entry) {
        if (!available()) return;
        Transfer j = new Transfer(next.incrementAndGet(), entry.getName(), false);
        j.size = entry.getSize();
        job = j;
        ui.toolStatus("正在接收 " + j.name);
        task(
                () -> {
                    j.temp = File.createTempFile("download-", ".part", ui.getCacheDir());
                    j.out = new BufferedOutputStream(new FileOutputStream(j.temp));
                    action(
                            FileAction.newBuilder()
                                    .setSend(
                                            FileTransferSendRequest.newBuilder()
                                                    .setId(j.id)
                                                    .setPath(full)));
                });
    }

    private void picked(Uri uri, String dest) {
        if (!closed && available()) {
            String name = null;
            try (Cursor c =
                    ui.getContentResolver()
                            .query(
                                    uri,
                                    new String[] {OpenableColumns.DISPLAY_NAME},
                                    null,
                                    null,
                                    null)) {
                if (c != null && c.moveToFirst()) name = c.getString(0);
            }
            if (name == null || !validName(name)) {
                ui.toolStatus("文件名无效");
                return;
            }
            Transfer j = new Transfer(next.incrementAndGet(), name, true);
            job = j;
            ui.toolStatus("正在准备 " + j.name);
            task(
                    () -> {
                        j.temp = File.createTempFile("upload-", ".part", ui.getCacheDir());
                        try (InputStream in = ui.getContentResolver().openInputStream(uri);
                                OutputStream out = new FileOutputStream(j.temp)) {
                            copy(in, out);
                        }
                        j.size = j.temp.length();
                        long modified = System.currentTimeMillis() / 1000;
                        FileEntry file =
                                FileEntry.newBuilder()
                                        .setEntryType(FileType.File)
                                        .setName(j.name)
                                        .setSize(j.size)
                                        .setModifiedTime(modified)
                                        .build();
                        action(
                                FileAction.newBuilder()
                                        .setReceive(
                                                FileTransferReceiveRequest.newBuilder()
                                                        .setId(j.id)
                                                        .setPath(dest)
                                                        .addFiles(file)
                                                        .setTotalSize(j.size)));
                        response(
                                FileResponse.newBuilder()
                                        .setDigest(
                                                FileTransferDigest.newBuilder()
                                                        .setId(j.id)
                                                        .setFileSize(j.size)
                                                        .setLastModified(modified)));
                    });
        }
    }

    private void copy(InputStream in, OutputStream out) throws IOException {
        if (in == null || out == null) throw new IOException("无法访问所选文件");
        byte[] buffer = new byte[65536];
        int n;
        while ((n = in.read(buffer)) != -1) {
            if (closed) throw new IOException("会话已断开");
            out.write(buffer, 0, n);
        }
    }

    private void upload(Transfer j, boolean skip) {
        if (j.sending) return;
        j.sending = true;
        task(
                () -> {
                    if (!skip) {
                        try (InputStream in = new FileInputStream(j.temp)) {
                            byte[] buffer = new byte[65536];
                            int n;
                            while ((n = in.read(buffer)) != -1 && job == j && !closed)
                                block(j.id, ByteString.copyFrom(buffer, 0, n));
                            if (job != j || closed) return;
                            block(j.id, ByteString.EMPTY);
                        }
                    }
                    response(
                            FileResponse.newBuilder()
                                    .setDone(
                                            FileTransferDone.newBuilder()
                                                    .setId(j.id)
                                                    .setFileNum(1)));
                });
    }

    private void block(int id, ByteString bytes) throws IOException {
        response(
                FileResponse.newBuilder()
                        .setBlock(FileTransferBlock.newBuilder().setId(id).setData(bytes)));
    }

    public void handle(Message msg) throws Exception {
        Transfer j = job;
        if (msg.hasFileAction() && msg.getFileAction().hasSendConfirm()) {
            FileTransferSendConfirmRequest c = msg.getFileAction().getSendConfirm();
            if (j != null && j.upload && c.getId() == j.id) upload(j, c.getSkip());
            return;
        }
        if (!msg.hasFileResponse()) return;
        FileResponse r = msg.getFileResponse();
        if (r.hasDir() && r.getDir().getId() == 0) {
            ui.runOnUiThread(() -> list(r.getDir()));
            return;
        }
        if (r.hasError()) {
            if (j != null && r.getError().getId() == j.id) finish(j, r.getError().getError());
            else ui.toolStatus(r.getError().getError());
            return;
        }
        if (j == null) {
            if (r.hasDone()) browse(directory);
            return;
        }
        if (r.hasDigest() && r.getDigest().getId() == j.id) {
            if (!j.upload) {
                j.size = r.getDigest().getFileSize();
                action(
                        FileAction.newBuilder()
                                .setSendConfirm(
                                        FileTransferSendConfirmRequest.newBuilder()
                                                .setId(j.id)
                                                .setOffsetBlk(0)));
            } else
                ui.runOnUiThread(
                        () -> {
                            if (closed || job != j) return;
                            new AlertDialog.Builder(ui)
                                    .setMessage("远端已存在 " + j.name + "，覆盖此文件？")
                                    .setPositiveButton(
                                            "覆盖",
                                            (d, w) ->
                                                    task(
                                                            () -> {
                                                                action(
                                                                        FileAction.newBuilder()
                                                                                .setSendConfirm(
                                                                                        FileTransferSendConfirmRequest
                                                                                                .newBuilder()
                                                                                                .setId(
                                                                                                        j.id)
                                                                                                .setOffsetBlk(
                                                                                                        0)));
                                                                upload(j, false);
                                                            }))
                                    .setNegativeButton("取消", (d, w) -> task(this::cancel))
                                    .setOnCancelListener(d -> task(this::cancel))
                                    .show();
                        });
        } else if (!j.upload && r.hasBlock() && r.getBlock().getId() == j.id) {
            FileTransferBlock block = r.getBlock();
            if (block.getFileNum() != 0 || j.out == null) throw new IOException("文件序号无效");
            byte[] bytes = ToolData.decode(block.getData(), block.getCompressed());
            if (j.size < 0 || bytes.length > j.size - j.received) throw new IOException("远端文件已改变");
            j.out.write(bytes);
            j.received += bytes.length;
        } else if (r.hasDone() && r.getDone().getId() == j.id) {
            if (j.upload) {
                finish(j, "上传完成 · " + j.name);
                browse(directory);
                return;
            }
            j.out.close();
            j.out = null;
            if (j.received != j.size) throw new IOException("接收长度不完整");
            File completed = j.temp;
            j.temp = null;
            job = null;
            ui.runOnUiThread(() -> ui.saveDownload(completed, j.name));
        }
    }

    private void finish(Transfer j, String status) {
        j.discard();
        if (job == j) job = null;
        ui.toolStatus(status);
    }

    private void cancel() {
        Transfer j = job;
        if (j != null) {
            try {
                action(
                        FileAction.newBuilder()
                                .setCancel(FileTransferCancel.newBuilder().setId(j.id)));
            } catch (Exception ignored) {
            }
            finish(j, "传输已取消");
        }
    }

    public void close() {
        closed = true;
        files.shutdownNow();
        Transfer j = job;
        if (j != null) j.discard();
    }
}
