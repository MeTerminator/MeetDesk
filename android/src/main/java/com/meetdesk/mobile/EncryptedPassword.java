package com.meetdesk.mobile;

import android.content.Context;
import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.util.Arrays;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

/** A device-local AES-GCM password backed by Android Keystore. */
class EncryptedPassword {
    private final SharedPreferences prefs;
    private final String alias;

    EncryptedPassword(Context context, String preferences, String alias) {
        prefs = context.getSharedPreferences(preferences, Context.MODE_PRIVATE);
        this.alias = alias;
    }

    boolean enabled() { return prefs.contains(alias); }

    private KeyStore store() throws Exception {
        KeyStore store = KeyStore.getInstance("AndroidKeyStore");
        store.load(null);
        return store;
    }

    void save(String password) throws Exception {
        SecretKey key = (SecretKey) store().getKey(alias, null);
        if (key == null) {
            KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
            generator.init(new KeyGenParameterSpec.Builder(alias,
                    KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build());
            key = generator.generateKey();
        }
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.ENCRYPT_MODE, key);
        byte[] plain = password.getBytes(StandardCharsets.UTF_8);
        try {
            String blob = Base64.encodeToString(cipher.getIV(), Base64.NO_WRAP) + "." +
                    Base64.encodeToString(cipher.doFinal(plain), Base64.NO_WRAP);
            prefs.edit().putString(alias, blob).apply();
        } finally { Arrays.fill(plain, (byte) 0); }
    }

    String read() throws Exception {
        String blob = prefs.getString(alias, null);
        if (blob == null) return null;
        String[] parts = blob.split("\\.", 2);
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, store().getKey(alias, null),
                new GCMParameterSpec(128, Base64.decode(parts[0], Base64.NO_WRAP)));
        byte[] plain = cipher.doFinal(Base64.decode(parts[1], Base64.NO_WRAP));
        try { return new String(plain, StandardCharsets.UTF_8); }
        finally { Arrays.fill(plain, (byte) 0); }
    }

    void forget() throws Exception {
        prefs.edit().remove(alias).apply();
        store().deleteEntry(alias);
    }
}
