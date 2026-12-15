package com.meetdesk.mobile;

import static android.view.MotionEvent.*;
import static org.junit.Assert.*;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import org.junit.Test;

public class TouchContactsTest {
    private final List<String> events = new ArrayList<>();
    private final TouchContacts.Sender sender = (kind, id, x, y, pressure) ->
            events.add(kind + "/" + id);
    private final TouchContacts contacts = new TouchContacts(sender);

    @Test public void warmSwitchDiscardsOldContactsUntilNewGesture() {
        contacts.event(ACTION_DOWN, false, 0, .2f, .3f, .4f);
        contacts.event(ACTION_POINTER_DOWN, false, 31, 1, 1, 1);
        contacts.cancel();
        contacts.cancel();
        TouchContacts resumed = new TouchContacts(sender);
        resumed.event(ACTION_MOVE, false, 0, 1, 1, 1);
        resumed.event(ACTION_POINTER_DOWN, false, 1, 1, 1, 1);
        resumed.event(ACTION_POINTER_UP, false, 31, 1, 1, 1);
        resumed.event(ACTION_UP, false, 0, 1, 1, 1);
        resumed.cancel();
        assertEquals(Arrays.asList("1/0", "1/31", "7/0"), events);
        resumed.event(ACTION_DOWN, false, 0, 1, 1, 1);
        resumed.event(ACTION_UP, false, 0, 1, 1, 1);
        resumed.cancel();
        assertEquals(Arrays.asList("1/0", "1/31", "7/0", "1/0", "2/0"), events);
    }

    @Test public void cancelOneFingerKeepsOtherFingerLiveAcrossIndexChange() {
        contacts.event(ACTION_DOWN, false, 5, 0, 0, 1);
        contacts.event(ACTION_POINTER_DOWN, false, 31, 1, 1, 1);
        contacts.event(ACTION_POINTER_DOWN, false, 31, 1, 1, 1);
        contacts.event(ACTION_POINTER_UP, true, 5, 0, 0, 1);
        contacts.event(ACTION_MOVE, false, 5, 0, 0, 1);
        contacts.event(ACTION_MOVE, false, 31, 0, 0, 1);
        contacts.event(ACTION_UP, false, 31, 0, 0, 1);
        contacts.cancel();
        assertEquals(Arrays.asList("1/5", "1/31", "4/5", "3/31", "2/31"), events);
    }

    @Test public void newDownCancelsAbandonedGestureAndPreservesCoordinates() {
        TouchContacts touch = new TouchContacts((kind, id, x, y, pressure) -> {
            if (kind != 7) {
                assertEquals(.2f, x, 0);
                assertEquals(.3f, y, 0);
                assertEquals(.4f, pressure, 0);
            }
            sender.send(kind, id, x, y, pressure);
        });
        touch.event(ACTION_DOWN, false, 3, .2f, .3f, .4f);
        touch.event(ACTION_DOWN, false, 3, .2f, .3f, .4f);
        touch.event(ACTION_UP, true, 3, .2f, .3f, .4f);
        touch.cancel();
        assertEquals(Arrays.asList("1/3", "7/0", "1/3", "4/3"), events);
    }
}
