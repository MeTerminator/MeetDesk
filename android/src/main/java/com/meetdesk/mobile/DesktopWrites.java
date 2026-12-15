package com.meetdesk.mobile;

import hbb.MessageOuterClass.Message;
import hbb.MessageOuterClass.MouseEvent;

import java.util.concurrent.Executor;

/** Replace only unsent, adjacent absolute positions on the session's serial writer. */
final class DesktopWrites {
    private final Executor executor;
    private int generation, buttons;
    private Motion tail;

    DesktopWrites(Executor executor) {
        this.executor = executor;
    }

    private final class Motion implements Runnable {
        Runnable write;

        Motion(Runnable write) {
            this.write = write;
        }

        @Override public void run() {
            Runnable current;
            synchronized (DesktopWrites.this) {
                if (tail == this) tail = null;
                current = write;
            }
            // Never hold the queue lock across a network write.
            current.run();
        }
    }

    synchronized void enqueue(Message input, int epoch, Runnable write) {
        if (input != null && input.hasMouseEvent()) {
            if (generation != epoch) {
                generation = epoch;
                buttons = 0;
                tail = null;
            }
            MouseEvent mouse = input.getMouseEvent();
            int mask = mouse.getMask();
            // Count queued presses, not just presses that reached the socket.
            if ((mask & 7) == 1) buttons |= mask >> 3;
            if ((mask & 7) == 2) buttons &= ~(mask >> 3);
            if (mask == 0 && buttons == 0 && mouse.getModifiersCount() == 0) {
                if (tail != null) {
                    tail.write = write;
                } else {
                    tail = new Motion(write);
                    executor.execute(tail);
                }
                return;
            }
        }
        tail = null;
        executor.execute(write);
    }
}
