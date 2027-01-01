package com.meetdesk.mobile;

import android.os.Build;

import org.json.*;

import java.io.*;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.security.cert.CertificateFactory;
import java.security.cert.X509Certificate;

import javax.net.ssl.*;

final class Account {
    static final class InvalidCredentials extends IOException {
        InvalidCredentials() { super("账号或密码无效，请重新登录"); }
    }

    static final class ServiceError extends IOException {
        final int code;

        ServiceError(String method, String path, int code) {
            super(description(method, path, code));
            this.code = code;
        }

        private static String description(String method, String path, int code) {
            if (code == 401) return "账号登录已失效，请重新登录（401）";
            if ("qr/scan".equals(path) && code == 410) return "二维码已失效，请确认服务器一致并重新获取";
            if (code == 423) return "客户端已锁定";
            if ("client-lock".equals(path)) {
                if (code == 403) return "锁定密码错误，请重试";
                if (code == 404 || code == 405) return ClientLock.UPGRADE;
                if (code == 429) return "尝试次数过多，请稍后再试";
            }
            if ("wireless-display".equals(path)) {
                if (code == 404 || code == 409 || code == 410) return "无线副屏邀请已取消、过期或电脑已离线";
                if (code == 403) return "无法使用这个无线副屏邀请";
            }
            if ("POST".equals(method) && "sessions".equals(path)) {
                if (code == 404) return "无法访问此设备，请返回设备列表刷新（404）";
                if (code == 409) return "请确认两端在线、主机已开启共享，并关闭已有的同类会话后重试（409）";
            }
            if (code == 404 && "GET".equals(method) && path.startsWith("sessions/")
                    && path.indexOf('/', "sessions/".length()) < 0)
                return "会话授权已失效，请重新连接（404）";
            return "账号服务返回 " + code + (code == 409 ? "，设备或会话状态已改变" : "");
        }
    }

    final String base;
    final ClientLock clientLock = new ClientLock();
    volatile String token = "";
    String device, refreshToken;
    JSONObject transport;

    final SSLSocketFactory tls;

    Account(String address, byte[] privateCa) throws Exception {
        URI uri = new URI(address.trim());
        boolean testHttp =
                "http".equalsIgnoreCase(uri.getScheme())
                        && uri.getHost() != null
                        && android.security.NetworkSecurityPolicy.getInstance()
                                .isCleartextTrafficPermitted(uri.getHost());
        if ((!"https".equalsIgnoreCase(uri.getScheme()) && !testHttp)
                || uri.getHost() == null
                || uri.getUserInfo() != null
                || uri.getQuery() != null
                || uri.getFragment() != null) throw new IOException("请输入 HTTPS 账号服务地址");
        if (privateCa == null) {
            tls = null;
        } else {
            X509Certificate cert =
                    (X509Certificate)
                            CertificateFactory.getInstance("X.509")
                                    .generateCertificate(new ByteArrayInputStream(privateCa));
            if (cert.getBasicConstraints() < 0) throw new IOException("请选择 CA 证书");
            KeyStore roots = KeyStore.getInstance(KeyStore.getDefaultType());
            roots.load(null);
            roots.setCertificateEntry("account-ca", cert);
            TrustManagerFactory trust =
                    TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
            trust.init(roots);
            SSLContext context = SSLContext.getInstance("TLS");
            context.init(null, trust.getTrustManagers(), null);
            tls = context.getSocketFactory();
        }
        base = uri.toASCIIString().replaceAll("/+$", "");
    }

    String call(String method, String path, JSONObject body) throws Exception {
        long started = clientLock.generation();
        if (!clientLock.allows(started, method, path)) throw new ServiceError(method, path, 423);
        HttpURLConnection connection =
                (HttpURLConnection) new URL(base + "/v1/" + path).openConnection();
        try {
            if (tls != null && connection instanceof HttpsURLConnection)
                ((HttpsURLConnection) connection).setSSLSocketFactory(tls);
            connection.setInstanceFollowRedirects(false);
            connection.setConnectTimeout(4500);
            connection.setReadTimeout(4500);
            connection.setRequestMethod(method);
            if (!token.isEmpty()) connection.setRequestProperty("Authorization", "Bearer " + token);
            if (body != null) {
                connection.setDoOutput(true);
                connection.setRequestProperty("Content-Type", "application/json");
                byte[] bytes = body.toString().getBytes(StandardCharsets.UTF_8);
                try (OutputStream out = connection.getOutputStream()) {
                    out.write(bytes);
                } finally { java.util.Arrays.fill(bytes, (byte) 0); }
            }
            int code = connection.getResponseCode();
            if (code == 423) clientLock.update(started, ClientLock.State.LOCKED);
            if (code == 401 && path.equals("login")) throw new InvalidCredentials();
            if (code / 100 != 2) throw new ServiceError(method, path, code);
            try (InputStream in = connection.getInputStream();
                    ByteArrayOutputStream out = new ByteArrayOutputStream()) {
                byte[] buffer = new byte[4096];
                int n;
                while ((n = in.read(buffer)) >= 0) {
                    if (out.size() + n > 1024 * 1024) throw new IOException("响应过大");
                    out.write(buffer, 0, n);
                }
                String data = out.toString("UTF-8");
                if ("pulse".equals(path) && !data.isEmpty())
                    readClientLock(started, new JSONObject(data));
                if (!clientLock.allows(started, method, path)) throw new ServiceError(method, path, 423);
                return data;
            }
        } finally {
            connection.disconnect();
        }
    }

    void login(String user, String password, String install) throws Exception {
        JSONObject reply =
                new JSONObject(
                        call(
                                "POST",
                                "login",
                                new JSONObject()
                                        .put("username", user)
                                        .put("password", password)
                                        .put("name", Build.MODEL)
                                        .put("arch", Build.SUPPORTED_ABIS[0])
                                        .put("platform", "android")
                                        .put("installKey", install)));
        accept(reply);
    }

    void resume(String id, String secret) throws Exception {
        JSONObject reply = new JSONObject(call("POST", "refresh",
                new JSONObject().put("deviceId", id).put("refreshToken", secret)));
        if (!id.equals(reply.getString("deviceId"))) throw new IOException("设备身份已改变");
        accept(reply);
    }

    private void accept(JSONObject reply) throws Exception {
        refreshToken = reply.getString("refreshToken");
        token = reply.getString("token");
        presence = new SessionPulse();
        device = reply.getString("deviceId");
        transport = reply.getJSONObject("transport");
        shareOptions = reply.optJSONObject("shareOptions");
        readClientLock(clientLock.generation(), reply);
    }

    private void readClientLock(long started, JSONObject reply) {
        if (!reply.has("clientLock")) return; // Legacy service.
        try {
            clientLock.update(started, ClientLock.State.read(reply.getJSONObject("clientLock")));
        } catch (JSONException | IOException invalid) {
            clientLock.update(started, ClientLock.State.LOCKED);
        }
    }

    ClientLock.State lockRequest(String action, char[] password, char[] current) throws Exception {
        long started = clientLock.generation();
        JSONObject request = null;
        if (action != null) {
            request = new JSONObject().put("action", action);
            if (password != null) request.put("password", new String(password));
            if (current != null) request.put("currentPassword", new String(current));
        }
        String data = call(action == null ? "GET" : "POST", "client-lock", request);
        ClientLock.State result = ClientLock.State.read(new JSONObject(data));
        clientLock.update(started, result);
        return result;
    }

    private HostTransport sharingHost;
    private JSONObject shareOptions;

    String sharingPreferenceKey() {
        return "share/" + base + "/" + device + "/";
    }

    void cacheShareOptions(android.content.SharedPreferences prefs) {
        if (shareOptions == null) return; // Legacy broker or no preference yet.
        String key = sharingPreferenceKey();
        prefs.edit().putBoolean(key + "root", shareOptions.optBoolean("root"))
                .putBoolean(key + "audio", shareOptions.optBoolean("audio"))
                .putBoolean(key + "input", shareOptions.optBoolean("input"))
                .putBoolean(key + "tools", shareOptions.optBoolean("tools")).apply();
    }

    synchronized void enableSharing(HostTransport host, boolean alreadySharing,
            JSONObject options, android.content.SharedPreferences prefs) throws Exception {
        if (clientLock.state().locked) {
            if (!alreadySharing) throw new ServiceError("PUT", "sharing", 423);
        } else {
            if (sharingHost != null && sharingHost != host)
                call("PUT", "sharing", new JSONObject().put("enabled", false));
            call("PUT", "sharing", new JSONObject().put("enabled", true).put("shareOptions", options));
            shareOptions = options;
            cacheShareOptions(prefs);
        }
        sharingHost = host;
    }

    synchronized void disableSharing(HostTransport host) throws Exception {
        if (sharingHost != host) return;
        sharingHost = null;
        if (!clientLock.state().locked) {
            try {
                call("PUT", "sharing", new JSONObject().put("enabled", false));
                return;
            } catch (ServiceError failure) {
                if (failure.code != 423) throw failure;
            }
        }
        // Locked brokers freeze sharing settings. Stopping the projection must
        // still withdraw the incoming endpoint and its outstanding grants.
        call("POST", "pulse", new JSONObject().put("signaling_online", false));
    }

    // Use a dedicated lock so an in-flight device refresh can also satisfy
    // startup. Lease renewals and device refreshes still send their own pulse.
    static final class SessionPulse {
        interface Request { void send() throws Exception; }
        private long last = -1;

        synchronized void send(boolean starting, java.util.function.LongSupplier clock, Request request)
                throws Exception {
            long now = clock.getAsLong();
            if (starting && last >= 0 && now >= last && now - last < 4000) return;
            last = -1;
            request.send();
            last = now;
        }
    }

    private volatile SessionPulse presence = new SessionPulse();

    void pulse() throws Exception {
        pulse(false);
    }

    void pulse(boolean starting) throws Exception {
        pulse(starting, false);
    }

    WirelessDisplay.Invitation pulse(boolean starting, boolean available) throws Exception {
        WirelessDisplay.Invitation[] result = new WirelessDisplay.Invitation[1];
        presence.send(starting, android.os.SystemClock::elapsedRealtime, () -> {
            // Only HostTransport may advertise an active share while locked.
            if (clientLock.state().locked) throw new ServiceError("POST", "pulse", 423);
            JSONObject request = new JSONObject().put("signaling_online", true);
            if (available) request.put("wireless_display", true);
            String data = call("POST", "pulse", request);
            if (available && !data.isEmpty()) result[0] = WirelessDisplay.Invitation.from(
                    new JSONObject(data).optJSONObject("wirelessDisplay"));
        });
        return result[0];
    }

    String wirelessDisplay(String action, String id) throws Exception {
        return call("POST", "wireless-display", new JSONObject().put("action", action).put("id", id));
    }
}
