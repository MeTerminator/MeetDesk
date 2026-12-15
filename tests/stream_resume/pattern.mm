#include "src/platform/common.h"
#include "src/platform/macos/av_img_t.h"
#include "src/platform/macos/nv12_zero_device.h"
#include "src/video.h"

#include <thread>

namespace platf {
  struct pattern_t: display_t {
    int w = 1280, h = 720, frame = 0;
    int format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;

    pattern_t() {
      width = env_width = w;
      height = env_height = h;
    }

    std::shared_ptr<img_t> alloc_img() override {
      return std::make_shared<av_img_t>();
    }

    std::unique_ptr<avcodec_encode_device_t> make_avcodec_encode_device(pix_fmt_e fmt) override {
      if (fmt != pix_fmt_e::nv12 && fmt != pix_fmt_e::p010) {
        return nullptr;
      }
      auto device = std::make_unique<nv12_zero_device>();
      device->init(this, fmt, [this](void *, int x, int y) {
        w = x;
        h = y;
      },
                   [this](void *, int type) {
                     format = type;
                   });
      return device;
    }

    int dummy_img(img_t *out) override {
      auto &img = static_cast<av_img_t &>(*out);
      CVPixelBufferRef buffer = nullptr;
      if (CVPixelBufferCreate(nullptr, w, h, format, nullptr, &buffer)) {
        return 1;
      }
      if (CVPixelBufferLockBaseAddress(buffer, 0)) {
        CVPixelBufferRelease(buffer);
        return 1;
      }
      for (int p = 0; p < 2; p++) {
        auto row = static_cast<uint8_t *>(CVPixelBufferGetBaseAddressOfPlane(buffer, p));
        size_t pitch = CVPixelBufferGetBytesPerRowOfPlane(buffer, p);
        for (size_t y = 0; y < CVPixelBufferGetHeightOfPlane(buffer, p); y++, row += pitch) {
          memset(row, p ? 128 : 40, pitch);
          if (!p && format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
            memset(row + (frame * 16) % (w / 2), 210, w / 2);
          }
        }
      }
      CVPixelBufferUnlockBaseAddress(buffer, 0);
      CVPixelBufferRelease(img.pixel_buffer);
      img.pixel_buffer = buffer;
      img.width = w;
      img.height = h;
      ++frame;
      return 0;
    }

    capture_e capture(const push_captured_image_cb_t &push, const pull_free_image_cb_t &pull, bool *) override {
      while (true) {
        auto now = std::chrono::steady_clock::now();
        std::shared_ptr<img_t> out;
        if (!pull(out)) {
          return capture_e::ok;
        }
        if (dummy_img(out.get())) {
          return capture_e::error;
        }
        out->frame_timestamp = now;
        if (!push(std::move(out), true)) {
          return capture_e::ok;
        }
        std::this_thread::sleep_until(now + std::chrono::microseconds(16667));
      }
    }
  };

  std::shared_ptr<display_t> display(mem_type_e, const std::string &, const video::config_t &) {
    return std::make_shared<pattern_t>();
  }

  std::vector<std::string> display_names(mem_type_e) {
    return {"1"};
  }

  bool needs_encoder_reenumeration() {
    return true;
  }

  std::unique_ptr<audio_control_t> audio_control() {
    return nullptr;
  }
}  // namespace platf
