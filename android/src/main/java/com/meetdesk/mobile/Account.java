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
            if (code / 100 != 2)
                throw new IOException(
                        "账号服务返回 "
                                + code
                                + (code == 401 ? "，请检查账号并重新登录" : code == 409 ? "，设备或会话状态已改变" : ""));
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

    void pulse() throws Exception {
        call("POST", "pulse", new JSONObject().put("signaling_online", true));
    }
}
