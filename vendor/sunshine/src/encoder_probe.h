#pragma once

#include <atomic>
#include <chrono>
#include <memory>
#include <string>
#include <utility>

namespace video {
  // A successful startup probe may serve one launch and subsequent warm
  // resumes. Neither kind of reuse extends the original probe's lifetime.
  struct managed_probe_t {
    using clock = std::chrono::steady_clock;
    std::atomic<bool> changed {false};
    std::string output;
    clock::time_point completed {};
    bool pending_launch = false;

    void begin(const std::string &current, bool startup) {
      changed.store(false);
      output = current;
      completed = {};
      pending_launch = startup;
    }

    bool reusable(const std::string &current, clock::time_point now, bool resume) {
      const bool launch = std::exchange(pending_launch, false);
      if (output.empty() || output != current || changed.load() || completed == clock::time_point {} ||
          now < completed || (!resume && !launch) || now - completed >= std::chrono::seconds(resume ? 60 : 5)) {
        output.clear();
        return false;
      }
      return true;
    }
  };

  // Lives for one encoder search. Only a vendor mismatch before an encode
  // attempt leaves a pristine SDR capture for the next hardware candidate.
  template<class Display>
  struct probe_capture_t {
    std::string output;
    std::shared_ptr<Display> unused;

    std::shared_ptr<Display> take(const std::string &name, bool compatible) {
      auto candidate = std::move(unused);
      if (candidate && compatible && name == output && candidate->valid_for_probe()) {
        return candidate;
      }
      return {};
    }
  };

  // Called once per candidate, after a successful SDR test on its selected display.
  // Reuse only the capture device, never an encoder session or its test result.
  template<class Encoder, class Probe>
  void probe_color_modes(Encoder &encoder, bool supports_444, bool reuse_capture, bool h264_only_444, Probe probe) {
    int capture_range = 0;
    auto check = [&](auto &codec, int format, bool hdr, bool yuv444) {
      if (!codec[Encoder::PASSED] || (yuv444 && (!supports_444 || (h264_only_444 && format != 0)))) {
        return false;
      }

      const bool reopen = !reuse_capture || capture_range != int(hdr);
      const bool passed = probe(format, hdr, yuv444, reopen);
      // A failed probe may have lost its device. Retry the next mode from scratch.
      capture_range = passed ? int(hdr) : -1;
      return passed;
    };

    encoder.h264[Encoder::YUV444] = check(encoder.h264, 0, false, true);
    encoder.h264[Encoder::DYNAMIC_RANGE] = false;
    encoder.h264[Encoder::DYNAMIC_RANGE_YUV444] = false;
    auto check_extended = [&](auto &codec, int format) {
      codec[Encoder::YUV444] = check(codec, format, false, true);
      codec[Encoder::DYNAMIC_RANGE] = check(codec, format, true, false);
      codec[Encoder::DYNAMIC_RANGE_YUV444] = check(codec, format, true, true);
    };
    check_extended(encoder.hevc, 1);
    check_extended(encoder.av1, 2);
  }
}  // namespace video
