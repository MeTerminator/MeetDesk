private final class FixtureHover: UIHoverGestureRecognizer {
  var point = CGPoint.zero
  override func location(in view: UIView?) -> CGPoint { point }
}

extension Integration {
  @MainActor func testKernelSwitch() async throws {
    guard let path = ProcessInfo.processInfo.environment["MD_PATTERN_FILE"] else {
      throw XCTSkip("No local synthetic Sunshine fixture")
    }
    try Data().write(to: URL(fileURLWithPath: path + ".ready"))
    for _ in 0..<500 where !FileManager.default.fileExists(atPath: path) {
      try await Task.sleep(for: .milliseconds(20))
    }
    let port = try JSONDecoder().decode(UInt16.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    let control = FileManager.default.fileExists(atPath: path + ".pointer")
    let s = Session(try Account("https://localhost", ca: nil),
      Device(id: "fixture", name: "pattern", platform: "macOS", arch: "arm64", online: true,
        sharing: true), control ? .control : .view, false)
    defer { s.finish() }
    s.preferStream = false
    s.ready = true
    s.peer.meetdeskEmbeddedStream = true
    s.peer.meetdeskTouchSupported = control
    let rates = FileManager.default.fileExists(atPath: path + ".rates")
    s.peer.meetdeskLiveDisplay = rates
    if rates { s.preset = Preset.get(60) }
    s.screen.width = 1280
    s.screen.height = 720
    s.pictureTiming.begin(at: ProcessInfo.processInfo.systemUptime)
    try s.wire.connect("127.0.0.1", port, .shared, seconds: 60)
    // Start at the post-login control channel. Keep the session reader running
    // across switches, including the Swift Moonlight relay and RustDesk VP9 frames.
    let reader = Task {
      do {
        while !s.closed { try await s.receive(s.wire.message()) }
      } catch {
        if !s.closed { s.finish(error.localizedDescription) }
      }
    }
    defer { reader.cancel() }
    func waitFor(_ condition: () -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(12)
      while !condition() {
        guard !s.closed, !s.streamFailed, ContinuousClock.now < deadline else {
          throw Failure(s.failure ?? "Switch failed: " + s.streamIssue)
        }
        try await Task.sleep(for: .milliseconds(5))
      }
    }
    try await waitFor { s.image != nil }
    s.wire.connected()
    XCTAssertTrue(s.pictureTiming.first?.contains("RustDesk") == true)
    let controller = GCController.withExtendedGamepad()
    let pad = try XCTUnwrap(controller.extendedGamepad)
    let canvas = RemoteInput.Surface()
    if control {
      canvas.bounds = CGRect(x: 0, y: 0, width: 640, height: 1280)
      let image = try XCTUnwrap(s.image)
      canvas.picture = Viewport.fit(CGSize(width: image.width, height: image.height), in: canvas.bounds.size)
      XCTAssertEqual(canvas.rect, CGRect(x: 0, y: 460, width: 640, height: 360))
      canvas.s = s
      canvas.trackpad = true
      s.surface = canvas
      s.updateControllers([pad])
    }
    var moves: UInt32 = 0
    var handshake: SunshineHandshake?
    var results = [String]()
    let cycles = try JSONDecoder().decode(Int.self, from: Data(contentsOf: URL(fileURLWithPath: path + ".cycles")))
    for i in 0..<cycles {
      for sunshine in [true, false] {
        let retired = { [weak decoder = sunshine ? s.video : nil] in decoder == nil }
        let before = s.image
        let start = ProcessInfo.processInfo.systemUptime
        s.selectKernel(sunshine)
        try await waitFor { s.streaming == sunshine && s.image != nil && s.image !== before }
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
        let kernel = sunshine ? "Sunshine" : "RustDesk"
        let line = try XCTUnwrap(s.pictureTiming.change)
        let ms = try XCTUnwrap(Int(line.split(separator: " ").dropLast().last ?? ""))
        XCTAssertTrue(line.contains(kernel))
        XCTAssertTrue(s.diagnostics(at: ProcessInfo.processInfo.systemUptime).contains(line))
        XCTAssertLessThanOrEqual(ms, elapsed + 1)
        XCTAssertEqual(s.image?.width, 1280)
        XCTAssertEqual(s.image?.height, 720)
        XCTAssertEqual(s.round, 1)
        if sunshine {
          try await waitFor(retired)
          let current = try XCTUnwrap(s.moon?.handshake)
          if let handshake { XCTAssertTrue(handshake === current) }
          handshake = current
          XCTAssertTrue(s.metrics.path == "Sunshine" && !s.metrics.codec.isEmpty)
          if control {
            XCTAssertTrue(s.supportsNativeTouch)
            canvas.trackpad = false
            let from = CGPoint(x: 160, y: 730), to = CGPoint(x: 480, y: 550)
            canvas.begin(from)
            canvas.stroke(to)
            canvas.finishStroke(to)
            canvas.begin(from)
            canvas.beginPair([from, to], fresh: false)
            canvas.finishStroke(from)
            canvas.trackpad = true
            var contacts = NativeContacts<Int>()
            for (kind, finger) in [(1, 1), (1, 2), (4, 1), (2, 2), (1, 3)] {
              let id = try XCTUnwrap(contacts.id(for: finger, kind: UInt8(kind)))
              mdTouch(UInt8(kind), id, finger == 2 ? 0.75 : 0.25, finger == 2 ? 0.25 : 0.75, 0.5)
            }
            XCTAssertTrue(contacts.cancel())
            mdTouch(7, 0, 0, 0, 0)
            try await waitFor { s.delay == UInt32(101 + i) }
            XCTAssertTrue(s.moon?.canForward == true)
            pad.buttonA.setValue(1)
            pad.leftTrigger.setValue(0.5)
            pad.rightTrigger.setValue(0.25)
            pad.leftThumbstick.setValueForXAxis(1, yAxis: -1)
            pad.rightThumbstick.setValueForXAxis(-0.5, yAxis: 0.5)
            s.updateControllers([pad])
            let callback = try XCTUnwrap(pad.valueChangedHandler)
            // Prepare one complete release report without emitting intermediate axis changes.
            pad.valueChangedHandler = nil
            pad.buttonA.setValue(0)
            pad.leftTrigger.setValue(0)
            pad.rightTrigger.setValue(0)
            pad.leftThumbstick.setValueForXAxis(0, yAxis: 0)
            pad.rightThumbstick.setValueForXAxis(0, yAxis: 0)
            pad.valueChangedHandler = callback
            callback(pad, pad.buttonA)
            try await waitFor { s.delay == UInt32(151 + i) }
            s.updateControllers([])
            s.updateControllers([pad])
            s.updateControllers([])
            try await waitFor { s.delay == UInt32(201 + i) }
          }
          let stalled = i == 0 && FileManager.default.fileExists(atPath: path + ".stall")
          if stalled {
            try await waitFor {
              s.diagnostics(at: ProcessInfo.processInfo.systemUptime).contains("画面中断 · 已请求关键帧")
            }
            try await waitFor { s.delay == 301 }
          }
          let first = s.image
          try await waitFor { s.image !== first }
          let report = s.diagnostics(at: ProcessInfo.processInfo.systemUptime)
          XCTAssertFalse(report.contains("画面中断"))
          XCTAssertEqual(report.contains("画面已恢复 · 本次串流共恢复 1 次"), stalled)
        } else {
          XCTAssertEqual(s.metrics.codec, "VP9")
          XCTAssertTrue(s.pausedStream?.handshake === handshake)
          XCTAssertNil(s.moon)
        }
        if rates && i == 0 {
          if sunshine {
            s.setVideoRate(8000)
            try await waitFor { s.delay == 501 }
            s.selectPreset(Preset.get(20))
            try await waitFor { s.delay == 502 && s.image?.width == 960 && s.image?.height == 540 }
            s.setVideoRate(8000)
            try await waitFor { s.delay == 503 }
            s.selectPreset(Preset.get(30))
            try await waitFor { s.delay == 504 && s.image?.width == 1280 && s.image?.height == 720 }
            s.coverVideo(true)
            try await waitFor { s.delay == 505 }
            s.coverVideo(false)
            try await waitFor { s.delay == 506 }
          } else {
            s.setVideoRate(12000)
            try await waitFor { s.delay == 507 }
          }
        }
        if control {
          for (from, to) in [(CGPoint(x: 240, y: 100), CGPoint(x: 400, y: 100)),
            (CGPoint(x: 400, y: 1180), CGPoint(x: 240, y: 1180))]
          {
            XCTAssertFalse(canvas.rect.contains(from) || canvas.rect.contains(to))
            canvas.begin(from)
            canvas.stroke(to)
            canvas.finishStroke(to)
            moves += 1
            try await waitFor { s.delay == moves }
          }
        }
        results.append("Switch \(i + 1) \(kernel) submitted \(ms) ms, observed \(elapsed) ms")
      }
    }
    if control {
      canvas.releaseAll()
      canvas.trackpad = false
      // A legacy peer must receive neither mouse emulation nor unknown touch packets.
      s.peer.meetdeskTouchSupported = false
      let legacy = CGPoint(x: 320, y: 640)
      canvas.begin(legacy)
      canvas.finishStroke(legacy)
      s.peer.meetdeskTouchSupported = true
      let origin = CGPoint(x: 160, y: 730), target = CGPoint(x: 480, y: 550)
      canvas.begin(origin)
      canvas.stroke(target)
      canvas.finishStroke(target)
      canvas.begin(origin)
      canvas.beginPair([origin, target], fresh: false)
      canvas.finishStroke(origin)
      let mini = RemoteInput.Surface()
      mini.s = s
      mini.small = true
      mini.trackpad = true
      mini.begin(.zero)
      mini.finishStroke(.zero)
      for x: CGFloat in [160, 480] {
        let point = CGPoint(x: x, y: 640)
        canvas.begin(point)
        canvas.finishStroke(point)
        if x == 160 { try await Task.sleep(for: .milliseconds(500)) }
      }
      try await waitFor { s.delay == 401 }
      // Moving a hardware pointer during the pad's double-tap window must
      // not deliver a delayed click at the new pointer position.
      mini.begin(.zero)
      mini.finishStroke(.zero)
      let hover = FixtureHover()
      hover.point = CGPoint(x: 160, y: 640)
      canvas.hover(hover)
      try await Task.sleep(for: .milliseconds(500))
      hover.point.x = 480
      canvas.hover(hover)
      try await waitFor { s.delay == 403 }
      withExtendedLifetime(mini) {}

      canvas.trackpad = true
      let center = CGPoint(x: 320, y: 640)
      canvas.transform(center, center, 2)
      XCTAssertEqual(canvas.rect.width, 1280, accuracy: 0.01)
      let from = CGPoint(x: 400, y: 1180), to = CGPoint(x: 240, y: 1180)
      XCTAssertFalse(canvas.rect.contains(from))
      canvas.begin(from, timestamp: 1)
      canvas.finishStroke(from, timestamp: 1.04)
      canvas.begin(from, timestamp: 1.13)
      canvas.stroke(to)
      XCTAssertTrue(canvas.buttonHeld)
      canvas.finishStroke(to, timestamp: 1.25)
      XCTAssertFalse(canvas.buttonHeld)
      try await waitFor { s.delay == 402 }
    }
    try results.joined(separator: "\n").write(toFile: path + ".results", atomically: true, encoding: .utf8)
  }
}
