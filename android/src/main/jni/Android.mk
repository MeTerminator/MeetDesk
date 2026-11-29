LOCAL_PATH := $(call my-dir)
include $(CLEAR_VARS)
LOCAL_MODULE := meetdesk_pty
LOCAL_SRC_FILES := pty.c
include $(BUILD_SHARED_LIBRARY)
