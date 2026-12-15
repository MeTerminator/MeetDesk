import AVFoundation
import CoreImage

enum StreamColor: Int32 {
  case standard = 0
  case main10 = 1
  case high444 = 2
  var pixel: OSType {
    switch self {
    case .standard: return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    case .main10: return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    case .high444: return kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange
    }
  }
  var resource: String { self == .main10 ? "Main10" : "High444" }
  var serverMask: Int32 { self == .main10 ? 0x200 : 0x40000 }
  var name: String { self == .main10 ? "HDR10" : "4:4:4" }
  // Exercise the exact compressed profile and destination pixel format once per process.
  // Generic HEVC or H.264 support alone does not establish these capabilities.
  func probe() throws -> CVPixelBuffer {
    guard self != .standard, let url = Bundle.main.url(forResource: resource, withExtension: "bin")
    else { throw Failure("缺少解码样片") }
    let decoder = AnnexDecoder()
    decoder.color = self
    guard let frame = try decoder.decode(Data(contentsOf: url), hevc: self == .main10),
      CVPixelBufferGetPixelFormatType(frame) == pixel,
      CVPixelBufferGetWidth(frame) == 128, CVPixelBufferGetHeight(frame) == 96
    else { throw Failure("解码器不支持 " + name) }
    return frame
  }
  private static let hdrCapable = (try? StreamColor.main10.probe()) != nil
  private static let fullCapable = (try? StreamColor.high444.probe()) != nil
  var supported: Bool {
    self == .standard || (self == .main10 ? Self.hdrCapable : Self.fullCapable)
  }
  func negotiate(modes: Int32, decoder: @autoclosure () -> Bool) -> (color: StreamColor, note: String) {
    if self == .standard { return (.standard, "") }
    if modes & serverMask == 0 { return (.standard, "主机未提供" + name) }
    if !decoder() { return (.standard, "本机解码器不支持" + name) }
    return (self, "")
  }
  static func select(hdr: Bool, chroma: Bool, modes: Int32, canDecode: (StreamColor) -> Bool) -> (
    color: StreamColor, note: String
  ) {
    var notes = [String]()
    for candidate in [StreamColor.main10, .high444] where candidate == .main10 ? hdr : chroma {
      let match = candidate.negotiate(modes: modes, decoder: canDecode(candidate))
      if match.color != .standard { return (match.color, notes.joined(separator: " · ")) }
      notes.append(match.note)
    }
    if !notes.isEmpty { notes.append("使用标准画质") }
    return (.standard, notes.joined(separator: " · "))
  }
  func outputDescription(requested: StreamColor, pq: Bool) -> String {
    if self == .main10 { return pq ? "解码输出 PQ" : "" }
    if requested == .main10 { return "已请求 Main10，实际收到 8 位码流" }
    if requested == .high444 && self != .high444 { return "已请求 4:4:4，实际收到 4:2:0" }
    return ""
  }
  func description(hevc: Bool, hostHDR: Bool) -> String {
    switch self {
    case .standard: return hevc ? "HEVC" : "H.264"
    case .high444: return "H.264 4:4:4"
    case .main10: return "HEVC Main10 · 主机 " + (hostHDR ? "HDR" : "SDR")
    }
  }
}
