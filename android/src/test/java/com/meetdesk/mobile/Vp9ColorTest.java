package com.meetdesk.mobile;

import android.media.MediaFormat;
import java.nio.ByteBuffer;
import java.util.Base64;
import org.junit.Test;
import static org.junit.Assert.*;

public class Vp9ColorTest {
    @Test public void losslessKeyframesPreserveRangeMatrixAndPayloadPosition() {
        String[] headers = {"gkmDQlA", "gkmDQnA", "gkmDQmA", "gkmDQkA"};
        int[] expected = {5, 7, 6, 4};
        for (int i = 0; i < headers.length; i++) {
            byte[] data = Base64.getDecoder().decode(headers[i] +
                    "D8AL2ADgkHBgAAACQfY69o6Dr2gAAeLZUXgSeL19oGOrGQiQnwqVzrO4BrFO4AA==");
            ByteBuffer payload = ByteBuffer.allocateDirect(data.length + 3);
            payload.position(3);
            payload.put(data);
            payload.flip();
            payload.position(3);
            payload = payload.asReadOnlyBuffer();
            int flags = Vp9Color.read(payload);
            assertEquals(expected[i], flags);
            assertEquals(3, payload.position());
            assertEquals(i == 0 || i == 3 ? MediaFormat.COLOR_STANDARD_BT709
                    : MediaFormat.COLOR_STANDARD_BT601_NTSC, Vp9Color.standard(flags));
        }
    }

    @Test public void invalidOrUnsupportedHeadersDoNotOverrideDecoderDefaults() {
        ByteBuffer packet = ByteBuffer.wrap(new byte[]{(byte) 0x82, 0x49, (byte) 0x83, 0x42, 0, 0, 0, 0, 0});
        for (int n = 0; n < 9; n++) {
            packet.limit(n);
            assertEquals(-1, Vp9Color.read(packet));
        }
        packet.clear();
        assertEquals(0, Vp9Color.read(packet));
        assertEquals(-1, Vp9Color.standard(0));
        for (int marker : new int[]{0, 0x86, 0x88, 0x92, 0xa2, 0xb2}) {
            packet.put(0, (byte) marker);
            assertEquals(-1, Vp9Color.read(packet));
        }
        packet.put(0, (byte) 0x82).put(4, (byte) 0xe0);
        assertEquals(-1, Vp9Color.read(packet));
        packet.put(4, (byte) 0x40).put(1, (byte) 0);
        assertEquals(-1, Vp9Color.read(packet));
    }
}
