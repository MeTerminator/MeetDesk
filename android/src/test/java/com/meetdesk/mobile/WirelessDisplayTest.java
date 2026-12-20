package com.meetdesk.mobile;

import hbb.MessageOuterClass.*;
import java.io.IOException;
import java.util.Map;
import org.junit.Test;
import static org.junit.Assert.*;

public class WirelessDisplayTest {
    private static final String COMPUTER = "a".repeat(64), PHONE = "b".repeat(64);
    private static final DisplayInfo PRIMARY = screen("internal", 0, 0);
    private static final DisplayInfo EXTRA = screen("extension", 1920, 0);
    private static final Map<String, Integer> OWNED = Map.of("extension", 1);

    private static DisplayInfo screen(String name, int x, int y) {
        return DisplayInfo.newBuilder().setName(name).setWidth(1920).setHeight(1080)
                .setX(x).setY(y).build();
    }

    private static PeerInfo layout(DisplayInfo... screens) {
        return PeerInfo.newBuilder().setPlatform("Windows")
                .addAllDisplays(java.util.Arrays.asList(screens)).build();
    }

    private static SwitchDisplay switchTo(int index, DisplayInfo panel) {
        return SwitchDisplay.newBuilder().setDisplay(index).setX(panel.getX()).setY(panel.getY())
                .setWidth(panel.getWidth()).setHeight(panel.getHeight()).build();
    }

    private static WirelessDisplay receiver(String platform) throws IOException {
        return new WirelessDisplay(new WirelessDisplay.Invitation("invite-2", COMPUTER, "工作站", platform));
    }

    private static WirelessDisplay begin() throws IOException {
        WirelessDisplay display = receiver("windows");
        display.begin(layout(PRIMARY), true, true, Map.of());
        return display;
    }

    private static WirelessDisplay select() throws IOException {
        WirelessDisplay display = begin();
        assertEquals(-1, display.created(OWNED));
        assertEquals(1, display.layout(layout(PRIMARY, EXTRA)));
        return display;
    }

    @Test public void inviteAndGrantMustReferToSameDesktopAndPhone() throws Exception {
        WirelessDisplay.Invitation invite = receiver("windows").invite;
        String controller = "m" + PHONE.substring(0, 23), target = "m" + COMPUTER.substring(0, 23);
        assertTrue(invite.matches(controller, target, "control", PHONE));
        assertFalse(invite.matches(target, target, "control", PHONE));
        assertFalse(invite.matches(controller, controller, "control", PHONE));
        assertFalse(invite.matches(controller, target, "terminal", PHONE));
        assertFalse(invite.matches(target, target, "control", COMPUTER));
        assertTrue(invite.same(receiver("windows").invite));
        assertFalse(invite.same(receiver("macos").invite));
        assertFalse(invite.same(null));
        assertThrows(IOException.class, () -> receiver("android"));
        assertThrows(IOException.class, () -> new WirelessDisplay.Invitation("../id", COMPUTER, "A", "windows"));
        assertThrows(IOException.class, () -> new WirelessDisplay.Invitation("ok", "a", "A", "windows"));
        assertEquals("ABC", new WirelessDisplay.Invitation("ok", COMPUTER, "A\nB\u202eC", "windows").name);
    }

    @Test public void encryptedSupportedDesktopMustCompleteLoginFirst() throws Exception {
        WirelessDisplay display = receiver("windows");
        assertThrows(IOException.class, () -> display.created(OWNED));
        assertThrows(IOException.class, () -> display.layout(layout(PRIMARY)));
        assertThrows(IOException.class, () -> display.begin(layout(PRIMARY), false, true, Map.of()));
        assertThrows(IOException.class, () -> display.begin(layout(PRIMARY), true, false, Map.of()));
        assertThrows(IOException.class, () -> receiver("linux").begin(layout(PRIMARY), true, true, Map.of()));
        display.begin(layout(PRIMARY), true, true, Map.of());
        assertThrows(IOException.class, () -> display.begin(layout(PRIMARY), true, true, Map.of()));
        receiver("macos").begin(layout(PRIMARY).toBuilder().setPlatform("Mac OS").build(), true, true, Map.of());
        receiver("linux").begin(layout(PRIMARY).toBuilder().setPlatform("Linux").build(), true, true, Map.of());
    }

    @Test public void noPhysicalFramesBeforeOrAfterSwitch() throws Exception {
        WirelessDisplay display = select();
        assertFalse(display.acceptsFrame(0));
        assertFalse(display.acceptsFrame(1));
        assertFalse(display.confirm(switchTo(0, PRIMARY)));
        assertFalse(display.acceptsFrame(0));
        assertTrue(display.confirm(switchTo(1, EXTRA)));
        assertTrue(display.acceptsFrame(1));
        assertFalse(display.acceptsFrame(0));
        assertFalse(display.connected()); // Input still waits for a rendered frame and broker acknowledgement.
        assertThrows(IOException.class, () -> display.confirm(switchTo(0, PRIMARY)));
    }

    @Test public void earlierTopologyWaitsForOwnershipAndSwitchesOnlyOnce() throws Exception {
        WirelessDisplay display = begin();
        assertEquals(-1, display.layout(layout(EXTRA, PRIMARY)));
        assertFalse(display.confirm(switchTo(0, EXTRA)));
        assertEquals(0, display.created(OWNED));
        assertEquals(-1, display.created(OWNED));
        assertEquals(-1, display.layout(layout(EXTRA, PRIMARY)));
        assertTrue(display.confirm(switchTo(0, EXTRA)));
        assertFalse(display.confirm(switchTo(0, EXTRA)));
        assertTrue(display.acceptsFrame(0));
        assertFalse(display.acceptsFrame(1));
    }

    @Test public void existingAmbiguousOrReassignedOwnershipIsRejected() throws Exception {
        assertThrows(IOException.class, () -> begin().created(Map.of("internal", 1)));
        assertThrows(IOException.class, () -> begin().created(Map.of("A", 1, "B", 2)));
        WirelessDisplay old = receiver("windows");
        old.begin(layout(PRIMARY), true, true, Map.of("previous", 1));
        assertThrows(IOException.class, () -> old.created(OWNED));
        assertThrows(IOException.class, () -> select().created(Map.of("extension", 2)));
        assertThrows(IOException.class, () -> select().created(Map.of()));
        assertThrows(IOException.class, () -> select().layout(layout(PRIMARY, EXTRA, EXTRA)));
    }

    @Test public void movingOnlyTheOriginKeepsTheOwnedMonitorAndItsVideo() throws Exception {
        WirelessDisplay display = select();
        assertTrue(display.confirm(switchTo(1, EXTRA)));
        DisplayInfo above = screen("extension", 0, -1080);
        assertEquals(-1, display.layout(layout(PRIMARY, above)));
        assertEquals(above, display.panel());
        DisplayInfo left = screen("extension", -1920, 0);
        assertFalse(display.confirm(switchTo(1, left)));
        assertEquals(left, display.panel());
        assertTrue(display.acceptsFrame(1));
        assertFalse(display.acceptsFrame(0));
    }

    @Test public void missingRecycledReorderedOrResizedMonitorStopsTheReceiver() throws Exception {
        DisplayInfo resized = EXTRA.toBuilder().setWidth(1280).build();
        assertThrows(IOException.class, () -> select().layout(layout(PRIMARY)));
        assertThrows(IOException.class, () -> select().layout(layout(EXTRA, PRIMARY)));
        assertThrows(IOException.class, () -> select().layout(layout(PRIMARY, screen("other", 1920, 0))));
        assertThrows(IOException.class, () -> select().layout(layout(PRIMARY, resized)));
        assertThrows(IOException.class, () -> select().confirm(switchTo(1, resized)));
        WirelessDisplay display = begin();
        display.created(OWNED);
        assertThrows(IOException.class,
                () -> display.layout(layout(PRIMARY, EXTRA.toBuilder().setHeight(0).build())));
    }

    @Test public void pointerWhitelistExcludesOtherControlToolsAndModifiedClicks() {
        for (int mask : new int[]{0, 9, 10})
            assertTrue(WirelessDisplay.pointerOnly(Message.newBuilder().setMouseEvent(
                    MouseEvent.newBuilder().setMask(mask)).build()));
        assertTrue(WirelessDisplay.pointerOnly(Message.newBuilder().setPointerDeviceEvent(
                PointerDeviceEvent.newBuilder().setMeetdeskTouch(
                        MeetDeskTouch.newBuilder().setPhase(MeetDeskTouch.Phase.DOWN))).build()));
        assertFalse(WirelessDisplay.pointerOnly(Message.newBuilder().setMouseEvent(
                MouseEvent.newBuilder().setMask(9).addModifiers(ControlKey.Alt)).build()));
        assertFalse(WirelessDisplay.pointerOnly(Message.newBuilder().setMouseEvent(
                MouseEvent.newBuilder().setMask(17)).build()));
        assertFalse(WirelessDisplay.pointerOnly(Message.newBuilder().setKeyEvent(
                KeyEvent.newBuilder().setControlKey(ControlKey.LockScreen)).build()));
        assertFalse(WirelessDisplay.pointerOnly(Message.newBuilder().setMisc(
                Misc.newBuilder().setMeetdeskShutdown(true)).build()));
        assertFalse(WirelessDisplay.pointerOnly(Message.newBuilder().setMisc(
                Misc.newBuilder().setSwitchDisplay(switchTo(0, PRIMARY))).build()));
    }
}
