import Foundation

// Account only for packets accepted by the bounded stream. Keep decoding every
// reference, but avoid converting stale pictures when a burst is already queued.
struct StreamBacklog: Sendable {
  private(set) var waiting = 0
  private var skipped = 0

  mutating func enqueued() { waiting += 1 }

  mutating func shouldPresent(starting: Bool) -> Bool {
    precondition(waiting > 0)
    waiting -= 1
    if !starting && waiting >= 2 && skipped < 2 {
      skipped += 1
      return false
    }
    skipped = 0
    return true
  }
}

/// Frame numbers are unsigned counters on the wire, exposed as signed 32-bit values.
struct StreamSequence: Sendable {
  private struct Sample: Sendable {
    let hostTenthsMS: UInt16
    let assemblyUS: Int64
  }
  private var samples = [Sample]()
  private var last: Int32?
  private(set) var received: UInt64 = 0
  private(set) var missing: UInt64 = 0

  mutating func record(_ number: Int32, host: UInt16, assembly: Int64) {
    if let last {
      let step = number &- last
      guard step > 0 else { return }
      missing += UInt64(step - 1)
    }
    last = number
    let sample = Sample(hostTenthsMS: host, assemblyUS: assembly)
    if samples.count < 60 { samples.append(sample) } else { samples[Int(received % 60)] = sample }
    received += 1
  }

  var summary: String {
    let counts = "本次串流 · 收到 \(received) 帧 · 解码前帧号缺口 \(missing) 帧"
    guard !samples.isEmpty else { return counts }
    func mean(_ values: [Double]) -> String {
      guard !values.isEmpty else { return "暂无数据" }
      return String(
        format: "%.1f ms", locale: Locale(identifier: "en_US_POSIX"),
        values.reduce(0, +) / Double(values.count))
    }
    let host = mean(samples.compactMap { $0.hostTenthsMS > 0 ? Double($0.hostTenthsMS) / 10 : nil })
    let assembly = mean(
      samples.compactMap { $0.assemblyUS >= 0 ? Double($0.assemblyUS) / 1000 : nil })
    return counts + "\n最近 \(samples.count) 帧均值 · 主机处理 \(host) · 手机组帧 \(assembly)"
  }
}

struct StreamWatchdog {
  enum Action { case wait, keyFrame, fallback }
  private var observed: UInt64?
  private var since: TimeInterval = 0
  private var requests = 0
  private var recovered = 0

  // The readout can refresh between decoded output and the next watchdog tick.
  func summary(decoded: UInt64) -> String {
    var count = recovered
    if requests > 0, let observed, observed > 0 {
      if observed == decoded {
        return requests == 1 ? "画面中断 · 已请求关键帧" : "画面中断 · 已再次请求关键帧"
      }
      count += 1
    }
    return count == 0 ? "" : "画面已恢复 · 本次串流共恢复 \(count) 次"
  }

  mutating func check(decoded: UInt64, now: TimeInterval) -> Action {
    if observed != decoded {
      if requests > 0, let observed, observed > 0 { recovered += 1 }
      observed = decoded
      since = now
      requests = 0
    } else {
      // Leave the original fallback window intact. During playback a second
      // request can recover if the first keyframe was lost in the same outage.
      let delay: TimeInterval = requests == 0 ? 2 : decoded > 0 && requests == 1 ? 4 : 6
      guard now - since >= delay else { return .wait }
      if requests >= (decoded == 0 ? 1 : 2) { return .fallback }
      requests += 1
      since = now
      return .keyFrame
    }
    return .wait
  }

  static func reason(_ code: Int32) -> String {
    switch code {
    case 0: return "串流主机已结束 Sunshine"
    case -100: return "Sunshine 未收到视频数据"
    case -101: return "Sunshine 未收到完整视频帧"
    case -102: return "Sunshine 连接提前结束"
    case -103: return "Sunshine 无法捕获受保护的画面"
    case -104: return "Sunshine 主机画面转换失败"
    default: return "Sunshine 连接已中断（\(code)）"
    }
  }
}
