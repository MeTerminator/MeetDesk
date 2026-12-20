package com.meetdesk.mobile;

import org.junit.Test;

import java.io.IOException;
import java.util.concurrent.atomic.AtomicInteger;
import static org.junit.Assert.*;

public class ClientLockTest {
    @Test public void validateNewPasswordsByUnicodeScalarCount() {
        assertTrue(ClientLock.valid("🔐".repeat(8)));
        assertTrue(ClientLock.valid("💠".repeat(128)));
        assertTrue(ClientLock.valid("  密码有空格  "));
        assertFalse(ClientLock.valid("💠".repeat(7)));
        assertFalse(ClientLock.valid("🔐".repeat(129)));
        assertFalse(ClientLock.valid(" ".repeat(12)));
        assertFalse(ClientLock.valid("\u3000\u00a0".repeat(4)));
        assertFalse(ClientLock.valid("abc\n123456"));
        assertFalse(ClientLock.valid("abc123456\0"));
        assertFalse(ClientLock.valid("abc123456\ud800"));
    }

    @Test public void maskDoesNotExposeShortAccountsOrSplitSurrogates() {
        assertEquals("••••", ClientLock.masked("我"));
        assertEquals("••••", ClientLock.masked("ab"));
        assertEquals("🧩••••🍁", ClientLock.masked("🧩用户🍁"));
    }

    @Test public void distinguishLegacyFromMalformedAndLockedStates() throws Exception {
        ClientLock lock = new ClientLock();
        assertFalse(lock.state().supported);
        assertTrue(lock.allows(lock.generation(), "GET", "devices"));
        ClientLock.State supported = ClientLock.State.parse(false, false);
        assertTrue(supported.supported);
        assertFalse(supported.configured);
        assertTrue(ClientLock.State.parse(false, true).configured);
        assertTrue(ClientLock.State.parse(true, true).locked);
        assertThrows(IOException.class, () -> ClientLock.State.parse(true, false));
        assertThrows(IOException.class, () -> ClientLock.State.parse("false", true));
        assertThrows(IOException.class, () -> ClientLock.State.parse(null, true));
    }

    @Test public void lockingClosesAllOutgoingConnectionsAndRejectsStaleWork() throws Exception {
        ClientLock lock = new ClientLock();
        AtomicInteger closed = new AtomicInteger(), noticed = new AtomicInteger();
        long before = lock.generation();
        lock.observe(noticed::incrementAndGet);
        AutoCloseable completed = () -> fail("Should already be detached");
        assertTrue(lock.attach(before, completed));
        lock.detach(completed);
        assertTrue(lock.attach(before, () -> { closed.incrementAndGet(); throw new IOException(); }));
        assertTrue(lock.attach(before, closed::incrementAndGet));
        lock.update(before, ClientLock.State.LOCKED);
        assertEquals(2, closed.get());
        assertEquals(1, noticed.get());
        assertFalse(lock.attach(lock.generation(), () -> fail()));
        lock.update(before, ClientLock.State.parse(false, true));
        lock.update(lock.generation(), ClientLock.State.parse(false, false));
        assertTrue(lock.state().locked);
        assertThrows(IOException.class, () -> lock.release(ClientLock.State.UNSUPPORTED));
        assertThrows(IOException.class, () -> lock.release(ClientLock.State.LOCKED));
        long during = lock.generation();
        lock.release(ClientLock.State.parse(false, true));
        lock.update(during, ClientLock.State.LOCKED);
        assertFalse(lock.state().locked);
        assertFalse(lock.attach(before, () -> fail()));
        assertFalse(lock.allows(before, "GET", "devices"));
        assertTrue(lock.attach(lock.generation(), closed::incrementAndGet));
        assertTrue(lock.allows(lock.generation(), "POST", "sessions"));
    }

    @Test public void onlyHostHeartbeatAndLockRequestsSurvive() {
        ClientLock lock = new ClientLock();
        lock.update(lock.generation(), ClientLock.State.LOCKED);
        long epoch = lock.generation();
        assertTrue(lock.allows(epoch, "POST", "pulse"));
        assertTrue(lock.allows(epoch, "GET", "client-lock"));
        assertTrue(lock.allows(epoch, "POST", "client-lock"));
        assertFalse(lock.allows(epoch, "PUT", "sharing"));
        assertFalse(lock.allows(epoch, "DELETE", "sessions/id"));
        assertFalse(lock.allows(epoch, "DELETE", "client-lock"));
        assertFalse(lock.allows(epoch, "GET", "sessions/id"));
        assertFalse(lock.allows(epoch, "GET", "sessions/id/direct"));
        assertFalse(lock.allows(epoch, "GET", "devices/id/wallpaper"));
        assertFalse(lock.allows(epoch, "GET", "devices"));
        for (String path : new String[]{"login", "logout", "sessions", "wireless-display"})
            assertFalse(lock.allows(epoch, "POST", path));
    }

    @Test public void serviceFailuresOfferActionableMessages() {
        assertEquals(ClientLock.UPGRADE, new Account.ServiceError("GET", "client-lock", 404).getMessage());
        assertTrue(new Account.ServiceError("POST", "client-lock", 403).getMessage().contains("密码"));
        assertTrue(new Account.ServiceError("GET", "devices", 423).getMessage().contains("锁定"));
        assertTrue(new Account.ServiceError("POST", "client-lock", 429).getMessage().contains("稍后"));
    }
}
