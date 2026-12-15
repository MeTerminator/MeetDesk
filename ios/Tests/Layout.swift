import Network
import SwiftUI
import WebKit
import XCTest

@testable import MeetDesk

final class Layout: XCTestCase {
  func testShortcutStripSharesOnlySpareWidth() {
    let mixed: [CGFloat] = [56, 32, 44, 56, 92]
    XCTAssertEqual(ShortcutStrip.widths(mixed, in: 368), [64, 64, 64, 64, 96])
    XCTAssertEqual(ShortcutStrip.widths(mixed, in: 300), [60, 60, 60, 60, 92])
    XCTAssertEqual(ShortcutStrip.widths([20], in: 320), [320])
    XCTAssertEqual(ShortcutStrip.widths([], in: 320), [])
  }

  @MainActor func testDesktopCursorPixelsAndHotspot() throws {
    // Two RGBA pixels (opaque red, transparent), with the hotspot on the second.
    let bitmap = try XCTUnwrap(CursorBitmap(.with {
      $0.width = 2
      $0.height = 1
      $0.hotx = 1
      $0.colors = Data([40, 181, 47, 253, 32, 8, 65, 0, 0, 255, 0, 0, 255, 0, 0, 0, 0])
    }))
    let cases: [(CGFloat, CGFloat, CursorBitmap?)] = [
      (3, 0.2, nil), (2, 0.5, nil), (3, 1, nil), (3, 4, nil), (2, 10, nil), (3, 2, bitmap),
    ]
    for direction in [LayoutDirection.leftToRight, .rightToLeft] {
      for (density, zoom, shape) in cases {
        let imageSize = CGSize(width: 100, height: 100)
        let blank = try XCTUnwrap(UIGraphicsImageRenderer(size: imageSize).image { _ in }.cgImage)
        let screen = Hbb_DisplayInfo.with {
          $0.width = Int32(imageSize.width / zoom)
          $0.height = $0.width
        }
        // An off-center pan must use the same physical coordinates in RTL.
        let content = DesktopPicture(image: blank, hdr: false, screen: screen,
          cursor: CGPoint(x: 0.35, y: 0.4), shape: shape,
          rect: CGRect(origin: CGPoint(x: -15, y: -10), size: imageSize),
          size: CGSize(width: 80, height: 80))
          .environment(\.displayScale, density).environment(\.layoutDirection, direction)
        let renderer = ImageRenderer(content: content)
        renderer.scale = density
        let image = try XCTUnwrap(renderer.cgImage)
        let w = image.width, h = image.height
        let mask = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
          bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        mask.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = try XCTUnwrap(mask.data).assumingMemoryBound(to: UInt8.self)
        var bounds = CGRect.null
        for i in 0..<(w * h) where pixels[i * 4 + 3] > 64 {
          bounds = bounds.union(CGRect(x: i % w, y: i / w, width: 1, height: 1))
        }
        let factor = shape == nil ? min(density, max(1, density * zoom)) : density * zoom
        let tip = CGPoint(x: 20 * density, y: 30 * density)
        XCTAssertFalse(bounds.isNull)
        if shape != nil {
          XCTAssertEqual(bounds.minX, tip.x - factor, accuracy: 1)
          XCTAssertEqual(bounds.minY, tip.y, accuracy: 1)
          XCTAssertEqual(bounds.width, factor, accuracy: 2)
          XCTAssertEqual(bounds.height, factor, accuracy: 1)
          continue
        }
        XCTAssertEqual(bounds.minX, tip.x, accuracy: factor)
        XCTAssertEqual(bounds.minY, tip.y, accuracy: 2 * factor)
        XCTAssertEqual(bounds.width, 13 * factor, accuracy: 2 * factor)
        XCTAssertEqual(bounds.height, 18 * factor, accuracy: 3 * factor)
        XCTAssertGreaterThan(pixels[(Int(tip.y + factor) * w + Int(tip.x)) * 4 + 3], 64)
      }
    }
  }

  @MainActor func testCompactTerminalComposer() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    defer { window.isHidden = true }
    let text = "第一行\n第二行\n第三行\n第四行\n第五行"
    for (width, height) in [(CGFloat(360), CGFloat(140)), (600, 104)] {
      let composer = TerminalComposer(title: "测试会话", line: .constant(text),
        previous: "previous", enabled: true, cancel: {}, submit: { _ in })
      let scale: CGFloat = width > 400 ? 0.6 : 1
      window.rootViewController = UIHostingController(rootView:
        composer.frame(width: width, height: height).background(.white).clipped()
          .scaleEffect(scale).frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea())
      window.makeKeyAndVisible()
      try await Task.sleep(for: .milliseconds(500))
      func find(_ view: UIView) -> UITextView? {
        if let editor = view as? UITextView, editor.isFirstResponder { return editor }
        for child in view.subviews {
          if let editor = find(child) { return editor }
        }
        return nil
      }
      let editor = try XCTUnwrap(find(window))
      XCTAssertEqual(editor.text, text)
      let frame = CGRect(x: window.bounds.midX - width * scale / 2,
        y: window.bounds.midY - height * scale / 2, width: width * scale, height: height * scale)
      let box = editor.convert(editor.bounds, to: window)
      XCTAssertTrue(frame.insetBy(dx: -1, dy: -1).contains(box))
      XCTAssertGreaterThanOrEqual(box.height, 19 * scale)
      let photo = UIGraphicsImageRenderer(bounds: frame).image { _ in
        window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
      }
      let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
        path: "../../.build/ios")
      if FileManager.default.isWritableFile(atPath: dir.path) {
        try photo.pngData()?.write(to: dir.appending(path: "i-terminal-\(Int(width)).png"))
      }
    }
  }

  @MainActor func testCompactRemoteKeyboard() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    let account = try Account("https://localhost", ca: nil)
    let device = Device(id: "typing", name: "Test", platform: "windows", arch: "x64",
      online: true, sharing: true)
    let s = Session(account, device, .control, false)
    s.ready = true
    defer { window.isHidden = true; s.finish() }
    let text = "第一行\n第二行\n第三行\n第四行\n第五行\n最后一行"
    func mount(_ name: String, height: CGFloat, composing: Bool) async throws {
      let width: CGFloat = 360
      let keyboard = ScreenKeyboard(session: s, close: {}, state: KeyboardState(page: .function),
        draft: .constant(RemoteTextDraft(text: text, composing: composing)))
      func content(_ height: CGFloat) -> some View {
        keyboard.frame(width: width, height: height).clipped()
          .frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea()
      }
      let controller = UIHostingController(rootView: content(height))
      window.rootViewController = controller
      window.makeKeyAndVisible()
      try await Task.sleep(for: .milliseconds(550))
      let frame = CGRect(x: window.bounds.midX - width / 2, y: window.bounds.midY - height / 2,
        width: width, height: height)
      let photo = UIGraphicsImageRenderer(bounds: frame).image { _ in
        window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
      }
      let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
        path: "../../.build/ios")
      if FileManager.default.isWritableFile(atPath: dir.path) {
        try photo.pngData()?.write(to: dir.appending(path: "i-" + name + ".png"))
      }
      func find(_ view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView,
          composing ? scroll.isFirstResponder : scroll.contentSize.height > height { return scroll }
        for child in view.subviews {
          if let child = find(child) { return child }
        }
        return nil
      }
      guard let view = find(window) else { XCTFail("Missing scrollable \(name)"); return }
      let box = view.convert(view.bounds, to: window)
      XCTAssertTrue(frame.insetBy(dx: -1, dy: -1).contains(box), "\(box) outside \(frame)")
      if composing {
        let editor = try XCTUnwrap(view as? UITextView)
        XCTAssertEqual(editor.text, text)
        let line = try XCTUnwrap(editor.font).lineHeight
        XCTAssertGreaterThanOrEqual(box.height, floor(line))
        editor.selectedRange = NSRange(location: 2, length: 0)
        for h: CGFloat in [76, 350, 104] {
          controller.rootView = content(h)
          try await Task.sleep(for: .milliseconds(250))
          XCTAssertTrue(editor.isFirstResponder)
          XCTAssertEqual(editor.text, text)
          XCTAssertEqual(editor.selectedRange.location, 2)
          let box = editor.convert(editor.bounds, to: window)
          XCTAssertGreaterThanOrEqual(box.minY, window.bounds.midY - h / 2)
          XCTAssertLessThanOrEqual(box.maxY, window.bounds.midY + h / 2)
        }
      } else {
        XCTAssertTrue(view.isScrollEnabled)
        XCTAssertEqual(view.contentSize.height, 6 * 30, accuracy: 1)
        XCTAssertEqual(view.bounds.height, 4 * 30, accuracy: 1)
        view.setContentOffset(CGPoint(x: 0, y: 60), animated: false)
        XCTAssertEqual(view.bounds.maxY, view.contentSize.height, accuracy: 1)
      }
    }
    try await mount("compact-fn", height: 160, composing: false)
    try await mount("compact-composer", height: 104, composing: true)
  }

  @MainActor func testToolbarKeepsViewportStableDuringStationaryDrag() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    let suite = UUID().uuidString
    let store = try XCTUnwrap(UserDefaults(suiteName: suite))
    let device = Device(id: "drag", name: "Test", platform: "windows", arch: "x64",
      online: true, sharing: true)
    let s = Session(try Account("https://localhost", ca: nil), device, .control, false)
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
    s.writer = gate
    defer { gate.cancel() }
    defer { window.isHidden = true; s.finish(); store.removePersistentDomain(forName: suite) }
    s.ready = true
    s.image = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 90)).image { _ in }.cgImage
    store.set(true, forKey: "hideBar")
    let desktop = Desktop(s: s, exit: {}, switchRole: {}, pinStore: store)
    window.rootViewController = UIHostingController(rootView:
      desktop.frame(width: 360, height: 240).defaultAppStorage(store))
    window.makeKeyAndVisible()
    try await Task.sleep(for: .milliseconds(450))
    let canvas = try XCTUnwrap(s.surface)
    let width = canvas.bounds.width
    XCTAssertLessThan(width, 360)
    canvas.button(false, down: true, source: "mouse")
    XCTAssertTrue(canvas.pointerActive)
    try await Task.sleep(for: .seconds(6))
    XCTAssertEqual(canvas.bounds.width, width)
    XCTAssertFalse(s.closed)
    XCTAssertTrue(canvas.pointerActive)
    canvas.button(false, down: false, source: "mouse")
    s.peer.platform = "Windows"
    s.peer.version = "1.5.1"
    XCTAssertTrue(s.canCaptureMouse)
    try await Task.sleep(for: .seconds(3))
    canvas.relativeMouse(14, -8)
    try await Task.sleep(for: .seconds(3))
    XCTAssertEqual(canvas.bounds.width, width)
    try await Task.sleep(for: .seconds(3))
    XCTAssertEqual(try XCTUnwrap(s.surface).bounds.width, 360, accuracy: 1)
  }

  @MainActor func testCompactDesktopRail() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    let account = try Account("https://localhost", ca: nil)
    let device = Device(id: "rail", name: "Test", platform: "windows", arch: "x64",
      online: true, sharing: true)
    let s = Session(account, device, .control, false)
    let tunnels = TunnelSessions(start: { _ in })
    tunnels.open(Session(account, device, .tunnel, false))
    let tools = DesktopTools(tunnels: tunnels, device: device.id)
    tools.terminal = Session(account, device, .terminal, false)
    defer { window.isHidden = true; tools.finish(); tunnels.finishAll(); s.finish() }
    s.peer.platform = "Windows"
    s.image = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 90)).image { ctx in
      UIColor.blue.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
    }.cgImage
    let size = CGSize(width: 360, height: 240)
    let desktop = Desktop(s: s, tools: tools, exit: {}, switchRole: {})
    window.rootViewController = UIHostingController(rootView:
      desktop.frame(width: size.width, height: size.height).dynamicTypeSize(.xxLarge))
    window.makeKeyAndVisible()
    try await Task.sleep(for: .milliseconds(450))
    let canvas = try XCTUnwrap(s.surface)
    let box = canvas.convert(canvas.bounds, to: window)
    XCTAssertEqual(box.width, size.width - 80, accuracy: 1)
    XCTAssertEqual(box.height, size.height, accuracy: 1)
    let rail = CGRect(x: box.maxX, y: box.minY, width: 80, height: size.height)
    let photo = UIGraphicsImageRenderer(bounds: rail).image { _ in
      window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
    }
    let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios")
    if FileManager.default.isWritableFile(atPath: dir.path) {
      try photo.pngData()?.write(to: dir.appending(path: "i-compact-rail.png"))
    }

    func scrollRail(_ view: UIView) -> UIScrollView? {
      if let scroll = view as? UIScrollView, scroll.bounds.width <= 80,
        scroll.contentSize.height > scroll.bounds.height { return scroll }
      for child in view.subviews {
        if let found = scrollRail(child) { return found }
      }
      return nil
    }
    XCTAssertNil(scrollRail(window))
    window.rootViewController = UIHostingController(rootView:
      desktop.frame(width: size.width, height: 180).dynamicTypeSize(.accessibility3))
    try await Task.sleep(for: .milliseconds(450))
    let tiny = try XCTUnwrap(s.surface)
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    defer { s.finish(); gate.cancel() }
    s.writer = gate
    s.ready = true
    s.peer.displays = [.init(), .init()]
    let scroll = try XCTUnwrap(scrollRail(window))
    XCTAssertEqual(scroll.contentSize.height, 7 * 44 + 6 * 2, accuracy: 1)
    XCTAssertEqual(scroll.contentOffset.y, 0, accuracy: 1)
    func invoke(_ name: String) throws {
      let command = try XCTUnwrap(tiny.keyCommands?.first { $0.discoverabilityTitle == name })
      XCTAssertTrue(UIApplication.shared.sendAction(try XCTUnwrap(command.action), to: nil, from: command, for: nil))
    }
    try invoke("进入工具栏")
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertEqual(tiny.toolbarInput?(82, false, false), true)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(scroll.contentOffset.y + scroll.bounds.height, scroll.contentSize.height, accuracy: 1)
    XCTAssertEqual(tiny.toolbarInput?(81, false, false), true)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(scroll.contentOffset.y, 0, accuracy: 1)
    try invoke("上一块显示屏")
    XCTAssertEqual(s.pendingDisplay, 1)
    try invoke("返回远控画面")
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertFalse(tiny.toolbarFocused)
  }

  @MainActor func testPortraitTrackpad() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    let suite = "portrait-trackpad-" + UUID().uuidString
    let store = try XCTUnwrap(UserDefaults(suiteName: suite))
    let account = try Account("https://localhost", ca: nil)
    let device = Device(id: "fixture", name: "Test", platform: "windows", arch: "x64",
      online: true, sharing: true)
    let session = Session(account, device, .control, false)
    defer {
      window.isHidden = true
      session.finish()
      store.removePersistentDomain(forName: suite)
    }
    session.screen.width = 1920
    session.screen.height = 1080
    session.image = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 90)).image { ctx in
      UIColor.blue.setFill()
      ctx.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
    }.cgImage
    store.set(true, forKey: "trackpad")
    let desktop = Desktop(s: session, exit: {}, switchRole: {}, pinStore: store)
    window.rootViewController = UIHostingController(rootView: desktop.defaultAppStorage(store))
    window.makeKeyAndVisible()
    try await Task.sleep(for: .milliseconds(450))
    let canvas = try XCTUnwrap(session.surface)
    XCTAssertTrue(canvas.trackpad)
    let size = window.bounds.size
    let box = canvas.convert(canvas.bounds, to: window)
    let picture = canvas.convert(canvas.rect, to: window)
    XCTAssertGreaterThan(box.height, picture.height)
    for y in [size.height * 0.18, size.height * 0.77, 48] {
      session.streaming = y != size.height * 0.18
      let start = CGPoint(x: size.width * 0.22, y: y)
      let hit = window.hitTest(start, with: nil)
      XCTAssertTrue(box.contains(start))
      XCTAssertTrue(hit === canvas)
      XCTAssertFalse(picture.contains(start))
      let local = canvas.convert(start, from: window)
      let end = CGPoint(x: local.x + 24, y: local.y + 10)
      let last = canvas.last
      canvas.begin(local)
      canvas.stroke(end)
      canvas.finishStroke(end)
      XCTAssertEqual(session.visibleCursor, canvas.last)
      XCTAssertGreaterThan(canvas.last.x, last.x)
      XCTAssertGreaterThan(canvas.last.y, last.y)
      XCTAssertFalse(canvas.buttonHeld)
    }

    // Switching input changes the gesture handler, not the visible region.
    var zoomed = Viewport()
    let origin = CGPoint(x: box.midX, y: box.midY)
    zoomed.move(picture.size, in: box.size, from: origin,
      to: CGPoint(x: origin.x + 35, y: origin.y), scale: 2.1)
    XCTAssertNotEqual(zoomed.pan, .zero)
    session.viewport = zoomed
    try await Task.sleep(for: .milliseconds(150))
    let zoomedRect = canvas.convert(canvas.rect, to: window)
    let center = CGPoint(x: zoomedRect.midX, y: zoomedRect.midY)
    canvas.button(false, down: true, source: "test")
    XCTAssertTrue(canvas.buttonHeld)
    for mode in [Session.PointerMode.tablet, .screen, .trackpad] {
      session.pointerMode = mode
      try await Task.sleep(for: .milliseconds(160))
      XCTAssertFalse(canvas.buttonHeld)
      XCTAssertEqual(canvas.trackpad, mode == .trackpad)
      XCTAssertEqual(session.viewport, zoomed)
      let frame = canvas.convert(canvas.rect, to: window)
      XCTAssertEqual(frame.minX, zoomedRect.minX, accuracy: 0.01)
      XCTAssertEqual(frame.minY, zoomedRect.minY, accuracy: 0.01)
      XCTAssertEqual(frame.size, zoomedRect.size)
      let normalized = canvas.normalize(canvas.convert(center, from: window))
      XCTAssertEqual(normalized.x, 0.5, accuracy: 0.0001)
      XCTAssertEqual(normalized.y, 0.5, accuracy: 0.0001)
      XCTAssertTrue(store.bool(forKey: "trackpad"))
    }
    session.pointerMode = .screen
    let replacement = session.replacement()
    defer { replacement.finish() }
    XCTAssertNil(replacement.pointerMode)
  }

  @MainActor func testDesktopDisplayLinkTracksSceneAndStopsWhenIdle() async throws {
    XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "CADisableMinimumFrameDurationOnPhone") as? Bool, true)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    let account = try Account("https://localhost", ca: nil)
    let device = Device(id: "refresh", name: "Test", platform: "windows", arch: "x64",
      online: true, sharing: true)
    let s = Session(account, device, .view, false)
    defer { s.finish(); window.isHidden = true }
    s.screen.width = 1920
    s.screen.height = 1080
    s.fps = 240
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 90))
    let frames = try (0..<12).map { n in
      try XCTUnwrap(renderer.image { context in
        UIColor.darkGray.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
        UIColor.white.setFill()
        context.fill(CGRect(x: n * 12, y: 32, width: 14, height: 20))
      }.cgImage)
    }
    s.image = frames[0]
    window.rootViewController = UIHostingController(rootView: Desktop(s: s, exit: {}, switchRole: {}))
    window.makeKeyAndVisible()
    try await Task.sleep(for: .milliseconds(400))
    let surface = try XCTUnwrap(s.surface)
    let refresh = surface.refresh
    let maximum = scene.screen.maximumFramesPerSecond
    let request = DesktopRefresh.target(fps: 144, maximum: maximum)
    for n in 0..<120 {
      s.display(frames[n % frames.count])
      try await Task.sleep(for: .milliseconds(8))
    }
    print("REFRESH maximum", maximum, "request", refresh.requested, "callbacks", refresh.measured)
    XCTAssertEqual(refresh.requested, request)
    if request > 0 {
      XCTAssertGreaterThan(refresh.measured, 0)
      XCTAssertTrue(s.diagnostics(at: 0).contains("刷新回调"))
    }
    s.coverVideo(true)
    XCTAssertEqual(refresh.requested, 0)
    s.display(frames[0])
    XCTAssertEqual(refresh.requested, 0)
    s.coverVideo(false)
    s.streaming = true
    s.display(frames[1])
    let sunshine = DesktopRefresh.target(fps: 240, maximum: maximum)
    XCTAssertEqual(refresh.requested, sunshine)
    s.setPictureMode(true)
    s.display(frames[2])
    XCTAssertEqual(refresh.requested, 0)
    s.setPictureMode(false)
    s.display(frames[3])
    XCTAssertEqual(refresh.requested, sunshine)
    s.selectPreset(Preset.get(60))
    XCTAssertEqual(refresh.requested, 0)
    s.fps = 240
    s.display(frames[4])
    try await Task.sleep(for: .milliseconds(1050))
    XCTAssertEqual(refresh.requested, 0)
    XCTAssertEqual(refresh.measured, 0)
    s.display(frames[5])
    s.finish()
    XCTAssertEqual(refresh.requested, 0)
  }

  @MainActor func testPages() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    defer { window.isHidden = true }
    func capture<V: View>(
      _ name: String, _ content: V, focusSearch: Bool = false,
      wideField: Bool = false, afterMount: (() async throws -> Void)? = nil
    ) async throws {
      let controller = UIHostingController(rootView: content.preferredColorScheme(.light))
      window.rootViewController = controller
      window.makeKeyAndVisible()
      try await Task.sleep(for: .milliseconds(350))
      if let afterMount {
        try await afterMount()
        try await Task.sleep(for: .milliseconds(350))
      }
      if focusSearch {
        func findSearch(_ view: UIView) -> UITextField? {
          if let field = view as? UITextField { return field }
          for child in view.subviews {
            if let field = findSearch(child) { return field }
          }
          return nil
        }
        let field = try XCTUnwrap(findSearch(controller.view))
        XCTAssertTrue(field.becomeFirstResponder())
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertTrue(field.isFirstResponder)
        if wideField { XCTAssertGreaterThan(field.bounds.width, 360) }
        else { XCTAssertLessThan(field.bounds.width, 240) }
      }
      let frame = window.bounds
      XCTAssertGreaterThan(frame.width, 300)
      let photo = UIGraphicsImageRenderer(bounds: frame).image { _ in
        window.drawHierarchy(in: frame, afterScreenUpdates: true)
      }
      let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
        path: "../../.build/ios")
      if FileManager.default.isWritableFile(atPath: dir.path) {
        try photo.pngData()?.write(to: dir.appending(path: "i-" + name + ".png"))
      } else {
        let attachment = XCTAttachment(image: photo)
        attachment.name = "i-" + name
        attachment.lifetime = .keepAlways
        add(attachment)
      }
    }
    let a = try Account("https://127.0.0.1:43781", ca: nil)
    let d = Device(
      id: "fixture", name: "Fixture", platform: "android", arch: "arm64", online: true,
      sharing: true)
    let list = [
      d,
      Device(
        id: "offline", name: "iPhone", platform: "ios", arch: "arm64", online: false, sharing: false
      ),
    ]
    try await capture("login", Home(restore: false))
    try await capture(
      "login-retry",
      Home(
        login: Login(server: "https://127.0.0.1:43781", user: "fixture"), remember: true,
        retrySaved: true, error: "无法连接到服务器。", restore: false))
    try await capture("device-loading", Home(account: a, restore: false))
    try await capture("device-error", Home(account: a, error: "无法连接到服务器。", restore: false))
    try await capture("device-none", Home(account: a, devices: [], restore: false))
    try await capture("devices", Home(account: a, devices: list, restore: false))
    try await capture(
      "device-compact",
      Home(account: a, query: "Fix", devices: list, restore: false)
        .frame(width: 720, height: 220).scaleEffect(0.5)
        .frame(width: 360, height: 110).frame(maxHeight: .infinity, alignment: .top),
      focusSearch: true)
    try await capture(
      "device-filter", Home(account: a, devices: list, choosingDevices: true, restore: false))
    try await capture(
      "device-empty", Home(account: a, query: "missing", devices: list, restore: false))
    try await capture(
      "profile",
      Home(
        login: Login(server: "https://127.0.0.1:43781", user: "fixture"), account: a, profile: true,
        restore: false))
    for (key, setting) in [("quality", ProfileSetting.quality), ("decoder", .decoder), ("keyboard", .keyboard)] {
      try await capture(
        "setting-" + key,
        Home(login: Login(server: "https://127.0.0.1:43781", user: "fixture"), account: a,
          profile: true, choice: setting, restore: false))
    }
    try await capture(
      "quality-short",
      Choices(setting: .quality, current: "跟随目标显示器", select: { _ in })
        .pageStyle().frame(width: 650, height: 240).scaleEffect(0.55)
        .frame(width: 360, height: 140).frame(maxHeight: .infinity, alignment: .top))
    try await capture(
      "detail",
      NavigationStack {
        DeviceDetails(
          account: a, d: d, user: "fixture", refresh: {}, start: { _, _ in }
        ).pageStyle()
      })
    let windows = Device(
      id: "windows", name: "Windows", platform: "windows", arch: "x64", online: true, sharing: true)
    try await capture(
      "quick-launch", NavigationStack {
        DeviceDetails(account: a, d: windows, user: "fixture", refresh: {}, start: { _, _ in }).pageStyle()
      })
    try await capture(
      "more",
      NavigationStack {
        MoreTools(order: .constant(Tool.allCases), scope: "demo", open: { _ in }).pageStyle()
      })
    try await capture(
      "more-edit",
      NavigationStack {
        MoreTools(
          order: .constant(Tool.allCases), scope: "demo", open: { _ in }, draft: Tool.allCases
        ).pageStyle()
      })
    try await capture(
      "detail-large-text",
      NavigationStack {
        DeviceDetails(account: a, d: d, user: "fixture", refresh: {}, start: { _, _ in })
          .pageStyle().dynamicTypeSize(.accessibility2)
      })
    let chooser = Session(a, windows, .control, false)
    let catalog = (1...103).map {
      WindowsApp(id: String(format: "%064x", $0), name: "主机应用 " + String($0))
    }
    chooser.menu.state = .listing
    chooser.menu.pinned = [catalog[102]]
    chooser.menu.receive(
      String(decoding: try JSONEncoder().encode(["apps": catalog]), as: UTF8.self))
    XCTAssertEqual(chooser.menu.choices(editing: false).first, catalog.last)
    XCTAssertEqual(chooser.menu.choices(editing: true, query: " 应用 2 ").count, 11)
    let picker = DesktopOptions(s: chooser, root: "启动 Windows 应用", toggleRelay: {}, close: {})
    try await capture(
      "app-picker",
      ZStack {
        Color.black
        picker
      })
    try await capture(
      "app-picker-wide",
      ZStack {
        Color.black
        picker
      }
      .frame(width: 720, height: 340).scaleEffect(0.5).frame(width: 360, height: 170))
    try await capture(
      "app-pin",
      WindowsAppList(menu: chooser.menu, action: .pin(.constant([catalog[1].id])), query: "应用 2")
        .padding())
    let session = Session(a, d, .control, false)
    try await capture("connecting", DesktopConnecting(session: session, cancel: {}))
    session.ready = true
    session.route = "加密中继"
    session.status = "已连接"
    session.peer.platform = "android"
    session.screen.width = 128
    session.screen.height = 96
    try await capture("waiting-frame", Desktop(s: session, exit: {}, switchRole: {}))
    session.image =
      UIGraphicsImageRenderer(size: CGSize(width: 128, height: 96)).image { ctx in
        UIColor.blue.setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: 128, height: 96))
      }.cgImage
    for (id, page) in [("profiles", "画质与帧率"), ("bitrate", "自定义码率"), ("network", "网络状态")] {
      try await capture(
        id,
        ZStack {
          Color.black
          DesktopOptions(s: session, root: page, toggleRelay: {}, close: {})
        })
    }
    session.peer.meetdeskEmbeddedStream = true
    session.streamIssue = "Sunshine 视频中断，请求关键帧后仍未恢复"
    session.streamFailed = true
    try await capture(
      "network-retry",
      ZStack {
        Color.black
        DesktopOptions(s: session, root: "网络状态", toggleRelay: {}, close: {})
      })
    session.peer.meetdeskEmbeddedStream = false
    session.streamIssue = ""
    session.streamFailed = false
    try await capture("pad-mapping", GamepadSettings(pad: session.mapping, dismiss: {}))
    try await capture(
      "pad-profiles", GamepadSettings(pad: session.mapping, profilesOnly: true, dismiss: {}))
    try await capture("pad-choice", GamepadSettings(pad: session.mapping, dismiss: {}, slot: 3))
    try await capture(
      "microphone",
      ZStack {
        Color.black
        DesktopOptions(
          s: session, root: "麦克风", toggleRelay: {}, close: {}, microphonePinned: .constant(true))
      })
    session.peer.platform = "Windows"
    session.voiceID = 1
    session.voiceStatus = "等待被控端接受麦克风请求"
    try await capture(
      "microphone-wait",
      ZStack {
        Color.black
        DesktopOptions(s: session, root: "麦克风", toggleRelay: {}, close: {})
      })
    session.voiceID = 0
    session.voiceStatus = "麦克风已关闭"
    session.peer.platform = "android"
    try await capture("desktop", Desktop(s: session, exit: {}, switchRole: {}))
    try await capture("keyboard", Desktop(s: session, exit: {}, switchRole: {}, keyboard: true))
    let suite = "operation-panel-" + UUID().uuidString
    let store = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    func operationPanel(_ group: OperationGroup, pinSettings: Bool = false) -> some View {
      let desktop = Desktop(s: session, exit: {}, switchRole: {}, panel: true, pinStore: store)
      store.set(group.rawValue, forKey: "controlMenuGroup")
      store.set(pinSettings ? desktop.sessionItems : desktop.mainKeys, forKey: desktop.pinKey)
      return desktop.defaultAppStorage(store)
    }
    try await capture("ops", operationPanel(.method))
    try await capture("actions", operationPanel(.tools))
    try await capture("ops-pinned", operationPanel(.settings, pinSettings: true))
    try await capture(
      "ops-side",
      operationPanel(.tools)
        .frame(width: 844, height: 390).scaleEffect(0.45).frame(width: 380, height: 176))
    let deny = Hbb_Message.with {
      $0.misc.permissionInfo.permission = .keyboard
      $0.misc.permissionInfo.enabled = false
    }
    try await capture(
      "draft-restricted",
      Desktop(s: session, exit: {}, switchRole: {}, keyboard: true,
        keyboardDraft: RemoteTextDraft(text: "第一行\n草稿仍可编辑", composing: true)),
      afterMount: { try await session.handle(deny) })
    var restore = deny
    restore.misc.permissionInfo.enabled = true
    try await session.handle(restore)
    try await capture(
      "ops-restricted", operationPanel(.method),
      afterMount: { try await session.handle(deny) })
    try await capture(
      "tools-restricted", operationPanel(.tools))
    var allow = deny
    allow.misc.permissionInfo.enabled = true
    try await session.handle(allow)
    session.files.owner = session
    session.files.directory.path = "/test"
    session.files.directory.entries = [
      .with {
        $0.name = "test.txt"
        $0.size = 3
        $0.entryType = .file
      }
    ]
    session.files.receiveDirectoryPath = "/test"
    try await capture("files", Browser(files: session.files))
    session.files.browsing = true
    try await capture("browse", Browser(files: session.files))
    session.files.directory.entries.append(
      .with {
        $0.name = "Documents"
        $0.entryType = .dir
      })
    session.files.destinationChoice = .directory
    try await capture("file-receive", Browser(files: session.files))
    session.files.destinationChoice = nil
    session.files.browser.current.query = " test "
    session.files.browser.current.filterOpen = true
    try await capture("file-filter", Browser(files: session.files))
    session.files.browser.current.query = ""
    session.files.browser.current.filterOpen = false
    try await capture(
      "file-details",
      Browser(files: session.files, entry: session.files.directory.entries[0], details: true))
    try await capture(
      "folder-details",
      Browser(files: session.files, entry: session.files.directory.entries[1], details: true))
    let drives = Files()
    drives.browsing = true
    drives.owner = session
    drives.directory.path = "/"
    drives.directory.entries = [
      .with {
        $0.name = "C:"; $0.entryType = .dirDrive
      },
      .with {
        $0.name = "D:\\"; $0.entryType = .dirDrive
      },
    ]
    session.peer.platform = "Windows"
    try await capture("file-drives", Browser(files: drives))
    session.peer.platform = "android"
    let transfers = Files(history: [
      TransferRecord(
        id: UUID(), name: "test.txt", path: "/test", upload: true, size: 3, date: Date(),
        folder: nil)
    ])
    transfers.directory = session.files.directory
    transfers.directory.entries.append(
      .with {
        $0.name = "设计草图.png"
        $0.entryType = .file
        $0.size = 2_134_567
      })
    transfers.selected = ["设计草图.png"]
    try await capture("file-select", DownloadReview(files: transfers, started: {}))
    try await capture(
      "file-select-compact",
      DownloadReview(files: transfers, query: "txt", started: {})
        .environment(\.verticalSizeClass, .compact)
        .frame(width: 720, height: 160).scaleEffect(0.5)
        .frame(width: 360, height: 80).frame(maxHeight: .infinity, alignment: .top),
      focusSearch: true)
    try await capture(
      "file-select-hardware",
      DownloadReview(files: transfers, query: "txt", started: {})
        .environment(\.verticalSizeClass, .compact)
        .frame(width: 720, height: 340).scaleEffect(0.5)
        .frame(width: 360, height: 170).frame(maxHeight: .infinity, alignment: .top),
      focusSearch: true, wideField: true)
    try await capture(
      "file-save-compact",
      DownloadReview(files: transfers, single: transfers.directory.entries[0],
        localName: "test.txt", started: {})
        .environment(\.verticalSizeClass, .compact)
        .frame(width: 720, height: 140).scaleEffect(0.5)
        .frame(width: 360, height: 70).frame(maxHeight: .infinity, alignment: .top),
      focusSearch: true, wideField: true)
    try await capture(
      "history-compact",
      HistoryView(files: transfers, upload: true)
        .environment(\.verticalSizeClass, .compact)
        .frame(width: 720, height: 160).scaleEffect(0.5)
        .frame(width: 360, height: 80).frame(maxHeight: .infinity, alignment: .top),
      focusSearch: true)
    try await capture(
      "file-save",
      DownloadReview(
        files: transfers, single: transfers.directory.entries[0], localName: "test.txt", started: {}
      ))
    transfers.download(transfers.directory.entries[0])
    try transfers.handle(
      .with {
        $0.fileResponse.error.id = transfers.job
        $0.fileResponse.error.error = "文件已移动"
      })
    try await capture("file-queue-count", Browser(files: transfers))
    transfers.browsing = true
    try await capture("file-directory-count", Browser(files: transfers))
    try await capture("file-retry", TransferQueue(files: transfers))
    try await capture("file-sent", HistoryView(files: transfers, upload: true))
    transfers.retryFailed(try XCTUnwrap(transfers.failures.first))
    transfers.downloads = [
      .with {
        $0.name = "notes.txt"
        $0.entryType = .file
      }
    ]
    transfers.pauseQueue()
    try await capture("file-paused", TransferQueue(files: transfers))
    transfers.cancel()
    let received = Files()
    received.directory.path = "/inbox"
    received.browsing = true
    let document = Hbb_FileEntry.with {
      $0.name = "会议记录.pdf"
      $0.entryType = .file
    }
    received.directory.entries = [document]
    received.download(document)
    let blocker = try blockDownloadFolder(received)
    defer { try? FileManager.default.removeItem(at: blocker) }
    try received.handle(.with { $0.fileResponse.done.id = received.job })
    XCTAssertTrue(received.needsSaveLocation)
    try await capture("save-location", Browser(files: received))
    try await capture("save-queue", TransferQueue(files: received))
    received.interrupt()
    try await capture(
      "save-offline", FileRecovery(files: received, reason: "网络中断", retry: { _, _ in }))
    received.cancel()
    let interrupted = Files()
    interrupted.directory.path = "/inbox"
    interrupted.sentCount = 2
    interrupted.uploads = [URL.temporaryDirectory.appending(path: "notes.txt")]
    interrupted.send(URL.temporaryDirectory.appending(path: "设计草图.png"))
    interrupted.failures = [
      .init(
        source: .download(transfers.directory.entries[0]), path: "/outbox",
        reason: "文件已移动", batch: nil, destination: nil)
    ]
    interrupted.interrupt()
    try await capture(
      "file-recovery", FileRecovery(files: interrupted, reason: "网络中断", retry: { _, _ in }))
    session.terminal.owner = session
    session.terminal.status = "已连接 · PID 42"
    try await capture("terminal", ShellView(t: session.terminal, hide: {}, exit: {}))
    let group = Session(a, d, .tunnel, false)
    group.tunnel.remote = ""
    group.ready = true
    try await capture("tunnel", TunnelSetup(t: group.tunnel, parent: group, hide: {}, exit: {}))
    let mapped = Session(a, d, .tunnel, false)
    mapped.tunnel.bound = 49123
    mapped.status = "已连接"
    group.mappings = [mapped]
    try await capture("tunnel-active", TunnelSetup(t: group.tunnel, parent: group, hide: {}, exit: {}))
    group.finish()
    session.finish()
  }
  @Observable final class Panel {
    var size = CGSize(width: 350, height: 540)
  }
  @MainActor func testBrowserRestoresVisibleRowAfterBack() async throws {
    let f = Files()
    f.browsing = true
    f.browser.current.order = .ascending
    let original = Hbb_FileDirectory.with {
      $0.path = "/docs"
      $0.entries = (0..<100).map { index in
        .with {
          $0.entryType = .file; $0.name = String(format: "file-%03d", index)
        }
      }
    }
    try f.receiveDirectory(original)
    let window = UIWindow(
      windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    window.rootViewController = UIHostingController(rootView: Browser(files: f))
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    func list(_ view: UIView) -> UIScrollView? {
      if let scroll = view as? UIScrollView, scroll.contentSize.height > 2000 { return scroll }
      for child in view.subviews { if let scroll = list(child) { return scroll } }
      return nil
    }
    try await Task.sleep(for: .milliseconds(400))
    let scroll = try XCTUnwrap(list(window))
    scroll.setContentOffset(CGPoint(x: 0, y: 1763), animated: false)
    try await Task.sleep(for: .milliseconds(400))
    let row = try XCTUnwrap(f.browser.current.position.top)
    XCTAssertGreaterThan(f.browser.current.position.index, 20)
    XCTAssertGreaterThan(f.browser.current.position.clipped, 1)
    f.navigate("/other")
    try f.receiveDirectory(.with { $0.path = "/other" })
    f.browser.current.order = .largest
    f.browser.current.query = "other"
    try await Task.sleep(for: .milliseconds(300))
    f.revisit(backward: true)
    try f.receiveDirectory(original)
    try await Task.sleep(for: .milliseconds(450))
    XCTAssertEqual(f.browser.current.position.top, row)
    let restored = try XCTUnwrap(list(window))
    XCTAssertEqual(restored.contentOffset.y, 1763, accuracy: 1)
    f.browser.current.order = .descending
    try await Task.sleep(for: .milliseconds(350))
    XCTAssertEqual(restored.contentOffset.y, 0, accuracy: 1)
    XCTAssertEqual(f.browser.current.position.top, "file-099")
    restored.setContentOffset(CGPoint(x: 0, y: 980), animated: false)
    try await Task.sleep(for: .milliseconds(200))
    f.browser.current.query = "file-0"
    try await Task.sleep(for: .milliseconds(350))
    XCTAssertEqual(restored.contentOffset.y, 0, accuracy: 1)
  }

  @MainActor func testDownloadReviewRestoresFilteredScroll() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    let files = Files()
    files.directory.entries = (1...90).map { n in
      .with { $0.name = "demo-\(n).txt"; $0.entryType = .file }
    }
    files.directory.entries.append(.with { $0.name = "photo.png"; $0.entryType = .file })
    files.selected = ["photo.png", "demo-1.txt"]
    let review = DownloadReviewState()
    review.query = "demo"
    window.rootViewController = UIHostingController(rootView: DownloadReview(
      files: files, review: review, started: {}))
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    func lists(_ view: UIView) -> [UIScrollView] {
      if let scroll = view as? UIScrollView, scroll.contentSize.height > 90 { return [scroll] }
      return view.subviews.flatMap { lists($0) }
    }
    try await Task.sleep(for: .milliseconds(420))
    let original = try XCTUnwrap(lists(window).first)
    XCTAssertGreaterThan(original.contentSize.height, 4000)
    for offset in [CGFloat(1783), original.contentSize.height - original.bounds.height - 5] {
      original.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
      try await Task.sleep(for: .milliseconds(250))
      review.selectedOnly = true
      try await Task.sleep(for: .milliseconds(250))
      let selected = try XCTUnwrap(lists(window).first { $0 !== original })
      XCTAssertEqual(selected.contentSize.height, 109, accuracy: 2)
      XCTAssertEqual(selected.contentOffset.y, 0, accuracy: 1)
      review.selectedOnly = false
      try await Task.sleep(for: .milliseconds(250))
      XCTAssertTrue(lists(window).first === original)
      XCTAssertEqual(original.contentOffset.y, offset, accuracy: 2)
    }
    original.setContentOffset(CGPoint(x: 0, y: 1760), animated: false)
    try await Task.sleep(for: .milliseconds(300))
    files.directory.path = "/test"
    files.selecting = true
    files.interrupt()
    let next = Files()
    next.reconnect(from: files, choice: .browse)
    try next.receiveDirectory(files.directory)
    let restored = try XCTUnwrap(next.activeReview)
    XCTAssertNotNil(restored.top)
    window.rootViewController = UIHostingController(rootView:
      DownloadReview(files: next, review: restored, started: {}))
    try await Task.sleep(for: .milliseconds(500))
    let reopened = try XCTUnwrap(lists(window).first)
    XCTAssertEqual(reopened.contentOffset.y, 1760, accuracy: 56)
  }

  @MainActor func testSentHistoryRestoresScrollAfterLocate() async throws {
    let window = UIWindow(
      windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    let files = Files(history: (1...48).map { n in
      TransferRecord(id: UUID(), name: "demo-\(n).txt", path: "/target", upload: true,
        size: 1024, date: Date(), folder: nil)
    })
    files.directory.path = "/origin"
    func list(_ view: UIView) -> UIScrollView? {
      if let scroll = view as? UIScrollView, scroll.contentSize.height > 2000 { return scroll }
      for child in view.subviews { if let scroll = list(child) { return scroll } }
      return nil
    }
    let tracker = HistoryView.ScrollTracker()
    window.rootViewController = UIHostingController(rootView: HistoryView(
      files: files, upload: true, restored: HistoryPosition(query: "demo-"), tracker: tracker))
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    try await Task.sleep(for: .milliseconds(450))
    let original = try XCTUnwrap(list(window))
    original.setContentOffset(CGPoint(x: 0, y: 1783), animated: false)
    try await Task.sleep(for: .milliseconds(350))
    var position = tracker.position
    position.query = "demo-"
    position.fromQueue = true
    XCTAssertGreaterThan(position.clipped, 0)
    let top = try XCTUnwrap(position.top)
    let record = try XCTUnwrap(files.history.first { $0.id == top })
    XCTAssertTrue(files.locate(record, position: position))
    try files.receiveDirectory(.with {
      $0.path = record.path
      $0.entries = [.with { $0.entryType = .file; $0.name = record.name }]
    })
    XCTAssertEqual(files.highlighted, record.name)
    window.rootViewController = UIHostingController(rootView: Browser(files: files))
    try await Task.sleep(for: .milliseconds(300))
    let restored = try XCTUnwrap(files.returnToHistory())
    let after = HistoryView.ScrollTracker()
    window.rootViewController = UIHostingController(rootView: HistoryView(
      files: files, upload: true, fromQueue: true, restored: restored, tracker: after))
    try await Task.sleep(for: .milliseconds(650))
    XCTAssertEqual(after.position.top, top)
    XCTAssertEqual(after.position.clipped, position.clipped, accuracy: 1)
    XCTAssertEqual(try XCTUnwrap(list(window)).contentOffset.y, 1783, accuracy: 1)
    let queue = UIHostingController(rootView: TransferQueue(
      files: files, history: true, sent: true, restored: restored))
    window.rootViewController = queue
    try await Task.sleep(for: .milliseconds(900))
    let sheet = try XCTUnwrap(queue.presentedViewController)
    let inQueue = try XCTUnwrap(list(sheet.view))
    XCTAssertEqual(inQueue.contentOffset.y, 1783, accuracy: 2)
    files.interrupt()
    queue.dismiss(animated: false)
    let retry = Files(history: files.history)
    retry.reconnect(from: files, choice: .browse)
    XCTAssertNil(retry.takeHistoryRestore())
    retry.interrupt()
    let next = Files(history: files.history)
    next.reconnect(from: retry, choice: .browse)
    try next.receiveDirectory(.with { $0.path = "/origin" })
    let resumed = try XCTUnwrap(next.takeHistoryRestore())
    XCTAssertEqual(resumed.upload, true)
    XCTAssertTrue(resumed.fromQueue)
    XCTAssertEqual(resumed.query, "demo-")
    XCTAssertEqual(resumed.top, top)
    XCTAssertEqual(resumed.clipped, position.clipped, accuracy: 2)
    XCTAssertNil(next.takeHistoryRestore())
  }

  @MainActor func testRestoredTerminalBuffers() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    let account = try Account("https://localhost", ca: nil)
    let device = Device(id: UUID().uuidString, name: "Test", platform: "windows", arch: "x64",
      online: true, sharing: true)
    let session = Session(account, device, .terminal, false)
    let t = session.terminal
    t.owner = session
    let key = t.selectedKey
    UserDefaults.standard.set(5, forKey: key)
    defer {
      window.isHidden = true
      session.finish()
      UserDefaults.standard.removeObject(forKey: key)
    }
    t.pendingReconnect = true
    t.start(session)
    window.rootViewController = UIHostingController(rootView:
      Console(terminal: t).frame(width: 330, height: 220))
    window.makeKeyAndVisible()
    for _ in 0..<80 {
      if let web = t.web, !web.isLoading, t.cols != 80 { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    let web = try XCTUnwrap(t.web)
    XCTAssertNotEqual(t.cols, 80)
    XCTAssertEqual(t.selected, 5)
    func ids() async throws -> [Int] {
      let value = try await web.evaluateJavaScript("Array.from(terms.keys())")
      return try XCTUnwrap(value as? [Int])
    }
    let initial = try await ids()
    XCTAssertEqual(initial, [5])
    let paused = try await web.evaluateJavaScript(
      "active.options.disableStdin && !active.options.cursorBlink && document.activeElement!==active.textarea")
    XCTAssertEqual(paused as? Bool, true)
    t.activateReconnect()
    XCTAssertTrue(t.pendingReconnect)
    try t.handle(.with {
      $0.opened.terminalID = 5; $0.opened.success = true
      $0.opened.persistentSessions = [8, 9, 8, 5]
    })
    let restored = try await ids()
    XCTAssertEqual(restored, [5, 8, 9])
    t.activateReconnect()
    XCTAssertFalse(t.pendingReconnect)
    let resumed = try await web.evaluateJavaScript(
      "Array.from(terms.values()).every(t=>!t.options.disableStdin && t.options.cursorBlink)")
    XCTAssertEqual(resumed as? Bool, true)
    try t.handle(.with { $0.opened.terminalID = 9; $0.opened.success = false })
    try t.handle(.with {
      $0.opened.terminalID = 8; $0.opened.success = true; $0.opened.replayTerminalOutput = true
    })
    func write(_ id: Int32, _ text: String) throws {
      try t.handle(.with { $0.data.terminalID = id; $0.data.data = Data(text.utf8) })
    }
    try write(5, "hit\r\nheader")
    try write(8, "中文HIT 中Hit\r\nsecond hit\r\ne\u{301}中tail")
    let dimensions = try await web.evaluateJavaScript("[terms.get(8).cols,terms.get(8).rows]")
    XCTAssertEqual(dimensions as? [Int], [Int(t.cols), Int(t.rows)])
    func findHit() async throws -> String {
      for _ in 0..<50 {
        let ready = try await web.evaluateJavaScript("readableOutput(activeId).text.includes('\\n')")
        if ready as? Bool == true { break }
        try await Task.sleep(for: .milliseconds(20))
      }
      let value = try await web.evaluateJavaScript("searchBuffer('hit',1); active.getSelection()")
      return try XCTUnwrap(value as? String)
    }
    let first = try await findHit()
    XCTAssertEqual(first, "hit")
    t.select(8)
    let second = try await findHit()
    XCTAssertEqual(second, "HIT")
    let again = try await findHit()
    XCTAssertEqual(again, "Hit")
    let third = try await findHit()
    XCTAssertEqual(third, "hit")
    let wrapped = try await findHit()
    XCTAssertEqual(wrapped, "HIT")
    for expected in ["hit", "Hit", "HIT"] {
      let previous = try await web.evaluateJavaScript("searchBuffer('hit',-1); active.getSelection()")
      XCTAssertEqual(previous as? String, expected)
    }
    t.select(5)
    _ = try await findHit()
    t.select(8)
    let afterSwitch = try await findHit()
    XCTAssertEqual(afterSwitch, "Hit")
    let wide = try await web.evaluateJavaScript("searchBuffer('中文',-1); active.getSelection()")
    XCTAssertEqual(wide as? String, "中文")
    let accent = try await web.evaluateJavaScript("searchBuffer('tail',1); active.getSelection()")
    XCTAssertEqual(accent as? String, "tail")
    let across = try await web.callAsyncJavaScript(
      """
      await new Promise(done=>active.write('\\r\\n'+'x'.repeat(active.cols-2)+'HiT 中文',done))
      searchBuffer('hit 中文',-1)
      return active.getSelection()
      """, arguments: [:], in: nil, contentWorld: .page)
    XCTAssertEqual(across as? String, "HiT 中文")
    let blink = try await web.evaluateJavaScript("active.options.cursorBlink")
    XCTAssertEqual(blink as? Bool, true)
    try t.handle(.with { $0.closed.terminalID = 8 })
    t.select(8)
    try write(8, "late output")
    let current = try await web.evaluateJavaScript("activeId")
    XCTAssertEqual(current as? Int, 5)
    let remaining = try await ids()
    XCTAssertEqual(remaining, [5])
    XCTAssertEqual(t.selected, 5)
    let text = try await web.evaluateJavaScript("readableOutput(5).text")
    XCTAssertEqual(text as? String, "hit\nheader")
    t.freeze()
    let frozen = try await web.evaluateJavaScript("active.options.disableStdin && !active.options.cursorBlink")
    XCTAssertEqual(frozen as? Bool, true)
  }

  @MainActor func testTerminalSidebarKeepsWebViewAndOutput() async throws {
    struct Host: View {
      let panel: Panel
      let terminal: Terminal
      var body: some View {
        ShellView(t: terminal, hide: {}, exit: {})
          .frame(width: panel.size.width, height: panel.size.height)
          .scaleEffect(panel.size.width > 420 ? 0.5 : 1)
      }
    }
    XCTAssertFalse(ShellView.compact(CGSize(width: 420, height: 229)))
    XCTAssertFalse(ShellView.compact(CGSize(width: 421, height: 230)))
    XCTAssertTrue(ShellView.compact(CGSize(width: 421, height: 229)))
    let t = Terminal()
    let panel = Panel()
    let window = UIWindow(
      windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    window.rootViewController = UIHostingController(rootView: Host(panel: panel, terminal: t))
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    for _ in 0..<80 {
      if let web = t.web, !web.isLoading, t.cols != 80 { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    let web = try XCTUnwrap(t.web)
    XCTAssertNotEqual(t.cols, 80)
    try t.handle(
      .with {
        $0.opened.terminalID = 1; $0.opened.success = true
      })
    try t.handle(
      .with {
        $0.data.terminalID = 1; $0.data.data = Data("terminal-26".utf8)
      })
    let originalFont = t.font
    defer { t.font = originalFont }
    t.create()
    try t.handle(.with { $0.opened.terminalID = 2; $0.opened.success = true })
    let focus = try await web.evaluateJavaScript("""
      (() => {
        const focused = () => document.activeElement === active.textarea
        show(1,true)
        const hardware = focused()
        show(2,false)
        const touch = focused()
        active.focus()
        const tapped = focused()
        show(2,false)
        return [hardware,touch,tapped,focused()]
      })()
      """)
    XCTAssertEqual(focus as? [Bool], [true, false, true, true])
    // Font metrics in the hidden tab must match the visible one on first display.
    for font in [24, 12, originalFont] {
      t.font = font
      for _ in 0..<60 {
        let applied = try await web.evaluateJavaScript("active.options.fontSize")
        if applied as? Int == font { break }
        try await Task.sleep(for: .milliseconds(25))
      }
      let visible = try await web.evaluateJavaScript("[active.options.fontSize,active.cols,active.rows]")
      let grid = try XCTUnwrap(visible as? [Int])
      XCTAssertEqual(grid.first, font)
      t.select(t.selected == 1 ? 2 : 1)
      let switched = try await web.evaluateJavaScript("[active.options.fontSize,active.cols,active.rows]")
      XCTAssertEqual(switched as? [Int], grid)
      for _ in 0..<40 {
        if [font, Int(t.cols), Int(t.rows)] == grid { break }
        try await Task.sleep(for: .milliseconds(25))
      }
      XCTAssertEqual([font, Int(t.cols), Int(t.rows)], grid)
    }
    t.select(1)
    let normal = t.cols
    panel.size = CGSize(width: 780, height: 190)
    for _ in 0..<40 {
      if web.bounds.width >= 578 && t.cols > normal { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertTrue(t.web === web)
    XCTAssertEqual(web.bounds.width, 580, accuracy: 2)
    XCTAssertGreaterThan(t.cols, normal)
    let wide = t.cols
    for _ in 0..<3 {
      for (size, expected) in [(CGSize(width: 350, height: 540), normal), (CGSize(width: 780, height: 190), wide)] {
        panel.size = size
        for _ in 0..<40 {
          if t.cols == expected { break }
          try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(t.cols, expected)
        XCTAssertTrue(t.web === web)
      }
    }
    let photo = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
      window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
    }
    let attachment = XCTAttachment(image: photo)
    attachment.name = "i-terminal-sidebar"
    attachment.lifetime = .keepAlways
    add(attachment)
    t.freeze()
    panel.size = CGSize(width: 350, height: 540)
    try await Task.sleep(for: .milliseconds(450))
    XCTAssertTrue(t.web === web)
    let text = try await web.evaluateJavaScript("readableOutput(1).text")
    XCTAssertTrue((text as? String)?.contains("terminal-26") == true)
    let readOnly = try await web.evaluateJavaScript("active.options.disableStdin")
    XCTAssertEqual(readOnly as? Bool, true)
  }
  @MainActor func testTunnelSurvivesClosingViewsAndReleasesListener() async throws {
    let account = try Account("https://127.0.0.1", ca: nil)
    let device = Device(id: "fixture", name: "Fixture", platform: "windows", arch: "x64",
      online: true, sharing: true)
    let windows = TunnelSessions { $0.ready = true }
    let group = windows.open(Session(account, device, .tunnel, false))
    defer { windows.finishAll() }
    let child = Session(account, device, .tunnel, false)
    child.peer.features.portForwardMux = true
    group.mappings = [child]
    try child.tunnel.start(child)
    let window = UIWindow(
      windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
    defer { window.isHidden = true }
    window.rootViewController = UIHostingController(rootView: SessionView(session: group, tunnels: windows))
    window.makeKeyAndVisible()
    for _ in 0..<60 {
      if child.tunnel.bound > 0 { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    let bound = child.tunnel.bound
    XCTAssertGreaterThan(bound, 0)
    let flow = SessionFlow(Session(account, device, .control, false), tunnels: windows)
    let tools = flow.tools
    tools.visible = .tunnel
    window.rootViewController = UIHostingController(rootView: FloatingTools(flow: flow, close: {}))
    try await Task.sleep(for: .milliseconds(300))
    tools.visible = nil
    try await Task.sleep(for: .milliseconds(200))
    tools.finish()
    window.rootViewController = UIViewController()
    try await Task.sleep(for: .milliseconds(200))
    let resumed = windows.open(Session(account, device, .tunnel, false))
    XCTAssertTrue(resumed === group)
    XCTAssertEqual(resumed.mappings.first?.tunnel.bound, bound)
    let local = NWConnection(host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: bound)), using: .tcp)
    local.start(queue: .global())
    defer { local.cancel() }
    for _ in 0..<60 {
      if !child.tunnel.channels.isEmpty { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertEqual(child.tunnel.channels.count, 1)
    windows.disconnect(group)
    XCTAssertTrue(group.closed && child.closed)
    XCTAssertTrue(child.tunnel.channels.isEmpty)
    XCTAssertNil(child.tunnel.listener)
    XCTAssertEqual(child.tunnel.bound, 0)
  }

  @MainActor func testNetworkActionsFitCompactPanelOnOneLine() throws {
    let s = Session(try Account("https://localhost", ca: nil),
      Device(id: "network", name: "Test", platform: "windows", arch: "x64", online: true, sharing: true),
      .control, false)
    defer { s.finish() }
    s.ready = true
    s.peer.meetdeskEmbeddedStream = true
    let menu = DesktopOptions(s: s, root: "网络状态", toggleRelay: {}, close: {})
    for retry in [false, true] {
      s.streamFailed = retry
      XCTAssertEqual(s.canRetryStream, retry)
      // The 300-point landscape panel has 16 points of margin and 12 of inset per side.
      for width: CGFloat in [244, 264] {
        let renderer = ImageRenderer(content: menu.networkActions.buttonStyle(.plain).frame(width: width))
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage)
        let w = image.width, h = image.height
        XCTAssertEqual(w, Int(width))
        XCTAssertEqual(h, 52)
        let mask = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
          bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        mask.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = try XCTUnwrap(mask.data).assumingMemoryBound(to: UInt8.self)
        let ink = (0..<(w * h)).filter { pixels[$0 * 4 + 3] > 64 }
        // All three labels stay in the middle band, with space to tap above and below.
        XCTAssertFalse(ink.isEmpty)
        XCTAssertTrue(ink.allSatisfy { (14..<38).contains($0 / w) })
        XCTAssertTrue(ink.contains { $0 % w < 24 })
        XCTAssertTrue(ink.contains { $0 % w > w - 24 })
      }
    }
  }

  @MainActor func testRateDraftSurvivesCompactLayout() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    let session = Session(try Account("https://localhost", ca: nil),
      Device(id: "rate", name: "Test", platform: "windows", arch: "x64", online: true, sharing: true),
      .control, false)
    defer { window.isHidden = true; session.finish() }
    func editor(_ wide: Bool) -> some View {
      DesktopOptions(s: session, root: "输入自定义码率", toggleRelay: {}, close: {}, rate: "14")
        .frame(width: wide ? 640 : 360, height: wide ? 140 : 360)
    }
    func find(_ view: UIView) -> UITextField? {
      if let field = view as? UITextField, field.accessibilityIdentifier == "desktop.bitrate" { return field }
      return view.subviews.lazy.compactMap { find($0) }.first
    }
    let controller = UIHostingController(rootView: editor(false))
    window.rootViewController = controller
    window.makeKeyAndVisible()
    try await Task.sleep(for: .milliseconds(450))
    let field = try XCTUnwrap(find(window))
    XCTAssertTrue(field.isFirstResponder)
    XCTAssertEqual(field.keyboardType, .decimalPad)
    XCTAssertEqual(field.text(in: try XCTUnwrap(field.selectedTextRange)), "14")
    field.insertText("0.5")
    for wide in [true, false] {
      controller.rootView = editor(wide)
      try await Task.sleep(for: .milliseconds(250))
      XCTAssertTrue(find(window) === field)
      XCTAssertTrue(field.isFirstResponder)
      XCTAssertTrue(try XCTUnwrap(field.selectedTextRange).isEmpty)
      XCTAssertEqual(field.text, "0.5")
    }
    XCTAssertEqual(session.customKbps, 0)
  }

  @MainActor func testDesktopChoiceScrollsToCurrentResolutionAndQuality() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    let session = Session(
      try Account("https://localhost", ca: nil),
      Device(id: "x", name: "x", platform: "windows", arch: "x64", online: true, sharing: true),
      .control, false)
    defer { session.finish(); window.isHidden = true }
    session.ready = true
    session.screen.width = 1920
    session.screen.height = 1080
    session.peer.displays = [session.screen]
    session.preset = try XCTUnwrap(Preset.all.last)
    let menu = DesktopOptions(s: session, root: "分辨率", toggleRelay: {}, close: {})
    XCTAssertEqual(menu.pageTitle, "分辨率")
    session.peer.resolutions.resolutions = (1...12).map { n in
      .with { $0.width = Int32(n * 128); $0.height = Int32(n * 72) }
    }
    XCTAssertEqual(menu.pageTitle, "分辨率 · 当前 1920 × 1080")
    session.peer.resolutions.resolutions.append(.with { $0.width = 1920; $0.height = 1080 })
    XCTAssertEqual(menu.pageTitle, "分辨率")
    func content(_ page: String) -> some View {
      DesktopOptions(s: session, root: page, toggleRelay: {}, close: {})
        .frame(width: 640, height: 300)
    }
    func list(_ view: UIView) -> UIScrollView? {
      if let scroll = view as? UIScrollView, scroll.contentSize.height > 450 { return scroll }
      return view.subviews.lazy.compactMap { list($0) }.first
    }
    let controller = UIHostingController(rootView: content("显示"))
    window.rootViewController = controller
    window.makeKeyAndVisible()
    for page in ["分辨率", "画质与帧率"] {
      try await Task.sleep(for: .milliseconds(200))
      controller.rootView = content(page)
      try await Task.sleep(for: .milliseconds(350))
      let scroll = try XCTUnwrap(list(window))
      XCTAssertEqual(scroll.bounds.maxY, scroll.contentSize.height, accuracy: 1, page)
      controller.rootView = content("显示")
      try await Task.sleep(for: .milliseconds(250))
      XCTAssertEqual(try XCTUnwrap(list(window)).bounds.minY, 0, accuracy: 1, page)
    }
  }

  @MainActor func testQualityDialogRevealsCurrentChoiceInCompactHeight() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    defer { window.isHidden = true }
    let options = ProfileSetting.quality.values
    for (name, last) in [(try XCTUnwrap(options.first), false), (try XCTUnwrap(options.last), true)] {
      let menu = Choices(setting: .quality, current: name, select: { _ in })
        .frame(width: 340, height: 240)
      window.rootViewController = UIHostingController(rootView: menu)
      window.makeKeyAndVisible()
      try await Task.sleep(for: .milliseconds(350))
      func findOptions(_ view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, scroll.contentSize.height >= 48 * CGFloat(options.count) {
          return scroll
        }
        for child in view.subviews {
          if let scroll = findOptions(child) { return scroll }
        }
        return nil
      }
      let scroll = try XCTUnwrap(findOptions(window))
      XCTAssertGreaterThanOrEqual(scroll.bounds.height, 48)
      XCTAssertLessThan(scroll.bounds.height, 240)
      if last {
        XCTAssertEqual(scroll.bounds.maxY, scroll.contentSize.height, accuracy: 1)
      } else {
        XCTAssertEqual(scroll.bounds.minY, 0, accuracy: 1)
      }
    }
  }

  func testOrderAndPresets() {
    XCTAssertEqual(ProfileSetting.quality.values, Preset.all.map(\.title))
    XCTAssertEqual(ProfileSetting.decoder.values, ["自动选择", "软件解码"])
    XCTAssertEqual(ProfileSetting.keyboard.values, ["未开启", "已开启"])
    XCTAssertEqual(
      Tool.order("wake,wake,invalid,terminal"),
      [.terminal, .files, .view, .tunnel, .restart, .shutdown])
    XCTAssertEqual(Preset.all.map(\.id), [10, 15, 20, 30, 60, 90, 120, 144, 165, 180, 240, 0])
  }
}
