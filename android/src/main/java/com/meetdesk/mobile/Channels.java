package com.meetdesk.mobile;

import com.google.protobuf.ByteString;

import hbb.MessageOuterClass.*;

import java.io.*;
import java.net.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.Consumer;

/** Multiplexed port-forward protocol shared by listeners and target-side connections. */
final class Channels implements AutoCloseable {
    private static final int WINDOW = 256 * 1024, CHUNK = 32768;
    private final Wire wire;
    private final boolean host;
    private final PortForward destination;
    private final Consumer<String> notice;
    private final ConcurrentMap<Integer, Channel> channels = new ConcurrentHashMap<>();
    private final ConcurrentMap<Integer, ServerSocket> listeners = new ConcurrentHashMap<>();
    private final ExecutorService workers = Executors.newCachedThreadPool();
    private final AtomicInteger nextId = new AtomicInteger();
    private volatile boolean closed;

    Channels(Wire wire, PortForward destination, Consumer<String> notice) {
        this.wire = wire;
        this.destination = destination;
        this.host = destination != null;
        this.notice = notice;
    }

    int map(int port, String target, int remote) throws IOException {
        if (closed || host || listeners.size() >= 16) throw new IOException("无法新建监听");
        ServerSocket listener = new ServerSocket(port, 8, InetAddress.getByName("127.0.0.1"));
        int local = listener.getLocalPort();
        listeners.put(local, listener);
        workers.execute(
                () -> {
                    try {
                        while (!closed) {
                            Socket sock = listener.accept();
                            if (channels.size() >= 32) {
                                sock.close();
                                continue;
                            }
                            int id = nextId.incrementAndGet();
                            Channel channel = new Channel(id, sock);
                            channels.put(id, channel);
                            send(
                                    PortForwardChannel.newBuilder()
                                            .setOpen(
                                                    PortForwardOpen.newBuilder()
                                                            .setChannelId(id)
                                                            .setHost(target)
                                                            .setPort(remote)
                                                            .setWindow(WINDOW)));
                        }
                    } catch (IOException e) {
                        if (!listener.isClosed()) notice.accept(e.getMessage());
                    } finally {
                        unmap(local);
                    }
                });
        return local;
    }

    void unmap(int port) {
        ServerSocket server = listeners.remove(port);
        if (server != null)
            try {
                server.close();
            } catch (IOException ignored) {
            }
        for (Channel c : channels.values()) if (c.socket.getLocalPort() == port) c.end(true);
    }

    private void send(PortForwardChannel.Builder frame) throws IOException {
        wire.send(Message.newBuilder().setPortForwardChannel(frame).build());
    }

    void handle(PortForwardChannel msg) throws IOException {
        if (host && msg.hasOpen()) {
            PortForwardOpen open = msg.getOpen();
            int id = open.getChannelId();
            String expected = destination.getHost().isEmpty() ? "localhost" : destination.getHost();
            String requested = open.getHost().isEmpty() ? "localhost" : open.getHost();
            if (!expected.equalsIgnoreCase(requested)
                    || destination.getPort() != open.getPort()
                    || open.getPort() <= 0
                    || open.getPort() > 65535) throw new IOException("会话未授权此映射目标");
            Channel ch = new Channel(id, new Socket());
            if (id <= 0 || channels.size() >= 32 || channels.putIfAbsent(id, ch) != null)
                throw new IOException("映射连接过多或无效");
            workers.execute(
                    () -> {
                        try {
                            ch.socket.connect(
                                    new InetSocketAddress(
                                            open.getHost().isEmpty() ? "localhost" : open.getHost(),
                                            open.getPort()),
                                    4000);
                            send(
                                    PortForwardChannel.newBuilder()
                                            .setOpened(
                                                    PortForwardOpened.newBuilder()
                                                            .setChannelId(id)
                                                            .setSuccess(true)
                                                            .setWindow(WINDOW)));
                            ch.start(open.getWindow());
                        } catch (Exception e) {
                            try {
                                send(
                                        PortForwardChannel.newBuilder()
                                                .setOpened(
                                                        PortForwardOpened.newBuilder()
                                                                .setChannelId(id)
                                                                .setMessage("无法连接目标端口")));
                            } catch (IOException ignored) {
                            }
                            ch.end(false);
                        }
                    });
        } else if (!host && msg.hasOpened()) {
            PortForwardOpened opened = msg.getOpened();
            Channel c = channels.get(opened.getChannelId());
            if (c == null) return;
            if (opened.getSuccess()) c.start(opened.getWindow());
            else {
                notice.accept(opened.getMessage());
                c.end(false);
            }
        } else if (msg.hasData()) {
            PortForwardData data = msg.getData();
            Channel c = channels.get(data.getChannelId());
            if (c != null) c.accept(data.getData());
        } else if (msg.hasWindowUpdate()) {
            PortForwardWindowUpdate update = msg.getWindowUpdate();
            Channel c = channels.get(update.getChannelId());
            if (c != null) c.credit(update.getAdd());
        } else if (msg.hasClose()) {
            Channel c = channels.get(msg.getClose().getChannelId());
            if (c != null) c.peerEnd();
        }
    }

    private final class Channel {
        final int id;
        final Socket socket;
        final BlockingQueue<ByteString> received = new LinkedBlockingQueue<>();
        boolean ended, started;
        int sendCredit, remaining = WINDOW, drained;

        Channel(int id, Socket socket) {
            this.id = id;
            this.socket = socket;
        }

        synchronized void start(int window) {
            if (started || ended || closed) return;
            started = true;
            sendCredit = Math.max(65536, Math.min(WINDOW, window));
            workers.execute(this::readLocal);
            workers.execute(this::writeLocal);
        }

        synchronized void credit(int add) {
            if (add > 0) sendCredit = (int) Math.min(WINDOW, (long) sendCredit + add);
            notifyAll();
        }

        synchronized void accept(ByteString data) throws IOException {
            int cost = Math.max(64, data.size());
            if (data.size() == 0 || data.size() > 65536 || cost > remaining)
                throw new IOException("映射数据超出接收窗口");
            remaining -= cost;
            received.offer(data);
        }

        void readLocal() {
            byte[] buffer = new byte[CHUNK];
            try {
                InputStream in = socket.getInputStream();
                while (!closed) {
                    int limit;
                    synchronized (this) {
                        while (sendCredit < 64 && !ended) wait();
                        if (ended) return;
                        limit = Math.min(CHUNK, sendCredit);
                    }
                    int n = in.read(buffer, 0, limit);
                    if (n < 0) break;
                    synchronized (this) {
                        sendCredit -= Math.max(64, n);
                    }
                    send(
                            PortForwardChannel.newBuilder()
                                    .setData(
                                            PortForwardData.newBuilder()
                                                    .setChannelId(id)
                                                    .setData(ByteString.copyFrom(buffer, 0, n))));
                }
            } catch (Exception ignored) {
            } finally {
                end(true);
            }
        }

        void writeLocal() {
            try {
                OutputStream out = socket.getOutputStream();
                for (; ; ) {
                    ByteString bytes = received.take();
                    if (bytes.isEmpty()) break;
                    bytes.writeTo(out);
                    int grant;
                    synchronized (this) {
                        drained += Math.max(64, bytes.size());
                        if (drained < WINDOW / 2) continue;
                        grant = drained;
                        remaining += grant;
                        drained = 0;
                    }
                    send(
                            PortForwardChannel.newBuilder()
                                    .setWindowUpdate(
                                            PortForwardWindowUpdate.newBuilder()
                                                    .setChannelId(id)
                                                    .setAdd(grant)));
                }
            } catch (Exception ignored) {
            } finally {
                end(true);
            }
        }

        void peerEnd() {
            synchronized (this) {
                if (started) {
                    received.offer(ByteString.EMPTY);
                    return;
                }
            }
            end(false);
        }

        void end(boolean tell) {
            synchronized (this) {
                if (ended) return;
                ended = true;
                notifyAll();
            }
            channels.remove(id, this);
            received.offer(ByteString.EMPTY);
            try {
                socket.close();
            } catch (IOException ignored) {
            }
            if (tell && !closed)
                try {
                    send(
                            PortForwardChannel.newBuilder()
                                    .setClose(PortForwardClose.newBuilder().setChannelId(id)));
                } catch (IOException ignored) {
                }
        }
    }

    public void close() {
        closed = true;
        for (int port : listeners.keySet()) unmap(port);
        for (Channel ch : channels.values()) ch.end(false);
        workers.shutdownNow();
    }
}
