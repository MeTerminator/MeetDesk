#pragma once

#include <QJsonObject>

namespace meetdesk::session {

// The native viewer reports throughput and latency on separate timers. An
// update from one timer must not extend the life of the other timer's sample.
class SessionQuality
{
public:
  void record(const QJsonObject& report, qint64 now)
  {
    const auto kernel = report.value("kernel");
    if (kernel.isString() && fields.value("kernel") != kernel) {
      for (const auto key : {"fps", "speed", "stream", "codec", "hardwareDecode",
                             "hardwareEncode", "trueColor", "hdr"})
        fields.remove(key);
    }
    if (report.value("speed").isString()) {
      speedUntil = now + lifetime;
      // A complete sample with no entry for the selected display has no FPS.
      fields.remove("fps");
    }
    if (report.value("fps").isDouble()) fpsUntil = now + lifetime;
    if (report.value("delay").isDouble()) delayUntil = now + lifetime;
    if (report.value("stream").isString()) streamUntil = now + lifetime;
    for (auto it = report.constBegin(); it != report.constEnd(); ++it) {
      if (!it.value().isNull()) fields.insert(it.key(), it.value());
    }
  }

  void expire(qint64 now)
  {
    if (now >= fpsUntil) fields.remove("fps");
    if (now >= speedUntil) fields.remove("speed");
    if (now >= delayUntil) fields.remove("delay");
    if (now >= streamUntil) fields.remove("stream");
  }

  const QJsonObject& values() const { return fields; }

private:
  static constexpr qint64 lifetime = 3000;
  qint64 fpsUntil = 0, speedUntil = 0, delayUntil = 0, streamUntil = 0;
  QJsonObject fields;
};

} // namespace meetdesk::session
