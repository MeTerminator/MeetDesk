import AVFoundation
import CoreImage
import os

actor Video {
  private var decoder: UnsafeMutableRawPointer?
  private var vp9 = false
  private let annex = AnnexDecoder()
  func negotiate(_ preferred: StreamColor, modes: Int32) -> (color: StreamColor, note: String) {
    preferred.negotiate(modes: modes, decoder: preferred.supported)
  }
  func choose(hdr: Bool, chroma: Bool, modes: Int32) -> (color: StreamColor, note: String) {
    StreamColor.select(hdr: hdr, chroma: chroma, modes: modes) { $0.supported }
  }
  func setColor(_ color: StreamColor) { annex.color = color }
  private let ci = CIContext()
  func h26x(_ group: Hbb_EncodedVideoFrames, _ hevc: Bool) throws -> CGImage? {
    if decoder != nil {
      vpFree(decoder)
      decoder = nil
    }
    var last: CVPixelBuffer?
    for frame in group.frames {
      if let buf = try annex.decode(frame.data, hevc: hevc) { last = buf }
    }
    guard let last else { return nil }
    let image = CIImage(cvPixelBuffer: last)
    if annex.color == .main10, let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
    {
      return ci.createCGImage(image, from: image.extent, format: .RGBAh, colorSpace: space)
    }
    return ci.createCGImage(image, from: image.extent)
  }
  deinit { vpFree(decoder) }
  func decode(_ frame: Hbb_VideoFrame) throws -> CGImage? {
    if case .h264S = frame.union { return try h26x(frame.h264S, false) }
    if case .h265S = frame.union { return try h26x(frame.h265S, true) }
    let frames: Hbb_EncodedVideoFrames
    let nine: Bool
    switch frame.union {
    case .vp8S(let group):
      frames = group
      nine = false
    case .vp9S(let group):
      frames = group
      nine = true
    default: throw Failure("主机未协商 VP8 或 VP9 编码")
    }
    if decoder == nil || nine != vp9 {
      annex.reset()
      vpFree(decoder)
      decoder = vpCreate(nine ? 1 : 0)
      vp9 = nine
    }
    var last: CVPixelBuffer?
    for packet in frames.frames where !packet.data.isEmpty {
      if let buf = packet.data.withUnsafeBytes({
        vpDecode(decoder, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)
      }) {
        last = buf
      }
    }
    guard let last else { return nil }
    let image = CIImage(cvPixelBuffer: last)
    return ci.createCGImage(image, from: image.extent)
  }
}

final class AudioPlayer {
  let engine = AVAudioEngine(), player = AVAudioPlayerNode()
  var decoder: OpaquePointer?
  var format: AVAudioFormat?
  var queued = 0
  init() { engine.attach(player) }
  deinit { if let decoder { opus_decoder_destroy(decoder) } }
  func stop() {
    player.stop()
    engine.stop()
  }
  func configure(_ f: Hbb_AudioFormat) {
    guard [1, 2].contains(f.channels), [8000, 12000, 16000, 24000, 48000].contains(f.sampleRate)
    else { return }
    stop()
    if let decoder { opus_decoder_destroy(decoder) }
    decoder = opus_decoder_create(48000, Int32(f.channels), nil)
    format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: f.channels)
    engine.connect(player, to: engine.mainMixerNode, format: format)
  }
  func play(_ data: Data) {
    guard let decoder, let format, !data.isEmpty, data.count <= 8192, queued < 48 else { return }
    if !engine.isRunning {
      do {
        try engine.start()
        player.play()
      } catch { return }
    }
    let channels = Int(format.channelCount)
    var pcm = [Float](repeating: 0, count: 5760 * channels)
    let n = Int(opus_decode_float(decoder, [UInt8](data), Int32(data.count), &pcm, 5760, 0))
    guard n > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(n)),
      let planes = buffer.floatChannelData
    else { return }
    buffer.frameLength = UInt32(n)
    for i in 0..<n { for c in 0..<channels { planes[c][i] = pcm[i * channels + c] } }
    queued += 1
    player.scheduleBuffer(buffer) { [weak self] in DispatchQueue.main.async { self?.queued -= 1 } }
  }
}

/// Convert Annex B access units into length-prefixed samples for VideoToolbox.
final class AnnexDecoder {
  private var sets: [Int: Data] = [:]
  var color = StreamColor.standard {
    didSet { if oldValue != color { invalidate() } }
  }
  enum DecodeError: Error { case sessionLost }
  func checkSession(_ status: OSStatus) throws {
    if status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr
      || status == kVTSessionMalfunctionErr
    {
      // Retain parameter sets so the next IDR can rebuild VideoToolbox.
      invalidate()
      throw DecodeError.sessionLost
    }
  }
  // annexDecode completes synchronously. Once detached, only the cleanup
  // queue owns the old session. Bound the backlog during rapid format changes.
  private static let cleanup = DispatchQueue(label: "com.meetdesk.video.cleanup", qos: .utility)
  private static let pending = OSAllocatedUnfairLock(initialState: 0)
  private func invalidate() {
    format = nil
    guard let old = session else { return }
    session = nil
    let queued = Self.pending.withLock { count in
      guard count < 2 else { return false }
      count += 1
      return true
    }
    guard queued else {
      VTDecompressionSessionInvalidate(old)
      return
    }
    Self.cleanup.async {
      VTDecompressionSessionInvalidate(old)
      AnnexDecoder.pending.withLock { $0 -= 1 }
    }
  }
  func reset() {
    sets.removeAll()
    invalidate()
  }
  private var hevc = false
  private var session: VTDecompressionSession?
  private var format: CMVideoFormatDescription?
  deinit { invalidate() }

  static func units(_ bytes: Data) -> [Data] {
    let raw = [UInt8](bytes)
    var result: [Data] = []
    var start: Int?
    var zeros = 0
    for (i, b) in raw.enumerated() {
      if b == 0 {
        zeros += 1
        continue
      }
      if b == 1 && zeros >= 2 {
        if let start, i - zeros > start { result.append(Data(raw[start..<(i - zeros)])) }
        start = i + 1
      }
      zeros = 0
    }
    if let start, start < raw.count { result.append(Data(raw[start...])) }
    return result
  }
  func decode(_ data: Data, hevc: Bool) throws -> CVPixelBuffer? {
    if self.hevc != hevc {
      reset()
      self.hevc = hevc
    }
    var sample = Data()
    for unit in Self.units(data) {
      let kind = Int(hevc ? (unit[0] >> 1) & 63 : unit[0] & 31)
      if hevc ? (32...34).contains(kind) : (7...8).contains(kind) {
        if sets[kind] != unit {
          sets[kind] = unit
          invalidate()
        }
      } else {
        var len = UInt32(unit.count).bigEndian
        withUnsafeBytes(of: &len) { sample.append(contentsOf: $0) }
        sample.append(unit)
      }
    }
    if session == nil {
      let vps = sets[32] ?? Data()
      guard !hevc || !vps.isEmpty, let sps = sets[hevc ? 33 : 7], let pps = sets[hevc ? 34 : 8]
      else { return nil }
      let all = vps + sps + pps
      guard
        let desc = all.withUnsafeBytes({
          annexFormat($0.bindMemory(to: UInt8.self).baseAddress, vps.count, sps.count, pps.count)
        })
      else { throw Failure("视频参数无效") }
      let dimensions = CMVideoFormatDescriptionGetDimensions(desc)
      guard (1...8192).contains(dimensions.width), (1...8192).contains(dimensions.height) else {
        throw Failure("分辨率超出限制")
      }
      format = desc
      let attrs = [kCVPixelBufferPixelFormatTypeKey: color.pixel] as CFDictionary
      func create() -> OSStatus {
        VTDecompressionSessionCreate(
          allocator: nil, formatDescription: desc, decoderSpecification: nil,
          imageBufferAttributes: attrs, outputCallback: nil, decompressionSessionOut: &session)
      }
      var status = create()
      // Some devices have only one hardware slot. Drain retired sessions
      // and retry once only if VideoToolbox reports temporary exhaustion.
      if status == kVTVideoDecoderNotAvailableNowErr || status == kVTAllocationFailedErr {
        Self.cleanup.sync {}
        status = create()
      }
      guard status == noErr else { throw Failure("无法启动视频解码器") }
    }
    guard let session, let format, !sample.isEmpty else { return nil }
    var status: OSStatus = noErr
    let picture = sample.withUnsafeBytes {
      annexDecode(session, format, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &status)
    }
    try checkSession(status)
    return picture
  }
}
