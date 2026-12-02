package com.meetdesk.mobile;

import android.content.Context;
import android.util.Base64;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.MessageDigest;

/** A Windows sign-in password scoped to one account, service and host. */
final class WindowsUnlock extends EncryptedPassword {
    WindowsUnlock(Context context, String service, String user, String host) throws GeneralSecurityException {
        super(context, "windows-unlock", alias(service, user, host));
    }

    private static String alias(String service, String user, String host) throws GeneralSecurityException {
        byte[] id = MessageDigest.getInstance("SHA-256").digest(
                (service + "\0" + user + "\0" + host).getBytes(StandardCharsets.UTF_8));
        return "MeetDesk.Unlock." + Base64.encodeToString(id, Base64.NO_WRAP | Base64.URL_SAFE);
    }

}
