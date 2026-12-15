package com.meetdesk.mobile;

import android.view.MotionEvent;

/** One contact set per Sunshine connection, guarded by the stream lock. */
final class TouchContacts {
    interface Sender {
        void send(int kind, int id, float x, float y, float pressure);
    }

    private final Sender sender;
    private int active;

    TouchContacts(Sender sender) {
        this.sender = sender;
    }

    void cancel() {
        if (active == 0) return;
        active = 0;
        sender.send(7, 0, 0, 0, 0); // LI_TOUCH_EVENT_CANCEL_ALL
    }

    void event(int action, boolean canceled, int id, float x, float y, float pressure) {
        // Android pointer IDs occupy bits 0 through 31, independently of pointer index.
        if (id < 0 || id >= Integer.SIZE) return;
        int bit = 1 << id;
        int kind;
        switch (action) {
            case MotionEvent.ACTION_DOWN:
                cancel();
                active = bit;
                kind = 1;
                break;
            case MotionEvent.ACTION_POINTER_DOWN:
                // A secondary finger cannot start a gesture carried over from another stream.
                if (active == 0 || (active & bit) != 0) return;
                active |= bit;
                kind = 1;
                break;
            case MotionEvent.ACTION_MOVE:
                if ((active & bit) == 0) return;
                kind = 3;
                break;
            case MotionEvent.ACTION_POINTER_UP:
            case MotionEvent.ACTION_UP:
                if ((active & bit) == 0) return;
                active &= ~bit;
                kind = canceled ? 4 : 2;
                break;
            default:
                return;
        }
        sender.send(kind, id, x, y, pressure);
    }
}
