package com.meetdesk.mobile;

import com.google.protobuf.ByteString;
import com.google.protobuf.CodedInputStream;
import com.google.protobuf.CodedOutputStream;
import com.google.protobuf.WireFormat;
import com.google.protobuf.UnsafeByteOperations;
import com.google.protobuf.MessageLite;
import com.iwebpp.crypto.TweetNaclFast;

import hbb.MessageOuterClass.*;
import hbb.Rendezvous.*;

import org.bouncycastle.crypto.digests.Blake2bDigest;

import java.io.*;
import java.net.*;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.Base64;

/** RustDesk's framed TCP stream. Authenticate the signed host identity before sending the grant. */
final class Wire implements Closeable {
    private final Socket socket;
    private final javax.net.ssl.SSLSocketFactory tls;
    private volatile WsFrames ws;
    private int readTimeout = 12000;

    Wire(javax.net.ssl.SSLSocketFactory tls) {
        this.socket = new Socket();
        this.tls = tls;
    }

    Wire(Socket accepted) throws IOException {
        tls = null;
        socket = accepted;
        streams();
    }

    private DataInputStream input;
    private byte[] ciphertextBuffer;
    private OutputStream output;
    private TweetNaclFast.SecretBox tx;
    private byte[] signingKey;
    private WireSecretBox rx;
    private long sent, received;

    void connect(String address, int defaultPort, int timeout) throws Exception {
        if (address.startsWith("wss://")) {
            WsFrames frames = new WsFrames(new URI(address), timeout);
            ws = frames;
            if (tls != null) frames.setSocketFactory(tls);
            if (socket.isClosed()
                    || !frames.connectBlocking(timeout, java.util.concurrent.TimeUnit.MILLISECONDS))
                throw new IOException("WebSocket 连接失败");
            return;
        }
        URI endpoint = new URI("tcp://" + address);
        if (endpoint.getHost() == null) throw new IOException("无效的传输地址");
        socket.connect(
                new InetSocketAddress(
                        endpoint.getHost(),
                        endpoint.getPort() < 0 ? defaultPort : endpoint.getPort()),
                timeout);
        streams();
    }

    private void streams() throws IOException {
        socket.setTcpNoDelay(true);
        socket.setSoTimeout(12000);
        input = new DataInputStream(new BufferedInputStream(socket.getInputStream()));
        output = new BufferedOutputStream(socket.getOutputStream());
    }

    // Linux TCP_QUICKACK (linux/tcp.h). Android exposes setsockoptInt but
    // does not export this constant. The hint is temporary, not a socket mode.
    private static final int TCP_QUICKACK = 12;
    private boolean quickAckUnavailable;

    void acknowledgeHandshakeData() {
        if (ws != null || quickAckUnavailable || socket.isClosed()) return;
        // Duplicate the fd only for handshake records. Never retain an extra
        // reference that could prevent shutdown of a blocked session reader.
        try (android.os.ParcelFileDescriptor fd = android.os.ParcelFileDescriptor.fromSocket(socket)) {
            android.system.Os.setsockoptInt(fd.getFileDescriptor(),
                    android.system.OsConstants.IPPROTO_TCP, TCP_QUICKACK, 1);
        } catch (IOException | android.system.ErrnoException | RuntimeException unavailable) {
            quickAckUnavailable = true;
        }
    }

    void hostTimeout() throws IOException {
        setReadTimeout(0);
    }

    void setReadTimeout(int milliseconds) throws IOException {
        readTimeout = milliseconds;
        if (ws == null) socket.setSoTimeout(milliseconds);
    }

    @Override
    public void close() {
        if (ws != null) ws.close();
        try {
            socket.close();
        } catch (IOException ignored) {
        }
    }

    private static byte[] nonce(long sequence) {
        return ByteBuffer.allocate(24).order(ByteOrder.LITTLE_ENDIAN).putLong(sequence).array();
    }

    synchronized void send(MessageLite message) throws IOException {
        byte[] data = message.toByteArray();
        if (tx != null) data = tx.box(data, nonce(++sent));
        writeFrame(data);
    }

    // Encode the two dedicated protobuf fields directly. In particular, never
    // materialize the OSLogin string as an immutable Java password.
    static byte[] passwordFrame(boolean terminal, byte[] password) throws IOException {
        int outer = terminal ? Message.MISC_FIELD_NUMBER : Message.OS_LOGIN_FIELD_NUMBER;
        int inner = terminal ? Misc.MEETDESK_TERMINAL_PASSWORD_FIELD_NUMBER : OSLogin.PASSWORD_FIELD_NUMBER;
        int size = CodedOutputStream.computeByteArraySize(inner, password);
        byte[] frame = new byte[CodedOutputStream.computeTagSize(outer)
                + CodedOutputStream.computeUInt32SizeNoTag(size) + size];
        CodedOutputStream out = CodedOutputStream.newInstance(frame);
        out.writeTag(outer, WireFormat.WIRETYPE_LENGTH_DELIMITED);
        out.writeUInt32NoTag(size);
        out.writeByteArray(inner, password);
        out.checkNoSpaceLeft();
        return frame;
    }

    boolean encrypted() { return tx != null && rx != null && signingKey != null; }

    byte[] hostKey() { return signingKey.clone(); }

    synchronized boolean sendHostPassword(DesktopSession session, boolean terminal, HostPassword.Access access,
            java.util.function.BooleanSupplier current) throws IOException, java.security.GeneralSecurityException {
        if (!encrypted() || socket.isClosed() || !current.getAsBoolean()) return false;
        if (terminal && access == null) {
            send(Message.newBuilder().setMisc(Misc.newBuilder()
                    .setMeetdeskTerminalPassword(ByteString.EMPTY)).build());
            return true;
        }
        byte[][] boxed = new byte[1][];
        if (!access.use(session, android.os.SystemClock.elapsedRealtime(), current, password -> {
            byte[] frame = passwordFrame(terminal, password);
            try {
                boxed[0] = tx.box(frame, nonce(sent + 1));
            } finally {
                java.util.Arrays.fill(frame, (byte) 0);
            }
        }) || access.cancelled() || !current.getAsBoolean()) return false;
        sent++;
        writeFrame(boxed[0]);
        return true;
    }

    private void writeFrame(byte[] data) throws IOException {
        if (ws != null) {
            try {
                ws.send(data);
            } catch (org.java_websocket.exceptions.WebsocketNotConnectedException e) {
                throw new IOException("WebSocket 连接已关闭", e);
            }
            return;
        }
        int n = data.length;
        int extra = n < 64 ? 0 : n < 16384 ? 1 : n < 4194304 ? 2 : 3;
        int header = (n << 2) | extra;
        for (int i = 0; i <= extra; i++) output.write(header >>> (8 * i));
        output.write(data);
        output.flush();
    }

    byte[] read() throws IOException {
        for (; ; ) {
            byte[] data;
            int length;
            if (ws == null) {
                length = tcpFrameLength();
                if (length == 0) continue;
                // Only ciphertext is reused. The decoded message can retain its plaintext.
                if (rx != null && length <= 64 * 1024) {
                    if (ciphertextBuffer == null || ciphertextBuffer.length < length)
                        ciphertextBuffer = new byte[Math.max(1024, Integer.highestOneBit(length - 1) * 2)];
                    data = ciphertextBuffer;
                } else {
                    data = new byte[length];
                }
                input.readFully(data, 0, length);
            } else {
                data = ws.receive(readTimeout);
                length = data.length;
                if (length == 0) continue;
            }
            if (rx == null) return data;
            data = rx.open(data, length, nonce(++received));
            if (data == null) throw new IOException("会话数据校验失败");
            return data;
        }
    }

    Message readMessage() throws IOException {
        // read() hands off a distinct array per frame. Protobuf byte fields may
        // retain slices of it, including while an audio packet is queued.
        CodedInputStream frame = UnsafeByteOperations.unsafeWrap(read()).newCodedInput();
        frame.enableAliasing(true);
        Message message = Message.parseFrom(frame);
        frame.checkLastTagWas(0);
        return message;
    }

    private int tcpFrameLength() throws IOException {
        int head = input.read();
        if (head < 0) throw new EOFException("远端已断开");
        int extra = head & 3;
        for (int i = 1; i <= extra; i++) {
            int octet = input.read();
            if (octet < 0) throw new EOFException();
            head |= octet << (8 * i);
        }
        int n = head >>> 2;
        if (n > 16 * 1024 * 1024) throw new IOException("画面数据过大");
        return n;
    }

    static IdPk identity(String target, byte[] key, byte[] signed) throws Exception {
        if (key.length != 32 || signed.length <= 64) throw new IOException("设备身份无效");
        byte[] payload = new TweetNaclFast.Signature(key, null).open(signed);
        if (payload == null) throw new IOException("设备签名不匹配");
        IdPk peer = IdPk.parseFrom(payload);
        if (!target.equals(peer.getId()) || peer.getPk().size() != 32)
            throw new IOException("目标设备身份不匹配");
        return peer;
    }

    void handshake(String target, byte[] signingKey) throws Exception {
        exchange(readIdentity(target, signingKey));
    }

    IdPk readIdentity(String target, byte[] signingKey) throws Exception {
        SignedId signed = Message.parseFrom(read()).getSignedId();
        IdPk verified = identity(target, signingKey, signed.getId().toByteArray());
        this.signingKey = signingKey.clone();
        return verified;
    }

    void exchange(IdPk peer) throws Exception {
        int advertised = peer.getKxVersion();
        if (advertised < 1) throw new IOException("请升级被控端以支持分方向会话密钥");
        byte[] remote = peer.getPk().toByteArray();
        TweetNaclFast.Box.KeyPair local = TweetNaclFast.Box.keyPair();
        byte[] master = new byte[32];
        new SecureRandom().nextBytes(master);
        byte[] sealed =
                new TweetNaclFast.Box(remote, local.getSecretKey()).box(master, new byte[24]);
        send(
                Message.newBuilder()
                        .setPublicKey(
                                PublicKey.newBuilder()
                                        .setAsymmetricValue(
                                                ByteString.copyFrom(local.getPublicKey()))
                                        .setSymmetricValue(ByteString.copyFrom(sealed))
                                        .setKxVersion(1))
                        .build());
        tx = new TweetNaclFast.SecretBox(subkey(master, 1, advertised, local.getPublicKey(), remote));
        rx = new WireSecretBox(subkey(master, 2, advertised, local.getPublicKey(), remote));
    }

    void acceptHandshake(String id, TweetNaclFast.Signature.KeyPair signing) throws Exception {
        TweetNaclFast.Box.KeyPair local = TweetNaclFast.Box.keyPair();
        byte[] payload =
                IdPk.newBuilder()
                        .setId(id)
                        .setPk(ByteString.copyFrom(local.getPublicKey()))
                        .setKxVersion(1)
                        .build()
                        .toByteArray();
        byte[] signed =
                new TweetNaclFast.Signature(signing.getPublicKey(), signing.getSecretKey())
                        .sign(payload);
        send(
                Message.newBuilder()
                        .setSignedId(SignedId.newBuilder().setId(ByteString.copyFrom(signed)))
                        .build());
        PublicKey key = Message.parseFrom(read()).getPublicKey();
        if (key.getKxVersion() != 1
                || key.getAsymmetricValue().size() != 32
                || key.getSymmetricValue().size() != 48) throw new IOException("不支持的会话握手");
        byte[] remote = key.getAsymmetricValue().toByteArray();
        byte[] master =
                new TweetNaclFast.Box(remote, local.getSecretKey())
                        .open(key.getSymmetricValue().toByteArray(), new byte[24]);
        if (master == null || master.length != 32) throw new IOException("握手验证失败");
        tx = new TweetNaclFast.SecretBox(subkey(master, 2, 1, remote, local.getPublicKey()));
        rx = new WireSecretBox(subkey(master, 1, 1, remote, local.getPublicKey()));
    }

    private static byte[] subkey(
            byte[] master, int direction, int version, byte[] local, byte[] remote) {
        Blake2bDigest hash = new Blake2bDigest(master, 32, null, null);
        byte[] transcript =
                ByteBuffer.allocate(81)
                        .order(ByteOrder.LITTLE_ENDIAN)
                        .put("rdkx-spl".getBytes(StandardCharsets.US_ASCII))
                        .put((byte) direction)
                        .putInt(version)
                        .putInt(1)
                        .put(local)
                        .put(remote)
                        .array();
        hash.update(transcript, 0, transcript.length);
        byte[] key = new byte[32];
        hash.doFinal(key, 0);
        return key;
    }

    static RelayResponse requestRelay(Wire signal, String target, String key, ConnType type)
            throws Exception {
        signal.send(
                RendezvousMessage.newBuilder()
                        .setPunchHoleRequest(
                                PunchHoleRequest.newBuilder()
                                        .setId(target)
                                        .setLicenceKey(key)
                                        .setConnType(type)
                                        .setVersion("1.4.7")
                                        .setForceRelay(true)
                                        .setNatType(NatType.SYMMETRIC)
                                        .setMeetdeskPath(2))
                        .build());
        for (int i = 0; i < 4; i++) {
            RendezvousMessage reply = RendezvousMessage.parseFrom(signal.read());
            if (reply.hasKeyExchange()) continue;
            if (reply.hasRelayResponse() && !reply.getRelayResponse().getUuid().isEmpty())
                return reply.getRelayResponse();
            throw new IOException("中继未能连接目标设备");
        }
        throw new IOException("中继未响应");
    }

    void joinRelay(RelayResponse reply, String target, String key, ConnType type) throws Exception {
        IdPk host = identity(target, Base64.getDecoder().decode(key), reply.getPk().toByteArray());
        send(
                RendezvousMessage.newBuilder()
                        .setRequestRelay(
                                RequestRelay.newBuilder()
                                        .setUuid(reply.getUuid())
                                        .setLicenceKey(key)
                                        .setConnType(type)
                                        .setId(target))
                        .build());
        handshake(target, host.getPk().toByteArray());
    }
}
