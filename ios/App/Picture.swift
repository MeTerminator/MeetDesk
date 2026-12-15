import AVKit
import CoreImage
import SwiftUI

struct VideoAnchor: UIViewRepresentable {
  let pip: FloatingVideo
  func makeUIView(context: Context) -> UIView {
    let v = UIView()
    v.layer.addSublayer(pip.layer)
    pip.layer.frame = CGRect(x: 0, y: 0, width: 160, height: 90)
    return v
  }
  func updateUIView(_ view: UIView, context: Context) {}
}
@MainActor
final class FloatingVideo: NSObject, @preconcurrency AVPictureInPictureControllerDelegate,
  @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate
{
  let layer = AVSampleBufferDisplayLayer()
  let ci = CIContext()
  var controller: AVPictureInPictureController?
  weak var session: Session?
  var notify: ((String) -> Void)?
  var running: Task<Void, Never>?
  var paused = false
  struct Startup {
    private var nextAttempt = 0
    mutating func shouldStart(tick: Int, ready: @autoclosure () -> Bool) -> Bool {
      guard tick >= nextAttempt, ready() else { return false }
      nextAttempt = tick + 30
      return true
    }
  }
  struct Frame {
    let buffer: CVPixelBuffer
    let format: CMVideoFormatDescription
  }
  private weak var sourceImage: CGImage?
  private var cachedFrame: Frame?
  var frameReady: Bool {
    if #available(iOS 17.4, *) { return layer.isReadyForDisplay }
    return layer.sampleBufferRenderer.status == .rendering
  }
  func begin(_ s: Session, _ notify: @escaping (String) -> Void) {
    guard AVPictureInPictureController.isPictureInPictureSupported(), s.image != nil else {
      notify("当前设备或画面不支持小窗模式")
      return
    }
    end()
    self.notify = notify
    session = s
    let source = AVPictureInPictureController.ContentSource(
      sampleBufferDisplayLayer: layer, playbackDelegate: self)
    let controller = AVPictureInPictureController(contentSource: source)
    controller.delegate = self
    self.controller = controller
    let usingMic = s.mic != nil
    running = Task { [weak self, weak s] in
      do {
        try await Task.detached {
          let sound = AVAudioSession.sharedInstance()
          if !usingMic { try sound.setCategory(.playback, mode: .moviePlayback) }
          try sound.setActive(true)
        }.value
      } catch {
        guard !Task.isCancelled else { return }
        notify(error.localizedDescription)
        self?.end()
        return
      }
      var tick = 0
      var startup = Startup()
      var started = false
      while !Task.isCancelled, let self, let s, s.ready {
        if !paused, let image = s.image { enqueue(image) }
        if !started {
          if controller.isPictureInPictureActive {
            started = true
          } else if tick >= 150 {
            notify("当前无法开启小窗模式")
            end()
            return
          } else if startup.shouldStart(
            tick: tick, ready: !s.inPip && UIApplication.shared.applicationState == .active
              && frameReady && controller.isPictureInPicturePossible)
          {
            controller.startPictureInPicture()
          }
        }
        tick += 1
        try? await Task.sleep(for: .milliseconds(50))
      }
    }
  }
  func enqueue(_ image: CGImage) {
    let renderer = layer.sampleBufferRenderer
    guard renderer.isReadyForMoreMediaData else { return }
    guard let rendered = render(image) else { return }
    var time = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: 20),
      presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    if CMSampleBufferCreateReadyWithImageBuffer(
      allocator: nil, imageBuffer: rendered.buffer, formatDescription: rendered.format,
      sampleTiming: &time,
      sampleBufferOut: &sample) == 0, let sample
    {
      renderer.enqueue(sample)
    }
  }
  func render(_ image: CGImage) -> Frame? {
    // Keep the 20 Hz sample clock, but reuse immutable pixels for an unchanged desktop.
    if sourceImage === image, let cachedFrame { return cachedFrame }
    var buffer: CVPixelBuffer?
    let w = min(960, image.width)
    let h = max(2, image.height * w / max(1, image.width))
    guard
      CVPixelBufferCreate(
        nil, w, h, kCVPixelFormatType_32BGRA,
        [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary, &buffer) == 0,
      let buffer
    else { return nil }
    let frame = CIImage(cgImage: image).transformed(
      by: .init(scaleX: CGFloat(w) / CGFloat(image.width), y: CGFloat(h) / CGFloat(image.height)))
    ci.render(frame, to: buffer)
    var format: CMVideoFormatDescription?
    guard
      CMVideoFormatDescriptionCreateForImageBuffer(
        allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format) == 0, let format
    else { return nil }
    let rendered = Frame(buffer: buffer, format: format)
    sourceImage = image
    cachedFrame = rendered
    return rendered
  }
  func end() {
    sourceImage = nil
    cachedFrame = nil
    running?.cancel()
    running = nil
    session?.setPictureMode(false)
    session = nil
    controller?.delegate = nil
    controller?.stopPictureInPicture()
    controller = nil
    notify = nil
    layer.sampleBufferRenderer.flush()
    paused = false
  }
  func pictureInPictureControllerWillStartPictureInPicture(
    _ controller: AVPictureInPictureController
  ) { if controller === self.controller { session?.setPictureMode(true) } }
  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController)
  {
    guard controller === self.controller else { return }
    if UIApplication.shared.applicationState == .background { session?.finish("小窗已关闭") }
    end()
  }
  func pictureInPictureController(
    _ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error
  ) {
    guard controller === self.controller else { return }
    notify?(error.localizedDescription)
    end()
  }
  func pictureInPictureController(
    _ controller: AVPictureInPictureController, setPlaying playing: Bool
  ) { paused = !playing }
  func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController)
    -> CMTimeRange
  { CMTimeRange(start: .zero, duration: .positiveInfinity) }
  func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController)
    -> Bool
  { paused }
  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    didTransitionToRenderSize newRenderSize: CMVideoDimensions
  ) {}
  func pictureInPictureController(
    _ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) { completionHandler() }
}
