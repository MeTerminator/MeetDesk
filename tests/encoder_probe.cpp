#include "../vendor/sunshine/src/encoder_probe.h"

#include <bitset>
#include <cassert>
#include <vector>

struct Encoder {
  enum Flag { PASSED, YUV444, DYNAMIC_RANGE, DYNAMIC_RANGE_YUV444 };
  // The real encoder starts with all flags enabled for validation.
  std::bitset<4> h264 {15}, hevc {15}, av1 {};
};

struct Mode {
  int format;
  bool hdr, yuv444, reopen;
  bool operator==(const Mode &) const = default;
};

struct Display {
  bool current = true;
  bool valid_for_probe() { return current; }
};

int main() {
  using namespace std::chrono_literals;
  const auto now = video::managed_probe_t::clock::now();
  video::managed_probe_t probe;
  auto complete = [&](bool startup = true) {
    probe.begin("1", startup);
    probe.completed = now;
  };
  probe.begin("1", true);
  assert(!probe.reusable("1", now, false));
  assert(!probe.reusable("1", now, true));
  complete();
  assert(!probe.reusable("1", now - 1ms, false));
  assert(!probe.reusable("1", now, false));
  complete();
  assert(probe.reusable("1", now + 4999ms, false));
  assert(!probe.reusable("1", now + 4999ms, false));
  complete();
  assert(!probe.reusable("1", now + 5s, false));
  complete();
  assert(!probe.reusable("2", now, false));
  assert(!probe.reusable("1", now, false));
  complete();
  assert(probe.reusable("1", now, false));
  assert(probe.reusable("1", now + 5s, true));
  assert(probe.reusable("1", now + 59999ms, true));
  assert(!probe.reusable("1", now + 60s, true));
  complete(false);
  assert(!probe.reusable("1", now, false));
  complete(false);
  assert(probe.reusable("1", now, true));
  assert(!probe.reusable("2", now, true));
  assert(!probe.reusable("1", now, true));
  probe.begin("1", true);
  probe.changed.store(true);
  probe.completed = now;
  assert(!probe.reusable("1", now, false));
  complete();
  assert(probe.reusable("1", now, false));
  probe.changed.store(true);
  assert(!probe.reusable("1", now, true));

  // Simulate one AMD output rejecting NVENC and Quick Sync before AMF.
  video::probe_capture_t<Display> capture;
  int opens = 0;
  for (int i = 0; i < 3; ++i) {
    auto device = capture.take("DISPLAY1", true);
    if (!device) {
      ++opens;
      device = std::make_shared<Display>();
    }
    assert(!capture.unused);
    if (i < 2) {
      capture.output = "DISPLAY1";
      capture.unused = std::move(device);
    }
  }
  assert(opens == 1 && !capture.unused);

  // A display switch, software fallback or invalidated adapter must release
  // the previous device before another duplication session is created.
  for (int i = 0; i < 3; ++i) {
    capture.unused = std::make_shared<Display>();
    capture.unused->current = i != 2;
    std::weak_ptr<Display> old = capture.unused;
    auto discarded = capture.take(i == 0 ? "DISPLAY2" : "DISPLAY1", i != 1);
    assert(!discarded && old.expired());
  }

  for (bool reuse : {false, true}) {
    Encoder e;
    std::vector<Mode> calls;
    video::probe_color_modes(e, true, reuse, false, [&](int format, bool hdr, bool yuv444, bool reopen) {
      calls.push_back({format, hdr, yuv444, reopen});
      return true;
    });
    const std::vector<Mode> expected {
      {0, false, true, !reuse},
      {1, false, true, !reuse},
      {1, true, false, true},
      {1, true, true, !reuse},
    };
    assert(calls == expected);
    assert(e.h264.to_ulong() == 3 && e.hevc.all() && e.av1.none());
  }

  // Mobile clients still negotiate every supported 4:2:0 mode, including HDR.
  for (bool reuse : {false, true}) {
    Encoder mobile;
    std::vector<Mode> mobile_calls;
    video::probe_color_modes(mobile, true, reuse, true, [&](int format, bool hdr, bool yuv444, bool reopen) {
      mobile_calls.push_back({format, hdr, yuv444, reopen});
      return true;
    });
    const std::vector<Mode> expected {{0, false, true, !reuse}, {1, true, false, true}};
    assert(mobile_calls == expected);
    assert(mobile.h264.to_ulong() == 3 && mobile.hevc.to_ulong() == 5 && mobile.av1.none());
  }

  // VideoToolbox and other 4:2:0-only encoders must still probe Main10.
  Encoder only420;
  int attempts = 0;
  video::probe_color_modes(only420, false, true, false, [&](int format, bool hdr, bool yuv444, bool reopen) {
    ++attempts;
    assert(format == 1 && hdr && !yuv444 && reopen);
    return true;
  });
  assert(attempts == 1 && only420.hevc.to_ulong() == 5 && only420.h264.to_ulong() == 1);

  // Simulate display loss during the first SDR test and the HEVC HDR test.
  Encoder lost;
  lost.av1.set();
  std::vector<Mode> calls;
  video::probe_color_modes(lost, true, true, false, [&](int format, bool hdr, bool yuv444, bool reopen) {
    calls.push_back({format, hdr, yuv444, reopen});
    return format != 0 && !(format == 1 && hdr && !yuv444);
  });
  assert(calls.size() == 7 && calls[1].reopen && calls[3].reopen);
  assert(calls[4].reopen && !calls[4].hdr && calls[5].reopen && calls[5].hdr && !calls[6].reopen);
  assert(!lost.h264[Encoder::YUV444] && !lost.hevc[Encoder::DYNAMIC_RANGE]);
  assert(lost.hevc[Encoder::DYNAMIC_RANGE_YUV444] && lost.av1.all());

  Encoder failed;
  video::probe_color_modes(failed, true, true, false, [](int, bool, bool, bool) { return false; });
  assert(failed.h264.to_ulong() == 1 && failed.hevc.to_ulong() == 1 && failed.av1.none());
}
