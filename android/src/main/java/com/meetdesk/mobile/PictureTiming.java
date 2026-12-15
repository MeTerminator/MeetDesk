package com.meetdesk.mobile;

/** Time to the first output submitted to the surface, not physical scan-out. */
final class PictureTiming {
    private long start, selected;
    private boolean started, pending, target;
    private String first = "", change = "";

    synchronized void begin(long now) {
        start = now;
        started = true;
    }

    synchronized void select(boolean sunshine, boolean active, long now) {
        target = sunshine;
        pending = sunshine != active;
        selected = now;
    }

    synchronized void cancel() {
        pending = false;
    }

    synchronized void submit(boolean sunshine, long now) {
        String kernel = sunshine ? "Sunshine" : "RustDesk";
        if (started) {
            first = "\n会话首帧提交 · " + kernel + " " + (now - start) + " ms";
            started = false;
        }
        if (pending && target == sunshine) {
            change = "\n上次手动切换至 " + kernel + " · 首帧提交 " + (now - selected) + " ms";
            pending = false;
        }
    }

    synchronized String summary() {
        return first + change;
    }
}
