extension Integration {
  @MainActor func testPatternStream() async throws {
    guard let path = ProcessInfo.processInfo.environment["MD_PATTERN_FILE"] else {
      throw XCTSkip("No local synthetic Sunshine fixture")
    }
    try Data().write(to: URL(fileURLWithPath: path + ".ready"))
    for _ in 0..<500 {
      if FileManager.default.fileExists(atPath: path) { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    struct Fixture: Decodable {
      let port: UInt32
      let token: String
      let certificate: String
    }
    let config = try JSONDecoder().decode(
      Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    let offer = Hbb_MeetdeskStreamOffer.with {
      $0.id = 1
      $0.port = config.port
      $0.token = config.token
      $0.certificate = config.certificate
    }
    let s = Session(
      try Account("https://localhost", ca: nil),
      Device(
        id: "fixture", name: "pattern", platform: "macOS", arch: "arm64", online: true,
        sharing: true), .view, false)
    defer { s.finish() }
    s.screen.width = 1280
    s.screen.height = 720
    var saved: SunshineHandshake?
    for i in 0..<4 {
      let m = try Moonlight(s, offer, reusing: saved)
      s.moon = m
      s.armStreamDeadline(resume: i != 0, timeout: .seconds(5))
      let start = ProcessInfo.processInfo.systemUptime
      m.task = Task {
        do { try await m.launch() } catch is CancellationError {} catch {
          print("PATTERN error", error.localizedDescription)
          m.stop()
        }
      }
      while !s.streaming && !m.stopped && ProcessInfo.processInfo.systemUptime - start < 12 {
        try await Task.sleep(for: .milliseconds(5))
      }
      let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
      let image = try XCTUnwrap(s.image)
      print("PATTERN first", i, ms, image.width, image.height, s.streamColor)
      XCTAssertTrue(s.streaming)
      XCTAssertEqual(image.width, 1280)
      XCTAssertEqual(image.height, 720)
      if i == 0 {
        try Data().write(to: URL(fileURLWithPath: path + ".resize"))
        for _ in 0..<400 where s.image?.width != 640 {
          try await Task.sleep(for: .milliseconds(10))
        }
        print("PATTERN resize", s.image?.width ?? 0, s.image?.height ?? 0)
        XCTAssertEqual(s.image?.width, 640)
        XCTAssertEqual(s.image?.height, 360)
      }
      XCTAssertNil(s.streamDeadline)
      try await Task.sleep(for: .seconds(1))
      print("PATTERN frames", m.frameSummary)
      XCTAssertTrue(s.streaming)
      XCTAssertFalse(image === s.image)
      if i == 3 {
        let begin = ProcessInfo.processInfo.systemUptime
        try Data().write(to: URL(fileURLWithPath: path + ".disconnect"))
        for _ in 0..<1800 where !m.stopped { try await Task.sleep(for: .milliseconds(10)) }
        print(
          "PATTERN disconnect", m.stopped, s.streaming,
          Int((ProcessInfo.processInfo.systemUptime - begin) * 1000))
        XCTAssertTrue(m.stopped)
        XCTAssertFalse(s.streaming)
        XCTAssertNil(s.moon)
        break
      }
      saved = m.takeHandshake()
      s.stopStream()
      s.image = nil
      if i == 0 {
        // The current parent pauses the helper on the active-to-zero transition.
        try Data().write(to: URL(fileURLWithPath: path + ".pause"))
        for _ in 0..<300 where !FileManager.default.fileExists(atPath: path + ".paused") {
          try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + ".paused"))
      } else if i == 1 {
        // Resume while the old worker is still tearing down.
        try Data().write(to: URL(fileURLWithPath: path + ".quick"))
        for _ in 0..<1000 where FileManager.default.fileExists(atPath: path + ".quick") {
          try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".quick"))
      } else {
        // Legacy parents close the relay without delivering any disconnect.
        try await Task.sleep(for: .milliseconds(850))
      }
    }
  }
}
