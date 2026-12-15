#include <jni.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "Limelight.h"

/* moonlight-common-c owns one connection per process. The Java runner serializes
 * starts and retains its receiver until all native callbacks have joined. */
static JavaVM *vm;
static pthread_key_t attached;
static jobject receiver;
static jmethodID prepare_method, frame_method, ended_method, rumble_method;
static int video_format, video_width, video_height;
// VideoDec serializes frame submissions. The Java callback copies the encoded
// bytes to MediaCodec before returning, while Moonlight still owns the entries.
static uint8_t *frame_buffer;
static size_t frame_capacity;

static void detach(void *unused) { (*vm)->DetachCurrentThread(vm); }

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *machine, void *reserved) {
    vm = machine;
    if (pthread_key_create(&attached, detach)) return JNI_ERR;
    return JNI_VERSION_1_6;
}

static JNIEnv *environment(void) {
    JNIEnv *env = NULL;
    if ((*vm)->GetEnv(vm, (void **) &env, JNI_VERSION_1_6) == JNI_EDETACHED) {
        if ((*vm)->AttachCurrentThread(vm, &env, NULL) != JNI_OK) return NULL;
        pthread_setspecific(attached, (void *)1);
    }
    return env;
}

static int setup(int format, int width, int height, int rate, void *context, int flags) {
    video_format = format;
    video_width = width;
    video_height = height;
    // The chosen codec is known now, before the first video ping is sent.
    if (!(format & (VIDEO_FORMAT_MASK_10BIT | VIDEO_FORMAT_MASK_YUV444))) {
        JNIEnv *env = environment();
        if (env && receiver) {
            (*env)->CallVoidMethod(env, receiver, prepare_method, (format & VIDEO_FORMAT_MASK_H265) != 0);
            if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
        }
    }
    return 0;
}

static int frame(PDECODE_UNIT unit) {
    JNIEnv *env = environment();
    if (!env || !receiver || unit->fullLength <= 0 || unit->fullLength > 16*1024*1024) return DR_NEED_IDR;
    PLENTRY first = unit->bufferList;
    if (!first || !first->data) return DR_NEED_IDR;
    void *data = first->data;
    if (!first->next) {
        if (first->length != unit->fullLength) return DR_NEED_IDR;
    } else {
        if ((size_t)unit->fullLength > frame_capacity) {
            size_t capacity = 4096;
            while (capacity < (size_t)unit->fullLength) capacity *= 2;
            uint8_t *larger = realloc(frame_buffer, capacity);
            if (!larger) return DR_NEED_IDR;
            frame_buffer = larger;
            frame_capacity = capacity;
        }
        int offset = 0;
        for (PLENTRY part = first; part; part = part->next) {
            if (!part->data || part->length < 0 || part->length > unit->fullLength - offset)
                return DR_NEED_IDR;
            memcpy(frame_buffer + offset, part->data, part->length);
            offset += part->length;
        }
        if (offset != unit->fullLength) return DR_NEED_IDR;
        data = frame_buffer;
    }
    jobject bytes = (*env)->NewDirectByteBuffer(env, data, unit->fullLength);
    if (!bytes) { (*env)->ExceptionClear(env); return DR_NEED_IDR; }
    jboolean ok = (*env)->CallBooleanMethod(env, receiver, frame_method, bytes, (jint)unit->frameNumber,
            (jlong)unit->presentationTimeUs, unit->frameType == FRAME_TYPE_IDR,
            (video_format & VIDEO_FORMAT_MASK_H265) != 0,
            (video_format & VIDEO_FORMAT_MASK_YUV444) != 0,
            (video_format & VIDEO_FORMAT_MASK_10BIT) != 0, unit->hdrActive, video_width, video_height,
            (jint)unit->frameHostProcessingLatency,
            unit->enqueueTimeUs >= unit->receiveTimeUs
                    ? (jlong)(unit->enqueueTimeUs - unit->receiveTimeUs) : (jlong)-1);
    (*env)->DeleteLocalRef(env, bytes);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        return DR_NEED_IDR;
    }
    return ok ? DR_OK : DR_NEED_IDR;
}

static void rumble(uint16_t player, uint16_t low, uint16_t high) {
    JNIEnv *env = environment();
    if (env && receiver) {
        (*env)->CallVoidMethod(env, receiver, rumble_method, (jint)player, (jint)low, (jint)high);
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    }
}

static void terminated(int reason) {
    JNIEnv *env = environment();
    if (env && receiver) {
        (*env)->CallVoidMethod(env, receiver, ended_method, reason);
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    }
}

JNIEXPORT jint JNICALL Java_com_meetdesk_mobile_SunshineStream_videoFormats(
        JNIEnv *env, jclass cls, jint modes, jboolean hevc, jboolean high444, jboolean hdr) {
    if (hdr && hevc && (modes & SCM_HEVC_MAIN10)) return VIDEO_FORMAT_H265_MAIN10;
    if (high444 && (modes & SCM_H264_HIGH8_444)) return VIDEO_FORMAT_H264_HIGH8_444;
    return VIDEO_FORMAT_H264 | (hevc ? VIDEO_FORMAT_H265 : 0);
}

JNIEXPORT jboolean JNICALL Java_com_meetdesk_mobile_SunshineStream_tenBit(JNIEnv *env, jclass cls, jint formats) {
    return (formats & VIDEO_FORMAT_MASK_10BIT) != 0;
}

JNIEXPORT jint JNICALL Java_com_meetdesk_mobile_SunshineStream_startNative(
        JNIEnv *env, jobject self, jstring version, jstring gfe, jint modes,
        jstring url, jint width, jint height, jint fps, jint kbps, jint formats,
        jbyteArray key, jbyteArray iv) {
    SERVER_INFORMATION host;
    STREAM_CONFIGURATION config;
    DECODER_RENDERER_CALLBACKS video;
    CONNECTION_LISTENER_CALLBACKS events;
    LiInitializeServerInformation(&host);
    LiInitializeStreamConfiguration(&config);
    LiInitializeVideoCallbacks(&video);
    LiInitializeConnectionCallbacks(&events);
    host.address = "127.0.0.1";
    host.serverInfoAppVersion = (*env)->GetStringUTFChars(env, version, NULL);
    host.serverInfoGfeVersion = (*env)->GetStringUTFChars(env, gfe, NULL);
    host.rtspSessionUrl = (*env)->GetStringUTFChars(env, url, NULL);
    host.serverCodecModeSupport = modes;
    config.width = width;
    config.height = height;
    config.fps = fps;
    config.bitrate = kbps;
    config.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
    config.supportedVideoFormats = formats;
    config.streamingRemotely = STREAM_CFG_LOCAL;
    config.packetSize = 1392;
    config.colorSpace = COLORSPACE_REC_709;
    config.encryptionFlags = ENCFLG_ALL;
    (*env)->GetByteArrayRegion(env, key, 0, 16, (jbyte *)config.remoteInputAesKey);
    (*env)->GetByteArrayRegion(env, iv, 0, 16, (jbyte *)config.remoteInputAesIv);
    video.setup = setup;
    video.submitDecodeUnit = frame;
    events.rumble = rumble;
    events.connectionTerminated = terminated;
    jclass cls = (*env)->GetObjectClass(env, self);
    prepare_method = (*env)->GetMethodID(env, cls, "prepareDecoder", "(Z)V");
    frame_method = (*env)->GetMethodID(env, cls, "frame", "(Ljava/nio/ByteBuffer;IJZZZZZIIIJ)Z");
    ended_method = (*env)->GetMethodID(env, cls, "terminated", "(I)V");
    rumble_method = (*env)->GetMethodID(env, cls, "rumble", "(III)V");
    receiver = (*env)->NewGlobalRef(env, self);
    int ret = LiStartConnection(&host, &config, &events, &video, NULL, NULL, 0, NULL, 0);
    (*env)->ReleaseStringUTFChars(env, version, host.serverInfoAppVersion);
    (*env)->ReleaseStringUTFChars(env, gfe, host.serverInfoGfeVersion);
    (*env)->ReleaseStringUTFChars(env, url, host.rtspSessionUrl);
    return ret;
}

JNIEXPORT void JNICALL Java_com_meetdesk_mobile_SunshineStream_finishNative(JNIEnv *env, jclass cls, jboolean started, jboolean relayClosed) {
    if (started) {
        if (relayClosed) LiStopConnectionAfterRelayClosed();
        else LiStopConnection();
    }
    free(frame_buffer);
    frame_buffer = NULL;
    frame_capacity = 0;
    if (receiver) (*env)->DeleteGlobalRef(env, receiver);
    receiver = NULL;
}

JNIEXPORT void JNICALL Java_com_meetdesk_mobile_SunshineStream_interruptNative(JNIEnv *env, jclass cls) {
    LiInterruptConnection();
}

JNIEXPORT void JNICALL Java_com_meetdesk_mobile_SunshineStream_requestIdrNative(JNIEnv *env, jclass cls) {
    LiRequestIdrFrame();
}

JNIEXPORT jint JNICALL Java_com_meetdesk_mobile_SunshineStream_gamepadNative(JNIEnv *env, jclass cls,
        jint player, jint active, jint buttons, jint lt, jint rt, jint lx, jint ly, jint rx, jint ry) {
    return LiSendMultiControllerEvent(player, active, buttons, lt, rt, lx, ly, rx, ry);
}

JNIEXPORT jboolean JNICALL Java_com_meetdesk_mobile_SunshineStream_supportsTouchNative(
        JNIEnv *env, jclass type) {
    return (LiGetHostFeatureFlags() & LI_FF_PEN_TOUCH_EVENTS) != 0;
}

JNIEXPORT void JNICALL Java_com_meetdesk_mobile_SunshineStream_touchNative(
        JNIEnv *env, jclass type, jint kind, jint id, jfloat x, jfloat y, jfloat pressure) {
    LiSendTouchEvent(kind, id, x, y, pressure, 0, 0, LI_ROT_UNKNOWN);
}
