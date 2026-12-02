LOCAL_PATH := $(call my-dir)
include $(CLEAR_VARS)
LOCAL_MODULE := meetdesk_pty
LOCAL_SRC_FILES := pty.c
include $(BUILD_SHARED_LIBRARY)

include $(CLEAR_VARS)
LOCAL_MODULE := meetdesk_crypto
LOCAL_SRC_FILES := ../../../build/moonlight-crypto/$(TARGET_ARCH_ABI)/libcrypto.a
LOCAL_EXPORT_C_INCLUDES := $(LOCAL_PATH)/../../../build/moonlight-crypto/include
include $(PREBUILT_STATIC_LIBRARY)

include $(CLEAR_VARS)
LOCAL_MODULE := meetdesk_stream
MOON := ../../../../vendor/moonlight-qt/moonlight-common-c/moonlight-common-c
MOON_ABS := $(LOCAL_PATH)/$(MOON)
LOCAL_SRC_FILES := video_batch.c stream.c $(patsubst $(LOCAL_PATH)/%,%,$(wildcard $(MOON_ABS)/src/*.c) $(wildcard $(MOON_ABS)/enet/*.c)) \
    $(MOON)/nanors/rs.c $(MOON)/nanors/deps/obl/oblas_common.c $(MOON)/nanors/deps/obl/oblas_lite.c
LOCAL_C_INCLUDES := $(MOON_ABS)/src $(MOON_ABS)/enet/include $(MOON_ABS)/nanors $(MOON_ABS)/nanors/deps/obl
LOCAL_CFLAGS := -DHAS_SOCKLEN_T=1 -DHAVE_CLOCK_GETTIME=1 -DNDEBUG
ifeq ($(TARGET_ARCH_ABI),arm64-v8a)
LOCAL_SRC_FILES += arm64_caps.c
LOCAL_LDFLAGS += -Wl,--wrap=getauxval
endif
LOCAL_STATIC_LIBRARIES := meetdesk_crypto
LOCAL_LDLIBS := -llog -latomic
LOCAL_LDFLAGS += -Wl,--exclude-libs,ALL
include $(BUILD_SHARED_LIBRARY)

include $(CLEAR_VARS)
LOCAL_MODULE := sodium_minimal
LOCAL_SRC_FILES := ../../../build/wire-crypto/libs/android.$(TARGET_ARCH_ABI)/libsodium-minimal-static.a
LOCAL_EXPORT_C_INCLUDES := $(LOCAL_PATH)/../../../build/wire-crypto/include
include $(PREBUILT_STATIC_LIBRARY)

include $(CLEAR_VARS)
LOCAL_MODULE := meetdesk_secretbox
LOCAL_SRC_FILES := secretbox.c
LOCAL_STATIC_LIBRARIES := sodium_minimal
LOCAL_LDFLAGS := -Wl,--exclude-libs,ALL
include $(BUILD_SHARED_LIBRARY)
