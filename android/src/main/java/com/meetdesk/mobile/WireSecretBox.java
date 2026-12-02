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

    byte[] open(byte[] ciphertext, int length, byte[] nonce) {
        return nativeAvailable ? openNative(ciphertext, length, nonce, key) : fallback.open(ciphertext, 0, length, nonce);
    }

    private static native byte[] openNative(byte[] ciphertext, int length, byte[] nonce, byte[] key);
}
