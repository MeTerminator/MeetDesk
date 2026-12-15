package com.meetdesk.mobile;

import hbb.MessageOuterClass.DisplayInfo;
import hbb.MessageOuterClass.PeerInfo;

/** Owned by the desktop session. The host may announce the new screen before or after its list. */
final class DisplayRecovery {
    private volatile String lostName;
    private int requested = -1;
    private String requestedName;
    private volatile boolean waitingForFrame;

    boolean missing() { return lostName != null; }
    boolean pending() { return requested >= 0; }
    boolean obscured() { return missing() || waitingForFrame; }

    boolean lost(PeerInfo previous, int index) {
        if (missing()) return false;
        lostName = index >= 0 && index < previous.getDisplaysCount()
                ? previous.getDisplays(index).getName() : "";
        waitingForFrame = false;
        return true;
    }

    int target(PeerInfo screens) {
        if (!missing() || screens.getDisplaysCount() == 0) return -1;
        int primary = -1;
        for (int i = 0; i < screens.getDisplaysCount(); i++) {
            DisplayInfo d = screens.getDisplays(i);
            if (!lostName.isEmpty() && lostName.equals(d.getName())) return i;
            if (primary < 0 && d.getX() == 0 && d.getY() == 0) primary = i;
        }
        return Math.max(0, primary);
    }

    boolean stillPending(PeerInfo screens) {
        return pending() && requested < screens.getDisplaysCount()
                && requestedName.equals(screens.getDisplays(requested).getName());
    }

    int request(PeerInfo screens) {
        if (stillPending(screens)) return -1;
        requested = target(screens);
        if (pending()) requestedName = screens.getDisplays(requested).getName();
        return requested;
    }

    void timeout() { requested = -1; }

    boolean restored() {
        if (!missing()) return false;
        waitingForFrame = true;
        lostName = null;
        requested = -1;
        return true;
    }

    boolean rendered() {
        if (!waitingForFrame) return false;
        waitingForFrame = false;
        return true;
    }
}
