package com.meetdesk.mobile;

import java.util.Locale;

/** Correlates MediaCodec input and output by PTS, including reordered output. */
final class DecoderTiming {
    private static final int WINDOW = 60;
    private final long[] pts = new long[WINDOW], submitted = new long[WINDOW];
    private final boolean[] pending = new boolean[WINDOW];
    private final long[] decodeNs = new long[WINDOW], scheduledNs = new long[WINDOW];
    private int nextInput, nextOutput, count;

    synchronized void submit(long presentationUs, long now) {
        pts[nextInput] = presentationUs;
        submitted[nextInput] = now;
        pending[nextInput] = true;
        nextInput = (nextInput + 1) % WINDOW;
    }

    synchronized void output(long presentationUs, long ready, long scheduled) {
        // Search oldest first so equal timestamps consume distinct input samples.
        for (int i = 0, slot = nextInput; i < WINDOW; i++, slot = (slot + 1) % WINDOW) {
            if (!pending[slot] || pts[slot] != presentationUs || submitted[slot] > ready) continue;
            pending[slot] = false;
            decodeNs[nextOutput] = ready - submitted[slot];
            scheduledNs[nextOutput] = scheduled - ready;
            nextOutput = (nextOutput + 1) % WINDOW;
            count = Math.min(count + 1, WINDOW);
            return;
        }
    }

    synchronized void reset() {
        java.util.Arrays.fill(pending, false);
        nextInput = nextOutput = count = 0;
    }

    String summary() {
        int samples;
        long decode = 0, scheduled = 0;
        synchronized (this) {
            samples = count;
            if (samples == 0) return "";
            for (int i = 0; i < samples; i++) {
                decode += decodeNs[i];
                scheduled += scheduledNs[i];
            }
        }
        return String.format(Locale.ROOT, "\n最近 %d 帧均值 · 解码输入至输出 %.1f ms · 计划等候呈现 %.1f ms",
                samples, decode / (samples * 1e6), scheduled / (samples * 1e6));
    }
}
