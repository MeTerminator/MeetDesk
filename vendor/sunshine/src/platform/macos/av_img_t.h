/**
 * @file src/platform/macos/av_img_t.h
 * @brief Declarations for AV image types on macOS.
 */
#pragma once

// platform includes
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>

// local includes
#include "src/platform/common.h"

namespace platf {
  // Retain the capture surface until the image pool reuses this slot.
  // Only the software encoder needs the surface mapped into CPU memory.
  struct av_img_t: img_t {
    CVPixelBufferRef pixel_buffer {};

    bool assign(CMSampleBufferRef sample) {
      auto pixel = CMSampleBufferGetImageBuffer(sample);
      if (!pixel) {
        return false;
      }
      clear();
      pixel_buffer = CVPixelBufferRetain(pixel);
      width = CVPixelBufferGetWidth(pixel);
      height = CVPixelBufferGetHeight(pixel);
      if (CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA) {
        if (CVPixelBufferLockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
          return false;
        }
        locked = true;
        data = static_cast<uint8_t *>(CVPixelBufferGetBaseAddress(pixel));
        row_pitch = CVPixelBufferGetBytesPerRow(pixel);
        pixel_pitch = 4;
        return data != nullptr;
      }
      return true;
    }

    ~av_img_t() override {
      clear();
    }

  private:
    bool locked {};

    void clear() {
      if (locked) {
        CVPixelBufferUnlockBaseAddress(pixel_buffer, kCVPixelBufferLock_ReadOnly);
        locked = false;
      }
      CVPixelBufferRelease(pixel_buffer);
      pixel_buffer = nullptr;
      data = nullptr;
      row_pitch = pixel_pitch = 0;
    }
  };
}  // namespace platf
