import AVFoundation
import Foundation

/// One converter per capture. Keep partial 20 ms frames between input buffers.
final class VoiceEncoder {
  private let encoder: OpaquePointer
  private let converter: AVAudioConverter
  private let target: AVAudioFormat
  private var samples = [Float]()

  init(source: AVAudioFormat) throws {
    guard source.sampleRate > 0, source.channelCount > 0,
      let target = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1),
      let converter = AVAudioConverter(from: source, to: target),
      let encoder = opus_encoder_create(48000, 1, OPUS_APPLICATION_VOIP, nil)
    else { throw Failure("麦克风不可用") }
    self.target = target
    self.converter = converter
    self.encoder = encoder
  }
  deinit { opus_encoder_destroy(encoder) }

  func encode(_ input: AVAudioPCMBuffer, deliver: (Data) -> Void) throws {
    guard input.frameLength > 0 else { return }
    guard input.format == converter.inputFormat,
      let pcm = AVAudioPCMBuffer(
        pcmFormat: target,
        frameCapacity: AVAudioFrameCount(
          ceil(Double(input.frameLength) * 48000 / input.format.sampleRate)) + 32)
    else { throw Failure("麦克风输入格式已改变") }
    var consumed = false
    var error: NSError?
    let result = converter.convert(to: pcm, error: &error) { _, state in
      if consumed {
        state.pointee = .noDataNow
        return nil
      }
      consumed = true
      state.pointee = .haveData
      return input
    }
    guard result != .error, error == nil, let data = pcm.floatChannelData else {
      throw Failure("无法转换麦克风音频")
    }
    samples.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(pcm.frameLength)))
    while samples.count >= 960 {
      var bytes = [UInt8](repeating: 0, count: 1500)
      let count = opus_encode_float(encoder, samples, 960, &bytes, 1500)
      guard count > 0 else { throw Failure("无法编码麦克风音频") }
      samples.removeFirst(960)
      deliver(Data(bytes.prefix(Int(count))))
    }
  }
}

typealias VoiceDelivery = @Sendable (Result<Data, Error>) -> Void

protocol VoiceInput: AnyObject {
  func start(_ deliver: @escaping VoiceDelivery) throws
  func stop()
}

final class Microphone: VoiceInput {
  private let engine = AVAudioEngine()
  private var installed = false
  private var observers = [NSObjectProtocol]()
  func start(_ deliver: @escaping VoiceDelivery) throws {
    let audio = AVAudioSession.sharedInstance()
    try audio.setCategory(
      .playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
    try audio.setActive(true)
    let node = engine.inputNode
    let source = node.outputFormat(forBus: 0)
    let encoder = try VoiceEncoder(source: source)
    node.installTap(onBus: 0, bufferSize: 1024, format: source) { input, _ in
      do { try encoder.encode(input) { deliver(.success($0)) } } catch { deliver(.failure(error)) }
    }
    installed = true
    try engine.start()
    let center = NotificationCenter.default
    observers = [
      center.addObserver(
        forName: AVAudioSession.interruptionNotification, object: audio, queue: nil
      ) { note in
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
          raw == AVAudioSession.InterruptionType.began.rawValue
        else { return }
        deliver(.failure(Failure("音频会话已中断")))
      },
      center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) {
        _ in
        deliver(.failure(Failure("音频设备已更改")))
      },
    ]
  }
  func stop() {
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers.removeAll()
    if installed {
      engine.inputNode.removeTap(onBus: 0)
      installed = false
    }
    engine.stop()
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
  }
}

extension Session {
  var voiceRequested: Bool { voiceID != 0 || permissionID != nil }
  var voiceAction: String { voiceRequested ? "关闭麦克风" : "开启麦克风" }
  var voiceCommand: () -> Void {
    let starting = !voiceRequested
    let previous = lastVoiceRequest
    let pending = permissionID
    return { [weak self] in
      guard let self, self.ready, !self.closed, self.voiceRequested != starting,
        self.lastVoiceRequest == previous, self.permissionID == pending
      else { return }
      if starting { Task { await self.requestVoice() } } else { self.stopVoice() }
    }
  }

  private func nextVoiceTimestamp() -> Int64 {
    lastVoiceRequest = max(lastVoiceRequest + 1, Int64(Date().timeIntervalSince1970 * 1000))
    return lastVoiceRequest
  }
  private func showVoice(_ message: String) {
    voiceStatus = message
    status = message
  }
  func requestVoice(
    permission: () async -> Bool = { await AVAudioApplication.requestRecordPermission() }
  ) async {
    guard mode == .control, ready, !closed, voiceID == 0, permissionID == nil else { return }
    let token = UUID()
    permissionID = token
    showVoice("正在请求录音权限")
    let allowed = await permission()
    guard permissionID == token else { return }
    permissionID = nil
    guard ready, !closed, !Task.isCancelled else { return }
    guard allowed else {
      showVoice("未获得录音权限，麦克风保持关闭")
      return
    }
    voiceID = nextVoiceTimestamp()
    showVoice("等待被控端接受麦克风请求")
    post(
      .with {
        $0.voiceCallRequest.reqTimestamp = voiceID
        $0.voiceCallRequest.isConnect = true
      })
  }
  func stopVoice(notify: Bool = true, reason: String = "麦克风已关闭") {
    guard voiceID != 0 || permissionID != nil || mic != nil else { return }
    let requested = voiceID != 0
    permissionID = nil
    voiceID = 0
    queuedVoiceFrames = 0
    mic?.stop()
    mic = nil
    if notify && requested && ready && !closed {
      let stamp = nextVoiceTimestamp()
      post(
        .with {
          $0.voiceCallRequest.reqTimestamp = stamp
          $0.voiceCallRequest.isConnect = false
        })
    }
    showVoice(reason)
  }
  func accepted(_ reply: Hbb_VoiceCallResponse) {
    guard mode == .control, ready, !closed, voiceID != 0, voiceID == reply.reqTimestamp,
      mic == nil
    else { return }
    guard reply.accepted else {
      stopVoice(notify: false, reason: "被控端未接受麦克风映射")
      return
    }
    let id = voiceID
    showVoice("被控端已接受，正在启动麦克风")
    do {
      let microphone = makeVoiceInput()
      mic = microphone
      try microphone.start { [weak self] result in
        Task { @MainActor in
          guard let self, self.voiceID == id, !self.closed else { return }
          switch result {
          case .success(let bytes):
            // Drop late audio instead of letting a congested stream backlog input indefinitely.
            guard !bytes.isEmpty, self.queuedVoiceFrames < 10 else { return }
            self.queuedVoiceFrames += 1
            self.post(.with { $0.audioFrame.data = bytes }, voiceRequest: id)
          case .failure(let error):
            self.stopVoice(reason: "麦克风已停止 · " + error.localizedDescription)
          }
        }
      }
      post(
        .with {
          $0.misc.audioFormat.channels = 1
          $0.misc.audioFormat.sampleRate = 48000
        }, voiceRequest: id)
    } catch {
      stopVoice(reason: "麦克风已停止 · " + error.localizedDescription)
    }
  }
  func voiceFrameSent(_ id: Int64) {
    guard voiceID == id, mic != nil else { return }
    queuedVoiceFrames = max(0, queuedVoiceFrames - 1)
    if voiceStatus != "正在发送麦克风音频" { showVoice("正在发送麦克风音频") }
  }
}
