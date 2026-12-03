package com.meetdesk.mobile;

import static org.junit.Assert.*;

import org.junit.Test;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

public class ControllerSlotsTest {
    @Test
    public void focusLossReleasesInputWithoutRenumberingFourPlayers() {
        List<Integer> neutral = new ArrayList<>();
        ControllerSlots pads = new ControllerSlots((player, mask, pad) -> {
            assertEquals(15, mask);
            assertEquals(0, pad.buttons | pad.hat | pad.lt | pad.rt | pad.lx | pad.ly | pad.rx | pad.ry);
            return neutral.add(player);
        });
        List<Integer> stopped = new ArrayList<>();
        for (int i = 0; i < 4; i++) {
            ControllerSlots.Pad pad = pads.acquire(20 + i);
            pad.buttons = pad.hat = pad.lt = pad.rt = 1;
            pad.lx = pad.ly = pad.rx = pad.ry = -100;
            pad.stopRumble = () -> stopped.add(pad.device);
        }
        pads.neutralize();
        assertEquals(Arrays.asList(0, 1, 2, 3), neutral);
        assertEquals(Arrays.asList(20, 21, 22, 23), stopped);
        for (int i = 3; i >= 0; i--) assertEquals(i, pads.acquire(20 + i).player);
        assertNull(pads.acquire(99));
    }

    @Test
    public void devicesKeepSeparateAxesButtonsAndPlayerNumbers() {
        List<List<Integer>> packets = new ArrayList<>();
        ControllerSlots pads =
                new ControllerSlots(
                        (player, mask, state) ->
                                packets.add(
                                        Arrays.asList(
                                                player, mask, state.buttons, state.rx, state.lt)));
        ControllerSlots.Pad first = pads.acquire(51);
        first.buttons = 0x1000;
        first.rx = 27000;
        pads.update(first);
        ControllerSlots.Pad second = pads.acquire(94);
        second.lt = 220;
        pads.update(second);
        assertSame(first, pads.acquire(51));
        pads.remove(51);
        assertNull(pads.find(51));
        assertSame(second, pads.find(94));
        assertFalse(pads.update(first));
        pads.update(second);
        assertEquals(0, pads.acquire(35).player);
        assertEquals(
                Arrays.asList(
                        Arrays.asList(0, 1, 4096, 27000, 0), Arrays.asList(1, 3, 0, 0, 220),
                        Arrays.asList(0, 2, 0, 0, 0), Arrays.asList(1, 2, 0, 0, 220)),
                packets);
    }

    @Test
    public void feedbackStopsOnlyForTheReleasedPlayer() {
        List<Integer> stopped = new ArrayList<>();
        ControllerSlots pads = new ControllerSlots((player, mask, state) -> true);
        ControllerSlots.Pad first = pads.acquire(51), second = pads.acquire(94);
        first.stopRumble = () -> stopped.add(51);
        second.stopRumble = () -> stopped.add(94);
        assertNull(pads.player(-1));
        assertNull(pads.player(4));
        pads.remove(51);
        assertEquals(Arrays.asList(51), stopped);
        assertNull(pads.player(0));
        assertSame(second, pads.player(1));
        ControllerSlots.Pad replacement = pads.acquire(72);
        assertSame(replacement, pads.player(0));
        assertNotSame(first, replacement);
        pads.clear();
        assertEquals(Arrays.asList(51, 94), stopped);
    }

    @Test
    public void disconnectClearsAllSlotsWithoutEvictingActivePlayers() {
        List<Integer> masks = new ArrayList<>();
        ControllerSlots pads = new ControllerSlots((player, mask, state) -> masks.add(mask));
        for (int i = 0; i < 4; i++) assertEquals(i, pads.acquire(i).player);
        assertNull(pads.acquire(20));
        pads.clear();
        assertEquals(Arrays.asList(14, 12, 8, 0), masks);
        assertEquals(0, pads.acquire(20).player);
    }
}
