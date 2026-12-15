import AVKit
import GameController
import SwiftUI
import XCTest

@testable import MeetDesk

final class Playback: XCTestCase {
  @MainActor func testControllerSnapshot() throws {
    let device = GCController.withExtendedGamepad()
    let profile = try XCTUnwrap(device.extendedGamepad)
    profile.buttonA.setValue(1)
    profile.buttonY.setValue(1)
    profile.dpad.setValueForXAxis(-1, yAxis: 1)
    profile.leftTrigger.setValue(0.5)
    profile.rightTrigger.setValue(1)
    profile.leftThumbstick.setValueForXAxis(0.5, yAxis: 0)
    profile.rightThumbstick.setValueForXAxis(0, yAxis: -1)
    let state = PadState(profile)
    XCTAssertEqual(state.buttons, 0x9005)
    XCTAssertEqual(state.lt, 128)
    XCTAssertEqual(state.rt, 255)
    XCTAssertEqual(state.lx, 16384)
    XCTAssertEqual(state.ry, -32767)
    profile.buttonA.setValue(0)
    XCTAssertEqual(PadState(profile).buttons, 0x8005)
  }
  func testOnlyAdvertisedColorFormatsProbeDecoders() {
    var probes = [StreamColor]()
    let result = StreamColor.select(hdr: true, chroma: true, modes: 0x40000) {
      probes.append($0)
      return true
    }
    XCTAssertEqual(probes, [.high444])
    XCTAssertEqual(result.color, .high444)
    XCTAssertEqual(result.note, "主机未提供HDR10")
    let fallback = StreamColor.select(hdr: true, chroma: true, modes: 1) { _ in
      XCTFail("Unsupported formats must not start a decoder")
      return true
    }
    XCTAssertEqual(fallback.color, .standard)
    XCTAssertTrue(fallback.note.contains("使用标准画质"))
  }

  func testControllerSlotReuse() {
    var slots = ControllerSlots<String>()
    XCTAssertEqual(slots.reconcile(["a", "b", "c", "d", "e"]).added, [0, 1, 2, 3])
    XCTAssertEqual(slots.mask, 15)
    XCTAssertNil(slots.players["e"])
    let changed = slots.reconcile(["d", "e", "c", "b"])
    XCTAssertEqual(changed.removed, [0])
    XCTAssertEqual(changed.added, [0])
    XCTAssertEqual(slots.players, ["d": 3, "e": 0, "c": 2, "b": 1])
    XCTAssertEqual(slots.reconcile(["c", "e"]).removed, [1, 3])
    XCTAssertEqual(slots.mask, 5)
    XCTAssertEqual(slots.reconcile([]).removed, [0, 2])
    XCTAssertEqual(slots.mask, 0)
    XCTAssertEqual(PadState.axis(-0.5), -16383)
    XCTAssertEqual(PadState.trigger(0.5), 128)
    XCTAssertEqual(PadState.trigger(Float(0.5).nextDown), 127)
    XCTAssertEqual(PadState.axis(-1.5), -32767)
    XCTAssertEqual(PadState.axis(.nan), 0)
    XCTAssertEqual(PadState.trigger(1.5), 255)
    XCTAssertEqual(PadState.trigger(-0.05), 0)
  }
  func testHostNegotiation() {
    XCTAssertEqual(
      StreamColor.select(hdr: true, chroma: true, modes: 0x40200) { _ in true }.color, .main10)
    XCTAssertEqual(
      StreamColor.select(hdr: true, chroma: true, modes: 0x40000) { _ in true }.color, .high444)
    XCTAssertEqual(
      StreamColor.select(hdr: true, chroma: true, modes: 0x40200) { $0 == .high444 }.color, .high444
    )
    XCTAssertEqual(
      StreamColor.select(hdr: false, chroma: false, modes: 0x40200) { _ in true }.color, .standard)
    for mode in [StreamColor.high444, .main10] {
      let advertised: Int32 = mode == .main10 ? 0x200 : 0x40000
      XCTAssertEqual(mode.negotiate(modes: advertised, decoder: true).color, mode)
      XCTAssertEqual(mode.negotiate(modes: advertised, decoder: false).color, .standard)
      XCTAssertEqual(mode.negotiate(modes: 0x101, decoder: true).color, .standard)
    }
    XCTAssertEqual(
      StreamColor.main10.description(hevc: true, hostHDR: false), "HEVC Main10 · 主机 SDR")
    XCTAssertEqual(
      StreamColor.main10.description(hevc: true, hostHDR: true), "HEVC Main10 · 主机 HDR")
  }
  func testAnnexBLengthPrefixesAndParameterSets() {
    let decoder = AnnexDecoder()
    // Preamble, empty unit, both prefix lengths, SPS/PPS, escaped 00 00 03 01,
    // extra inter-unit padding, a second slice, and a trailing zero.
    let frame = Data([99, 12, 0, 0, 1, 0, 0, 0, 1, 0x67, 9, 0, 0, 1, 0x68, 5,
      0, 0, 1, 0x65, 0, 0, 3, 1, 0, 0, 0, 0, 1, 0x41, 0])
    XCTAssertEqual(decoder.makeSample(frame.dropFirst(), hevc: false),
      Data([0, 0, 0, 5, 0x65, 0, 0, 3, 1, 0, 0, 0, 2, 0x41, 0]))
    let hevc = Data([0, 0, 1, 64, 1, 0, 0, 1, 66, 1, 0, 0, 1, 68, 1,
      0, 0, 1, 38, 1, 5, 0, 0, 1])
    XCTAssertEqual(decoder.makeSample(hevc, hevc: true), Data([0, 0, 0, 3, 38, 1, 5]))
    for bytes: [UInt8] in [[], [0], [0, 0], [0, 0, 1], [1, 1, 1], [0, 0, 3, 1]] {
      XCTAssertTrue(decoder.makeSample(Data(bytes), hevc: false).isEmpty)
    }
  }

  func testProfileFrames() async throws {
    let video = Video()
    for color in [StreamColor.main10, .high444] {
      let url = try XCTUnwrap(Bundle.main.url(forResource: color.resource, withExtension: "bin"))
      let packet = try Data(contentsOf: url)
      XCTAssertFalse(packet.isEmpty)
      let negotiation = await video.negotiate(color, modes: 0x40201)
      print("PROFILE", color.resource, negotiation.color, negotiation.note)
      if negotiation.color == .standard {
        XCTAssertFalse(negotiation.note.isEmpty)
        XCTAssertThrowsError(try color.probe())
        continue
      }
      let decoder = AnnexDecoder()
      decoder.color = color
      XCTAssertNotNil(try decoder.decode(packet, hevc: color == .main10))
      XCTAssertThrowsError(try decoder.checkSession(kVTInvalidSessionErr))
      XCTAssertNotNil(try decoder.decode(packet, hevc: color == .main10))
      let frame = try color.probe()
      XCTAssertEqual(CVPixelBufferGetPixelFormatType(frame), color.pixel)
      let picture = try await video.decodeStream(packet, hevc: color == .main10, color: color)
      let result = try XCTUnwrap(picture)
      XCTAssertEqual(result.pq, color == .main10)
      let decoded = result.image
      XCTAssertEqual(decoded.width, 128)
      XCTAssertEqual(decoded.height, 96)
      if color == .main10 {
        XCTAssertEqual(decoded.bitsPerComponent, 16)
        XCTAssertTrue(decoded.bitmapInfo.contains(.floatComponents))
        let transfer = CVBufferCopyAttachment(frame, kCVImageBufferTransferFunctionKey, nil)
        XCTAssertEqual(
          transfer as? String, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
      } else {
        XCTAssertEqual(CVPixelBufferGetWidthOfPlane(frame, 1), 128)
        XCTAssertEqual(CVPixelBufferGetHeightOfPlane(frame, 1), 96)
      }
    }
  }
  @MainActor func testPictureStartupChecksEveryFrameUntilReady() {
    for readyAt in [0, 1, 9, 37] {
      var startup = FloatingVideo.Startup()
      let attempts = (0...(readyAt + 30)).filter { tick in
        startup.shouldStart(tick: tick, ready: tick >= readyAt)
      }
      XCTAssertEqual(attempts, [readyAt, readyAt + 30])
    }
  }

  @MainActor func testPicturePlayback() async throws {
    let account = try Account("https://127.0.0.1", ca: nil)
    let device = Device(
      id: "test", name: "fixture", platform: "android", arch: "arm64", online: true, sharing: true)
    let s = Session(account, device, .control, false)
    s.ready = true
    let picture = FloatingVideo()
    let window = UIWindow(
      windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    window.rootViewController = UIHostingController(rootView: VideoAnchor(pip: picture))
    window.makeKeyAndVisible()
    defer {
      picture.end()
      s.finish()
      window.isHidden = true
    }
    let image = try XCTUnwrap(
      UIGraphicsImageRenderer(size: CGSize(width: 160, height: 90)).image { ctx in
        UIColor.blue.setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
      }.cgImage)
    s.image = image
    let first = try XCTUnwrap(picture.render(image))
    for _ in 0..<20 {
      XCTAssertTrue(try XCTUnwrap(picture.render(image)).buffer === first.buffer)
    }
    let cropped = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: 80, height: 60)))
    let changed = try XCTUnwrap(picture.render(cropped))
    XCTAssertFalse(changed.buffer === first.buffer)
    XCTAssertEqual(CVPixelBufferGetWidth(changed.buffer), 80)
    picture.end()
    XCTAssertFalse(try XCTUnwrap(picture.render(cropped)).buffer === changed.buffer)
    for _ in 0..<15 {
      picture.enqueue(image)
      try await Task.sleep(for: .milliseconds(40))
      if picture.layer.sampleBufferRenderer.status == .rendering { break }
    }
    XCTAssertTrue(
      picture.layer.sampleBufferRenderer.status == .rendering,
      picture.layer.sampleBufferRenderer.error?.localizedDescription ?? "未输出画面")
    var error: String?
    picture.begin(s) { error = $0 }
    print("PIP SYSTEM SUPPORT", AVPictureInPictureController.isPictureInPictureSupported())
    if !AVPictureInPictureController.isPictureInPictureSupported() {
      XCTAssertEqual(error, "当前设备或画面不支持小窗模式")
      XCTAssertFalse(s.inPip)
      return
    }
    for tick in 0..<210 {
      if tick % 15 == 0 {
        print(
          "PIP CHECK", UIApplication.shared.applicationState.rawValue,
          window.windowScene?.activationState.rawValue ?? -1, picture.frameReady,
          picture.controller?.isPictureInPicturePossible == true, s.inPip, error ?? "")
      }
      if error != nil || picture.controller?.isPictureInPictureActive == true { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertTrue(picture.controller?.isPictureInPictureActive == true, error ?? "未进入小窗")
    XCTAssertFalse(s.acceptsInput)
    picture.end()
    XCTAssertTrue(s.acceptsInput)
  }
}

extension Playback {
  func testTimingWindowAndStreamSwitch() {
    var stats = VideoMetrics()
    stats.record("VP8", stream: false, bytes: 300, start: 0.99, now: 1, delivered: true)
    stats.record("VP8", stream: false, bytes: 700, start: 1.48, now: 1.5, delivered: false)
    let rates = stats.window(at: 1.51)
    XCTAssertEqual(rates.inputs, 2)
    XCTAssertEqual(rates.outputs, 1)
    XCTAssertEqual(rates.kbps, 4, accuracy: 0.0001)
    XCTAssertEqual(stats.average, 10, accuracy: 0.001)
    XCTAssertEqual(stats.window(at: 2.51).inputs, 2)
    XCTAssertEqual(stats.window(at: 3).inputs, 1)
    XCTAssertEqual(stats.window(at: 3.5).inputs, 0)
    for index in 0..<200 {
      stats.record(
        "HEVC", stream: true, bytes: 700, start: Double(index), now: Double(index) + (index < 140 ? 0.012 : 0.003),
        delivered: true)
    }
    XCTAssertEqual(stats.recent.count, 60)
    XCTAssertEqual(stats.average, 3, accuracy: 0.001)
    XCTAssertEqual(stats.path, "Sunshine")
  }
}
