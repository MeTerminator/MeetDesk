package com.meetdesk.mobile;

/** Only the desktop session that received this offer may resume it. */
final class PausedStream {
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

    SunshineStream.Handshake resume(int round, int display, boolean hdr, long now) {
        return handshake.offer.getId() == round && this.display == display && this.hdr == hdr
                && now >= pausedAt && now - pausedAt < 60_000 ? handshake : null;
    }
}
