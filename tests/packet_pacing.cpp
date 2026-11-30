#include "../vendor/sunshine/src/packet_pacing.h"

constexpr auto slow = video::packet_pacing(1024, 4096, 25, 4000, 60);
static_assert(slow.batch == 1 && slow.packet_interval.count() == 1024000);
constexpr auto fast = video::packet_pacing(1024, 4096, 25, 100000, 60);
static_assert(fast.batch == 24 && fast.packet_interval < slow.packet_interval);
constexpr auto keyframe = video::packet_pacing(1024, 102400, 25, 1000, 60);
static_assert(keyframe.packet_interval.count() * 125 <= 1000000000 / 60);
static_assert(video::packet_pacing(1400, 4000000, 20, 500000, 240).batch <= 65536 / 1400);
int main() {}
