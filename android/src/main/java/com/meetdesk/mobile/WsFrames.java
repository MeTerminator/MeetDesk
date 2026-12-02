package com.meetdesk.mobile;

import org.java_websocket.client.WebSocketClient;
import org.java_websocket.drafts.Draft_6455;
import org.java_websocket.handshake.ServerHandshake;

import java.io.IOException;
import java.net.URI;
import java.nio.ByteBuffer;
import java.util.Collections;
import java.util.concurrent.*;

import javax.net.ssl.SSLParameters;

final class WsFrames extends WebSocketClient {
    private static final byte[] END = new byte[0];
    // Reserve one slot for END so a peer close preserves already received frames.
    private final BlockingQueue<byte[]> inbound = new ArrayBlockingQueue<>(13);
    private IOException failure;

    WsFrames(URI uri, int timeout) {
        super(uri, new Draft_6455(Collections.emptyList(), 16 * 1024 * 1024), null, timeout);
    }

    @Override
    protected void onSetSSLParameters(SSLParameters params) {
        params.setEndpointIdentificationAlgorithm("HTTPS");
    }

    @Override
    public void onOpen(ServerHandshake handshake) {}

    @Override
    public void onMessage(String text) {
        close(1003, "binary frames required");
    }

    @Override
    public synchronized void onMessage(ByteBuffer data) {
        if (failure != null) return;
        if (inbound.remainingCapacity() <= 1) {
            ended(new IOException("中继接收缓冲区已满"));
            close(1009, "receiver busy");
            return;
        }
        byte[] bytes = new byte[data.remaining()];
        data.get(bytes);
        inbound.add(bytes);
    }

    @Override
    public void onError(Exception error) {
        ended(new IOException("WebSocket 传输异常", error));
    }

    @Override
    public void onClose(int code, String reason, boolean remote) {
        ended(new java.io.EOFException("WebSocket 会话已断开"));
    }

    private synchronized void ended(IOException cause) {
        if (failure != null) return;
        failure = cause;
        inbound.add(END);
    }

    byte[] receive(int timeout) throws IOException {
        try {
            byte[] bytes =
                    timeout == 0 ? inbound.take() : inbound.poll(timeout, TimeUnit.MILLISECONDS);
            if (bytes == null) throw new java.net.SocketTimeoutException("WebSocket 接收超时");
            if (bytes == END) {
                inbound.offer(END);
                throw failure;
            }
            return bytes;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new IOException(e);
        }
    }
}
