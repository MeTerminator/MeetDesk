package com.meetdesk.mobile;

import android.content.Context;
import android.content.SharedPreferences;
import org.json.JSONObject;

import java.io.IOException;
import java.util.Base64;

/** Journal the lock before sending it. A network failure never clears the journal. */
final class ClientLockStore {
    private static final String DEVICE = "locked-device", PENDING = "client-lock-pending";
    private final SharedPreferences prefs;
    private final EncryptedPassword session;

    ClientLockStore(Context context, SharedPreferences prefs) {
        this.prefs = prefs;
        session = new EncryptedPassword(context, "client-lock-session", "MeetDesk.ClientLock.Session");
    }

    boolean required() { return prefs.contains(DEVICE); }
    boolean pending() { return prefs.getBoolean(PENDING, false); }
    String user() { return prefs.getString("user", ""); }

    boolean mark(Account account, boolean pending) {
        return prefs.edit().putString(DEVICE, account.device).putBoolean(PENDING, pending).commit();
    }

    private void check(Account account) throws IOException {
        if (account.device == null || !account.device.equals(prefs.getString(DEVICE, ""))
                || !account.base.equals(prefs.getString("server", "")))
            throw new IOException("本机身份已变更");
    }

    void save(Account account) {
        try {
            check(account);
            session.save(new JSONObject().put("token", account.token).put("device", account.device)
                    .put("refreshToken", account.refreshToken).put("transport", account.transport).put("server", account.base)
                    .put("user", user()).put("ca", prefs.getString("ca", "")).toString());
        } catch (Exception unavailable) {
            // Recovery can ask for the original account password. Never store a cleartext token.
            try { session.forget(); } catch (Exception ignored) {}
        }
    }

    private Account original() throws Exception {
        String ca = prefs.getString("ca", null);
        return new Account(prefs.getString("server", ""), ca == null ? null : Base64.getDecoder().decode(ca));
    }

    Account restore() throws Exception {
        Account active = ShareService.owner;
        if (active != null) {
            check(active);
            return active;
        }
        JSONObject saved = new JSONObject(session.read());
        Account account = original();
        account.device = saved.getString("device");
        check(account);
        if (!account.base.equals(saved.getString("server")) || !user().equals(saved.getString("user"))
                || !prefs.getString("ca", "").equals(saved.getString("ca"))) throw new IOException();
        account.token = saved.getString("token");
        account.refreshToken = saved.optString("refreshToken", null);
        account.transport = saved.getJSONObject("transport");
        account.clientLock.update(account.clientLock.generation(), ClientLock.State.LOCKED);
        return account;
    }

    Account reauthenticate(char[] password) throws Exception {
        Account account = original();
        String install = prefs.getString("install", "");
        if (install.isEmpty()) throw new IOException();
        account.login(user(), new String(password), install);
        check(account);
        if (!account.clientLock.state().supported) throw new IOException(ClientLock.UPGRADE);
        account.clientLock.update(account.clientLock.generation(), ClientLock.State.LOCKED);
        save(account);
        return account;
    }

    void clear() throws Exception {
        // Destroy the recovery key before removing the launch barrier.
        if (session.enabled()) session.forget();
        if (!prefs.edit().remove(DEVICE).remove(PENDING).commit()) throw new IOException();
    }
}
