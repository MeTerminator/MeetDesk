package com.meetdesk.mobile;

/** One presentation clock per decoder, shared by RustDesk and Moonlight. */
final class FramePacing {
    private static final long DIRECT_LEAD_NS = 1_000_000_000L / 60;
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
        boolean directControl = control && localMoonlight;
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
                // A late direct-control picture already missed its deadline. Show it
                // now and rebuild the jitter buffer at the same rate as on startup.
                long bufferNs = directControl ? DIRECT_LEAD_NS : marginNs;
                if (directControl && presentationNs < now) startupAdvanceNs = bufferNs;
                sourceDeadlineNs = presentationNs = now + bufferNs;
            } else if (directControl && stepUs * 1000 <= 2 * periodNs) {
                // Keep up to one 60 Hz frame of lead, or 1.75 periods at high refresh.
                long targetNs = Math.min(DIRECT_LEAD_NS, periodNs + 3 * periodNs / 4);
                long excessNs = presentationNs - now - targetNs;
                if (excessNs > 0) {
                    // Match the startup ramp and avoid large jumps at low frame rates.
                    long adjustmentNs = Math.min(excessNs, Math.min(periodNs / 8, 2_000_000L));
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
