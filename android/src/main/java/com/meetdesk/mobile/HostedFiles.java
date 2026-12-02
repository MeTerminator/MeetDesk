package com.meetdesk.mobile;

import com.google.protobuf.ByteString;

import hbb.MessageOuterClass.*;

import java.io.*;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.*;

/**
 * Exposes only the phone's MeetDesk exchange folder. Commit each received file after its EOF block.
 */
final class HostedFiles implements AutoCloseable {
    private final Path root;
    private final Wire wire;
    private final ExecutorService reads = Executors.newSingleThreadExecutor();
    private volatile boolean closed;
    private final Map<Integer, Job> jobs = new ConcurrentHashMap<>();

    private static final class Job implements Closeable {
        final int id;
        final Path base;
        final List<FileEntry> files;
        final boolean incoming;
        int index;
        volatile boolean cancelled;
        Path part;
        OutputStream output;
        long written;
        boolean overwrite;

        Job(int id, Path base, List<FileEntry> files, boolean incoming) {
            this.id = id;
            this.base = base;
            this.files = files;
            this.incoming = incoming;
        }

        public void close() {
            cancelled = true;
            try {
                if (output != null) output.close();
                if (part != null) Files.deleteIfExists(part);
            } catch (IOException ignored) {
            }
        }
    }

    HostedFiles(File folder, Wire wire) throws IOException {
        this.wire = wire;
        Files.createDirectories(folder.toPath());
        root = folder.getCanonicalFile().toPath();
    }

    private Path checked(Path base, String name) throws IOException {
        if (name.indexOf('\0') >= 0) throw new IOException("文件路径无效");
        Path path = base;
        for (String part : name.replace('\\', '/').split("/")) {
            if (part.isEmpty() || part.equals(".")) continue;
            if (!FilesTool.validName(part) || part.startsWith(".meetdesk-part-"))
                throw new IOException("只能访问共享目录");
            path = path.resolve(part);
            if (Files.isSymbolicLink(path)) throw new IOException("不支持符号链接");
        }
        if (!path.toFile().getCanonicalFile().toPath().startsWith(root))
            throw new IOException("路径超出共享目录");
        return path;
    }

    private String virtual(Path path) {
        return "/" + root.relativize(path);
    }

    private FileEntry entry(Path path, String name) throws IOException {
        boolean dir = Files.isDirectory(path, LinkOption.NOFOLLOW_LINKS);
        return FileEntry.newBuilder()
                .setName(name)
                .setEntryType(dir ? FileType.Dir : FileType.File)
                .setSize(dir ? 0 : Files.size(path))
                .setModifiedTime(Files.getLastModifiedTime(path).toMillis() / 1000)
                .setIsHidden(name.startsWith("."))
                .build();
    }

    private List<FileEntry> contents(Path base, boolean hidden, boolean recursive)
            throws IOException {
        if (Files.isRegularFile(base, LinkOption.NOFOLLOW_LINKS))
            return Collections.singletonList(entry(base, ""));
        ArrayList<FileEntry> entries = new ArrayList<>();
        try (java.util.stream.Stream<Path> paths = Files.walk(base, recursive ? 32 : 1)) {
            Iterator<Path> it = paths.iterator();
            while (it.hasNext()) {
                Path path = it.next();
                if (path.equals(base)
                        || Files.isSymbolicLink(path)
                        || path.getFileName().toString().startsWith(".meetdesk-part-")) continue;
                String name = base.relativize(path).toString();
                if (!hidden && (name.startsWith(".") || name.contains("/."))) continue;
                if (recursive && Files.isDirectory(path)) continue;
                if (entries.size() >= 10000) throw new IOException("目录条目过多");
                entries.add(entry(path, name));
            }
        }
        return entries;
    }

    private void directory(Path path, int id, boolean hidden, boolean recursive)
            throws IOException {
        response(
                FileResponse.newBuilder()
                        .setDir(
                                FileDirectory.newBuilder()
                                        .setPath(virtual(path))
                                        .setId(id)
                                        .addAllEntries(contents(path, hidden, recursive))));
    }

    void initial(String dir) throws IOException {
        directory(checked(root, dir), 0, false, false);
    }

    private void add(Job job) throws IOException {
        if (jobs.size() >= 8 || jobs.putIfAbsent(job.id, job) != null)
            throw new IOException("文件任务过多或编号重复");
    }

    void handle(Message msg) throws IOException {
        FileAction action = msg.getFileAction();
        FileResponse res = msg.getFileResponse();
        int id = 0;
        try {
            if (action.hasReadDir()) {
                ReadDir d = action.getReadDir();
                directory(checked(root, d.getPath()), 0, d.getIncludeHidden(), false);
            } else if (action.hasAllFiles()) {
                ReadAllFiles d = action.getAllFiles();
                id = d.getId();
                directory(checked(root, d.getPath()), id, d.getIncludeHidden(), true);
            } else if (action.hasSend()) {
                FileTransferSendRequest r = action.getSend();
                id = r.getId();
                Path base = checked(root, r.getPath());
                Job j = new Job(id, base, contents(base, r.getIncludeHidden(), true), false);
                add(j);
                response(
                        FileResponse.newBuilder()
                                .setDir(
                                        FileDirectory.newBuilder()
                                                .setPath(r.getPath())
                                                .setId(id)
                                                .addAllEntries(j.files)));
                nextDigest(j);
            } else if (action.hasReceive()) {
                FileTransferReceiveRequest r = action.getReceive();
                id = r.getId();
                if (r.getFilesCount() > 10000) throw new IOException("文件过多");
                Path base = checked(root, r.getPath());
                for (FileEntry f : r.getFilesList()) checked(base, f.getName());
                add(new Job(id, base, r.getFilesList(), true));
            } else if (action.hasCancel()) remove(action.getCancel().getId());
            else if (action.hasSendConfirm()) {
                FileTransferSendConfirmRequest c = action.getSendConfirm();
                id = c.getId();
                Job j = jobs.get(id);
                if (j == null || c.getFileNum() != j.index) return;
                if (j.incoming) {
                    if (c.getSkip()) {
                        j.index++;
                        return;
                    }
                    if (c.getOffsetBlk() != 0) throw new IOException("请从头传输");
                    j.overwrite = true;
                    openPart(j);
                } else readFile(j, c);
            } else if (res.hasDigest()) {
                FileTransferDigest d = res.getDigest();
                id = d.getId();
                Job j = jobs.get(id);
                if (j == null
                        || !j.incoming
                        || j.index != d.getFileNum()
                        || j.index >= j.files.size()) return;
                FileEntry file = j.files.get(j.index);
                Path path = checked(j.base, file.getName());
                if (Files.exists(path))
                    response(FileResponse.newBuilder().setDigest(d.toBuilder().setIsUpload(true)));
                else {
                    openPart(j);
                    send(
                            FileAction.newBuilder()
                                    .setSendConfirm(
                                            FileTransferSendConfirmRequest.newBuilder()
                                                    .setId(id)
                                                    .setFileNum(j.index)
                                                    .setOffsetBlk(0)));
                }
            } else if (res.hasBlock()) {
                FileTransferBlock b = res.getBlock();
                id = b.getId();
                Job j = jobs.get(id);
                if (j == null
                        || !j.incoming
                        || j.index != b.getFileNum()
                        || j.index >= j.files.size()) return;
                // Older senders may begin a new file without an overwrite digest.
                if (j.output == null) {
                    if (Files.exists(checked(j.base, j.files.get(j.index).getName())))
                        throw new IOException("覆盖前必须确认目标文件");
                    openPart(j);
                }
                byte[] bytes = ToolData.decode(b.getData(), b.getCompressed());
                FileEntry f = j.files.get(j.index);
                if (bytes.length > f.getSize() - j.written) throw new IOException("接收长度超出文件大小");
                if (bytes.length != 0) {
                    j.output.write(bytes);
                    j.written += bytes.length;
                } else {
                    if (j.written != f.getSize()) throw new IOException("文件未完整接收");
                    j.output.close();
                    j.output = null;
                    Path dest = checked(j.base, f.getName());
                    if (j.overwrite) Files.move(j.part, dest, StandardCopyOption.REPLACE_EXISTING);
                    else Files.move(j.part, dest);
                    j.part = null;
                    j.overwrite = false;
                    j.index++;
                }
            } else if (res.hasDone()) {
                id = res.getDone().getId();
                Job j = jobs.get(id);
                if (j != null && j.incoming) {
                    if (j.index != j.files.size()) throw new IOException("文件未完整接收");
                    done(id, j.index);
                    remove(id);
                }
            } else if (action.hasCreate()) {
                FileDirCreate d = action.getCreate();
                id = d.getId();
                Files.createDirectories(checked(root, d.getPath()));
                done(id, 0);
            } else if (action.hasRename()) {
                FileRename r = action.getRename();
                id = r.getId();
                Path src = checked(root, r.getPath());
                if (src.equals(root) || !FilesTool.validName(r.getNewName()))
                    throw new IOException("不能重命名此路径");
                Files.move(src, checked(src.getParent(), r.getNewName()));
                done(id, 0);
            } else if (action.hasRemoveFile() || action.hasRemoveDir()) {
                id =
                        action.hasRemoveFile()
                                ? action.getRemoveFile().getId()
                                : action.getRemoveDir().getId();
                Path path =
                        checked(
                                root,
                                action.hasRemoveFile()
                                        ? action.getRemoveFile().getPath()
                                        : action.getRemoveDir().getPath());
                if (path.equals(root)) throw new IOException("不能删除共享目录");
                Files.delete(path);
                done(id, action.hasRemoveFile() ? action.getRemoveFile().getFileNum() : 0);
            }
        } catch (Exception e) {
            remove(id);
            error(id, e);
        }
    }

    private void openPart(Job j) throws IOException {
        Path dest = checked(j.base, j.files.get(j.index).getName());
        if (j.part != null || dest.equals(root)) throw new IOException("文件状态无效");
        Files.createDirectories(dest.getParent());
        j.part = Files.createTempFile(dest.getParent(), ".meetdesk-part-", ".tmp");
        j.output = Files.newOutputStream(j.part);
        j.written = 0;
    }

    private void nextDigest(Job j) throws IOException {
        if (j.index >= j.files.size()) {
            done(j.id, j.index);
            remove(j.id);
            return;
        }
        FileEntry f = j.files.get(j.index);
        response(
                FileResponse.newBuilder()
                        .setDigest(
                                FileTransferDigest.newBuilder()
                                        .setId(j.id)
                                        .setFileNum(j.index)
                                        .setFileSize(f.getSize())
                                        .setLastModified(f.getModifiedTime())));
    }

    private void readFile(Job j, FileTransferSendConfirmRequest confirm) {
        int index = j.index;
        reads.execute(
                () -> {
                    if (closed || j.cancelled || index != j.index) return;
                    try {
                        if (!confirm.getSkip()) {
                            Path path = checked(j.base, j.files.get(index).getName());
                            try (java.nio.channels.FileChannel channel = java.nio.channels.FileChannel.open(
                                    path, StandardOpenOption.READ, LinkOption.NOFOLLOW_LINKS);
                                    InputStream in = java.nio.channels.Channels.newInputStream(channel)) {
                                long offset = Integer.toUnsignedLong(confirm.getOffsetBlk());
                                FileEntry offered = j.files.get(index);
                                if (offset > channel.size()) throw new IOException("下载偏移超出文件大小");
                                if (offset != 0 && (channel.size() != offered.getSize()
                                        || Files.getLastModifiedTime(path).toMillis() / 1000 != offered.getModifiedTime()))
                                    throw new IOException("文件已改变，请重新下载");
                                channel.position(offset);
                                byte[] buf = new byte[65536];
                                int n;
                                while ((n = in.read(buf)) != -1) {
                                    if (closed || j.cancelled) return;
                                    block(j, index, ByteString.copyFrom(buf, 0, n));
                                }
                                block(j, index, ByteString.EMPTY);
                            }
                        }
                        j.index++;
                        nextDigest(j);
                    } catch (Exception e) {
                        remove(j.id);
                        try {
                            error(j.id, e);
                        } catch (IOException ignored) {
                        }
                    }
                });
    }

    private void remove(int id) {
        Job j = jobs.remove(id);
        if (j != null) j.close();
    }

    private void send(FileAction.Builder r) throws IOException {
        wire.send(Message.newBuilder().setFileAction(r).build());
    }

    private void response(FileResponse.Builder r) throws IOException {
        wire.send(Message.newBuilder().setFileResponse(r).build());
    }

    private void done(int id, int index) throws IOException {
        response(
                FileResponse.newBuilder()
                        .setDone(FileTransferDone.newBuilder().setId(id).setFileNum(index)));
    }

    private void error(int id, Exception e) throws IOException {
        response(
                FileResponse.newBuilder()
                        .setError(
                                FileTransferError.newBuilder()
                                        .setId(id)
                                        .setError(String.valueOf(e.getMessage()))));
    }

    private void block(Job j, int index, ByteString bytes) throws IOException {
        response(
                FileResponse.newBuilder()
                        .setBlock(
                                FileTransferBlock.newBuilder()
                                        .setId(j.id)
                                        .setFileNum(index)
                                        .setData(bytes)));
    }

    public void close() {
        closed = true;
        reads.shutdownNow();
        for (Job job : jobs.values()) job.close();
        jobs.clear();
    }
}
