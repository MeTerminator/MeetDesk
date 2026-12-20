package com.meetdesk.mobile;

import static org.junit.Assert.*;

import hbb.MessageOuterClass.Message;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.util.Arrays;
import javax.crypto.Cipher;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;
import org.junit.Test;

public class HostPasswordTest {
    private static final String DEVICE = "123456789abcdef123456789abcdef";
    private static final String PEER = "m" + DEVICE.substring(0, 23);
    private static final String TEXT = "  口令 🎹";
    private static final byte[] UTF8 = TEXT.getBytes(StandardCharsets.UTF_8);
    private final Object owner = new Object();
    private final SecretKey key = new SecretKeySpec(new byte[32], "AES");

    private byte[] keyBytes() {
        byte[] changed = new byte[32];
        changed[0] = 1;
        return changed;
    }

    private byte[] scope() throws Exception {
        return HostPassword.scope("https://accounts", "me", DEVICE, "windows", "key", new byte[32], null);
    }

    private byte[] seal() throws Exception {
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.ENCRYPT_MODE, key);
        return HostPassword.seal(cipher, scope(), TEXT);
    }

    private HostPassword.Access grant(byte[] record, byte[] scope) throws Exception {
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(128, record, 0, 12));
        return new HostPassword.Access(owner, cipher, scope, record, 0);
    }

    @Test public void encryptedRecordBindsEveryIdentityAndRejectsTampering() throws Exception {
        byte[] record = seal();
        assertFalse(Arrays.equals(record, seal()));
        for (byte[] changed : new byte[][]{
                HostPassword.scope("https://other", "me", DEVICE, "windows", "key", new byte[32], null),
                HostPassword.scope("https://accounts", "other", DEVICE, "windows", "key", new byte[32], null),
                HostPassword.scope("https://accounts", "me", DEVICE + "1", "windows", "key", new byte[32], null),
                HostPassword.scope("https://accounts", "me", DEVICE, "macos", "key", new byte[32], null),
                HostPassword.scope("https://accounts", "me", DEVICE, "windows", "key", new byte[32], new byte[]{1}),
                HostPassword.scope("https://accounts", "me", DEVICE, "windows", "other", new byte[32], null),
                HostPassword.scope("https://accounts", "me", DEVICE, "windows", "key", keyBytes(), null)}) {
            assertThrows(GeneralSecurityException.class, () ->
                    grant(record, changed).use(owner, 1, () -> true, plain -> fail()));
        }
        record[record.length - 1] ^= 1;
        assertThrows(GeneralSecurityException.class, () ->
                grant(record, scope()).use(owner, 1, () -> true, plain -> fail()));
    }

    @Test public void expiredCancelledOrForeignAccessNeverDecryptsEvenAMalformedRecord() throws Exception {
        byte[] record = seal();
        record[12] ^= 1;
        HostPassword.Access cancelled = grant(record, scope());
        cancelled.cancel();
        assertFalse(cancelled.use(owner, 1, () -> true, plain -> fail()));
        assertFalse(grant(record, scope()).use(new Object(), 1, () -> true, plain -> fail()));
        assertFalse(grant(record, scope()).use(owner, 1, () -> false, plain -> fail()));
        assertFalse(grant(record, scope()).use(owner, 15000, () -> true, plain -> fail()));
    }

    @Test public void singleUseWipesBuffersIncludingFailedWrites() throws Exception {
        for (HostPassword.Access access : new HostPassword.Access[]{
                grant(seal(), scope()), HostPassword.Access.manual(owner, TEXT, 0)}) {
            byte[][] sent = new byte[1][];
            assertTrue(access.use(owner, 1, () -> true, plain -> {
                assertArrayEquals(UTF8, plain);
                sent[0] = plain;
            }));
            assertArrayEquals(new byte[UTF8.length], sent[0]);
            assertFalse(access.use(owner, 2, () -> true, plain -> fail()));
        }
        byte[][] failed = new byte[1][];
        assertThrows(IOException.class, () -> grant(seal(), scope()).use(owner, 1, () -> true, plain -> {
            failed[0] = plain;
            throw new IOException();
        }));
        assertArrayEquals(new byte[UTF8.length], failed[0]);
    }

    @Test public void validationCountsUtf8AndRejectsControls() {
        assertTrue(HostPassword.valid(TEXT));
        assertTrue(HostPassword.valid("a".repeat(1024)));
        assertFalse(HostPassword.valid("密".repeat(342)));
        for (String text : new String[]{"", "a\0b", "a\nb", "a\rb", "a\tb", "\ud800"})
            assertFalse(HostPassword.valid(text));
    }

    @Test public void dedicatedFramesPreserveUnicodeAndCancelPresence() throws Exception {
        Message unlock = Message.parseFrom(Wire.passwordFrame(false, UTF8));
        assertTrue(unlock.hasOsLogin());
        assertEquals(TEXT, unlock.getOsLogin().getPassword());
        for (byte[] value : new byte[][]{UTF8, new byte[0], new byte[1024]}) {
            Message terminal = Message.parseFrom(Wire.passwordFrame(true, value));
            assertTrue(terminal.getMisc().hasMeetdeskTerminalPassword());
            assertArrayEquals(value, terminal.getMisc().getMeetdeskTerminalPassword().toByteArray());
            assertFalse(terminal.hasOsLogin());
        }
    }

    @Test public void terminalRequiresSignedExpectedPeerAndCorrectPlatform() {
        for (String mode : new String[]{"view", "control", "files", "tunnel"}) {
            HostVerification other = new HostVerification(mode, "windows", DEVICE, PEER, true);
            assertFalse(other.challenge("Windows"));
            assertEquals("control".equals(mode), other.desktop("Windows"));
            assertFalse(other.desktop("Mac OS"));
        }
        for (String platform : new String[]{"windows-headless", "macos-headless", "linux", "", "android"})
            assertFalse(new HostVerification("terminal", platform, DEVICE, PEER, true).terminal());
        assertFalse(new HostVerification("terminal", "windows", DEVICE, PEER, false).terminal());
        assertFalse(new HostVerification("terminal", "windows", DEVICE, PEER + "x", true).terminal());
        assertFalse(new HostVerification("terminal", "macos", DEVICE, PEER, true).challenge("Windows"));
    }

    @Test public void terminalAcceptsOneChallengeOnlyBeforeLogin() {
        HostVerification flow = new HostVerification("terminal", "macos", DEVICE, PEER, true);
        assertFalse(flow.queue());
        assertTrue(flow.challenge("macOS"));
        assertFalse(flow.challenge("macOS"));
        assertTrue(flow.waiting());
        assertTrue(flow.queue());
        assertFalse(flow.queue());
        flow.sent();
        assertTrue(flow.acceptLogin("Mac OS"));
        assertFalse(flow.challenge("macOS"));
        assertFalse(flow.acceptLogin("macOS"));

        HostVerification unlocked = new HostVerification("terminal", "windows", DEVICE, PEER, true);
        assertTrue(unlocked.acceptLogin("Windows"));
        assertFalse(unlocked.challenge("Windows"));
        HostVerification pending = new HostVerification("terminal", "windows", DEVICE, PEER, true);
        assertTrue(pending.challenge("Windows"));
        assertFalse(pending.acceptLogin("Windows"));
        assertFalse(pending.queue());
    }

    @Test public void terminalRejectsPlatformChangesBeforeSaving() {
        HostVerification flow = new HostVerification("terminal", "windows", DEVICE, PEER, true);
        assertTrue(flow.challenge("Windows"));
        assertTrue(flow.queue());
        flow.sent();
        assertFalse(flow.acceptLogin("macOS"));
        assertFalse(flow.acceptLogin("Windows"));
    }
}
