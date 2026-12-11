package com.meetdesk.mobile;

/** Places a wheel-driven swipe near the cursor, including at the screen edges. */
final class PhoneScroll {
    float dx, dy;
    private long lastUpdate;
    static final int IDLE_MS = 100;
    boolean active;
    float touchX, touchY;

    void add(float x, float y, long now) {
        if (!active && now - lastUpdate > IDLE_MS) clear();
        lastUpdate = now;
        dx += x;
        dy += y;
    }

    boolean ready(int touchSlop) {
        return Math.max(Math.abs(dx), Math.abs(dy)) > touchSlop * 2;
    }

    void beginAtPointer(float x, float y) {
        touchX = x;
        touchY = y;
        active = true;
    }

    void drag(int width, int height) {
        touchX = Math.max(0, Math.min(width - 1, touchX + dx));
        touchY = Math.max(0, Math.min(height - 1, touchY + dy));
        clear();
    }

    void begin(float x, float y, int width, int height) {
        // Leave room in the direction of travel when the cursor is at an edge.
        touchX = axis(x, Math.signum(dx) * width / 3f, width).from;
        touchY = axis(y, Math.signum(dy) * height / 3f, height).from;
        active = true;
    }

    boolean idle(long now) {
        return now - lastUpdate >= IDLE_MS;
    }

    void move(int width, int height) {
        // A burst can contain accelerated trackpad deltas spanning several screens.
        // Consume it once, preserving direction and bounding one frame's travel.
        float divisor = Math.max(1f, Math.max(Math.abs(dx) * 12 / width, Math.abs(dy) * 12 / height));
        touchX = Math.max(0, Math.min(width - 1, touchX + dx / divisor));
        touchY = Math.max(0, Math.min(height - 1, touchY + dy / divisor));
        clear();
    }

    void clear() {
        dx = dy = 0;
    }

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
