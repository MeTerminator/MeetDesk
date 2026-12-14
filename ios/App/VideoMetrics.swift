import Foundation

/// Count compressed video bytes before decoding. SwiftUI output is measured at image delivery,
/// not at display scan-out. Idle seconds age out of the one-second rate window.
struct VideoMetrics {
  struct Sample {
    let time: Double
    let bytes: Int
    let decodeMS: Double
    let delivered: Bool
  }
  private(set) var codec = ""
  private(set) var path = ""
  private var samples = [Sample]()
  private var first = 0
  private(set) var recent = [Double]()
  mutating func record(
    _ codec: String, stream: Bool, bytes: Int, start: Double, now: Double, delivered: Bool
  ) {
    let path = stream ? "Sunshine" : "RustDesk"
    if self.codec != codec || self.path != path { self = VideoMetrics() }
    self.codec = codec
    self.path = path
    let ms = max(0, (now - start) * 1000)
    samples.append(Sample(time: now, bytes: bytes, decodeMS: ms, delivered: delivered))
    while first < samples.count && samples[first].time <= now - 1 { first += 1 }
    if first > 256 {
      samples.removeFirst(first)
      first = 0
    }
    if delivered {
      recent.append(ms)
      if recent.count > 120 { recent.removeFirst() }
    }
  }
  func rates(at now: Double) -> (input: Int, output: Int, kbps: Double) {
    var input = 0
    var output = 0
    var bytes = 0
    for sample in samples.reversed() {
      if sample.time <= now - 1 { break }
      input += 1
      if sample.delivered { output += 1 }
      bytes += sample.bytes
    }
    return (input, output, Double(bytes) * 0.008)
  }
  var average: Double { recent.reduce(0, +) / Double(max(1, recent.count)) }
}

extension Session {
  func diagnostics(at now: Double) -> String {
    let rates = metrics.rates(at: now)
    let limit = budget > 0 ? String(format: "%.1f Mbps", Double(budget) / 1000) : "自动码率"
    let decoder = metrics.codec.hasPrefix("VP") ? "libvpx" : "VideoToolbox"
    var lines = [
      [route, metrics.path, metrics.codec].filter { !$0.isEmpty }.joined(separator: " · "),
      "\(screen.width) × \(screen.height) · 串流 \(image?.width ?? 0) × \(image?.height ?? 0) · 目标 \(fps) FPS · "
        + limit,
      "送入解码器 \(rates.input) FPS · 输出 \(rates.output) FPS",
      String(format: "视频数据 %.0f kbps", rates.kbps),
    ]
    if !metrics.recent.isEmpty {
      lines.append(
        String(format: "最近 %d 帧均值 · 解码至画面提交 %.1f ms", metrics.recent.count, metrics.average))
      lines.append("解码器 " + decoder)
    }
    if delay > 0 { lines.append("网络延迟 \(delay) ms") }
    if !streamNote.isEmpty { lines.append(streamNote) }
    if !status.isEmpty && !["已连接", "Sunshine"].contains(status) { lines.append(status) }
    return lines.joined(separator: "\n")
  }
}
