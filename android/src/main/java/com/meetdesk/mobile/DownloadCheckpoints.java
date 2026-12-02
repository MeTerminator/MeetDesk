package com.meetdesk.mobile;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Arrays;
import java.util.Base64;
import java.util.Comparator;

/** Inactive downloads live in the app cache. A resumed transfer takes exclusive ownership by rename. */
final class DownloadCheckpoints {
    private static final long MAX_AGE_MS = 2L * 24 * 60 * 60 * 1000;

    static File slot(File cache, String scope, String path, long size, long modified) {
        String identity = scope + '\0' + path + '\0' + size + '\0' + modified;
        try {
            byte[] hash = MessageDigest.getInstance("SHA-256").digest(identity.getBytes(StandardCharsets.UTF_8));
            String name = Base64.getUrlEncoder().withoutPadding().encodeToString(hash);
            return new File(new File(cache, "interrupted-downloads"), name);
        } catch (NoSuchAlgorithmException impossible) {
            throw new AssertionError(impossible);
        }
    }

    static synchronized boolean claim(File slot, File destination, long size) {
        long bytes = slot.length();
        if (bytes <= 0) return false;
        if (bytes > size || bytes > 0xffffffffL || System.currentTimeMillis() - slot.lastModified() > MAX_AGE_MS) {
            slot.delete();
            return false;
        }
        return slot.renameTo(destination);
    }

    static synchronized void store(File part, File slot) {
        File directory = slot.getParentFile();
        if (!directory.isDirectory() && !directory.mkdir()) return;
        long now = System.currentTimeMillis();
        if (slot.length() >= part.length() && now - slot.lastModified() <= MAX_AGE_MS) return;
        if (!part.renameTo(slot)) return;
        slot.setLastModified(now);
        File[] saved = directory.listFiles();
        if (saved == null) return;
        Arrays.sort(saved, Comparator.comparingLong(File::lastModified).reversed());
        for (int i = 0; i < saved.length; i++)
            if (i >= 8 || now - saved[i].lastModified() > MAX_AGE_MS) saved[i].delete();
    }
}
