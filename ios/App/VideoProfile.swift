import Foundation

struct Preset: Identifiable {
  let id: Int, quality: Int32, name: String
  var title: String { id == 0 ? name : "\(name) · \(id) FPS" + (id <= 15 ? " · 500 kbps" : "") }
  static let all: [Preset] = [
    (10, 40, "弱网文字"), (15, 10, "极弱网"), (20, 15, "弱网"), (30, 0, "均衡"), (60, 135, "高清"),
    (90, 220, "高刷新率"), (120, 250, "高刷新率"), (144, 250, "高刷新率"), (165, 250, "高刷新率"),
    (180, 250, "高刷新率"), (240, 250, "高刷新率"), (0, 250, "跟随目标显示器"),
  ].map { Preset(id: $0.0, quality: Int32($0.1), name: $0.2) }
  static func get(_ n: Int) -> Preset { all.first { $0.id == n } ?? all[4] }
  var fixedKbps: Int32 {
    switch id {
    case 10, 15: return 500
    case 20: return 1000
    default: return 0
    }
  }
  var longEdge: Double {
    switch id {
    case 10: return 1920
    case 15: return 640
    case 20: return 960
    default: return 4096
    }
  }
  func frames(refresh: UInt32, limit: UInt32) -> Int32 {
    let ceiling = limit >= 5 ? min(240, limit) : 240
    let follow = limit >= 5 ? limit : (refresh >= 5 ? refresh : 60)
    return Int32(min(ceiling, id == 0 ? follow : UInt32(id)))
  }
}

struct VideoPlan: Equatable {
  let width, height, fps, automatic, reference, target: Int32
  init(preset: Preset, screen: Hbb_DisplayInfo, lan: Bool, custom: Int32) {
    fps = preset.frames(refresh: screen.meetdeskRefreshRate, limit: screen.meetdeskPhysicalFpsLimit)
    let w = Double(max(1, screen.width))
    let h = Double(max(1, screen.height))
    let maxPixels = 3840.0 * 2160
    let scale = min(1, preset.longEdge / max(w, h), sqrt(maxPixels / (w * h)))
    width = max(2, Int32(w * scale) & ~1)
    height = max(2, Int32(h * scale) & ~1)
    reference = custom > 0 ? custom : preset.fixedKbps
    let base: Int32 = preset.id == 30 ? 8 : 14
    if preset.fixedKbps > 0 {
      automatic = preset.fixedKbps
    } else if !lan || screen.width <= 0 || screen.height <= 0 {
      automatic = base * 1000
    } else {
      let factor = min(1, 4096 / max(w, h))
      let pixels = min(maxPixels, w * factor * h * factor)
      let mbps = max(4, pixels / 160000) * sqrt(Double(fps) / 60) * (preset.id == 30 ? 1 : 1.5)
      automatic = min(150, max(base, Int32(mbps.rounded()))) * 1000
    }
    target = custom > 0 ? custom : automatic
  }
  func choice(_ preset: Preset, screen: Hbb_DisplayInfo, streaming: Bool) -> String {
    let requested = preset.id == 0 ? fps : Int32(preset.id)
    let title = "\(preset.name) · \(requested) FPS\n"
    if streaming {
      return title + "目标 \(width) × \(height) · " + VideoRate.format(target)
        + (requested > fps ? " · 主机限 \(fps) FPS" : "")
    }
    let effective = min(144, fps)
    return title + "桌面 \(screen.width) × \(screen.height) · "
      + (reference > 0 ? "参考码率 " + VideoRate.format(reference) : "自动码率")
      + (effective < requested ? " · 生效 \(effective) FPS" : "")
  }
}

enum VideoRate {
  static let options: [(name: String, kbps: Int32)] = [
    ("自动 · 跟随画质与分辨率", 0), ("高清", 8000), ("超清", 14000), ("原画", 30000), ("高细节", 80000),
  ]
  static func format(_ kbps: Int32) -> String {
    kbps % 1000 == 0 ? "\(kbps/1000) Mbps" : "\(kbps) kbps"
  }
  static func measured(_ kbps: Double) -> String {
    if kbps <= 0 { return "0 kbps" }
    if kbps < 1 { return "<1 kbps" }
    if kbps < 1000 { return "\(Int(kbps.rounded())) kbps" }
    return String(format: "%.1f Mbps", locale: Locale(identifier: "en_US_POSIX"), kbps / 1000)
  }
  static func input(_ kbps: Int32) -> String {
    guard kbps > 0 else { return "" }
    return NSDecimalNumber(mantissa: UInt64(kbps), exponent: -3, isNegative: false).stringValue
  }
  static func usage(_ kbps: Int32) -> String {
    String(
      format: "约 %.2f GB/小时", locale: Locale(identifier: "en_US_POSIX"), Double(kbps) * 0.00045)
  }
  static func parse(_ input: String) -> Int32? {
    let value = input.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(
      of: ",", with: ".")
    let parts = value.split(separator: ".", omittingEmptySubsequences: false)
    guard (1...2).contains(parts.count),
      parts.allSatisfy({ $0.utf8.count <= 3 && $0.utf8.allSatisfy { (48...57).contains($0) } })
    else { return nil }
    var rate = (Int32(parts[0]) ?? 0) * 1000
    if parts.count == 2 {
      guard !parts[1].isEmpty, let fraction = Int32(parts[1]) else { return nil }
      rate += fraction * [0, 100, 10, 1][parts[1].count]
    }
    return (500...500000).contains(rate) ? rate : nil
  }
}
