package com.meetdesk.mobile;

import com.iwebpp.crypto.TweetNaclFast;

/** XSalsa20-Poly1305 authentication and decryption for received wire frames. */
final class WireSecretBox {
    private static final boolean nativeAvailable;
    static {
        boolean loaded;
        try {
            System.loadLibrary("meetdesk_secretbox");
            loaded = true;
        } catch (UnsatisfiedLinkError unavailable) {
            loaded = false;
        }
        nativeAvailable = loaded;
    }

    private final byte[] key;
    private final TweetNaclFast.SecretBox fallback;

    WireSecretBox(byte[] key) {
        this.key = key;
        fallback = nativeAvailable ? null : new TweetNaclFast.SecretBox(key);
    }

    byte[] open(byte[] ciphertext, byte[] nonce) {
        return nativeAvailable ? openNative(ciphertext, nonce, key) : fallback.open(ciphertext, nonce);
    }

    private static native byte[] openNative(byte[] ciphertext, byte[] nonce, byte[] key);
}
