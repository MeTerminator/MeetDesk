package com.meetdesk.mobile;

import com.google.protobuf.ByteString;

import hbb.MessageOuterClass.*;

import java.io.*;
import java.net.*;
import java.nio.ByteBuffer;
import java.util.concurrent.*;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.Consumer;

/** Connects the local GameStream client to the host's per-session loopback sockets. */
final class StreamRelay implements AutoCloseable {
    private static final int LIMIT = 16384;
    private static final int OPEN = 0, DATA = 1, FIN = 2, RESET = 3, DATAGRAM = 4, BATCH = 5;
    // Only the desktop session's wire reader forwards inbound datagrams.
    private final byte[] inboundBytes = new byte[LIMIT];
    private final DatagramPacket inboundPacket = new DatagramPacket(inboundBytes, 0);
    private android.os.ParcelFileDescriptor videoSocket;
    private ByteBuffer videoBatch;
    private final InetAddress loopback;
    private final Wire wire;
    private final int round;
    private final Consumer<Message> enqueueReset;
    private final ExecutorService workers = Executors.newCachedThreadPool();
    private final ConcurrentMap<Integer, Tcp> clients = new ConcurrentHashMap<>();
    private final ConcurrentMap<Integer, ServerSocket> listeners = new ConcurrentHashMap<>();
    private final ConcurrentMap<Integer, DatagramSocket> udp = new ConcurrentHashMap<>();
    private final ConcurrentMap<Integer, SocketAddress> endpoints = new ConcurrentHashMap<>();
    private final AtomicInteger serial;
    private volatile boolean closed;

    private interface Bind {
        void run() throws IOException;
    }

    // A warm switch reuses the offer's fixed ports. Linux can keep a closed
    // socket bound until its blocked accept/receive returns. Keep UDP exclusive.
    private static void bindLoopback(Bind bind) throws IOException {
        for (int attempt = 0; ; attempt++) {
            try {
                bind.run();
                return;
            } catch (BindException busy) {
                if (attempt == 3) throw busy;
                try {
                    Thread.sleep(5);
                } catch (InterruptedException cancelled) {
                    Thread.currentThread().interrupt();
                    throw busy;
                }
            }
        }
    }

    StreamRelay(Wire wire, int round, int port, AtomicInteger serial,
            Consumer<Message> enqueueReset) throws IOException {
        this.enqueueReset = enqueueReset;
        this.serial = serial;
        this.wire = wire;
        this.round = round;
        if (port < 35000 || port >= 55000) throw new IOException("串流端口无效");
        loopback = InetAddress.getByName("127.0.0.1");
        try {
            for (int offset : new int[] {-5, 21}) {
                ServerSocket server = new ServerSocket();
                listeners.put(offset, server);
                // A previous RTSP connection on this offer may still be in TIME_WAIT.
                server.setReuseAddress(true);
                bindLoopback(() -> server.bind(new InetSocketAddress(loopback, port + offset), 8));
                workers.execute(() -> accept(server, offset));
            }
            for (int offset : new int[] {9, 10, 11}) {
                DatagramSocket socket = new DatagramSocket((SocketAddress) null);
                udp.put(offset, socket);
                bindLoopback(() -> socket.bind(new InetSocketAddress(loopback, port + offset)));
                if (offset == 9 && android.os.Build.VERSION.SDK_INT >= 29) {
                    try {
                        videoSocket = android.os.ParcelFileDescriptor.fromDatagramSocket(socket);
                        videoBatch = ByteBuffer.allocateDirect(8 * (LIMIT + 2));
                    } catch (UncheckedIOException unavailable) {
                        // The original socket can still forward individual datagrams.
                    }
                }
                workers.execute(() -> datagrams(socket, offset));
            }
        } catch (IOException | RuntimeException e) {
            close();
            throw e;
        }
    }

    private void send(int kind, int id, int offset, byte[] bytes, int length) throws IOException {
        Message message = packet(kind, id, offset, bytes, length);
        // Recheck after waiting for the encrypted writer. A warm resume reuses the round.
        synchronized (wire) {
            if (closed || (id != 0 && !clients.containsKey(id))) throw new EOFException();
            wire.send(message);
        }
    }

    private Message packet(int kind, int id, int offset, byte[] bytes, int length) {
        ByteBuffer packet = ByteBuffer.allocate(11 + length);
        packet.putInt(round).put((byte) kind).putInt(id).putShort((short) offset);
        if (length != 0) packet.put(bytes, 0, length);
        return Message.newBuilder()
                .setMisc(Misc.newBuilder()
                        .setMeetdeskMoonlightRelay(ByteString.copyFrom(packet.array())))
                .build();
    }

    private void accept(ServerSocket server, int offset) {
        try {
            while (!closed) {
                Socket socket = server.accept();
                if (clients.size() >= 16) {
                    socket.close();
                    continue;
                }
                socket.setTcpNoDelay(true);
                int id = serial.incrementAndGet();
                Tcp connection = new Tcp(socket, id);
                clients.put(id, connection);
                if (closed) {
                    connection.close();
                    return;
                }
                workers.execute(() -> connection.read(offset));
                workers.execute(connection::write);
            }
        } catch (IOException | RejectedExecutionException ignored) {
        }
    }

    private final class Tcp {
        final int id;
        final Socket socket;
        final BlockingQueue<byte[]> queue = new ArrayBlockingQueue<>(32);
        final AtomicInteger finished = new AtomicInteger();

        Tcp(Socket socket, int id) {
            this.socket = socket;
            this.id = id;
        }

        void read(int offset) {
            try {
                send(OPEN, id, offset, null, 0);
                byte[] buf = new byte[LIMIT];
                for (int n; (n = socket.getInputStream().read(buf)) != -1; )
                    send(DATA, id, 0, buf, n);
                send(FIN, id, 0, null, 0);
            } catch (IOException e) {
                abort();
            } finally {
                if (finished.incrementAndGet() == 2) close();
            }
        }

        void write() {
            try {
                while (!socket.isClosed()) {
                    byte[] data = queue.take();
                    if (data.length == 0) break;
                    socket.getOutputStream().write(data);
                }
                if (!socket.isClosed()) socket.shutdownOutput();
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            } catch (IOException e) {
                abort();
            } finally {
                if (finished.incrementAndGet() == 2) close();
            }
        }

        void abort() {
            close(true);
        }

        void close() {
            close(false);
        }

        private void close(boolean reset) {
            synchronized (StreamRelay.this) {
                if (!clients.remove(id, this)) return;
                // Never block the UI on the wire. Queue teardown before activation changes.
                if (reset) enqueueReset.accept(packet(RESET, id, 0, null, 0));
            }
            try {
                socket.close();
            } catch (IOException ignored) {
            }
            queue.clear();
            queue.offer(new byte[0]);
        }
    }

    private void datagrams(DatagramSocket socket, int offset) {
        byte[] buf = new byte[LIMIT + 1];
        DatagramPacket packet = new DatagramPacket(buf, buf.length);
        try {
            while (!closed) {
                packet.setLength(buf.length);
                socket.receive(packet);
                if (packet.getLength() > LIMIT || !packet.getAddress().isLoopbackAddress())
                    continue;
                endpoints.put(offset, packet.getSocketAddress());
                send(DATAGRAM, 0, offset, buf, packet.getLength());
            }
        } catch (IOException ignored) {
        }
    }

    private static native int sendVideoBatch(int fd, int port, ByteBuffer batch, int size);

    // The duplicate descriptor must stay open until the native send returns.
    private synchronized boolean forwardBatch(ByteBuffer data, InetSocketAddress endpoint) {
        if (videoSocket == null || !endpoint.getAddress().equals(loopback)) return false;
        int start = data.position();
        int size = data.remaining();
        if (size > videoBatch.capacity()) return true;
        videoBatch.clear();
        videoBatch.put(data);
        int consumed = sendVideoBatch(videoSocket.getFd(), endpoint.getPort(), videoBatch, size);
        if (consumed == size) return true;
        // Resume at the first unsent datagram if the kernel accepted only a prefix.
        data.position(start + consumed);
        return false;
    }

    void receive(ByteString payload) {
        ByteBuffer b = payload.asReadOnlyByteBuffer();
        if (closed || b.remaining() < 11 || b.getInt() != round) return;
        int kind = b.get(), id = b.getInt(), offset = b.getShort();
        if (kind == DATAGRAM || kind == BATCH) {
            DatagramSocket socket = udp.get(offset);
            SocketAddress endpoint = endpoints.get(offset);
            if (socket == null || endpoint == null || id != 0 || (kind == BATCH && offset != 9))
                return;
            if (kind == BATCH && forwardBatch(b, (InetSocketAddress) endpoint)) return;
            try {
                inboundPacket.setSocketAddress(endpoint);
                for (int count = 0; b.hasRemaining() && count < 8; count++) {
                    if (kind == BATCH && b.remaining() < 2) return;
                    int len = kind == BATCH ? b.getShort() & 65535 : b.remaining();
                    if (len > LIMIT || len > b.remaining()) return;
                    b.get(inboundBytes, 0, len);
                    inboundPacket.setLength(len);
                    socket.send(inboundPacket);
                }
            } catch (IOException ignored) {
            }
        } else {
            Tcp channel = clients.get(id);
            if (channel == null || offset != 0 || b.remaining() > LIMIT) return;
            if (kind == RESET) channel.close();
            else if (kind == FIN && !b.hasRemaining() || kind == DATA && b.hasRemaining()) {
                byte[] data = new byte[b.remaining()];
                b.get(data);
                // A sender buffering the rest of an HTTPS/RTSP reply can otherwise
                // wait a delayed-ACK interval on every negotiation round trip.
                if (kind == DATA) wire.acknowledgeHandshakeData();
                if (!channel.queue.offer(data)) channel.abort();
            }
        }
    }

    public synchronized void close() {
        closed = true;
        if (videoSocket != null) {
            try { videoSocket.close(); } catch (IOException ignored) {}
            videoSocket = null;
        }
        for (ServerSocket server : listeners.values()) {
            try {
                server.close();
            } catch (IOException ignored) {
            }
        }
        for (DatagramSocket socket : udp.values()) socket.close();
        for (Tcp connection : clients.values()) connection.abort();
        workers.shutdownNow();
    }
}
