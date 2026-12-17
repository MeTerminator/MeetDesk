// c++ -std=c++17 -fPIC tests/session_quality.cpp $(pkg-config --cflags --libs Qt6Core) -o session_quality
#include "../desktop/qt/SessionQuality.h"

#include <cassert>

int main()
{
  meetdesk::session::SessionQuality stats;
  const auto& data = stats.values();
  stats.record({{"kernel", "available"}, {"fps", 60}, {"speed", "700kB/s"}, {"codec", "VP9"}}, 0);
  stats.record({{"delay", 11}, {"fps", QJsonValue::Null}, {"speed", QJsonValue::Null}}, 2500);
  stats.expire(2999);
  assert(data.value("fps").toInt() == 60);
  stats.expire(3000);
  assert(!data.contains("speed") && !data.contains("fps"));
  assert(data.value("delay").toInt() == 11 && data.value("codec") == "VP9");

  stats.record({{"fps", 24}, {"speed", "900kB/s"}}, 4200);
  stats.record({{"fps", QJsonValue::Null}, {"speed", "0.00kB/s"}}, 5200);
  stats.expire(5500);
  assert(!data.contains("delay") && !data.contains("fps"));
  assert(data.value("speed") == "0.00kB/s");

  stats.record({{"kernel", "moonlight"}, {"stream", "60.0 8.8"}, {"hardwareDecode", true}}, 6000);
  assert(!data.contains("codec") && !data.contains("speed"));
  stats.record({{"delay", 15}}, 8500);
  stats.expire(9000);
  assert(!data.contains("stream") && data.value("hardwareDecode").toBool());
  stats.record({{"stream", "30.0 4.0"}}, 9500);
  stats.record({{"kernel", "available"}, {"fps", 0}}, 9600);
  assert(!data.contains("stream") && !data.contains("hardwareDecode"));
  assert(data.value("fps").toInt(-1) == 0 && data.value("delay").toInt() == 15);
  stats = {};
  assert(data.isEmpty());
}
