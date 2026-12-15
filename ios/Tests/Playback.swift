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
  func testVideoSampleSharesStorageUntilLastBlockRelease() throws {
    XCTAssertNil(annexBlock(Data() as CFData))
    let released = expectation(description: "sample storage released")
    let length = 256 * 1024
    var retained: CMBlockBuffer?
    try autoreleasepool {
      let bytes = try XCTUnwrap(malloc(length))
      memset(bytes, 0x58, length)
      let data = Data(bytesNoCopy: bytes, count: length, deallocator: .custom { ptr, _ in
        free(ptr)
        released.fulfill()
      })
      let block = try XCTUnwrap(annexBlock(data as CFData))
      var ptr: UnsafeMutablePointer<Int8>?
      XCTAssertEqual(CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
        totalLengthOut: nil, dataPointerOut: &ptr), noErr)
      XCTAssertEqual(UnsafeMutableRawPointer(ptr), bytes)
      retained = block
    }
    XCTAssertEqual(CMBlockBufferGetDataLength(retained!), length)
    var tail: UInt8 = 0
    XCTAssertEqual(CMBlockBufferCopyDataBytes(retained!, atOffset: length - 1,
      dataLength: 1, destination: &tail), noErr)
    XCTAssertEqual(tail, 0x58)
    retained = nil
    wait(for: [released], timeout: 1)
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

  func testVPxChromaTail() async throws {
    // 130x98 blue frame with a red stripe on the right. The 65th chroma
    // sample falls outside the four complete 16-sample NEON vectors.
    let video = Video()
    for (nine, packet) in [
      (false, "0AcAnQEqggBiAABHCIWFiIWEiAICAuzlC/gP4A6orwH8Af1VA3KRie8ZZd6j5DywECCr5YC11V8sF/Sq+WcIJVfNZMbUVkTg/v9NDxvP8Zn//4rcf/kQvs3ER4FQl3JyIT0A"),
      (true, "gkmDQgAIEAYWADgkHBhCAAAwYAAAZz///zUzf////+xTB////+OnUcev7n///xrD///969/////uZgc8+/GUWwqDAA=="),
    ] {
      var frame = Hbb_VideoFrame()
      let data = try XCTUnwrap(Data(base64Encoded: packet))
      if nine { frame.vp9S.frames = [.with { $0.data = data }] }
      else { frame.vp8S.frames = [.with { $0.data = data }] }
      let decoded = try await video.decode(frame)
      let image = try XCTUnwrap(decoded)
      XCTAssertEqual(image.width, 130)
      XCTAssertEqual(image.height, 98)
      let canvas = try XCTUnwrap(CGContext(data: nil, width: 130, height: 98,
        bitsPerComponent: 8, bytesPerRow: 520, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
      canvas.draw(image, in: CGRect(x: 0, y: 0, width: 130, height: 98))
      let bytes = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
      for row in [0, 48, 97] {
        let left = row * 520
        let right = left + 129 * 4
        XCTAssertGreaterThan(bytes[left + 2], 200)
        XCTAssertLessThan(bytes[left], 60)
        XCTAssertGreaterThan(bytes[right], 200)
        XCTAssertLessThan(bytes[right + 2], 60)
      }
    }
  }

  func testVP9RangeAndMatrixFollowEachKeyframe() async throws {
    // Lossless 64x48 VP9. Only the range and matrix flags differ. Each
    // image has neutral Y=12 and Y=242 stripes, then YUV=(112,90,190).
    let video = Video()
    func samples(_ decoder: Video, _ header: String) async throws -> [Int] {
      let packet = try XCTUnwrap(Data(base64Encoded:
        header + "D8AL2ADgkHBgAAACQfY69o6Dr2gAAeLZUXgSeL19oGOrGQiQnwqVzrO4BrFO4AA=="))
      let result = try await decoder.decode(.with {
        $0.vp9S.frames = [.with { $0.data = packet; $0.key = true }]
      })
      let image = try XCTUnwrap(result)
      let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
      let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 48,
        bitsPerComponent: 8, bytesPerRow: 256, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
      context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 48))
      let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
      return [32, 96, 192, 193, 194].map { Int(pixels[$0]) }
    }
    for (header, expected) in [
      ("gkmDQlA", [12, 242, 210, 90, 41]),  // Full range, BT.709
      ("gkmDQnA", [12, 242, 199, 81, 44]),  // Full range, SMPTE 170M
      ("gkmDQmA", [0, 255, 211, 76, 35]),   // Video range, SMPTE 170M
      ("gkmDQkA", [0, 255, 223, 87, 32]),   // Video range, BT.709
    ] {
      let actual = try await samples(video, header)
      for (value, reference) in zip(actual, expected) {
        XCTAssertEqual(value, reference, accuracy: 3, header)
      }
    }
    // Unspecified matrix must not inherit the previous keyframe's attachment.
    let defaultColor = try await samples(Video(), "gkmDQgA")
    let reusedColor = try await samples(video, "gkmDQgA")
    XCTAssertEqual(reusedColor, defaultColor)
    let full = try await samples(video, "gkmDQlA")
    XCTAssertEqual(full[0], 12, accuracy: 3)
  }

  func testVPBuffersKeepRetainedPicturesAcrossResizes() async throws {
    // Synthetic keyframes: 64x48 red and blue, then 130x98 green.
    for (nine, packets) in [
      (false, [
        "kAMAnQEqQAAwAABHCIWFiIWEiAICAnWqA/gD+gIHO3nizzMeXgD+/W7z/+OZNzDE/45t//FhPA4oyP/xUQA=",
        "UAMAnQEqQAAwAABHCIWFiIWEiAICAnWqA/gCBwjVZ5mPN9IA/v9NEv/8WFfxYV/FhX/xYV/8/M7txfzmAA==",
        "UAYAnQEqggBiAABHCIWFiIWEiAICAnWqA/gD+gIGypPghqqTXcQ6qk13EOqpNdxDqqTXcQ6qk13EOqOA/v1u8//itYdZxf+K3//TZPFXjP/piwA=",
      ]),
      (true, [
        "gkmDQgAD8AL2ADgkHBhKAAAwYAAAE7//+HMQAAj////3FNv////+rHWAAA==",
        "gkmDQgAD8AL2ADgkHBhKAAAwYAAAE7//+/04ABH////6sdZ////+QYgA",
        "gkmDQgAIEAYWADgkHBhKAAAwYAAAHN///DmIAAR////7im3////+IiIN65UA",
      ]),
    ] {
      let video = Video()
      var pictures = [CGImage]()
      for index in [0, 1, 1, 2, 1] {
        let data = try XCTUnwrap(Data(base64Encoded: packets[index]))
        var frame = Hbb_VideoFrame()
        if nine { frame.vp9S.frames = [.with { $0.data = data }] }
        else { frame.vp8S.frames = [.with { $0.data = data }] }
        let result = try await video.decode(frame)
        let image = try XCTUnwrap(result)
        XCTAssertEqual(image.width, index == 2 ? 130 : 64)
        XCTAssertEqual(image.height, index == 2 ? 98 : 48)
        pictures.append(image)
      }
      // Defer reading any pixels until both pool replacements have completed.
      for (image, channel) in zip(pictures, [0, 2, 2, 1, 2]) {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1,
          bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixel = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan(pixel[channel], 90)
        XCTAssertLessThan(pixel[(channel + 1) % 3], 60)
        XCTAssertLessThan(pixel[(channel + 2) % 3], 60)
      }
    }
  }

  func testStreamBurstPreservesReferencePictures() async throws {
    // Synthetic 128x96 moving bar. One H.264 IDR followed by seven dependent P frames.
    let packets = [
      "AAAAAQkQAAAAAWdCwAraCDbARAAAAwAEAAADAPA8SJqAAAAAAWjOD8gAAAFliIQ6JigACKBJwhgOAAIBwAMDgABHxTAOAAeABgHXMOAAeABgHXPw4AB4AGAdcw4AB4AGAdc/JycnJydddeuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuvA",
      "AAAAAQkwAAABQZogLrxMUAAR34oAAjvxQABHfigACO/FAAEd+KAAI78UAAR34oAAjv1AgxUjGRiRiRj////n6PhumT+fz+fz+fo+HFMn8/n8/n8/R8N0yfz+fz+fz9Hw4pk/n8/n8/n6PhumT+fz+fz+",
      "AAAAAQkwAAABQZpALrAg//+JkYyMSMSMf//+fz+fz+fz+fz+fz+fz+fz+fz+fz+fz+fz+fz+fz+fz+fz+fz+fz+fz+fz+fz+",
      "AAAAAQkwAAABQZpgLpQIP////+j+fz+fz+fz9H8/n8/n8/n6P5/P5/P5/P0fz+fz+fz+fo/n8/n8/n8/gA==",
      "AAAAAQkwAAABQZqAKpCehPwIP//0fo/n8/n8/R+j+fz+fz9H6P5/P5/P0fo/n8/n8/R+j+fz+fz+",
      "AAAAAQkwAAABQZqgKpwIP////Z/P5/P5/P2fz+fz+fz9n8/n8/n8/Z/P5/P5/P2fz+fz+fz+",
      "AAAAAQkwAAABQZrAKpiehPwIP/7P0fz+fz9n6P5/P5+z9H8/n8/Z+j+fz+fs/R/P5/P4",
      "AAAAAQkwAAABQZrgKokCD///5D+fz+fz8h/P5/P5+Q/n8/n8/Ifz+fz+fkP5/P5/P4A=",
    ]
    func pixels(_ image: CGImage) throws -> Data {
      let context = try XCTUnwrap(CGContext(data: nil, width: 128, height: 96,
        bitsPerComponent: 8, bytesPerRow: 512, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      context.draw(image, in: CGRect(x: 0, y: 0, width: 128, height: 96))
      return Data(bytes: try XCTUnwrap(context.data), count: 512 * 96)
    }
    let normal = Video()
    let burst = Video()
    var queue = StreamBacklog()
    for _ in packets { queue.enqueued() }
    var shown = [Int]()
    var first: Data?
    var last: Data?
    for (index, packet) in packets.enumerated() {
      let data = try XCTUnwrap(Data(base64Encoded: packet))
      let present = queue.shouldPresent(starting: index == 0)
      let baseline = try await normal.decodeStream(data, hevc: false, color: .standard)
      guard case .picture(let expected, _) = baseline else { return XCTFail("Missing baseline") }
      let result = try await burst.decodeStream(data, hevc: false, color: .standard, present: present)
      switch result {
      case .picture(let image, _):
        let actual = try pixels(image)
        XCTAssertEqual(actual, try pixels(expected))
        if first == nil { first = actual }
        last = actual
        shown.append(index)
      case .reference:
        XCTAssertFalse(present)
      case nil: XCTFail("Lost a reference frame")
      }
    }
    XCTAssertNotEqual(first, last)
    XCTAssertEqual(shown, [0, 3, 6, 7])
    XCTAssertEqual(queue.waiting, 0)
    // A small burst still presents every frame.
    queue.enqueued()
    queue.enqueued()
    XCTAssertTrue(queue.shouldPresent(starting: false))
    XCTAssertTrue(queue.shouldPresent(starting: false))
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
      guard case .picture(let decoded, let pq) = picture else {
        return XCTFail("Expected a converted color sample")
      }
      XCTAssertEqual(pq, color == .main10)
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
