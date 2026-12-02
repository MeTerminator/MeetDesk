#include "../vendor/sunshine/src/packet_pacing.h"

constexpr auto slow = video::packet_pacing(1024, 4096, 25, 4000, 60);
static_assert(slow.batch == 1 && slow.packet_interval.count() == 1024000);
constexpr auto minimum = video::packet_pacing(1200, 2400, 20, 500, 20);
constexpr auto intermediate = video::packet_pacing(1200, 2400, 20, 750, 20);
constexpr auto megabit = video::packet_pacing(1200, 2400, 20, 1000, 20);
static_assert(minimum.batch == 1 && minimum.packet_interval.count() == 9600000);
static_assert(intermediate.packet_interval.count() == 6400000);
static_assert(megabit.packet_interval.count() == 4800000);
constexpr auto fast = video::packet_pacing(1024, 4096, 25, 100000, 60);
static_assert(fast.batch == 24 && fast.packet_interval < slow.packet_interval);
constexpr auto keyframe = video::packet_pacing(1024, 102400, 25, 1000, 60);
static_assert(keyframe.packet_interval.count() * 125 <= 1000000000 / 60);
static_assert(video::packet_pacing(1400, 4000000, 20, 500000, 240).batch <= 65536 / 1400);
// A 2.5 MB frame with 25% parity no longer needs to fit in 16.7 ms
// after the live profile changes from 60 FPS to 20 FPS.
constexpr auto deadline60 = video::packet_pacing(1400, 2500000, 25, 500000, 60);
constexpr auto deadline20 = video::packet_pacing(1400, 2500000, 25, 500000, 20);
static_assert(deadline60.packet_interval < deadline20.packet_interval);
static_assert(deadline20.packet_interval.count() == 11200);
int main() {}
