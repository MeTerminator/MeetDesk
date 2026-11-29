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
    private final BlockingQueue<byte[]> inbound = new ArrayBlockingQueue<>(12);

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
    public void onMessage(ByteBuffer data) {
        byte[] bytes = new byte[data.remaining()];
        data.get(bytes);
        if (!inbound.offer(bytes)) close(1009, "receiver busy");
    }

    @Override
    public void onError(Exception error) {
        ended();
    }

    @Override
    public void onClose(int code, String reason, boolean remote) {
        ended();
    }

    private void ended() {
        inbound.clear();
        inbound.offer(END);
    }

    byte[] receive(int timeout) throws IOException {
        try {
            byte[] bytes =
                    timeout == 0 ? inbound.take() : inbound.poll(timeout, TimeUnit.MILLISECONDS);
            if (bytes == END || bytes == null) throw new IOException("WebSocket 会话已断开");
            return bytes;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new IOException(e);
        }
    }
}
