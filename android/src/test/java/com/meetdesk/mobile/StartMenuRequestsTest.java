package com.meetdesk.mobile;

import org.junit.Test;
import static org.junit.Assert.*;

public class StartMenuRequestsTest {
    @Test public void secureDesktopInterruptsOnceAndRequiresNewRequest() {
        StartMenuRequests requests = new StartMenuRequests();
        long first = requests.begin(10);
        assertTrue(requests.active(first, 11));
        assertTrue(requests.desktopChanged(true, 12));
        assertFalse(requests.desktopChanged(true, 13));
        assertEquals(0, requests.begin(14));
        assertFalse(requests.desktopChanged(false, 15));
        assertFalse(requests.active(first, 16));
        long next = requests.begin(17);
        requests.cancel(first);
        assertTrue(requests.active(next, 18));
        requests.replied();
        assertFalse(requests.desktopChanged(true, 19));
    }

    @Test public void expiredOrCanceledRequestsNeverLaunchOrShowAnotherError() {
        StartMenuRequests requests = new StartMenuRequests();
        long first = requests.begin(0);
        requests.cancel(first);
        assertFalse(requests.active(first, 1));
        long second = requests.begin(5);
        assertTrue(requests.active(second, 22004));
        assertFalse(requests.active(second, 22005));
        assertFalse(requests.desktopChanged(true, 22006));
    }
}
