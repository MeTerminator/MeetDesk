#include <jni.h>
#include <sodium.h>

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *vm, void *reserved) {
    return sodium_init() < 0 ? JNI_ERR : JNI_VERSION_1_6;
}

JNIEXPORT jbyteArray JNICALL Java_com_meetdesk_mobile_WireSecretBox_openNative(
        JNIEnv *env, jclass cls, jbyteArray ciphertext, jint size, jbyteArray nonce, jbyteArray key) {
    unsigned char n[crypto_secretbox_NONCEBYTES], k[crypto_secretbox_KEYBYTES];
    if (size < (jsize)crypto_secretbox_MACBYTES || size > (*env)->GetArrayLength(env, ciphertext) ||
            (*env)->GetArrayLength(env, nonce) != sizeof(n) ||
            (*env)->GetArrayLength(env, key) != sizeof(k)) return NULL;

    jbyteArray result = (*env)->NewByteArray(env, size - crypto_secretbox_MACBYTES);
    if (!result) return NULL;
    jbyte *input = (*env)->GetByteArrayElements(env, ciphertext, NULL);
    if (!input) return NULL;
    jbyte *output = (*env)->GetByteArrayElements(env, result, NULL);
    if (!output) {
        (*env)->ReleaseByteArrayElements(env, ciphertext, input, JNI_ABORT);
        return NULL;
    }
    (*env)->GetByteArrayRegion(env, nonce, 0, sizeof(n), (jbyte *)n);
    (*env)->GetByteArrayRegion(env, key, 0, sizeof(k), (jbyte *)k);
    int ok = crypto_secretbox_open_easy((unsigned char *)output, (const unsigned char *)input, size, n, k);
    sodium_memzero(k, sizeof(k));
    (*env)->ReleaseByteArrayElements(env, result, output, ok == 0 ? 0 : JNI_ABORT);
    (*env)->ReleaseByteArrayElements(env, ciphertext, input, JNI_ABORT);
    return ok == 0 ? result : NULL;
}
