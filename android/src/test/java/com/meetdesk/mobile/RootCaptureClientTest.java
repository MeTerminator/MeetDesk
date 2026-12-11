package com.meetdesk.mobile;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

public class RootCaptureClientTest {
    @Test
    public void shellQuoteEscapesSingleQuotes() {
        assertEquals("'simple'", RootCaptureClient.shellQuote("simple"));
        assertEquals("'a'\\''b'", RootCaptureClient.shellQuote("a'b"));
    }

    @Test
    public void buildLaunchCommandContainsExpectedArguments() {
        String cmd =
                RootCaptureClient.buildLaunchCommand(
                        "/data/app/base.apk",
                        "meetdesk_root_123",
                        "tok_abc",
                        720,
                        1600,
                        440,
                        12345,
                        "com.meetdesk.mobile");
        assertTrue(cmd.startsWith("CLASSPATH='/data/app/base.apk' exec /system/bin/app_process /system/bin "));
        assertTrue(cmd.contains("com.meetdesk.mobile.RootHostDaemon"));
        assertTrue(cmd.contains("'meetdesk_root_123' 'tok_abc' 720 1600 440 12345 'com.meetdesk.mobile'\n"));
    }
}
