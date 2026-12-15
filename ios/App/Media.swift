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
  enum StreamOutput {
    case reference
    case picture(CGImage, pq: Bool)
  }

  // Moonlight delivers a single access unit. Read transfer metadata from the
  // same decoded buffer as the image, before conversion to extended linear RGB.
  func decodeStream(_ data: Data, hevc: Bool, color: StreamColor, present: Bool = true) throws
    -> StreamOutput?
  {
    annex.color = color
    guard let frame = try annex.decode(data, hevc: hevc) else { return nil }
    guard present else { return .reference }
    guard let image = picture(frame) else { return nil }
    let pq = color == .main10
      && CVBufferCopyAttachment(frame, kCVImageBufferTransferFunctionKey, nil) as? String
        == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
    return .picture(image, pq: pq)
  }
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
    return last.flatMap(picture)
  }
  private func picture(_ last: CVPixelBuffer) -> CGImage? {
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

// Keep network bursts compressed until the player can accept another buffer.
@MainActor final class AudioPlayer {
  private var format: Hbb_AudioFormat?
  private var pending = [Data]()
  private var scheduled = 0
  private var generation: UInt64 = 0
  private let output: DesktopAudioOutput
  var queued: Int { scheduled + pending.count }

  init(output: DesktopAudioOutput = OpusOutput()) { self.output = output }

  func stop() {
    generation &+= 1
    pending.removeAll()
    scheduled = 0
    output.stop()
  }

  func configure(_ f: Hbb_AudioFormat) {
    guard format != f else { return }
    if format != nil { stop() }
    format = nil
    guard [1, 2].contains(f.channels), [8000, 12000, 16000, 24000, 48000].contains(f.sampleRate)
    else { return }
    format = f
  }

  func play(_ data: Data) {
    guard format != nil, !data.isEmpty, data.count <= 8192 else { return }
    if queued == 48 { pending.removeFirst() }
    pending.append(data)
    pump()
  }

  private func pump() {
    guard let format else { return }
    let current = generation
    while scheduled < 3 && !pending.isEmpty {
      scheduled += 1
      output.submit(pending.removeFirst(), channels: format.channels) { [weak self] in
        guard let self, self.generation == current else { return }
        self.scheduled -= 1
        self.pump()
      }
    }
  }
}

protocol DesktopAudioOutput: AnyObject {
  func submit(_ data: Data, channels: UInt32, consumed: @escaping @MainActor @Sendable () -> Void)
  func stop()
}

// Only the serial playback queue touches the Opus decoder and AVAudioEngine.
final class OpusOutput: DesktopAudioOutput, @unchecked Sendable {
  private let queue = DispatchQueue(label: "com.meetdesk.audio.playback", qos: .userInitiated)
  private let generation = OSAllocatedUnfairLock(initialState: UInt64(0))
  private var playback: Playback?

  func stop() {
    generation.withLock { $0 &+= 1 }
    queue.async { self.playback = nil }
  }

  func submit(_ data: Data, channels: UInt32, consumed: @escaping @MainActor @Sendable () -> Void) {
    let current = generation.withLock { $0 }
    queue.async {
      guard self.generation.withLock({ $0 == current }) else { return }
      if self.playback == nil { self.playback = Playback(channels) }
      let done: @Sendable () -> Void = { DispatchQueue.main.async { consumed() } }
      guard let playback = self.playback, let buffer = playback.decode(data) else {
        done()
        return
      }
      do {
        if !playback.engine.isRunning { try playback.engine.start() }
        guard self.generation.withLock({ $0 == current }) else { return }
        if !playback.player.isPlaying { playback.player.play() }
        playback.player.scheduleBuffer(buffer, completionHandler: done)
      } catch {
        self.playback = nil
        done()
      }
    }
  }

  final class Playback {
    let engine = AVAudioEngine(), player = AVAudioPlayerNode()
    let decoder: OpaquePointer
    let format: AVAudioFormat
    init?(_ channels: UInt32) {
      guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: channels),
        let decoder = opus_decoder_create(48000, Int32(channels), nil)
      else { return nil }
      self.format = format
      self.decoder = decoder
      engine.attach(player)
      engine.connect(player, to: engine.mainMixerNode, format: format)
    }
    deinit {
      player.stop()
      engine.stop()
      opus_decoder_destroy(decoder)
    }
    func decode(_ data: Data) -> AVAudioPCMBuffer? {
      let channels = Int(format.channelCount)
      var pcm = [Float](repeating: 0, count: 5760 * channels)
      let n = Int(opus_decode_float(decoder, [UInt8](data), Int32(data.count), &pcm, 5760, 0))
      guard n > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(n)),
        let planes = buffer.floatChannelData
      else { return nil }
      buffer.frameLength = UInt32(n)
      for i in 0..<n { for c in 0..<channels { planes[c][i] = pcm[i * channels + c] } }
      return buffer
    }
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

  // The input may be a Data slice. Offsets are relative to its borrowed bytes.
  static func forEachUnit(_ data: Data, _ visit: (UnsafeRawBufferPointer) -> Void) {
    data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      guard let base = raw.baseAddress, raw.count >= 3 else { return }
      var start: Int?
      var cursor = 2
      while cursor < raw.count,
        let marker = memchr(base + cursor, 1, raw.count - cursor)
      {
        let end = UnsafeRawPointer(marker) - base
        cursor = end + 1
        guard raw[end - 1] == 0, raw[end - 2] == 0 else { continue }
        if let start {
          var limit = end - 2
          while limit > start && raw[limit - 1] == 0 { limit -= 1 }
          if limit > start { visit(UnsafeRawBufferPointer(rebasing: raw[start..<limit])) }
        }
        start = cursor
      }
      if let start, start < raw.count {
        visit(UnsafeRawBufferPointer(rebasing: raw[start...]))
      }
    }
  }

  func makeSample(_ data: Data, hevc: Bool) -> Data {
    var sample = Data()
    Self.forEachUnit(data) { unit in
      let kind = Int(hevc ? (unit[0] >> 1) & 63 : unit[0] & 31)
      if hevc ? (32...34).contains(kind) : (7...8).contains(kind) {
        if sets[kind]?.elementsEqual(unit) != true {
          sets[kind] = Data(unit)
          invalidate()
        }
      } else {
        if sample.isEmpty { sample.reserveCapacity(data.count + 1) }
        var len = UInt32(unit.count).bigEndian
        withUnsafeBytes(of: &len) { sample.append(contentsOf: $0) }
        sample.append(contentsOf: unit)
      }
    }
    return sample
  }

  func decode(_ data: Data, hevc: Bool) throws -> CVPixelBuffer? {
    if self.hevc != hevc {
      reset()
      self.hevc = hevc
    }
    let sample = makeSample(data, hevc: hevc)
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
