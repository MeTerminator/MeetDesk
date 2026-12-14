package com.meetdesk.mobile;

import hbb.MessageOuterClass.MeetdeskStreamOffer;

/** Only the desktop session that received this offer may resume it. */
final class PausedStream {
    final MeetdeskStreamOffer offer;
    private final int display;
    private final boolean hdr;
    private final long pausedAt;

    PausedStream(MeetdeskStreamOffer offer, int display, boolean hdr, long pausedAt) {
        this.offer = offer;
        this.display = display;
        this.hdr = hdr;
        this.pausedAt = pausedAt;
    }

    boolean matches(int round, int display, boolean hdr, long now) {
        return offer.getId() == round && this.display == display && this.hdr == hdr
                && now - pausedAt < 60_000;
    }
}
