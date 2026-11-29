package com.meetdesk.mobile;

import android.content.*;
import android.os.*;

import com.google.protobuf.ByteString;

import hbb.MessageOuterClass.*;
import hbb.MessageOuterClass.Message;

import java.io.*;
import java.util.concurrent.*;

final class HostedTerminal implements AutoCloseable {
    private final Context context;
    private final Wire wire;
    private final java.util.Map<Integer, Console> sessions =
            new java.util.concurrent.ConcurrentHashMap<>();

    HostedTerminal(Context context, Wire wire) {
        this.context = context;
        this.wire = wire;
    }

    void handle(TerminalAction action) throws IOException {
        int id =
                action.hasOpen()
                        ? action.getOpen().getTerminalId()
                        : action.hasData()
                                ? action.getData().getTerminalId()
                                : action.hasResize()
                                        ? action.getResize().getTerminalId()
                                        : action.getClose().getTerminalId();
        Console console = sessions.get(id);
        try {
            if (action.hasOpen()) {
                if (console != null || sessions.size() >= (Build.VERSION.SDK_INT >= 29 ? 8 : 1))
                    throw new IOException("当前终端数量已达上限");
                console = new Console(context, wire, c -> sessions.remove(id, c));
                sessions.put(id, console);
            }
            if (console == null) return;
            console.handle(action);
            if (action.hasClose()) sessions.remove(id);
        } catch (Exception e) {
            Console failed = sessions.remove(id);
            if (failed != null) failed.close();
            String message = e.getMessage() == null ? "隔离终端不可用" : e.getMessage();
            wire.send(
                    Message.newBuilder()
                            .setTerminalResponse(
                                    TerminalResponse.newBuilder()
                                            .setError(
                                                    TerminalError.newBuilder()
                                                            .setTerminalId(id)
                                                            .setMessage(message)))
                            .build());
        }
    }

    public void close() {
        for (Console c : sessions.values()) c.close();
        sessions.clear();
    }
}

final class Console implements AutoCloseable {
    private final Context context;
    private final Wire wire;
    private final java.util.function.Consumer<Console> finished;
    private final CountDownLatch connected = new CountDownLatch(1);
    private volatile IConsole worker;
    private volatile boolean closed;
    private ParcelFileDescriptor.AutoCloseInputStream read;
    private ParcelFileDescriptor.AutoCloseOutputStream write;
    private int id;
    private boolean stream;
    private final ByteArrayOutputStream line = new ByteArrayOutputStream();
    private final ServiceConnection connection =
            new ServiceConnection() {
                public void onServiceConnected(ComponentName name, IBinder service) {
                    worker = IConsole.Stub.asInterface(service);
                    connected.countDown();
                }

                public void onServiceDisconnected(ComponentName name) {
                    worker = null;
                    wire.close();
                }
            };

    Console(Context context, Wire wire, java.util.function.Consumer<Console> finished)
            throws Exception {
        this.finished = finished;
        this.context = context;
        this.wire = wire;
        Intent intent = new Intent(context, TerminalWorker.class);
        boolean bound =
                Build.VERSION.SDK_INT >= 29
                        ? context.bindIsolatedService(
                                intent,
                                Context.BIND_AUTO_CREATE,
                                "term" + java.util.UUID.randomUUID().toString().replace("-", ""),
                                context.getMainExecutor(),
                                connection)
                        : context.bindService(intent, connection, Context.BIND_AUTO_CREATE);
        if (!bound) throw new IOException("无法启动隔离终端");
        if (!connected.await(5, TimeUnit.SECONDS)) {
            close();
            throw new IOException("终端启动超时");
        }
    }

    synchronized void handle(TerminalAction action) throws Exception {
        if (closed || worker == null) return;
        if (action.hasOpen()) {
            if (read != null) throw new IOException("终端已经打开");
            OpenTerminal open = action.getOpen();
            id = open.getTerminalId();
            ParcelFileDescriptor pty = worker.open(open.getRows(), open.getCols());
            if (pty == null) throw new IOException("无法创建终端");
            stream = !android.system.Os.isatty(pty.getFileDescriptor());
            write = new ParcelFileDescriptor.AutoCloseOutputStream(pty.dup());
            read = new ParcelFileDescriptor.AutoCloseInputStream(pty);
            send(
                    TerminalResponse.newBuilder()
                            .setOpened(
                                    TerminalOpened.newBuilder()
                                            .setTerminalId(id)
                                            .setSuccess(true)));
            new Thread(this::output, "meetdesk-terminal-output").start();
        } else if (action.hasData() && action.getData().getTerminalId() == id && write != null) {
            byte[] bytes =
                    ToolData.decode(action.getData().getData(), action.getData().getCompressed());
            if (!stream) write.write(bytes);
            else {
                ByteArrayOutputStream echo = new ByteArrayOutputStream();
                for (byte b : bytes) {
                    if (b == 13 || b == 10) {
                        line.write(10);
                        write.write(line.toByteArray());
                        line.reset();
                        echo.write(13);
                        echo.write(10);
                    } else if (b == 127 || b == 8) {
                        byte[] saved = line.toByteArray();
                        if (saved.length > 0) {
                            line.reset();
                            line.write(saved, 0, saved.length - 1);
                            echo.write(new byte[] {8, 32, 8});
                        }
                    } else if (b == 3) {
                        worker.interruptCommand();
                        line.reset();
                        echo.write(new byte[] {94, 67, 13, 10});
                    } else if (line.size() < 65536) {
                        line.write(b);
                        echo.write(b);
                    }
                }
                send(
                        TerminalResponse.newBuilder()
                                .setData(
                                        TerminalData.newBuilder()
                                                .setTerminalId(id)
                                                .setData(ByteString.copyFrom(echo.toByteArray()))));
            }
        } else if (action.hasResize() && action.getResize().getTerminalId() == id) {
            worker.resize(action.getResize().getRows(), action.getResize().getCols());
        } else if (action.hasClose() && action.getClose().getTerminalId() == id) {
            close();
            send(
                    TerminalResponse.newBuilder()
                            .setClosed(TerminalClosed.newBuilder().setTerminalId(id)));
        }
    }

    private void output() {
        byte[] buf = new byte[8192];
        int n;
        try {
            while (!closed && (n = read.read(buf)) > 0)
                send(
                        TerminalResponse.newBuilder()
                                .setData(
                                        TerminalData.newBuilder()
                                                .setTerminalId(id)
                                                .setData(ByteString.copyFrom(buf, 0, n))));
        } catch (IOException ignored) {
        } finally {
            if (!closed)
                try {
                    send(
                            TerminalResponse.newBuilder()
                                    .setClosed(TerminalClosed.newBuilder().setTerminalId(id)));
                } catch (IOException ignored) {
                }
            close();
            finished.accept(this);
        }
    }

    private void send(TerminalResponse.Builder r) throws IOException {
        wire.send(Message.newBuilder().setTerminalResponse(r).build());
    }

    public synchronized void close() {
        if (closed) return;
        closed = true;
        try {
            if (worker != null) worker.stop();
        } catch (RemoteException ignored) {
        }
        context.unbindService(connection);
        try {
            if (read != null) read.close();
            if (write != null) write.close();
        } catch (IOException ignored) {
        }
    }
}
