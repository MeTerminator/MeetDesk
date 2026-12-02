package com.meetdesk.mobile;

import static org.junit.Assert.*;

import java.io.File;
import java.io.IOException;
import java.nio.file.Files;
import org.junit.Rule;
import org.junit.Test;
import org.junit.rules.TemporaryFolder;

public class DownloadCheckpointsTest {
    @Rule public TemporaryFolder cache = new TemporaryFolder();

    private File part(byte... bytes) throws IOException {
        File file = cache.newFile();
        Files.write(file.toPath(), bytes);
        return file;
    }

    @Test public void freshSessionClaimsLongestMatchingPrefixOnce() throws IOException {
        File slot = DownloadCheckpoints.slot(cache.getRoot(), "account|device", "/file", 8, 123);
        byte[] prefix = {12, 23, 34};
        DownloadCheckpoints.store(part(prefix), slot);
        DownloadCheckpoints.store(part((byte) 42), slot);
        File staging = part();
        assertTrue(DownloadCheckpoints.claim(slot, staging, 8));
        assertArrayEquals(prefix, Files.readAllBytes(staging.toPath()));
        assertFalse(DownloadCheckpoints.claim(slot, part(), 8));
    }

    @Test public void otherAccountDevicePathOrVersionCannotClaimPartial() throws IOException {
        File root = cache.getRoot();
        File slot = DownloadCheckpoints.slot(root, "A|pc", "/a", 8, 3);
        DownloadCheckpoints.store(part((byte) 1), slot);
        for (File different : new File[]{
                DownloadCheckpoints.slot(root, "B|pc", "/a", 8, 3),
                DownloadCheckpoints.slot(root, "A|phone", "/a", 8, 3),
                DownloadCheckpoints.slot(root, "A|pc", "/b", 8, 3),
                DownloadCheckpoints.slot(root, "A|pc", "/a", 9, 3),
                DownloadCheckpoints.slot(root, "A|pc", "/a", 8, 4)})
            assertFalse(DownloadCheckpoints.claim(different, part(), 8));
        assertTrue(slot.exists());
    }

    @Test public void expiredAndOversizedPartialsAreDiscarded() throws IOException {
        File slot = DownloadCheckpoints.slot(cache.getRoot(), "a", "/b", 1, 8);
        DownloadCheckpoints.store(part((byte) 1, (byte) 2), slot);
        assertFalse(DownloadCheckpoints.claim(slot, part(), 1));
        assertFalse(slot.exists());
        DownloadCheckpoints.store(part((byte) 1), slot);
        assertTrue(slot.setLastModified(1000));
        assertFalse(DownloadCheckpoints.claim(slot, part(), 1));
        assertFalse(slot.exists());
    }
}
