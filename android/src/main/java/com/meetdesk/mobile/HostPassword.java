package com.meetdesk.mobile;

import android.app.Activity;
import android.app.KeyguardManager;
import android.content.Context;
import android.content.SharedPreferences;
import android.hardware.biometrics.BiometricManager;
import android.hardware.biometrics.BiometricPrompt;
import android.os.Build;
import android.os.CancellationSignal;
import android.os.SystemClock;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyInfo;
import android.security.keystore.KeyPermanentlyInvalidatedException;
import android.security.keystore.KeyProperties;
import android.util.AtomicFile;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.CharBuffer;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.KeyStore;
import java.security.MessageDigest;
import java.util.Arrays;
import java.util.Base64;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.BooleanSupplier;
import java.util.function.Consumer;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.SecretKeyFactory;
import javax.crypto.spec.GCMParameterSpec;

/** A host OS password. Separate storage and keys from the MeetDesk account login. */
final class HostPassword {
    private static final String KEYSTORE = "AndroidKeyStore";
    private static final int NONCE_BYTES = 12;
    private final String alias;
    private final byte[] scope;
    private final AtomicFile file;
    private final DesktopSession owner;

    HostPassword(Context context, Account account, String user, DesktopSession owner, byte[] ca)
            throws GeneralSecurityException {
        this.owner = owner;
        scope = scope(account.base, user, owner.target, owner.expectedPlatform,
                account.transport.optString("key"), owner.hostKey(), ca);
        alias = "MeetDesk.HostPassword." + Base64.getUrlEncoder().withoutPadding().encodeToString(scope);
        file = new AtomicFile(new File(context.getNoBackupFilesDir(), alias));
    }

    static byte[] scope(String service, String user, String host, String platform,
            String networkKey, byte[] hostKey, byte[] ca) throws GeneralSecurityException {
        if (service.isEmpty() || user.isEmpty() || host.isEmpty() || hostKey.length != 32)
            throw new GeneralSecurityException();
        MessageDigest hash = MessageDigest.getInstance("SHA-256");
        for (String field : new String[]{"MeetDesk.HostPassword.v1", service, user, host, platform, networkKey}) {
            byte[] bytes = field.getBytes(StandardCharsets.UTF_8);
            hash.update(ByteBuffer.allocate(4).putInt(bytes.length).array());
            hash.update(bytes);
        }
        hash.update(hostKey);
        hash.update((byte) (ca == null ? 0 : 1));
        if (ca != null) hash.update(ca);
        return hash.digest();
    }

    // Never decrypt or silently upgrade old Windows passwords that had no authentication policy.
    static boolean discardLegacy(Context context) throws Exception {
        SharedPreferences old = context.getSharedPreferences("windows-unlock", Context.MODE_PRIVATE);
        java.util.Set<String> aliases = old.getAll().keySet();
        if (aliases.isEmpty()) return false;
        KeyStore keys = keys();
        for (String alias : aliases) {
            if (alias.startsWith("MeetDesk.Unlock.")) keys.deleteEntry(alias);
        }
        if (!old.edit().clear().commit()) throw new IOException();
        return true;
    }

    boolean saved() { return file.getBaseFile().exists(); }

    void forget() throws Exception {
        file.delete();
        keys().deleteEntry(alias);
        if (saved()) throw new IOException();
    }

    private static KeyStore keys() throws Exception {
        KeyStore store = KeyStore.getInstance(KEYSTORE);
        store.load(null);
        return store;
    }

    private SecretKey key(boolean saving) throws Exception {
        SecretKey key = (SecretKey) keys().getKey(alias, null);
        if (key == null) {
            if (!saving) throw new KeyPermanentlyInvalidatedException();
            KeyGenParameterSpec.Builder spec = new KeyGenParameterSpec.Builder(alias,
                    KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .setUserAuthenticationRequired(true);
            if (Build.VERSION.SDK_INT >= 30) {
                spec.setUserAuthenticationParameters(0,
                        KeyProperties.AUTH_BIOMETRIC_STRONG | KeyProperties.AUTH_DEVICE_CREDENTIAL);
            } else {
                spec.setUserAuthenticationValidityDurationSeconds(-1)
                        .setInvalidatedByBiometricEnrollment(true);
            }
            KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE);
            generator.init(spec.build());
            key = generator.generateKey();
        }
        KeyInfo info = (KeyInfo) SecretKeyFactory.getInstance(key.getAlgorithm(), KEYSTORE)
                .getKeySpec(key, KeyInfo.class);
        if (!info.isUserAuthenticationRequired() || !info.isUserAuthenticationRequirementEnforcedBySecureHardware()
                || info.getUserAuthenticationValidityDurationSeconds() > 0)
            throw new GeneralSecurityException();
        return key;
    }

    static byte[] seal(Cipher cipher, byte[] scope, CharSequence password) throws GeneralSecurityException {
        if (!valid(password) || cipher.getIV().length != NONCE_BYTES) throw new GeneralSecurityException();
        cipher.updateAAD(scope);
        ByteBuffer plain = StandardCharsets.UTF_8.encode(CharBuffer.wrap(password));
        try {
            byte[] encrypted = cipher.doFinal(plain.array(), plain.arrayOffset() + plain.position(), plain.remaining());
            return ByteBuffer.allocate(NONCE_BYTES + encrypted.length).put(cipher.getIV()).put(encrypted).array();
        } finally {
            Arrays.fill(plain.array(), (byte) 0);
        }
    }

    static boolean valid(CharSequence password) {
        if (password.length() == 0 || password.length() > 1024) return false;
        for (int i = 0; i < password.length(); i++) {
            if (Character.isISOControl(password.charAt(i))) return false;
        }
        try {
            ByteBuffer bytes = StandardCharsets.UTF_8.newEncoder().encode(CharBuffer.wrap(password));
            try { return bytes.remaining() <= 1024; }
            finally { Arrays.fill(bytes.array(), (byte) 0); }
        } catch (java.nio.charset.CharacterCodingException malformed) {
            return false;
        }
    }

    // A manually entered terminal password is committed only after the host accepts it.
    private byte[] pendingSave;

    boolean commit() throws IOException {
        if (pendingSave == null) return false;
        byte[] sealed = pendingSave;
        pendingSave = null;
        FileOutputStream out = file.startWrite();
        try {
            out.write(sealed);
            file.finishWrite(out);
            return true;
        } catch (Exception failed) {
            file.failWrite(out);
            throw failed;
        }
    }

    interface Sender { void send(byte[] password) throws IOException; }

    // A queued network write holds only the authorized operation and ciphertext.
    // Decrypt at most once, immediately before writing to the authenticated peer.
    static final class Access {
        private final Object owner;
        private final Cipher cipher;
        private final byte[] scope, sealed;
        private final long expires;
        private final AtomicBoolean unused = new AtomicBoolean(true);
        private volatile boolean cancelled;
        private byte[] entered;

        Access(Object owner, Cipher cipher, byte[] scope, byte[] sealed, long now) {
            this.owner = owner;
            this.cipher = cipher;
            this.scope = scope;
            this.sealed = sealed;
            expires = now + 15000;
        }

        static Access manual(Object owner, CharSequence password, long now) {
            if (!valid(password)) throw new IllegalArgumentException();
            ByteBuffer bytes = StandardCharsets.UTF_8.encode(CharBuffer.wrap(password));
            Access result = new Access(owner, null, null, null, now);
            result.entered = new byte[bytes.remaining()];
            bytes.get(result.entered);
            Arrays.fill(bytes.array(), (byte) 0);
            return result;
        }

        boolean cancelled() { return cancelled; }

        synchronized void cancel() {
            cancelled = true;
            if (entered != null) Arrays.fill(entered, (byte) 0);
            entered = null;
        }

        boolean use(Object session, long now, BooleanSupplier current, Sender sender) throws GeneralSecurityException, IOException {
            if (!unused.compareAndSet(true, false)) return false;
            byte[] plain;
            synchronized (this) {
                if (session != owner || cancelled || now >= expires || !current.getAsBoolean()) {
                    cancel();
                    return false;
                }
                plain = entered;
                entered = null;
            }
            if (cipher != null) {
                cipher.updateAAD(scope);
                plain = cipher.doFinal(sealed, NONCE_BYTES, sealed.length - NONCE_BYTES);
            }
            try {
                if (cancelled || !current.getAsBoolean() || plain.length == 0 || plain.length > 1024) return false;
                for (byte value : plain) if (value >= 0 && value < 32) return false;
                sender.send(plain);
                return true;
            } finally {
                Arrays.fill(plain, (byte) 0);
            }
        }
    }

    private CancellationSignal pending;
    private Access access;

    Access manual(CharSequence password) {
        access = Access.manual(owner, password, SystemClock.elapsedRealtime());
        return access;
    }

    void cancel() {
        if (access != null) access.cancel();
        access = null;
        pendingSave = null;
        CancellationSignal previous = pending;
        pending = null;
        if (previous != null) previous.cancel();
    }

    // API 28–29 support only biometric CryptoObjects. Never fall back to a
    // confirmation dialog followed by an unprotected or time-windowed key.
    void authenticate(Activity activity, String title, String target, CharSequence toSave,
            BooleanSupplier current, Consumer<Access> success, Consumer<String> failure) {
        cancel();
        if (Build.VERSION.SDK_INT < 28 || !activity.getSystemService(KeyguardManager.class).isDeviceSecure()) {
            failure.accept("需要 Android 9 或以上系统，并设置安全锁屏");
            return;
        }
        try {
            boolean saving = toSave != null;
            Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
            SecretKey key = key(saving);
            byte[] sealed = saving ? null : file.readFully();
            if (saving) {
                cipher.init(Cipher.ENCRYPT_MODE, key);
            } else {
                if (sealed.length <= NONCE_BYTES + 16) throw new GeneralSecurityException();
                cipher.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(128, sealed, 0, NONCE_BYTES));
            }
            pending = new CancellationSignal();
            prompt(activity, title, target, pending, cipher, current, () -> {
                if (!saving) {
                    access = new Access(owner, cipher, scope, sealed, SystemClock.elapsedRealtime());
                    success.accept(access);
                    return;
                }
                try {
                    pendingSave = seal(cipher, scope, toSave);
                    success.accept(null);
                } catch (Exception error) {
                    failure.accept("未能保存密码，请重新输入");
                }
            }, failure);
        } catch (KeyPermanentlyInvalidatedException invalid) {
            try { forget(); } catch (Exception ignored) {}
            failure.accept("本机密钥已失效，请重新保存密码");
        } catch (Exception unavailable) {
            cancel();
            failure.accept(Build.VERSION.SDK_INT < 30 ? "需要支持硬件验证的强生物识别"
                    : "无法使用硬件保护的密钥，请检查安全锁屏设置或清除后重新保存");
        }
    }

    @android.annotation.TargetApi(28)
    private void prompt(Activity activity, String title, String target, CancellationSignal operation,
            Cipher cipher, BooleanSupplier current, Runnable verified, Consumer<String> failure) {
        BiometricPrompt.Builder builder = new BiometricPrompt.Builder(activity)
                .setTitle(title).setDescription(target);
        Consumer<String> fail = message -> {
            if (pending != operation) return;
            pending = null;
            failure.accept(message);
        };
        if (Build.VERSION.SDK_INT >= 30) {
            builder.setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG
                    | BiometricManager.Authenticators.DEVICE_CREDENTIAL);
        } else {
            builder.setNegativeButton("取消", activity.getMainExecutor(), (d, w) -> fail.accept("已取消验证"));
        }
        builder.build().authenticate(new BiometricPrompt.CryptoObject(cipher), operation,
                activity.getMainExecutor(), new BiometricPrompt.AuthenticationCallback() {
                    @Override public void onAuthenticationSucceeded(BiometricPrompt.AuthenticationResult result) {
                        if (pending != operation) return;
                        if (!current.getAsBoolean() || result.getCryptoObject() == null
                                || result.getCryptoObject().getCipher() != cipher) {
                            fail.accept("验证已失效，请重试");
                            return;
                        }
                        pending = null;
                        verified.run();
                    }

                    @Override public void onAuthenticationError(int code, CharSequence message) {
                        fail.accept("未通过验证 · " + message);
                    }
                });
    }
}
