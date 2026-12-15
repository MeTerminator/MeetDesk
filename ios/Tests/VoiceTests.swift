import AVFoundation
import Network
import XCTest
import os

@testable import MeetDesk

private final class TestInput: VoiceInput {
  var delivery: VoiceDelivery?
  var starts = 0
  var stops = 0
  var fail = false

  func start(_ deliver: @escaping VoiceDelivery) throws {
    starts += 1
    if fail { throw Failure("无法采集音频") }
    delivery = deliver
  }
  func stop() { stops += 1 }
}

private final class TestOutput: DesktopAudioOutput {
  var packets = [Data]()
  var channels = [UInt32]()
  var completions = [@MainActor @Sendable () -> Void]()
  var stops = 0

  func submit(_ data: Data, channels: UInt32, consumed: @escaping @MainActor @Sendable () -> Void) {
    packets.append(data)
    self.channels.append(channels)
    completions.append(consumed)
  }
  func stop() { stops += 1 }
}

@MainActor final class VoiceTests: XCTestCase {
  private func session(_ mode: Mode = .control) throws -> Session {
    let s = Session(
      try Account("https://localhost", ca: nil),
      Device(id: "x", name: "x", platform: "windows", arch: "x64", online: true, sharing: true),
      mode, false)
    s.ready = true
    return s
  }

  func testPlaybackBacklogAndFormatChange() {
    let output = TestOutput()
    let audio = AudioPlayer(output: output)
    var format = Hbb_AudioFormat.with {
      $0.sampleRate = 48000
      $0.channels = 1
    }
    audio.configure(format)
    audio.play(Data())
    audio.play(Data(count: 8193))
    for i in 0..<60 { audio.play(Data([UInt8(i)])) }
    audio.configure(format)
    XCTAssertEqual(output.stops, 0)
    XCTAssertEqual(audio.queued, 48)
    XCTAssertEqual(output.packets, [Data([0]), Data([1]), Data([2])])
    output.completions[0]()
    XCTAssertEqual(output.packets.last, Data([15]))
    audio.stop()
    XCTAssertEqual(audio.queued, 0)
    audio.play(Data([60]))
    output.completions[1]()
    XCTAssertEqual(audio.queued, 1)
    format.channels = 3
    audio.configure(format)
    audio.play(Data([61]))
    XCTAssertEqual(audio.queued, 0)
    format.channels = 2
    format.sampleRate = 0
    audio.configure(format)
    audio.play(Data([62]))
    XCTAssertEqual(audio.queued, 0)
    format.sampleRate = 24000
    audio.configure(format)
    audio.play(Data([63]))
    XCTAssertEqual(output.channels.last, 2)
    XCTAssertEqual(output.packets.count, 6)
  }

  func testDesktopSilenceMuteAndResume() async throws {
    let silence = Data([0xf8, 0xff, 0xfe])
    for channels: UInt32 in [1, 2] {
      let decoder = try XCTUnwrap(OpusOutput.Playback(channels))
      let pcm = try XCTUnwrap(decoder.decode(silence))
      XCTAssertEqual(pcm.frameLength, 960)
      XCTAssertEqual(pcm.format.channelCount, channels)
    }
    let s = try session(.view)
    try await s.handle(.with {
      $0.misc.audioFormat.sampleRate = 48000
      $0.misc.audioFormat.channels = 2
    })
    let frame = Hbb_Message.with { $0.audioFrame.data = silence }
    for _ in 0..<12 { try await s.handle(frame) }
    XCTAssertGreaterThan(s.audio.queued, 0)
    s.muted = true
    XCTAssertEqual(s.options().disableAudio, .yes)
    try await s.handle(frame)
    XCTAssertEqual(s.audio.queued, 0)
    s.muted = false
    try await s.handle(frame)
    XCTAssertEqual(s.audio.queued, 1)
    for _ in 0..<150 where s.audio.queued > 0 { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertEqual(s.audio.queued, 0)
    s.finish()
    try await s.handle(frame)
    XCTAssertEqual(s.audio.queued, 0)
  }

  func testPermissionDeniedAndLateGrant() async throws {
    let viewer = try session(.view)
    defer { viewer.finish() }
    await viewer.requestVoice {
      XCTFail("viewer requested a microphone")
      return true
    }
    XCTAssertNil(viewer.writer)
    let s = try session()
    defer { s.finish() }
    await s.requestVoice { false }
    XCTAssertEqual(s.voiceID, 0)
    XCTAssertEqual(s.voiceStatus, "未获得录音权限，麦克风保持关闭")
    await s.requestVoice {
      await s.requestVoice {
        XCTFail("duplicate permission request")
        return true
      }
      s.stopVoice()
      return true
    }
    XCTAssertEqual(s.voiceID, 0)
    XCTAssertNil(s.writer)
    await s.requestVoice {
      s.finish()
      return true
    }
    XCTAssertNil(s.permissionID)
    XCTAssertEqual(s.voiceID, 0)
  }

  func testReplyIdentityAndRemoteStop() async throws {
    let s = try session()
    defer { s.finish() }
    let source = TestInput()
    s.makeVoiceInput = { source }
    s.lastVoiceRequest = 4_000_000_000_000
    await s.requestVoice { true }
    let old = s.voiceID
    XCTAssertEqual(old, 4_000_000_000_001)
    await s.requestVoice {
      XCTFail("duplicate start")
      return true
    }
    let previousClose = s.voiceCommand
    s.status = "Sunshine"
    XCTAssertEqual(s.voiceStatus, "等待被控端接受麦克风请求")
    s.accepted(
      .with {
        $0.reqTimestamp = old
        $0.accepted = false
      })
    XCTAssertEqual(s.voiceStatus, "被控端未接受麦克风映射")
    await s.requestVoice { true }
    let id = s.voiceID
    XCTAssertGreaterThan(id, old)
    previousClose()
    XCTAssertEqual(s.voiceID, id)
    s.accepted(
      .with {
        $0.reqTimestamp = old
        $0.accepted = true
      })
    XCTAssertEqual(source.starts, 0)
    for _ in 0...1 {
      s.accepted(
        .with {
          $0.reqTimestamp = id
          $0.accepted = true
        })
    }
    XCTAssertEqual(source.starts, 1)
    XCTAssertEqual(s.voiceStatus, "被控端已接受，正在启动麦克风")
    s.voiceFrameSent(old)
    XCTAssertFalse(s.voiceStatus.contains("正在发送"))
    s.voiceFrameSent(id)
    XCTAssertEqual(s.voiceStatus, "正在发送麦克风音频")
    let before = s.lastVoiceRequest
    try await s.handle(.with { $0.voiceCallRequest.isConnect = false })
    XCTAssertEqual(s.voiceID, 0)
    XCTAssertEqual(s.voiceStatus, "被控端已关闭麦克风映射")
    XCTAssertEqual(s.lastVoiceRequest, before)
    XCTAssertEqual(source.stops, 1)
    s.finish()
    XCTAssertEqual(source.stops, 1)
  }

  func testQueueBoundAndDeviceInterruption() async throws {
    let s = try session()
    // Hold the outgoing queue so frames cannot reach a socket in this unit test.
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
    s.writer = gate
    defer {
      s.finish()
      gate.cancel()
    }
    let source = TestInput()
    s.makeVoiceInput = { source }
    await s.requestVoice { true }
    s.accepted(
      .with {
        $0.reqTimestamp = s.voiceID
        $0.accepted = true
      })
    let deliver = try XCTUnwrap(source.delivery)
    for _ in 0..<40 { deliver(.success(Data([1]))) }
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(s.queuedVoiceFrames, 10)
    deliver(.failure(Failure("音频会话已中断")))
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(s.voiceID, 0)
    XCTAssertEqual(source.stops, 1)
    XCTAssertEqual(s.voiceStatus, "麦克风已停止 · 音频会话已中断")
    await s.requestVoice { true }
    let next = s.voiceID
    deliver(.success(Data([1])))
    deliver(.failure(Failure("stale")))
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(s.queuedVoiceFrames, 0)
    XCTAssertEqual(s.voiceID, next)
    s.stopVoice()
    s.accepted(
      .with {
        $0.reqTimestamp = next
        $0.accepted = true
      })
    XCTAssertNil(s.mic)
    XCTAssertEqual(source.starts, 1)
  }

  func testCaptureStartFailureAndDisconnect() async throws {
    let s = try session()
    let source = TestInput()
    s.makeVoiceInput = { source }
    source.fail = true
    await s.requestVoice { true }
    s.accepted(
      .with {
        $0.reqTimestamp = s.voiceID
        $0.accepted = true
      })
    XCTAssertEqual(s.voiceID, 0)
    XCTAssertEqual(source.stops, 1)
    XCTAssertTrue(s.voiceStatus.contains("无法采集音频"))
    source.fail = false
    await s.requestVoice { true }
    s.accepted(
      .with {
        $0.reqTimestamp = s.voiceID
        $0.accepted = true
      })
    s.finish()
    XCTAssertEqual(source.stops, 2)
    XCTAssertNil(s.mic)
    XCTAssertEqual(s.voiceID, 0)
  }

  func testVoiceRoundTripOnLoopback() async throws {
    let s = try session()
    let source = TestInput()
    s.makeVoiceInput = { source }
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: params)
    let ready = expectation(description: "loopback listener ready")
    let connected = expectation(description: "local voice test endpoint")
    listener.stateUpdateHandler = { status in
      if case .ready = status { ready.fulfill() }
    }
    let peer = OSAllocatedUnfairLock<NWConnection?>(initialState: nil)
    defer {
      s.finish()
      peer.withLock { $0 }?.cancel()
      listener.cancel()
    }
    listener.newConnectionHandler = { connection in
      peer.withLock { $0 = connection }
      connection.start(queue: .main)
      connected.fulfill()
    }
    listener.start(queue: .main)
    await fulfillment(of: [ready], timeout: 3)
    try s.wire.connect("127.0.0.1", XCTUnwrap(listener.port).rawValue, .shared, seconds: 6)
    await fulfillment(of: [connected], timeout: 3)
    let connection = try XCTUnwrap(peer.withLock { $0 })
    func receive(_ expected: Hbb_Message) async throws {
      let bytes = Wire.frame(try expected.serializedData())
      let done = expectation(description: "matching voice packet")
      connection.receive(minimumIncompleteLength: bytes.count, maximumLength: bytes.count) {
        data, _, _, _ in
        XCTAssertEqual(data, bytes)
        done.fulfill()
      }
      await fulfillment(of: [done], timeout: 2)
    }
    await s.requestVoice { true }
    let stamp = s.voiceID
    try await receive(
      .with {
        $0.voiceCallRequest.isConnect = true
        $0.voiceCallRequest.reqTimestamp = stamp
      })
    let reply = Hbb_Message.with {
      $0.voiceCallResponse.accepted = true
      $0.voiceCallResponse.reqTimestamp = stamp
    }
    connection.send(content: Wire.frame(try reply.serializedData()), completion: .idempotent)
    try await s.handle(s.wire.message())
    try await receive(
      .with {
        $0.misc.audioFormat.sampleRate = 48000
        $0.misc.audioFormat.channels = 1
      })
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
    let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
    pcm.frameLength = 960
    let plane = try XCTUnwrap(pcm.floatChannelData)[0]
    for i in 0..<960 { plane[i] = 0 }
    var packets = [Data]()
    try VoiceEncoder(source: format).encode(pcm) { packets.append($0) }
    let packet = try XCTUnwrap(packets.first)
    let deliver = try XCTUnwrap(source.delivery)
    deliver(.success(packet))
    try await receive(.with { $0.audioFrame.data = packet })
    await s.writer?.value
    XCTAssertEqual(s.voiceStatus, "正在发送麦克风音频")
    s.stopVoice()
    let end = s.lastVoiceRequest
    XCTAssertGreaterThan(end, stamp)
    try await receive(
      .with {
        $0.voiceCallRequest.isConnect = false
        $0.voiceCallRequest.reqTimestamp = end
      })
    XCTAssertEqual(source.stops, 1)
  }

  func testSyntheticVoicePackets() throws {
    for rate in [44100, 48000] {
      let format = try XCTUnwrap(
        AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2))
      let pcm = try XCTUnwrap(
        AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate / 100)))
      pcm.frameLength = pcm.frameCapacity
      let planes = try XCTUnwrap(pcm.floatChannelData)
      let encoder = try VoiceEncoder(source: format)
      var packets = [Data]()
      for block in 0..<100 {
        for i in 0..<Int(pcm.frameLength) {
          let t = Double(block * Int(pcm.frameLength) + i) / Double(rate)
          let sample = Float(sin(2 * .pi * 440 * t) * 0.1)
          planes[0][i] = sample
          planes[1][i] = sample
        }
        try encoder.encode(pcm) { packets.append($0) }
      }
      XCTAssertTrue((49...50).contains(packets.count), "\(rate) Hz, \(packets.count) packets")
      XCTAssertTrue(packets.allSatisfy { !$0.isEmpty && $0.count <= 1500 })
      let decoder = try XCTUnwrap(opus_decoder_create(48000, 1, nil))
      defer { opus_decoder_destroy(decoder) }
      var samples = [Float](repeating: 0, count: 960)
      for packet in packets {
        let n = opus_decode_float(decoder, [UInt8](packet), Int32(packet.count), &samples, 960, 0)
        XCTAssertEqual(n, 960)
      }
      XCTAssertGreaterThan(samples.map(abs).max() ?? 0, 0.02)
    }
  }
}
