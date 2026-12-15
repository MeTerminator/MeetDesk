package com.meetdesk.mobile;

/** One presentation clock per decoder, shared by RustDesk and Moonlight. */
final class FramePacing {
    private final boolean control;
    private final long marginNs;
    private long lastPtsUs, presentationNs, sourceDeadlineNs, startupAdvanceNs;
    private boolean started;

    FramePacing(boolean control) {
        this.control = control;
        marginNs = control ? 24_000_000L : 32_000_000L;
        startupAdvanceNs = marginNs;
    }

    long schedule(long ptsUs, long now, int fps, boolean localMoonlight) {
        long stepUs = ptsUs - lastPtsUs;
        long periodNs = 1_000_000_000L / fps;
        if (!started || stepUs <= 0 || stepUs > 250_000) {
            // A control frame after an idle desktop is usually an input response.
            boolean resumedControl = control && started && stepUs > 250_000;
            sourceDeadlineNs = presentationNs = resumedControl ? now : now + marginNs;
            if (started && stepUs > 250_000) startupAdvanceNs = 0;
        } else {
            sourceDeadlineNs += stepUs * 1000;
            // Absorb jitter around the requested cadence and follow larger source gaps.
            long next = presentationNs + periodNs;
            long phaseError = sourceDeadlineNs - next;
            presentationNs = Math.abs(phaseError) < periodNs
                    ? next + phaseError / 8 : sourceDeadlineNs;
            if (presentationNs < now || presentationNs > now + 90_000_000L) {
                sourceDeadlineNs = presentationNs = now + marginNs;
            } else if (control && localMoonlight && stepUs * 1000 <= 2 * periodNs) {
                // Preserve 1.75 periods for jitter and ease back without a jump.
                long excessNs = presentationNs - now - (periodNs + 3 * periodNs / 4);
                if (excessNs > 0) {
                    long adjustmentNs = Math.min(excessNs, periodNs / 64);
                    presentationNs -= adjustmentNs;
                    sourceDeadlineNs -= adjustmentNs;
                }
            }
        }
        started = true;
        lastPtsUs = ptsUs;
        // Present the first picture immediately. Keep the steady-state clock intact
        // and restore its cushion gradually instead of pausing on the second frame.
        long scheduled = Math.max(now, presentationNs - startupAdvanceNs);
        startupAdvanceNs = Math.max(0L, startupAdvanceNs - periodNs / 8);
        return scheduled;
    }
}
