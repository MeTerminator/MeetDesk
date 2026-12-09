package com.meetdesk.mobile;

/** Places a wheel-driven swipe near the cursor, including at the screen edges. */
final class PhoneScroll {
    static final class Axis {
        final float from, to;

        Axis(float from, float to) {
            this.from = from;
            this.to = to;
        }
    }

    static Axis axis(float anchor, float delta, int dimension) {
        float last = Math.max(0, dimension - 1);
        float travel = Math.max(-last / 3, Math.min(last / 3, delta));
        float low = Math.max(0, -travel);
        float high = last - Math.max(0, travel);
        float start = Math.max(low, Math.min(high, anchor));
        return new Axis(start, start + travel);
    }
}
