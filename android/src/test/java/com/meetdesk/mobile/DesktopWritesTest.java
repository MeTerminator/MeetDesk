package com.meetdesk.mobile;

import hbb.MessageOuterClass.ControlKey;
import hbb.MessageOuterClass.Message;
import hbb.MessageOuterClass.MouseEvent;

import org.junit.Test;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

import static org.junit.Assert.assertEquals;

public class DesktopWritesTest {
    private final ArrayDeque<Runnable> tasks = new ArrayDeque<>();
    private final DesktopWrites writes = new DesktopWrites(tasks::add);
    private final List<Integer> sent = new ArrayList<>();

    private void mouse(int mask, int x) {
        Message m = Message.newBuilder().setMouseEvent(MouseEvent.newBuilder().setMask(mask).setX(x)).build();
        writes.enqueue(m, 0, () -> sent.add(x));
    }

    @Test public void blockedWriterPreservesClickDragWheelRelativeKeysAndSwitches() {
        for (int x = 1; x <= 501; x++) mouse(0, x);
        assertEquals(1, tasks.size());
        mouse(9, 502);
        mouse(0, 503);
        mouse(0, 504);
        mouse(10, 505);
        mouse(0, 506);
        writes.enqueue(null, 0, () -> sent.add(507));
        mouse(0, 508);
        mouse(5, 509);
        mouse(5, 510);
        mouse(4, 511);
        mouse(4, 512);
        mouse(0, 513);
        Message modified = Message.newBuilder().setMouseEvent(
                MouseEvent.newBuilder().addModifiers(ControlKey.Control)).build();
        writes.enqueue(modified, 0, () -> sent.add(514));
        mouse(0, 515);
        while (!tasks.isEmpty()) tasks.remove().run();
        assertEquals(Arrays.asList(501,502,503,504,505,506,507,508,509,510,511,512,513,514,515), sent);
    }

    @Test public void displayChangeAndStartedWritesSealThePreviousPosition() {
        mouse(0, 1);
        Message move = Message.newBuilder().setMouseEvent(MouseEvent.getDefaultInstance()).build();
        writes.enqueue(move, 1, () -> {
            sent.add(2);
            writes.enqueue(move, 1, () -> sent.add(3));
        });
        assertEquals(2, tasks.size());
        while (!tasks.isEmpty()) tasks.remove().run();
        assertEquals(Arrays.asList(1, 2, 3), sent);
    }
}
