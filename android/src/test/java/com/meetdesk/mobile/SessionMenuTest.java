package com.meetdesk.mobile;

import java.util.Collections;
import java.util.Set;
import org.junit.Test;
import static org.junit.Assert.*;

public class SessionMenuTest {
    @Test public void editingOnAnotherHostPreservesHiddenWindowsPinAndSeparatesLayouts() {
        boolean[] windows = new boolean[26];
        windows[25] = true;
        Set<String> original = SessionMenu.editedPins(Collections.emptySet(), windows);
        assertEquals(Collections.singleton("24"), original);
        boolean[] other = new boolean[25];
        other[24] = true;
        Set<String> saved = SessionMenu.editedPins(original, other);
        assertEquals(2, saved.size());
        assertTrue(saved.contains("screenLayouts"));
        assertTrue(saved.contains("24"));
        assertEquals(1, original.size());
        windows[25] = false;
        windows[24] = true;
        assertEquals(Collections.singleton("screenLayouts"), SessionMenu.editedPins(saved, windows));
        assertTrue(SessionMenu.editedPins(saved, new boolean[26]).isEmpty());
    }
}
