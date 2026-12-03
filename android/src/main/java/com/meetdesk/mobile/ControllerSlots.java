package com.meetdesk.mobile;

/** Tracks the four XInput player slots for one stream. Accessed on the input thread. */
final class ControllerSlots {
    interface Output {
        boolean send(int player, int activeMask, Pad pad);
    }

    static final class Pad {
        final int device, player;
        Runnable stopRumble;
        int buttons, hat, lt, rt, lx, ly, rx, ry;

        Pad(int device, int player) {
            this.device = device;
            this.player = player;
        }
    }

    private final Pad[] players = new Pad[4];
    private final Output output;
    private int activeMask;

    ControllerSlots(Output output) {
        this.output = output;
    }

    synchronized Pad player(int number) {
        return number >= 0 && number < players.length ? players[number] : null;
    }

    synchronized Pad find(int device) {
        for (Pad pad : players) if (pad != null && pad.device == device) return pad;
        return null;
    }

    synchronized Pad acquire(int device) {
        Pad existing = find(device);
        if (existing != null) return existing;
        for (int i = 0; i < players.length; i++) {
            if (players[i] != null) continue;
            Pad pad = new Pad(device, i);
            players[i] = pad;
            activeMask |= 1 << i;
            return pad;
        }
        return null;
    }

    boolean update(Pad pad) {
        return players[pad.player] == pad && output.send(pad.player, activeMask, pad);
    }

    synchronized void neutralize() {
        for (Pad pad : players) {
            if (pad == null) continue;
            if (pad.stopRumble != null) {
                pad.stopRumble.run();
                pad.stopRumble = null;
            }
            pad.buttons = pad.hat = pad.lt = pad.rt = 0;
            pad.lx = pad.ly = pad.rx = pad.ry = 0;
            output.send(pad.player, activeMask, pad);
        }
    }

    synchronized void remove(int device) {
        for (Pad pad : players) {
            if (pad != null && pad.device == device) {
                if (pad.stopRumble != null) pad.stopRumble.run();
                players[pad.player] = null;
                activeMask &= ~(1 << pad.player);
                output.send(pad.player, activeMask, new Pad(device, pad.player));
                return;
            }
        }
    }

    void clear() {
        for (Pad pad : players) if (pad != null) remove(pad.device);
    }
}
