package com.meetdesk.mobile;

import org.json.JSONObject;
import java.io.IOException;
import java.util.HashSet;
import java.util.Set;

/** Controller access for this installation only. Incoming shares are never registered here. */
final class ClientLock {
    static final String UPGRADE = "请升级账号服务后使用客户端锁定";
    static final class State {
        static final State UNSUPPORTED = new State(false, false, false);
        static final State LOCKED = new State(true, true, true);
        final boolean supported, locked, configured;

        private State(boolean supported, boolean locked, boolean configured) {
            this.supported = supported;
            this.locked = locked;
            this.configured = configured;
        }

        static State read(JSONObject value) throws IOException {
            return parse(value.opt("locked"), value.opt("configured"));
        }

        static State parse(Object locked, Object configured) throws IOException {
            if (!(locked instanceof Boolean) || !(configured instanceof Boolean)
                    || ((boolean) locked && !(boolean) configured))
                throw new IOException("账号服务返回的锁定状态无效");
            return new State(true, (boolean) locked, (boolean) configured);
        }
    }

    private final Set<AutoCloseable> sessions = new HashSet<>();
    private volatile State state = State.UNSUPPORTED;
    private volatile long generation;
    private Runnable listener;

    State state() { return state; }
    long generation() { return generation; }
    synchronized void observe(Runnable listener) { this.listener = listener; }

    synchronized boolean attach(long started, AutoCloseable session) {
        if (state.locked || started != generation) return false;
        sessions.add(session);
        return true;
    }

    synchronized void detach(AutoCloseable session) { sessions.remove(session); }

    // An old heartbeat or HTTP error must not undo a newer lock or unlock.
    void update(long started, State next) {
        Runnable notify;
        AutoCloseable[] active;
        synchronized (this) {
            if (started != generation || state.locked) return;
            state = next;
            if (!next.locked) return;
            generation++;
            active = sessions.toArray(new AutoCloseable[0]);
            sessions.clear();
            notify = listener;
        }
        if (notify != null) notify.run();
        for (AutoCloseable session : active) {
            try { session.close(); } catch (Exception ignored) {}
        }
    }

    synchronized void release(State result) throws IOException {
        if (!result.supported || result.locked) throw new IOException("客户端尚未解锁");
        generation++;
        state = result;
    }

    boolean allows(long started, String method, String path) {
        return (!state.locked && started == generation)
                || ("client-lock".equals(path) && ("GET".equals(method) || "POST".equals(method)))
                || ("POST".equals(method) && "pulse".equals(path));
    }

    static boolean valid(CharSequence password) {
        int count = Character.codePointCount(password, 0, password.length());
        if (count < 8 || count > 128) return false;
        boolean visible = false;
        for (int i = 0; i < password.length();) {
            int point = Character.codePointAt(password, i);
            if (Character.isISOControl(point) || Character.getType(point) == Character.SURROGATE) return false;
            if (!Character.isWhitespace(point) && !Character.isSpaceChar(point)) visible = true;
            i += Character.charCount(point);
        }
        return visible;
    }

    static String masked(String account) {
        int n = account.codePointCount(0, account.length());
        if (n < 3) return "••••";
        return account.substring(0, account.offsetByCodePoints(0, 1)) + "••••"
                + account.substring(account.offsetByCodePoints(0, n - 1));
    }
}
