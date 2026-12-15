import Foundation
import SwiftUI

// Measure to the first picture submitted by the requested decoder, not screen scan-out.
struct PictureTiming {
  private var start: TimeInterval?
  private var pending: (sunshine: Bool, start: TimeInterval)?
  private(set) var first: String?
  private(set) var change: String?

  mutating func begin(at now: TimeInterval) { start = now }
  mutating func select(_ sunshine: Bool, active: Bool, at now: TimeInterval) {
    pending = sunshine == active ? nil : (sunshine, now)
  }
  mutating func cancel() { pending = nil }
  mutating func submit(_ sunshine: Bool, at now: TimeInterval) {
    guard start != nil || pending?.sunshine == sunshine else { return }
    let kernel = sunshine ? "Sunshine" : "RustDesk"
    if let start {
      first = "会话首帧提交 · \(kernel) \(Int(((now - start) * 1000).rounded())) ms"
      self.start = nil
    }
    if let pending, pending.sunshine == sunshine {
      change = "上次手动切换至 \(kernel) · 首帧提交 \(Int(((now - pending.start) * 1000).rounded())) ms"
      self.pending = nil
    }
  }
}

/// Count compressed video bytes before decoding. SwiftUI output is measured at image delivery,
/// not at display scan-out. Idle seconds age out of the two-second rate window.
struct VideoMetrics {
  struct Sample {
    let time: Double
    let bytes: Int
    let inputs: Int
    let delivered: Bool
  }
  private(set) var codec = ""
  private(set) var path = ""
  private static let interval = 2.0
  private var started: Double?
  private var samples = [Sample]()
  private var first = 0
  private(set) var recent = [Double]()
  mutating func record(
    _ codec: String, stream: Bool, bytes: Int, inputs: Int = 1, start: Double, now: Double, delivered: Bool
  ) {
    guard inputs > 0 else { return }
    let path = stream ? "Sunshine" : "RustDesk"
    if self.codec != codec || self.path != path { self = VideoMetrics() }
    if started == nil { started = start }
    self.codec = codec
    self.path = path
    let ms = max(0, (now - start) * 1000)
    samples.append(Sample(time: now, bytes: bytes, inputs: inputs, delivered: delivered))
    while first < samples.count && samples[first].time <= now - Self.interval { first += 1 }
    if first > 256 {
      samples.removeFirst(first)
      first = 0
    }
    if delivered {
      recent.append(ms)
      if recent.count > 60 { recent.removeFirst() }
    }
  }
  // Keep startup samples separate while the RustDesk decoder is still presenting.
  mutating func recordSunshine(
    _ codec: String, bytes: Int, start: Double, now: Double, delivered: Bool,
    startup: inout VideoMetrics
  ) {
    if path != "Sunshine" {
      startup.record(codec, stream: true, bytes: bytes, start: start, now: now, delivered: delivered)
      if delivered {
        self = startup
        startup = VideoMetrics()
      }
      return
    }
    record(codec, stream: true, bytes: bytes, start: start, now: now, delivered: delivered)
  }
  struct Window {
    var inputs = 0
    var outputs = 0
    var bytes = 0
    var kbps: Double { Double(bytes) * 0.008 / VideoMetrics.interval }
    private func fps(_ count: Int) -> String {
      String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"),
        Double(count) / VideoMetrics.interval)
    }
    var inputFPS: String { fps(inputs) }
    var outputFPS: String { fps(outputs) }
  }

  func hasFullWindow(at now: Double) -> Bool {
    guard let started else { return false }
    return now >= started + Self.interval
  }
  func window(at now: Double) -> Window {
    var result = Window()
    for sample in samples.reversed() {
      if sample.time <= now - Self.interval { break }
      result.inputs += sample.inputs
      if sample.delivered { result.outputs += 1 }
      result.bytes += sample.bytes
    }
    return result
  }
  var average: Double { recent.reduce(0, +) / Double(max(1, recent.count)) }
}

// Give Core Animation a frame-rate preference while a high-rate desktop is active.
// Decoded images still go straight to SwiftUI. No extra frame is queued for the next tick.
@MainActor final class DesktopRefresh {
  private var link: CADisplayLink?
  private weak var scene: UIWindowScene?
  private var lastFrame: CFTimeInterval = 0
  private var firstTick: CFTimeInterval = 0
  private var intervals = 0
  private(set) var requested = 0
  private(set) var measured = 0

  static func target(fps: Int, maximum: Int) -> Int {
    let rate = min(fps, maximum)
    return rate > 60 ? rate : 0
  }

  func submit(in window: UIWindow?, fps: Int) {
    guard fps > 60, let scene = window?.windowScene, scene.activationState == .foregroundActive else {
      stop()
      return
    }
    let rate = Self.target(fps: fps, maximum: scene.screen.maximumFramesPerSecond)
    guard rate > 0 else { stop(); return }
    lastFrame = CACurrentMediaTime()
    if link != nil, self.scene === scene, rate == requested { return }
    stop()
    let next: CADisplayLink?
    if #available(iOS 27.0, *) {
      next = scene.displayLink(target: self, selector: #selector(tick(_:)))
    } else {
      next = scene.screen.displayLink(withTarget: self, selector: #selector(tick(_:)))
    }
    guard let next else { return }
    let hz = Float(rate)
    next.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
    self.scene = scene
    requested = rate
    link = next
    next.add(to: .main, forMode: .common)
  }

  @objc private func tick(_ sender: CADisplayLink) {
    guard sender === link else { return }
    guard scene?.activationState == .foregroundActive, CACurrentMediaTime() - lastFrame < 0.75 else {
      stop()
      return
    }
    if firstTick == 0 { firstTick = sender.timestamp; return }
    intervals += 1
    let elapsed = sender.timestamp - firstTick
    guard elapsed >= 0.5 else { return }
    measured = Int((Double(intervals) / elapsed).rounded())
    intervals = 0
    firstTick = sender.timestamp
  }

  func stop() {
    guard let link else { return }
    link.invalidate()
    self.link = nil
    scene = nil
    requested = 0
    measured = 0
    firstTick = 0
    intervals = 0
  }
}

extension Session {
  // A frozen last picture can outlive its decoder while the next path starts.
  private var measuredImage: CGImage? {
    metrics.path == (streaming ? "Sunshine" : "RustDesk") && !metrics.recent.isEmpty ? image : nil
  }
  func videoSummary(at now: Double) -> String {
    if !streaming && !decoderNotice.isEmpty { return decoderNotice }
    let kernel = streaming ? "Sunshine" : "RustDesk"
    let size = measuredImage.map { "\($0.width) × \($0.height)" } ?? "等待画面尺寸"
    guard metrics.path == kernel else { return "\(route) · \(size) · \(kernel)" }
    guard metrics.hasFullWindow(at: now) else {
      return "\(route) · \(size) · \(kernel) \(metrics.codec)"
    }
    let rates = metrics.window(at: now)
    return
      "\(route) · \(size) · \(rates.outputFPS) FPS · \(VideoRate.measured(rates.kbps)) · \(kernel) \(metrics.codec)"
  }
  func diagnostics(at now: Double) -> String {
    let effective: Int32
    let limit: String
    if streaming {
      let profile = liveProfile
      effective = Int32(profile.fps)
      limit = VideoRate.format(Int32(profile.bitrateKbps))
    } else {
      effective = displayFPS
      let kbps = covered ? 500 : budget
      limit = kbps > 0 ? "参考码率 " + VideoRate.format(kbps) : "自动码率"
    }
    let kernel = streaming ? "Sunshine" : "RustDesk"
    let codec = metrics.path == kernel && !metrics.codec.isEmpty ? metrics.codec : "等待视频帧"
    let size = measuredImage.map { " · 串流 \($0.width) × \($0.height)" } ?? ""
    let decoder = metrics.codec.hasPrefix("VP") ? "libvpx" : "VideoToolbox"
    var lines = [
      [route, kernel, codec].filter { !$0.isEmpty }.joined(separator: " · "),
      "\(screen.width) × \(screen.height)" + size + " · 目标 \(effective) FPS · " + limit,
    ]
    if metrics.path == kernel && metrics.hasFullWindow(at: now) {
      let rates = metrics.window(at: now)
      lines.append("送入解码器 \(rates.inputFPS) FPS · 输出 \(rates.outputFPS) FPS")
      lines.append("视频数据 " + VideoRate.measured(rates.kbps))
    } else {
      lines.append("等待视频采样")
    }
    if let first = pictureTiming.first { lines.append(first) }
    if let change = pictureTiming.change { lines.append(change) }
    if let refresh = surface?.refresh, refresh.requested > 0 {
      let sample = refresh.measured > 0 ? " · 刷新回调 \(refresh.measured) Hz" : ""
      lines.append("本机请求 \(refresh.requested) Hz" + sample)
    }
    if streaming {
      if let moon {
        let recovery = moon.recoverySummary
        if !recovery.isEmpty { lines.append(recovery) }
        lines.append(moon.frameSummary)
      }
      lines.append("Sunshine 码流色彩采样 " + (activeColor == .high444 ? "4:4:4" : "4:2:0"))
      let range = activeColor == .main10
        ? activeColor.description(hevc: true, hostHDR: hostHDR) : "码流 SDR · 8 位"
      lines.append(streamOutput.isEmpty ? range : range + " · " + streamOutput)
    }
    if metrics.path == kernel && !metrics.recent.isEmpty {
      lines.append(
        String(format: "最近 %d 帧均值 · 解码至画面提交 %.1f ms", metrics.recent.count, metrics.average))
      lines.append("解码器 " + decoder)
    }
    if !streaming && !decoderNotice.isEmpty { lines.append(decoderNotice) }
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
  private struct ReadoutID: Equatable {
    let session: ObjectIdentifier
    let streaming: Bool
    let display: Int
    let issue: String
    let status: String
    let route: String
  }
  @State private var value = ""
  var body: some View {
    // Refresh connection changes with the retry controls. Keep frame statistics on the timer.
    let id = ReadoutID(session: ObjectIdentifier(session), streaming: session.streaming,
      display: session.index, issue: detailed ? session.streamIssue : "",
      status: detailed ? session.status : "", route: session.route)
    Text(value).task(id: id) {
      while !Task.isCancelled {
        let now = ProcessInfo.processInfo.systemUptime
        value = detailed ? session.diagnostics(at: now) : session.videoSummary(at: now)
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
      }
    }
  }
}
