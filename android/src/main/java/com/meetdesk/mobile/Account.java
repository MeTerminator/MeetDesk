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
        ServiceError(String method, String path, int code) {
            super(description(method, path, code));
        }

        private static String description(String method, String path, int code) {
            if (code == 401) return "账号登录已失效，请重新登录（401）";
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
    String token = "", device;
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
                try (OutputStream out = connection.getOutputStream()) {
                    out.write(body.toString().getBytes(StandardCharsets.UTF_8));
                }
            }
            int code = connection.getResponseCode();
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
                return out.toString("UTF-8");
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
        token = reply.getString("token");
        presence = new SessionPulse();
        device = reply.getString("deviceId");
        transport = reply.getJSONObject("transport");
    }

    private HostTransport sharingHost;

    synchronized void enableSharing(HostTransport host) throws Exception {
        if (sharingHost != null && sharingHost != host)
            call("PUT", "sharing", new JSONObject().put("enabled", false));
        call("PUT", "sharing", new JSONObject().put("enabled", true));
        sharingHost = host;
    }

    synchronized void disableSharing(HostTransport host) throws Exception {
        if (sharingHost != host) return;
        call("PUT", "sharing", new JSONObject().put("enabled", false));
        sharingHost = null;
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
        presence.send(starting, android.os.SystemClock::elapsedRealtime,
                () -> call("POST", "pulse", new JSONObject().put("signaling_online", true)));
    }
}
