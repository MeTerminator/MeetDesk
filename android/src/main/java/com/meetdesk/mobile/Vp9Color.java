package com.meetdesk.mobile;

import android.media.MediaFormat;
import java.nio.ByteBuffer;

/** The RustDesk VP9 encoder sends profile 0 (8-bit 4:2:0) without a container. */
final class Vp9Color {
    static final int UNKNOWN = -1;

    static int read(ByteBuffer packet) {
        int i = packet.position();
        // Frame marker, profile 0, no existing picture, keyframe, then the VP9 sync code.
        // Other profiles have different layouts. Leave them to the platform decoder.
        if (packet.remaining() < 9 || (packet.get(i) & 0xfc) != 0x80
                || packet.get(i + 1) != 0x49 || packet.get(i + 2) != (byte) 0x83
                || packet.get(i + 3) != 0x42) return UNKNOWN;
        int flags = (packet.get(i + 4) & 0xff) >>> 4;
        return flags < 12 ? flags : UNKNOWN; // Reserved space and RGB are invalid in profile 0.
    }

    static int standard(int flags) {
        switch (flags >> 1) {
            case 1: return MediaFormat.COLOR_STANDARD_BT601_PAL;
            case 2: return MediaFormat.COLOR_STANDARD_BT709;
            case 3: return MediaFormat.COLOR_STANDARD_BT601_NTSC;
            case 5: return MediaFormat.COLOR_STANDARD_BT2020;
            default: return UNKNOWN;
        }
    }

    static void apply(MediaFormat format, int flags) {
        if (flags == UNKNOWN) return;
        int standard = standard(flags);
        if (standard != UNKNOWN) format.setInteger(MediaFormat.KEY_COLOR_STANDARD, standard);
        format.setInteger(MediaFormat.KEY_COLOR_RANGE, (flags & 1) == 1
                ? MediaFormat.COLOR_RANGE_FULL : MediaFormat.COLOR_RANGE_LIMITED);
    }
}
