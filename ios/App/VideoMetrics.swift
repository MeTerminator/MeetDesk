import Foundation
import SwiftUI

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
  func videoSummary(at now: Double) -> String {
    let kernel = streaming ? "Sunshine" : "RustDesk"
    let size = image.map { "\($0.width) × \($0.height)" } ?? "等待画面尺寸"
    guard metrics.path == kernel else { return "\(route) · \(size) · \(kernel)" }
    let rates = metrics.rates(at: now)
    return
      "\(route) · \(size) · \(rates.output) FPS · \(VideoRate.measured(rates.kbps)) · \(kernel) \(metrics.codec)"
  }
  func diagnostics(at now: Double) -> String {
    let rates = metrics.rates(at: now)
    let plan = videoPlan
    let limit =
      streaming
      ? VideoRate.format(plan.target)
      : budget > 0 ? "参考码率 " + VideoRate.format(budget) : "自动码率"
    let effective = streaming ? plan.fps : min(144, plan.fps)
    let kernel = streaming ? "Sunshine" : "RustDesk"
    let codec = metrics.path == kernel && !metrics.codec.isEmpty ? metrics.codec : "等待视频帧"
    let size = image.map { " · 串流 \($0.width) × \($0.height)" } ?? ""
    let decoder = metrics.codec.hasPrefix("VP") ? "libvpx" : "VideoToolbox"
    var lines = [
      [route, kernel, codec].filter { !$0.isEmpty }.joined(separator: " · "),
      "\(screen.width) × \(screen.height)" + size + " · 目标 \(effective) FPS · " + limit,
    ]
    if metrics.path == kernel {
      lines.append("送入解码器 \(rates.input) FPS · 输出 \(rates.output) FPS")
      lines.append("视频数据 " + VideoRate.measured(rates.kbps))
    } else {
      lines.append("等待视频采样")
    }
    if streaming {
      if let moon { lines.append(moon.frameSummary) }
      lines.append("Sunshine 码流色彩采样 " + (activeColor == .high444 ? "4:4:4" : "4:2:0"))
      lines.append(
        activeColor == .main10 ? (hostHDR ? "HDR10 · 主机 HDR" : "Main10 · 主机 SDR") : "标准（SDR）")
    }
    if metrics.path == kernel && !metrics.recent.isEmpty {
      lines.append(
        String(format: "最近 %d 帧均值 · 解码至画面提交 %.1f ms", metrics.recent.count, metrics.average))
      lines.append("解码器 " + decoder)
    }
    if delay > 0 { lines.append("控制连接往返延迟 \(delay) ms") }
    if !streamIssue.isEmpty { lines.append(streamIssue) }
    if !streamNote.isEmpty { lines.append(streamNote) }
    if !status.isEmpty && !["已连接", "Sunshine"].contains(status) { lines.append(status) }
    return lines.joined(separator: "\n")
  }
}

/// Reading the current image inside SwiftUI's body would rescan the rate window every frame.
struct VideoReadout: View {
  let session: Session
  let detailed: Bool
  @State private var value = ""
  var body: some View {
    Text(value).task(id: ObjectIdentifier(session)) {
      while !Task.isCancelled {
        let now = ProcessInfo.processInfo.systemUptime
        value = detailed ? session.diagnostics(at: now) : session.videoSummary(at: now)
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
      }
    }
  }
}
