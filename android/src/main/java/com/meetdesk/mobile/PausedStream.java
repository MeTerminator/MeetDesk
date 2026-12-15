package com.meetdesk.mobile;

/** Only the desktop session that received this offer may resume it. */
final class PausedStream {
    static final long LIFETIME_MS = 60_000;

    // Keep the immutable pin and TLS context together with the exact offer.
    // Relay sockets, server state, stream keys and decoder selection are always new.
    private final SunshineStream.Handshake handshake;
    private final int display;
    private final boolean hdr;
    private final long pausedAt;

    PausedStream(SunshineStream.Handshake handshake, int display, boolean hdr, long pausedAt) {
        this.handshake = handshake;
        this.display = display;
        this.hdr = hdr;
        this.pausedAt = pausedAt;
    }

    boolean expired(long now) {
        return now < pausedAt || now - pausedAt >= LIFETIME_MS;
    }

    SunshineStream.Handshake resume(int round, int display, boolean hdr, long now) {
        return handshake.offer.getId() == round && this.display == display && this.hdr == hdr
                && !expired(now) ? handshake : null;
    }
}
