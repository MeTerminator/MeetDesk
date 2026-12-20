package com.meetdesk.mobile;

import java.util.concurrent.atomic.AtomicReference;

/** One challenge per authenticated terminal connection, only before LoginResponse. */
final class HostVerification {
    private enum State { NEW, ASKED, QUEUED, SENT, FINISHED }
    private final AtomicReference<State> state = new AtomicReference<>(State.NEW);
    private final String mode, platform;
    private final boolean trusted;

    HostVerification(String mode, String platform, String target, String peer, boolean encrypted) {
        this.mode = mode;
        this.platform = normalize(platform);
        trusted = encrypted && !this.platform.isEmpty() && target.length() >= 23
                && peer.equals("m" + target.substring(0, 23));
    }

    private static String normalize(String platform) {
        if ("windows".equalsIgnoreCase(platform)) return "Windows";
        if ("macos".equalsIgnoreCase(platform) || "mac os".equalsIgnoreCase(platform)) return "macOS";
        return "";
    }

    boolean desktop(String reported) {
        return trusted && "control".equals(mode) && platform.equals(normalize(reported));
    }

    boolean terminal() { return trusted && "terminal".equals(mode); }

    boolean challenge(String reported) {
        return terminal() && platform.equals(reported) && state.compareAndSet(State.NEW, State.ASKED);
    }

    boolean waiting() { return state.get() == State.ASKED; }
    boolean queue() { return state.compareAndSet(State.ASKED, State.QUEUED); }
    boolean queued() { return state.get() == State.QUEUED; }
    void sent() { state.compareAndSet(State.QUEUED, State.SENT); }

    synchronized boolean acceptLogin(String reported) {
        State before = state.getAndSet(State.FINISHED);
        return before == State.NEW || (before == State.SENT && platform.equals(normalize(reported)));
    }
}
