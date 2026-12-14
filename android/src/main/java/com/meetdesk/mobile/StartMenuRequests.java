package com.meetdesk.mobile;

/** Tracks a Windows app request across the UI, input queue and desktop reader. */
final class StartMenuRequests {
    static final int TIMEOUT_MS = 22_000;
    static final String SECURE = "Windows 处于安全桌面，请返回普通桌面后重试";
    static final String SECURE_REPLY = "{\"error\":\"" + SECURE + "\"}";

    private boolean secure;
    private long sequence, pending, deadline;

    synchronized long begin(long now) {
        if (secure) return 0;
        deadline = now + TIMEOUT_MS;
        return pending = ++sequence;
    }

    synchronized boolean active(long ticket, long now) {
        return ticket != 0 && ticket == pending && now < deadline;
    }

    synchronized void cancel(long ticket) {
        if (ticket == pending) pending = 0;
    }

    synchronized void replied() {
        pending = 0;
    }

    /** Notify the user once only if the secure desktop interrupted a live request. */
    synchronized boolean desktopChanged(boolean locked, long now) {
        secure = locked;
        if (!locked) return false;
        boolean interrupted = active(pending, now);
        pending = 0;
        return interrupted;
    }
}
