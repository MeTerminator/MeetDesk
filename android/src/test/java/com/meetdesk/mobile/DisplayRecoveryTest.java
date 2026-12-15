package com.meetdesk.mobile;

import static org.junit.Assert.*;
import hbb.MessageOuterClass.*;
import org.junit.Test;

public class DisplayRecoveryTest {
    private static DisplayInfo screen(String name, int x) {
        return DisplayInfo.newBuilder().setName(name).setX(x).setWidth(1920).setHeight(1080).build();
    }

    private final DisplayInfo primary = screen("panel", 0);
    private final DisplayInfo other = screen("external", 1920);
    private final PeerInfo both = PeerInfo.newBuilder().addDisplays(primary).addDisplays(other).build();
    private final PeerInfo panel = PeerInfo.newBuilder().addDisplays(primary).build();

    @Test public void unplugWaitsForNewPictureAndDoesNotDuplicateRequests() {
        DisplayRecovery r = new DisplayRecovery();
        assertTrue(r.lost(both, 1));
        assertTrue(r.obscured());
        assertFalse(r.rendered());
        assertEquals(-1, r.request(PeerInfo.getDefaultInstance()));
        assertFalse(r.lost(PeerInfo.getDefaultInstance(), 1));
        assertEquals(0, r.request(panel));
        assertEquals(-1, r.request(panel));
        assertTrue(r.restored());
        assertTrue(r.obscured());
        assertFalse(r.pending());
        assertEquals(-1, r.request(panel));
        assertTrue(r.rendered());
        assertFalse(r.obscured());
        assertFalse(r.rendered());
    }

    @Test public void followsMonitorNameBeforePrimaryAndRetriesOnlyAfterTimeoutOrReplacement() {
        DisplayRecovery r = new DisplayRecovery();
        PeerInfo three = both.toBuilder().addDisplays(screen("middle", 3840)).build();
        r.lost(three, 2);
        PeerInfo reordered = panel.toBuilder().addDisplays(three.getDisplays(2)).build();
        assertEquals(1, r.request(reordered));
        assertTrue(r.stillPending(reordered));
        assertFalse(r.stillPending(both));
        assertEquals(0, r.request(both));
        r.timeout();
        assertEquals(0, r.request(both));
        r.timeout();
        assertEquals(1, r.request(PeerInfo.newBuilder().addDisplays(other).addDisplays(primary).build()));
    }

    @Test public void secondRemovalIgnoresLatePictureFromFirstRecovery() {
        DisplayRecovery r = new DisplayRecovery();
        r.lost(both, 1);
        assertTrue(r.restored());
        assertTrue(r.lost(panel, 0));
        assertFalse(r.rendered());
        assertTrue(r.obscured());
        assertTrue(r.restored());
        assertTrue(r.rendered());
    }

    @Test public void touchReleaseSurvivesLossOfInput() {
        for (MeetDeskTouch.Phase phase : new MeetDeskTouch.Phase[]{MeetDeskTouch.Phase.DOWN,
                MeetDeskTouch.Phase.MOVE, MeetDeskTouch.Phase.UP, MeetDeskTouch.Phase.CANCEL}) {
            Message message = Message.newBuilder().setPointerDeviceEvent(PointerDeviceEvent.newBuilder()
                    .setMeetdeskTouch(MeetDeskTouch.newBuilder().setPhase(phase))).build();
            assertEquals(phase == MeetDeskTouch.Phase.UP || phase == MeetDeskTouch.Phase.CANCEL,
                    DesktopSession.isInputRelease(message));
        }
    }

    @Test public void onlyButtonAndKeyReleasesSurviveLossOfInput() {
        assertFalse(DesktopSession.isInputRelease(Message.newBuilder()
                .setKeyEvent(KeyEvent.newBuilder().setSeq("stale")).build()));
        assertFalse(DesktopSession.isInputRelease(Message.newBuilder()
                .setKeyEvent(KeyEvent.newBuilder().setControlKey(ControlKey.Return).setPress(true)).build()));
        assertTrue(DesktopSession.isInputRelease(Message.newBuilder()
                .setKeyEvent(KeyEvent.newBuilder().setControlKey(ControlKey.Shift)).build()));
        for (int mask : new int[]{0, 9, 10, 17, 18, 3, 4, 5}) {
            assertEquals(mask == 10 || mask == 18, DesktopSession.isInputRelease(Message.newBuilder()
                    .setMouseEvent(MouseEvent.newBuilder().setMask(mask)).build()));
        }
    }
}
