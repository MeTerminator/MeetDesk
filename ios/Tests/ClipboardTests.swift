import Network
import UIKit
import XCTest
import os

@testable import MeetDesk

@MainActor private final class TestBoard: TextPasteboard {
  var changeCount = 0
  var string: String? { didSet { changeCount += 1 } }
}

@MainActor final class ClipboardTests: XCTestCase {
  private func makeSession(_ board: TestBoard, mode: Mode = .control) throws -> Session {
    let session = Session(
      try Account("https://localhost", ca: nil),
      Device(
        id: "fixture", name: "fixture", platform: "windows", arch: "x64", online: true,
        sharing: true),
      mode, false)
    session.clipSync = ClipboardSync(source: board)
    session.ready = true
    return session
  }

  func testIsolatedSystemPasteboard() {
    let board = UIPasteboard.withUniqueName()
    defer { UIPasteboard.remove(withName: board.name) }
    board.string = "before"
    let sync = ClipboardSync(source: board)
    sync.reset(active: true)
    XCTAssertNil(sync.localChange())
    let local = "本机 🧪\nLine 2"
    board.string = local
    XCTAssertEqual(sync.localChange()?.content, Data(local.utf8))
    let remote = "远端 ✅"
    sync.receive(.with { $0.content = Data(remote.utf8) })
    XCTAssertEqual(board.string, remote)
    XCTAssertNil(sync.localChange())
  }

  func testAndroidTextLimitAndEchoSuppression() {
    let board = TestBoard()
    let sync = ClipboardSync(source: board)
    board.string = "not opted in"
    sync.reset(active: true)
    XCTAssertNil(sync.localChange())
    let text = String(repeating: "中", count: 1_048_574) + "🧪"
    board.string = text
    XCTAssertEqual(sync.localChange()?.content, Data(text.utf8))
    board.string = text
    XCTAssertNil(sync.localChange())
    board.string = text + "x"
    XCTAssertNil(sync.localChange())
    board.string = "ok"
    XCTAssertEqual(sync.localChange()?.content, Data("ok".utf8))
    let before = board.changeCount
    sync.receive(.with { $0.content = Data("ok".utf8) })
    XCTAssertEqual(board.changeCount, before)
  }

  func testInvalidRemoteClipsAndCompressedText() async throws {
    let board = TestBoard()
    let s = try makeSession(board)
    defer { s.finish() }
    s.clipboard = true
    let invalid: [Hbb_Clipboard] = [
      .with { $0.content = Data([255]) },
      .with {
        $0.content = Data([1, 2])
        $0.compress = true
      },
      .with { $0.content = Data(count: 4_194_305) },
      .with {
        $0.format = .html
        $0.content = Data("html".utf8)
      },
    ]
    for clip in invalid {
      try await s.handle(.with { $0.clipboard = clip })
    }
    XCTAssertEqual(board.changeCount, 0)
    let compressed = try XCTUnwrap(Data(base64Encoded: "KLUv/QRYeQAA6L+c56uv5rWL6K+V4pyFcoqk8g=="))
    let valid = Hbb_Clipboard.with {
      $0.content = compressed
      $0.compress = true
    }
    try await s.handle(.with { $0.multiClipboards.clipboards = [invalid[3], valid] })
    XCTAssertEqual(board.string, "远端测试✅")
    try await s.handle(.with { $0.clipboard = valid })
    XCTAssertEqual(board.changeCount, 1)
    s.pasteChanged()
    XCTAssertNil(s.writer)
    XCTAssertFalse(s.closed)
  }

  func testPauseAndResumeWithoutReplayingPrivateCopies() async throws {
    let board = TestBoard()
    let s = try makeSession(board)
    s.clipboard = true
    defer { s.finish() }
    for flag in 0..<3 {
      func pause(_ value: Bool) {
        switch flag {
        case 0: s.setForeground(!value)
        case 1: s.setPictureMode(value)
        default: s.inputAllowed = !value
        }
      }
      pause(true)
      board.string = "paused"
      s.pasteChanged()
      try await s.handle(.with { $0.clipboard.content = Data("remote".utf8) })
      XCTAssertEqual(board.string, "paused")
      pause(false)
      XCTAssertTrue(s.canSyncClipboard)
      s.pasteChanged()
      XCTAssertNil(s.writer)
    }
    s.finish()
    XCTAssertFalse(s.clipboard)
    XCTAssertFalse(s.replacement().clipboard)
    for mode in Mode.allCases where mode != .control {
      let other = try makeSession(board, mode: mode)
      other.toggleClipboard()
      XCTAssertFalse(other.clipboard)
      XCTAssertNil(other.writer)
      other.finish()
    }
  }

  private func withLoopback(
    _ s: Session, test: (NWConnection, (Hbb_Message) async throws -> Void) async throws -> Void
  ) async throws {
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: params)
    let ready = expectation(description: "loopback listener ready")
    let connected = expectation(description: "local text test endpoint")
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
      let done = expectation(description: "matching wire packet")
      connection.receive(minimumIncompleteLength: bytes.count, maximumLength: bytes.count) {
        data, _, _, _ in
        XCTAssertEqual(data, bytes)
        done.fulfill()
      }
      await fulfillment(of: [done], timeout: 2)
    }
    try await test(connection, receive)
  }

  func testTCPRelayFrameBurst() async throws {
    let s = try makeSession(TestBoard())
    try await withLoopback(s) { connection, _ in
      // Interleave short control packets, relay video fragments and empty keepalives.
      let frames = (0..<1024).map { index in
        Data(repeating: UInt8(truncatingIfNeeded: index), count: index % 8 == 0 ? 19 : 1400)
      }
      var burst = Data()
      for (index, frame) in frames.enumerated() {
        if index % 16 == 0 { burst.append(Wire.frame(Data())) }
        burst.append(Wire.frame(frame))
      }
      let start = ContinuousClock.now
      connection.send(content: burst, completion: .contentProcessed { XCTAssertNil($0) })
      for expected in frames {
        let decoded = try await s.wire.read()
        XCTAssertEqual(decoded, expected)
        XCTAssertEqual(decoded.startIndex, 0)
      }
      print("TCP relay 1024 frames", ContinuousClock.now - start)
    }
  }

  func testTCPSplitHeaderAndEarlyEOF() async throws {
    let s = try makeSession(TestBoard())
    try await withLoopback(s) { connection, _ in
      let frames = [63, 64, 16383, 16384, 4194304].map {
        Data(repeating: UInt8(truncatingIfNeeded: $0 + 1), count: $0)
      }
      let sender = Task {
        for frame in frames {
          let packet = Wire.frame(frame)
          let header = Int(packet[0] & 3) + 1
          for byte in packet.prefix(header + 1) {
            connection.send(content: Data([byte]), completion: .idempotent)
            try await Task.sleep(for: .milliseconds(3))
          }
          connection.send(content: packet.dropFirst(header + 1), completion: .idempotent)
        }
        connection.send(content: Data([12, 1, 2]), contentContext: .finalMessage,
          completion: .idempotent)
      }
      defer { sender.cancel() }
      for expected in frames {
        let decoded = try await s.wire.read()
        XCTAssertEqual(decoded.count, expected.count)
        XCTAssertTrue(decoded == expected)
      }
      try await sender.value
      do {
        _ = try await s.wire.read()
        XCTFail("Incomplete body returned as a frame")
      } catch { XCTAssertFalse(s.closed) }
    }
  }

  func testTCPOversizedFrame() async throws {
    let s = try makeSession(TestBoard())
    try await withLoopback(s) { connection, _ in
      // A four-byte little-endian length prefix for 16 MiB + 1.
      connection.send(content: Data([7, 0, 0, 4]), completion: .idempotent)
      do {
        _ = try await s.wire.read()
        XCTFail("Accepted an oversized frame")
      } catch { XCTAssertEqual(error.localizedDescription, "数据帧过大") }
    }
  }

  func testTerminalGridChangesAreScopedToProcess() async throws {
    let s = try makeSession(TestBoard(), mode: .terminal)
    try await withLoopback(s) { _, receive in
      let t = s.terminal
      t.owner = s
      t.resize(1, columns: 80, lines: 24, initial: true)
      for id in [Int32(1), 2] {
        try await receive(.with {
          $0.terminalAction.open.terminalID = id
          $0.terminalAction.open.cols = 80
          $0.terminalAction.open.rows = 24
        })
        try t.handle(.with {
          $0.opened.terminalID = id
          $0.opened.success = true
          if id == 1 { $0.opened.persistentSessions = [2] }
        })
      }
      t.resize(1, columns: 80, lines: 24, initial: false)
      for id in [Int32(1), 2] {
        t.select(id)
        if id == 2 { t.resize(1, columns: 100, lines: 30, initial: false) }
        for _ in 0..<2 { t.resize(id, columns: 90, lines: 25, initial: false) }
        try await receive(.with {
          $0.terminalAction.resize.terminalID = id
          $0.terminalAction.resize.cols = 90
          $0.terminalAction.resize.rows = 25
        })
      }
      t.select(1)
      t.resize(1, columns: 90, lines: 25, initial: false)
      t.input("ok")
      try await receive(.with {
        $0.terminalAction.data.terminalID = 1
        $0.terminalAction.data.data = Data("ok".utf8)
      })
    }
  }

  func testQueuedInputStaysWithOriginalLiveTerminal() async throws {
    let s = try makeSession(TestBoard(), mode: .terminal)
    try await withLoopback(s) { _, receive in
      let t = s.terminal
      t.owner = s
      t.ids = [1, 2]
      t.active = [1, 2]
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      s.writer = gate
      t.input("original")
      t.select(2)
      t.input("current")
      gate.cancel()
      for (id, text) in [(Int32(1), "original"), (Int32(2), "current")] {
        try await receive(.with {
          $0.terminalAction.data.terminalID = id
          $0.terminalAction.data.data = Data(text.utf8)
        })
      }
    }
  }

  func testQueuedTerminalActionsExpireWithProcess() async throws {
    let s = try makeSession(TestBoard(), mode: .terminal)
    try await withLoopback(s) { _, receive in
      let t = s.terminal
      t.owner = s
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      defer { gate.cancel() }
      s.writer = gate
      t.resize(1, columns: 80, lines: 24, initial: true)
      try t.handle(.with { $0.opened.terminalID = 1; $0.opened.success = true })
      t.input("expired")
      t.resize(1, columns: 90, lines: 25, initial: false)
      t.endProcess(1)
      try t.handle(.with { $0.closed.terminalID = 1 })
      XCTAssertTrue(t.ids.isEmpty)
      t.create()
      gate.cancel()
      try await receive(.with {
        $0.terminalAction.open.terminalID = 2
        $0.terminalAction.open.cols = 90
        $0.terminalAction.open.rows = 25
      })
    }
  }

  func testAndroidClipboardOptOutWhileInputIsPaused() async throws {
    let board = TestBoard()
    let s = try makeSession(board)
    s.peer.platform = "Android"
    func permission(_ enabled: Bool) async throws {
      try await s.handle(.with {
        $0.misc.permissionInfo.permission = .keyboard
        $0.misc.permissionInfo.enabled = enabled
      })
    }
    try await withLoopback(s) { _, receive in
      s.toggleClipboard()
      try await receive(.with { $0.misc.option.disableClipboard = .no })
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      defer { gate.cancel() }
      s.writer = gate
      board.string = "queued"
      s.pasteChanged()
      s.configure()
      var paused = s.options()
      paused.disableClipboard = .yes
      try await permission(false)
      XCTAssertTrue(s.canConfigureClipboard)
      XCTAssertFalse(s.canSyncClipboard)
      XCTAssertEqual(s.options(), paused)
      gate.cancel()
      try await receive(.with { $0.misc.option = paused })
      try await receive(.with { $0.misc.option.disableClipboard = .yes })
      s.toggleClipboard()
      XCTAssertFalse(s.clipboard)
      try await permission(true)
      board.string = "still private"
      s.pasteChanged()
      try await permission(false)
      s.toggleClipboard()
      XCTAssertTrue(s.clipboard)
      XCTAssertFalse(s.canSyncClipboard)
      board.string = "paused"
      s.pasteChanged()
      try await s.handle(.with { $0.clipboard.content = Data("ignored".utf8) })
      XCTAssertEqual(board.string, "paused")
      try await permission(true)
      try await receive(.with { $0.misc.option.disableClipboard = .no })
      s.pasteChanged()
      board.string = "after"
      s.pasteChanged()
      try await receive(.with { $0.clipboard.content = Data("after".utf8) })
    }
  }

  func testHostInputErrorIsVisibleAndKeepsLastConfirmedState() async throws {
    let s = try makeSession(TestBoard())
    defer { s.finish() }
    try await s.handle(.with { $0.misc.backNotification.blockInputState = .blkOnSucceeded })
    XCTAssertTrue(s.blocked)
    try await s.handle(.with { $0.misc.backNotification.blockInputState = .blkOffFailed })
    XCTAssertTrue(s.blocked)
    XCTAssertEqual(s.hostControls.error, "被控端未能更改本地输入状态")
    try await s.handle(.with { $0.misc.backNotification.blockInputState = .blkOffSucceeded })
    XCTAssertFalse(s.blocked)
  }

  func testClipboardWireAndQueuedCancellation() async throws {
    let board = TestBoard()
    board.string = "private"
    let s = try makeSession(board)
    try await withLoopback(s) { connection, receive in
      s.toggleClipboard()
      try await receive(.with { $0.misc.option.disableClipboard = .no })
      s.pasteChanged()
      board.string = "测试🧪"
      s.pasteChanged()
      try await receive(.with { $0.clipboard.content = Data("测试🧪".utf8) })
      let reply = Hbb_Message.with { $0.clipboard.content = Data("host".utf8) }
      connection.send(content: Wire.frame(try reply.serializedData()), completion: .idempotent)
      try await s.handle(s.wire.message())
      XCTAssertEqual(board.string, "host")
      s.pasteChanged()
      board.string = "canceled"
      s.pasteChanged()
      s.toggleClipboard()
      try await receive(.with { $0.misc.option.disableClipboard = .yes })
      s.toggleClipboard()
      try await receive(.with { $0.misc.option.disableClipboard = .no })
      board.string = "next"
      s.pasteChanged()
      try await receive(.with { $0.clipboard.content = Data("next".utf8) })
      XCTAssertFalse(s.closed)
    }
  }

  func testQueuedWindowsRequestsCannotOutliveCancellationOrSuspension() async throws {
    let s = try makeSession(TestBoard())
    s.peer.meetdeskStartMenuSupported = true
    let app = WindowsApp(id: String(repeating: "a", count: 64), name: "Demo")
    try await withLoopback(s) { _, receive in
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      defer { gate.cancel() }
      s.writer = gate
      s.requestApps()
      s.cancelAppRequest()
      s.requestApps(app, quickLaunch: true)
      s.setForeground(false)
      XCTAssertEqual(s.hostControls.notice, "远控已暂停，未启动 Demo")
      XCTAssertNil(s.appTimeout)
      s.setForeground(true)
      s.requestApps(app)
      s.menu.timeout()
      s.completeAppRequest()
      s.requestApps(app)
      s.inputAllowed = false
      s.inputAllowed = true
      XCTAssertEqual(s.menu.state, .failed("远控已暂停，未启动 Demo"))
      s.requestApps()
      gate.cancel()
      try await receive(.with { $0.misc.meetdeskStartMenuRequest = "list" })
      try await s.handle(.with { $0.misc.meetdeskStartMenuReply = #"{"apps":[]}"# })
      s.requestApps(app)
      try await receive(.with { $0.misc.meetdeskStartMenuRequest = app.id })
      s.setForeground(false)
      try await s.handle(.with { $0.misc.meetdeskStartMenuReply = #"{"launched":true}"# })
      XCTAssertEqual(s.menu.state, .launched)
    }
  }

  func testDesktopPowerChecksTargetAndRevocationBeforeWriting() async throws {
    let s = try makeSession(TestBoard())
    let restart = Hbb_Message.with { $0.misc.restartRemoteDevice = true }
    let shutdown = Hbb_Message.with { $0.misc.meetdeskShutdown = true }
    let refresh = Hbb_Message.with { $0.misc.refreshVideo = true }
    try await withLoopback(s) { _, receive in
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      defer { gate.cancel() }
      s.writer = gate
      s.peer.platform = "Windows"
      s.peer.meetdeskShutdownSupported = true
      s.post(restart)
      s.post(shutdown)
      s.inputAllowed = false
      s.post(restart)
      s.inputAllowed = true
      s.peer.platform = ""
      s.post(restart)
      s.peer.platform = "Android"
      s.post(shutdown)
      s.peer.platform = "Windows"
      s.post(shutdown)
      s.peer.meetdeskShutdownSupported = false
      s.post(shutdown)
      s.post(refresh)
      gate.cancel()
      try await receive(refresh)
      s.post(restart)
      try await receive(restart)
      s.peer.meetdeskShutdownSupported = true
      s.post(shutdown)
      try await receive(shutdown)
      s.inputAllowed = false
      s.deviceCommand = .power
      s.post(restart)
      try await receive(restart)
    }
  }

  func testRevokedInputDoesNotReplayOnReenable() async throws {
    let s = try makeSession(TestBoard())
    s.peer.platform = "Android"
    try await withLoopback(s) { _, receive in
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      defer { gate.cancel() }
      s.writer = gate
      s.sendText("old")
      s.post(.with { $0.mouseEvent.mask = 9 })
      s.post(.with { $0.mouseEvent.mask = 10 })
      s.post(.with { $0.mouseEvent.mask = 5; $0.mouseEvent.x = 30 })
      s.post(.with { $0.pointerDeviceEvent = .init() })
      var change = Hbb_Message.with { $0.misc.permissionInfo.permission = .keyboard }
      try await s.handle(change)
      XCTAssertFalse(s.acceptsInput)
      s.sendText("denied")
      let refresh = Hbb_Message.with { $0.misc.refreshVideo = true }
      s.post(refresh)
      change.misc.permissionInfo.enabled = true
      try await s.handle(change)
      XCTAssertTrue(s.acceptsInput)
      s.sendText("new")
      gate.cancel()
      try await receive(refresh)
      try await receive(.with { $0.keyEvent.seq = "new"; $0.keyEvent.press = true })
    }
  }

  func testBackloggedAbsoluteMovesRespectInputBoundaries() async throws {
    let s = try makeSession(TestBoard())
    try await withLoopback(s) { _, receive in
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      defer { gate.cancel() }
      s.writer = gate
      func mouse(_ x: Int32, _ mask: Int32 = 0) -> Hbb_Message {
        .with { $0.mouseEvent.x = x; $0.mouseEvent.mask = mask }
      }
      for x in 1...500 { s.post(mouse(Int32(x))) }
      let first = s.writer
      s.post(mouse(501))
      XCTAssertEqual(first, s.writer)
      let barrier = Hbb_Message.with { $0.misc.meetdeskEmbeddedActive = 0 }
      let packets = [mouse(501, 9), mouse(502), mouse(503), mouse(504, 10),
        mouse(505), barrier, mouse(506), mouse(1, 5), mouse(2, 5), mouse(3, 4),
        mouse(4, 4), mouse(507), Hbb_Message.with { $0.keyEvent.press = true; $0.keyEvent.chr = 97 },
        mouse(508)]
      for packet in packets { s.post(packet) }
      gate.cancel()
      try await receive(mouse(501))
      for packet in packets { try await receive(packet) }
      await s.writer?.value
      s.post(mouse(509))
      try await receive(mouse(509))
    }
  }

  func testTrackpadRepositionsBeforeClicksAndDrag() async throws {
    let s = try makeSession(TestBoard())
    s.screen.x = -1000
    s.screen.width = 1001
    s.screen.height = 501
    let canvas = RemoteInput.Surface()
    let mini = RemoteInput.Surface()
    s.surface = canvas
    canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
    canvas.picture = CGSize(width: 400, height: 200)
    mini.small = true
    let p = CGPoint(x: 20, y: 30)
    let end = CGPoint(x: 60, y: 30)
    try await withLoopback(s) { _, receive in
      func expect(_ masks: [Int32], x: Int32 = -750, ctrl: Bool = false) async throws {
        for mask in masks {
          try await receive(.with {
            $0.mouseEvent.mask = mask
            $0.mouseEvent.x = x
            $0.mouseEvent.y = 100
            $0.mouseEvent.modifiers = ctrl ? [.control] : []
          })
        }
      }
      for pad in [canvas, mini] {
        pad.s = s
        pad.trackpad = true
        s.cursor = CGPoint(x: 0.25, y: 0.2)
        s.mapping.pressed = ["Ctrl"]
        pad.begin(p, timestamp: 1)
        pad.finishStroke(p, timestamp: 1.05)
        s.mapping.pressed = []
        try await expect([0, 9, 10], ctrl: true)

        pad.begin(p, timestamp: 2)
        pad.finishStroke(p, timestamp: 2.6)
        try await expect([0, 17, 18])

        pad.begin(p, timestamp: 3)
        pad.finishStroke(p, timestamp: 3.05)
        pad.begin(p, timestamp: 3.1)
        pad.finishStroke(p, timestamp: 3.2)
        try await expect([0, 9, 10, 0, 9, 10])

        pad.begin(p, timestamp: 4)
        pad.finishStroke(p, timestamp: 4.05)
        pad.begin(p, timestamp: 4.1)
        pad.finishStroke(end, timestamp: 4.2)
        try await expect([0, 9])
        try await expect([0, 10], x: -650)

        pad.begin(p, timestamp: 5)
        pad.finishStroke(p, timestamp: 5.05)
        s.cursor = CGPoint(x: 0.25, y: 0.2)
        canvas.prepareOverlayPress()
        canvas.button(false, down: true, source: "virtual")
        canvas.click(false)
        canvas.button(false, down: false, source: "virtual")
        try await expect([9, 10])
        try await Task.sleep(for: .milliseconds(380))
        let marker = Hbb_Message.with { $0.misc.refreshVideo = true }
        s.post(marker)
        try await receive(marker)
      }
    }
  }

  func testExtraContactDuringTrackpadDragDoesNotScroll() async throws {
    let s = try makeSession(TestBoard())
    s.peer.platform = "Windows"
    let canvas = RemoteInput.Surface()
    let mini = RemoteInput.Surface()
    s.surface = canvas
    mini.small = true
    canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
    canvas.picture = CGSize(width: 400, height: 200)
    let p = CGPoint(x: 20, y: 720)
    let pair = [p, CGPoint(x: 80, y: 720)]
    let moved = pair.map { CGPoint(x: $0.x, y: $0.y + 24) }
    try await withLoopback(s) { _, receive in
      for pad in [canvas, mini] {
        pad.s = s
        pad.trackpad = true
        pad.begin(p, timestamp: 1)
        pad.finishStroke(p, timestamp: 1.05)
        pad.begin(p, timestamp: 1.1)
        pad.stroke(CGPoint(x: 40, y: 720))
        XCTAssertTrue(canvas.buttonHeld)
        pad.beginPair(pair, fresh: false)
        XCTAssertFalse(canvas.buttonHeld)
        pad.pair(moved, reset: false)
        pad.finishStroke(p, timestamp: 1.3)
        try await receive(.with { $0.mouseEvent.mask = 0 })
        try await receive(.with { $0.mouseEvent.mask = 9 })
        try await receive(.with { $0.mouseEvent.mask = 0 })
        try await receive(.with { $0.mouseEvent.mask = 10 })

        canvas.button(false, down: true, source: "virtual")
        pad.begin(p)
        pad.beginPair(pair, fresh: false)
        pad.pair(moved, reset: false)
        XCTAssertTrue(canvas.buttonHeld)
        canvas.button(false, down: false, source: "virtual")
        pad.pair(pair, reset: false)
        try await receive(.with { $0.mouseEvent.mask = 9 })
        try await receive(.with { $0.mouseEvent.mask = 10 })

        canvas.button(false, down: true, source: "virtual")
        pad.begin(p)
        canvas.button(false, down: false, source: "virtual")
        pad.beginPair(pair, fresh: false)
        pad.pair(moved, reset: false)
        try await receive(.with { $0.mouseEvent.mask = 9 })
        try await receive(.with { $0.mouseEvent.mask = 10 })

        pad.beginPair(pair + [CGPoint(x: 140, y: 720)], fresh: true)
        pad.continueGesture(afterLift: pair)
        pad.pair(moved, reset: false)

        // A fresh two-finger scroll must still reach the host.
        pad.beginPair(pair, fresh: true)
        pad.pair(moved, reset: false)
        try await receive(.with { $0.mouseEvent.mask = 4; $0.mouseEvent.y = 120 })
      }
      s.post(.with { $0.misc.refreshVideo = true })
      try await receive(.with { $0.misc.refreshVideo = true })
    }
  }

  func testUnpluggedDisplayWaitsForPictureBeforeResumingInput() async throws {
    let s = try makeSession(TestBoard())
    let panel = Hbb_DisplayInfo.with { $0.name = "panel"; $0.width = 128; $0.height = 96 }
    var external = panel
    external.name = "external"
    s.peer.displays = [panel, external]
    s.screen = external
    s.index = 1
    s.preferStream = false
    s.peer.resolutions.resolutions = [.with { $0.width = 128; $0.height = 96 }]
    try await withLoopback(s) { _, receive in
      try await s.handle(.with { $0.peerInfo.displays = [] })
      XCTAssertTrue(s.displayMissing)
      XCTAssertFalse(s.acceptsInput)
      XCTAssertFalse(s.peer.hasResolutions)
      XCTAssertEqual(DesktopConnecting.message(s), "等待主机连接显示屏")
      s.post(.with { $0.keyEvent.seq = "stale"; $0.keyEvent.press = true })
      try await s.handle(.with { $0.videoFrame.display = 1 })
      try await s.handle(.with { $0.peerInfo.displays = [panel] })
      try await s.handle(.with { $0.peerInfo.displays = [panel] })
      try await receive(.with { $0.misc.switchDisplay.display = 0 })
      try await receive(.with { $0.misc.captureDisplays.set = [0] })
      XCTAssertEqual(s.pendingDisplay, 0)
      XCTAssertFalse(s.acceptsInput)
      try await s.handle(.with {
        $0.misc.switchDisplay.display = 0
        $0.misc.switchDisplay.width = 128
        $0.misc.switchDisplay.height = 96
      })
      try await receive(.with { $0.misc.refreshVideo = true })
      XCTAssertFalse(s.displayMissing)
      XCTAssertFalse(s.acceptsInput)
      XCTAssertEqual(DesktopConnecting.message(s), "已连接，正在等待首帧")
      s.controllerConnected = true
      s.mapping.enabled = false
      XCTAssertTrue(s.needsGamepad)
      s.sendText("not visible")
      s.post(.with { $0.mouseEvent.mask = 9 })
      try await s.receive(.with { $0.videoFrame.display = 1 })
      XCTAssertFalse(s.acceptsInput)
      let picture = try XCTUnwrap(
        UIGraphicsImageRenderer(size: CGSize(width: 128, height: 96)).image { _ in }.cgImage)
      s.display(picture)
      s.sendText("visible")
      try await receive(.with { $0.keyEvent.seq = "visible"; $0.keyEvent.press = true })
      XCTAssertTrue(s.acceptsInput)
      XCTAssertNil(s.pendingDisplay)
      XCTAssertEqual(s.screen.name, "panel")
    }
  }

  func testRepeatedUnplugIgnoresStalePictureAndPreservesInputDenial() async throws {
    let s = try makeSession(TestBoard())
    s.preferStream = false
    s.peer.platform = "Android"
    let panel = Hbb_DisplayInfo.with { $0.name = "panel"; $0.width = 128; $0.height = 96 }
    s.peer.displays = [panel]
    s.screen = panel
    let picture = try XCTUnwrap(
      UIGraphicsImageRenderer(size: CGSize(width: 128, height: 96)).image { _ in }.cgImage)
    try await withLoopback(s) { _, receive in
      for _ in 0..<2 {
        try await s.handle(.with { $0.peerInfo.displays = [] })
        s.display(picture)
        XCTAssertNil(s.image)
        try await s.handle(.with { $0.peerInfo.displays = [panel] })
        try await receive(.with { $0.misc.refreshVideo = true })
        XCTAssertFalse(s.acceptsInput)
      }
      try await s.handle(.with {
        $0.misc.permissionInfo.permission = .keyboard
        $0.misc.permissionInfo.enabled = false
      })
      s.display(picture)
      XCTAssertNotNil(s.image)
      XCTAssertFalse(s.acceptsInput)
      s.controllerConnected = true
      XCTAssertFalse(s.needsGamepad)
      try await s.handle(.with {
        $0.misc.permissionInfo.permission = .keyboard
        $0.misc.permissionInfo.enabled = true
      })
      XCTAssertTrue(s.acceptsInput)
    }
  }

  func testHostRecoverySupersedesQueuedDisplaySubscription() async throws {
    let s = try makeSession(TestBoard(), mode: .view)
    s.preferStream = false
    let panel = Hbb_DisplayInfo.with { $0.name = "panel"; $0.width = 128; $0.height = 96 }
    var external = panel
    external.name = "external"
    s.index = 1
    s.screen = external
    s.peer.displays = [panel, external]
    try await withLoopback(s) { _, receive in
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      defer { gate.cancel() }
      s.writer = gate
      try await s.handle(.with { $0.peerInfo.displays = [panel] })
      s.recoverDisplay()
      XCTAssertEqual(s.pendingDisplay, 0)
      try await s.handle(.with { $0.peerInfo.displays = [panel, external] })
      XCTAssertNil(s.pendingDisplay)
      gate.cancel()
      try await receive(.with { $0.misc.refreshVideo = true })
      s.selectDisplay(0)
      try await receive(.with { $0.misc.switchDisplay.display = 0 })
      try await receive(.with { $0.misc.captureDisplays.set = [0] })
    }
  }

  func testReturningMonitorCancelsFallbackEvenAtSameSize() async throws {
    let s = try makeSession(TestBoard(), mode: .view)
    let panel = Hbb_DisplayInfo.with { $0.name = "panel"; $0.width = 128; $0.height = 96 }
    var external = panel
    external.name = "external"
    s.peer.displays = [panel, external]
    s.screen = external
    s.index = 1
    s.streaming = true
    s.peer.meetdeskEmbeddedStream = true
    try await withLoopback(s) { _, receive in
      try await s.handle(.with { $0.peerInfo.displays = [panel] })
      XCTAssertFalse(s.streaming)
      XCTAssertEqual(s.streamStartRequirement, "等待可用显示屏")
      try await receive(.with { $0.misc.meetdeskEmbeddedActive = 0 })
      s.preferStream = false
      try await s.handle(.with { $0.peerInfo.displays = [panel, external] })
      try await receive(.with { $0.misc.refreshVideo = true })
      try await Task.sleep(for: .milliseconds(450))
      XCTAssertFalse(s.displayMissing)
      XCTAssertNil(s.pendingDisplay)
      XCTAssertFalse(s.acceptsInput)
      XCTAssertEqual(s.index, 1)
    }
  }

  func testMonitorChangeDropsQueuedInputButReleasesHeldButtons() async throws {
    for replacement in [false, true] {
      let s = try makeSession(TestBoard())
      s.preferStream = false
      s.mapping.session = s
      let surface = RemoteInput.Surface()
      surface.s = s
      s.surface = surface
      let panel = Hbb_DisplayInfo.with { $0.name = "Panel"; $0.width = 128; $0.height = 96 }
      var external = panel
      external.name = "External"
      s.screen = panel
      s.peer.displays = [panel, external]
      try await withLoopback(s) { _, receive in
        surface.last = .zero
        surface.button(false, down: true, source: "held")
        try await receive(.with { $0.mouseEvent.mask = 9 })
        await s.writer?.value
        let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
        defer { gate.cancel() }
        s.writer = gate
        surface.button(true, down: true, source: "old")
        s.mapping.press("old", ["A"])
        s.sendText("old")
        if replacement {
          try await s.handle(.with { $0.peerInfo.displays = [external] })
        } else {
          try await s.handle(.with {
            $0.misc.switchDisplay.display = 1
            $0.misc.switchDisplay.width = 128
            $0.misc.switchDisplay.height = 96
          })
        }
        XCTAssertFalse(surface.buttonHeld)
        XCTAssertTrue(s.mapping.pressed.isEmpty)
        XCTAssertEqual(surface.last, CGPoint(x: 0.5, y: 0.5))
        s.sendText("new")
        gate.cancel()
        try await receive(.with { $0.mouseEvent.mask = 10 })
        try await receive(.with { $0.misc.refreshVideo = true })
        try await receive(.with { $0.keyEvent.seq = "new"; $0.keyEvent.press = true })
      }
    }
  }

  func testPictureModeReleasesOnlyPreviouslySentInputs() async throws {
    let s = try makeSession(TestBoard())
    s.mapping.session = s
    let surface = RemoteInput.Surface()
    surface.s = s
    s.surface = surface
    try await withLoopback(s) { _, receive in
      s.mapping.press("held", ["Ctrl"])
      surface.button(false, down: true, source: "held")
      try await receive(.with { $0.keyEvent.controlKey = .control; $0.keyEvent.down = true })
      try await receive(.with { $0.mouseEvent.mask = 9; $0.mouseEvent.modifiers = [.control] })
      await s.writer?.value
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      defer { gate.cancel() }
      s.writer = gate
      s.mapping.press("queued", ["A"])
      surface.button(true, down: true, source: "queued")
      s.sendText("old")
      s.setPictureMode(true)
      s.sendText("denied")
      s.setPictureMode(false)
      let refresh = Hbb_Message.with { $0.misc.refreshVideo = true }
      s.post(refresh)
      gate.cancel()
      try await receive(.with { $0.mouseEvent.mask = 10; $0.mouseEvent.modifiers = [.control] })
      try await receive(.with { $0.keyEvent.controlKey = .control })
      try await receive(refresh)
    }
  }

  func testLoginAndRepeatedDisplayUpdatesSendOnlyChanges() async throws {
    for refresh: UInt32 in [60, 120] {
      let s = try makeSession(TestBoard(), mode: .view)
      s.ready = false
      s.preset = Preset.get(0)
      let panel = Hbb_DisplayInfo.with {
        $0.width = 1920
        $0.height = 1080
        $0.meetdeskRefreshRate = refresh
      }
      try await withLoopback(s) { _, receive in
        try await s.handle(.with {
          $0.loginResponse.peerInfo.platform = "Windows"
          $0.loginResponse.peerInfo.displays = [panel]
        })
        if refresh != 60 {
          XCTAssertEqual(s.videoOptions().customFps, 120)
          try await receive(.with { $0.misc.option = s.videoOptions() })
        }
        let repeated = Hbb_Message.with {
          $0.misc.switchDisplay.width = panel.width
          $0.misc.switchDisplay.height = panel.height
          $0.misc.switchDisplay.cursorEmbedded = true
        }
        try await s.handle(repeated)
        try await s.handle(repeated)
        XCTAssertTrue(s.screen.cursorEmbedded)
        s.muted = true
        try await receive(.with { $0.misc.option.disableAudio = .yes })
      }
    }
  }

  func testQueuedRateChangesSurviveKernelSwitchWithoutReplayingOldRates() async throws {
    for mode in [Mode.control, .view] {
      let s = try makeSession(TestBoard(), mode: mode)
      s.screen.width = 1920
      s.screen.height = 1080
      s.streaming = true
      s.peer.meetdeskLiveDisplay = true
      s.round = 7
      try await withLoopback(s) { _, receive in
        let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
        defer { gate.cancel() }
        s.writer = gate
        s.setVideoRate(2000)
        s.muted = true
        s.setVideoRate(4000)
        s.setVideoRate(8000)
        s.selectKernel(false)
        gate.cancel()
        try await receive(.with { $0.misc.option.disableAudio = .yes })
        try await receive(.with { $0.misc.option = s.videoOptions() })
        try await receive(.with { $0.misc.meetdeskEmbeddedActive = 0 })
      }
    }
  }

  func testAudioAndRateUpdatesLeaveOtherServicesAlone() async throws {
    for mode in [Mode.control, .view] {
      let s = try makeSession(TestBoard(), mode: mode)
      s.screen.width = 1920
      s.screen.height = 1080
      try await withLoopback(s) { _, receive in
        s.muted = true
        try await receive(.with { $0.misc.option.disableAudio = .yes })
        s.muted = true
        s.setVideoRate(8000)
        try await receive(.with {
          $0.misc.option.customFps = s.options().customFps
          $0.misc.option.customImageQuality = 193 << 8
        })
        XCTAssertEqual(s.options().disableAudio, .yes)
        XCTAssertTrue(s.options().hasSupportedDecoding)
        s.muted = false
        try await receive(.with { $0.misc.option.disableAudio = .no })
      }
    }
  }

  func testCoveredAndInactiveDesktopWaitsForBothToResume() async throws {
    let board = TestBoard()
    let s = try makeSession(board)
    s.clipboard = true
    s.mapping.session = s
    try await withLoopback(s) { _, receive in
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      defer { gate.cancel() }
      s.writer = gate
      s.mapping.press("held", ["A"])
      s.sendText("before")
      s.coverVideo(true)
      XCTAssertTrue(s.mapping.pressed.isEmpty)
      XCTAssertFalse(s.acceptsInput)
      s.setForeground(false)
      board.string = "terminal"
      s.pasteChanged()
      s.coverVideo(false)
      XCTAssertFalse(s.acceptsInput)
      XCTAssertFalse(s.canSyncClipboard)
      let normal = s.videoOptions()
      s.sendText("inactive")
      s.setForeground(true)
      XCTAssertTrue(s.acceptsInput)
      XCTAssertTrue(s.canSyncClipboard)
      s.pasteChanged()
      s.sendText("after")
      gate.cancel()
      try await receive(.with { $0.misc.option = normal })
      try await receive(.with { $0.keyEvent.seq = "after"; $0.keyEvent.press = true })
    }
  }

  func testRateChangesDuringMoonlightLaunchKeepConnection() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let pem = try? String(contentsOf: path, encoding: .utf8) else { throw XCTSkip("未启动本地测试环境") }
    let s = try makeSession(TestBoard(), mode: .view)
    s.screen.width = 1920
    s.screen.height = 1080
    s.peer.meetdeskLiveDisplay = true
    s.round = 7
    let relay = try Moonlight(s, .with {
      $0.id = 7
      $0.token = String(repeating: "a", count: 64)
      $0.certificate = pem
      $0.port = 42100
    })
    s.moon = relay
    try await withLoopback(s) { _, receive in
      let fps = s.fps
      s.setVideoRate(8000)
      try await receive(.with { $0.misc.option = s.videoOptions() })
      s.setVideoRate(6000)
      try await receive(.with { $0.misc.option = s.videoOptions() })
      XCTAssertTrue(s.moon === relay)
      XCTAssertEqual(s.round, 7)
      s.streaming = true
      s.reconcileStreamRates(launchFPS: fps, launchRate: 6000)
      s.configure()
      try await receive(.with { $0.misc.option = s.options() })
      s.reconcileStreamRates(launchFPS: fps, launchRate: 8000)
      XCTAssertEqual(s.liveProfile.bitrateKbps, 6000)
      XCTAssertEqual(s.liveProfile.width, 0)
      try await receive(.with { $0.misc.meetdeskStreamProfile = s.liveProfile })
      s.stopStream()
    }
  }

  func testKernelSwitchAndLiveProfileWireMessages() async throws {
    let s = try makeSession(TestBoard(), mode: .view)
    s.screen.width = 1920
    s.screen.height = 1080
    s.peer.meetdeskLiveDisplay = true
    s.streaming = true
    s.round = 7
    try await withLoopback(s) { _, receive in
      s.activeColor = .main10
      s.selectPreset(Preset.get(30))
      XCTAssertEqual(s.liveProfile.width, 0)
      XCTAssertEqual(s.liveProfile.height, 0)
      XCTAssertFalse(s.liveProfile.hdr)
      XCTAssertEqual(s.liveProfile.selectedDisplay, 0)
      try await receive(.with { $0.misc.meetdeskStreamProfile = s.liveProfile })
      try await receive(.with { $0.misc.option = s.videoOptions() })
      s.activeColor = .standard
      s.selectPreset(Preset.get(20))
      XCTAssertEqual(s.liveProfile.width, 960)
      XCTAssertEqual(s.liveProfile.height, 540)
      try await receive(.with { $0.misc.meetdeskStreamProfile = s.liveProfile })
      try await receive(.with { $0.misc.option = s.videoOptions() })
      s.setVideoRate(2000)
      XCTAssertEqual(s.liveProfile.width, 960)
      XCTAssertEqual(s.liveProfile.bitrateKbps, 2000)
      try await receive(.with { $0.misc.meetdeskStreamProfile = s.liveProfile })
      try await receive(.with { $0.misc.option = s.videoOptions() })
      s.coverVideo(true)
      XCTAssertEqual(s.liveProfile.fps, 5)
      XCTAssertEqual(s.liveProfile.height, 540)
      try await receive(.with { $0.misc.option = s.videoOptions() })
      try await receive(.with { $0.misc.meetdeskStreamProfile = s.liveProfile })
      s.configure()
      try await receive(.with { $0.misc.option = s.options() })
      s.selectKernel(false)
      XCTAssertNil(s.liveStreamSize)
      XCTAssertNil(s.resizeCheck)
      s.configure()
      try await receive(.with { $0.misc.meetdeskEmbeddedActive = 0 })
      try await receive(.with { $0.misc.option = s.options() })
    }
  }

  func testMoonlightVideoDatagrams() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let pem = try? String(contentsOf: path, encoding: .utf8) else { throw XCTSkip("未启动本地测试环境") }
    let session = try makeSession(TestBoard(), mode: .view)
    defer { session.finish() }
    let relay = try Moonlight(session, .with {
      $0.id = 12
      $0.token = String(repeating: "a", count: 64)
      $0.certificate = pem
      $0.port = 42100
    })
    session.moon = relay
    // Drain each burst through a real loopback socket before timing the next submission.
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { throw Failure("UDP socket") }
    defer { Darwin.close(fd) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(address.sin_len)
    let bound = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
      }
    }
    guard bound else { throw Failure("UDP bind") }
    let port = try XCTUnwrap(NWEndpoint.Port(rawValue: UInt16(bigEndian: address.sin_port)))
    let connection = NWConnection(host: "127.0.0.1", port: port, using: .udp)
    relay.sockets[-9] = connection
    let ready = expectation(description: "UDP ready")
    connection.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
    connection.start(queue: .global(qos: .userInitiated))
    await fulfillment(of: [ready], timeout: 3)
    var buffer = [UInt8](repeating: 0, count: 16385)
    func next() async throws -> Data {
      let deadline = ContinuousClock.now + .seconds(2)
      while ContinuousClock.now < deadline {
        let n = Darwin.recv(fd, &buffer, 16385, MSG_DONTWAIT)
        if n >= 0 { return Data(buffer.prefix(n)) }
        guard errno == EAGAIN else { throw Failure("UDP recv") }
        try await Task.sleep(for: .microseconds(100))
      }
      throw Failure("UDP timeout")
    }
    let header = Data([0, 0, 0, 12, 5, 0, 0, 0, 0, 0, 9])
    let packets = (1...8).map { Data(repeating: UInt8($0), count: 1392 + $0) }
    var batch = header
    for packet in packets {
      batch.append(contentsOf: [UInt8(packet.count >> 8), UInt8(truncatingIfNeeded: packet.count)])
      batch.append(packet)
    }
    let sliced = (Data([99, 98]) + batch).dropFirst(2)
    var elapsed = Duration.zero
    for iteration in 0..<128 {
      let start = ContinuousClock.now
      relay.receive(iteration.isMultiple(of: 2) ? batch : sliced)
      elapsed += ContinuousClock.now - start
      for packet in packets {
        let received = try await next()
        XCTAssertEqual(received, packet)
      }
    }
    print("Moonlight UDP 1024 datagrams submission", elapsed)
    // A corrupt suffix must not forward a prefix of the batch.
    var expired = batch
    expired[3] = 11
    relay.receive(expired)
    relay.receive(batch.dropLast())
    relay.receive(batch + Data([0, 1, 33]))
    relay.receive(header + Data([0, 1, 44, 0]))
    var single = header
    single[4] = 4
    relay.receive(single + Data(repeating: 1, count: 16385))
    relay.receive((Data([9, 8, 7]) + single + Data([77])).dropFirst(3))
    let marker = try await next()
    XCTAssertEqual(marker, Data([77]))
  }

  func testMoonlightTCPHalfCloseAndReset() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let pem = try? String(contentsOf: path, encoding: .utf8) else { throw XCTSkip("未启动本地测试环境") }
    let s = try makeSession(TestBoard(), mode: .view)
    try await withLoopback(s) { _, receive in
      for _ in 0..<10 {
        let base = UInt32.random(in: 35005...48000)
        let relay = try Moonlight(s, .with {
          $0.id = 1
          $0.token = String(repeating: "a", count: 64)
          $0.certificate = pem
          $0.port = base
        })
        s.moon = relay
        defer { relay.stop() }
        do { try await relay.listen(21) } catch NWError.posix(.EADDRINUSE) { continue }
        let port = try XCTUnwrap(relay.listeners.first?.port)
        enum Order: UInt8, CaseIterable { case clientFirst = 1, hostFirst, reset }
        for order in Order.allCases {
          let id = order.rawValue
          let client = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
          defer { client.cancel() }
          client.start(queue: .main)
          func packet(_ kind: UInt8, _ bytes: Data = Data()) -> Data {
            Data([0, 0, 0, 1, kind, 0, 0, 0, id, 0, kind == 0 ? 21 : 0]) + bytes
          }
          let request = Data("OPTIONS".utf8)
          client.send(content: request, contentContext: order == .hostFirst ? .defaultMessage : .finalMessage,
            completion: .idempotent)
          try await receive(.with { $0.misc.meetdeskMoonlightRelay = packet(0) })
          try await receive(.with { $0.misc.meetdeskMoonlightRelay = packet(1, request) })
          if order != .hostFirst {
            try await receive(.with { $0.misc.meetdeskMoonlightRelay = packet(2) })
          }
          XCTAssertNotNil(relay.sockets[Int(id)])
          if order == .reset {
            relay.receive(packet(3))
            XCTAssertTrue(relay.sockets.isEmpty)
            continue
          }
          let response = Data(repeating: 42, count: 16384)
          let done = expectation(description: "response survives FIN")
          client.receive(minimumIncompleteLength: response.count + 1, maximumLength: response.count + 1) {
            data, _, complete, error in
            XCTAssertNil(error)
            XCTAssertEqual(data, response)
            XCTAssertTrue(complete)
            done.fulfill()
          }
          relay.receive(packet(1, response))
          relay.receive(packet(2))
          relay.receive(packet(2))
          relay.receive(packet(1, request))
          await fulfillment(of: [done], timeout: 3)
          if order == .hostFirst {
            let tail = Data("end".utf8)
            client.send(content: tail, contentContext: .finalMessage, completion: .idempotent)
            try await receive(.with { $0.misc.meetdeskMoonlightRelay = packet(1, tail) })
            try await receive(.with { $0.misc.meetdeskMoonlightRelay = packet(2) })
          }
          for _ in 0..<100 where !relay.sockets.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
          XCTAssertTrue(relay.sockets.isEmpty)
        }
        return
      }
      XCTFail("无法分配本地串流端口")
    }
  }

  func testWarmResumeDropsPreviousRelayWritesWithSameOffer() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let pem = try? String(contentsOf: path, encoding: .utf8) else { throw XCTSkip("未启动本地测试环境") }
    for mode in [Mode.control, .view] {
      let s = try makeSession(TestBoard(), mode: mode)
      try await withLoopback(s) { _, receive in
        let offer = Hbb_MeetdeskStreamOffer.with {
          $0.id = 12
          $0.token = String(repeating: "a", count: 64)
          $0.certificate = pem
          $0.port = 42100
        }
        let first = try Moonlight(s, offer)
        s.moon = first
        s.round = offer.id
        s.streaming = true
        first.sockets[1] = NWConnection(host: "127.0.0.1", port: 42121, using: .tcp)
        first.send(0, 1, 21)
        try await receive(.with {
          $0.misc.meetdeskMoonlightRelay = Data([0, 0, 0, 12, 0, 0, 0, 0, 1, 0, 21])
        })
        let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
        defer { gate.cancel() }
        s.writer = gate
        first.send(1, 1, 0, Data(repeating: 10, count: 16384))
        first.send(0, 2, -5)
        first.send(4, 0, 10, Data([22]))
        s.selectKernel(false)
        XCTAssertEqual(s.pausedStream?.offer, offer)
        let resumed = try Moonlight(s, offer)
        s.moon = resumed
        resumed.send(4, 0, 10, Data([33]))
        gate.cancel()
        try await receive(.with {
          $0.misc.meetdeskMoonlightRelay = Data([0, 0, 0, 12, 3, 0, 0, 0, 1, 0, 0])
        })
        try await receive(.with { $0.misc.meetdeskEmbeddedActive = 0 })
        try await receive(.with {
          $0.misc.meetdeskMoonlightRelay = Data([0, 0, 0, 12, 4, 0, 0, 0, 0, 0, 10, 33])
        })
      }
    }
  }

  func testQueuedFileRequestsExpireBeforeAnnouncement() async throws {
    let s = try makeSession(TestBoard(), mode: .files)
    let files = s.files
    files.owner = s
    files.directory.path = "/test"
    let source = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try Data([1, 2, 3]).write(to: source)
    defer { try? FileManager.default.removeItem(at: source) }
    try await withLoopback(s) { _, receive in
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      defer { gate.cancel() }
      s.writer = gate
      files.send(source)
      await files.preparing?.value
      XCTAssertNotNil(files.file)
      files.cancel()
      let entry = Hbb_FileEntry.with { $0.name = "first"; $0.entryType = .file }
      files.enqueueDownloads([entry, entry])
      files.pauseQueue()
      files.pauseQueue()
      files.cancel()
      XCTAssertEqual(files.pendingCount, 0)
      files.download(.with { $0.name = "last"; $0.entryType = .file })
      let id = files.job
      gate.cancel()
      // Neither the abandoned upload nor the cancelled batch reached the host.
      try await receive(.with {
        $0.fileAction.send.id = id
        $0.fileAction.send.path = "/test/last"
      })
      await s.writer?.value
      let blocked = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      defer { blocked.cancel() }
      s.writer = blocked
      files.confirmDownload()
      files.cancel()
      files.list("/next")
      blocked.cancel()
      // A sent request still gets Cancel, without the pending confirmation.
      try await receive(.with { $0.fileAction.cancel.id = id })
      try await receive(.with { $0.fileAction.readDir.path = "/next" })
    }
  }

  func testPausedQueuedUploadWaitsForResumeOrCancellation() async throws {
    let s = try makeSession(TestBoard(), mode: .files)
    let files = s.files
    files.owner = s
    files.directory.path = "/test"
    let source = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try Data([1, 2, 3]).write(to: source)
    defer { try? FileManager.default.removeItem(at: source) }
    try await withLoopback(s) { _, receive in
      for resume in [false, true] {
        let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
        defer { gate.cancel() }
        s.writer = gate
        files.send(source)
        let id = files.job
        await files.preparing?.value
        files.pauseQueue()
        gate.cancel()
        let writer = s.writer
        var flushed = false
        let flush = Task { @MainActor in await writer?.value; flushed = true }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(flushed)
        if resume {
          files.pauseQueue()
          try await receive(.with {
            $0.fileAction.receive.id = id
            $0.fileAction.receive.path = "/test"
            $0.fileAction.receive.files = [.with {
              $0.entryType = .file
              $0.name = source.lastPathComponent
              $0.size = 3
              $0.modifiedTime = files.modified
            }]
            $0.fileAction.receive.totalSize = 3
          })
          try await receive(.with {
            $0.fileResponse.digest.id = id
            $0.fileResponse.digest.fileSize = 3
            $0.fileResponse.digest.lastModified = files.modified
          })
        }
        files.cancel()
        files.list("/after")
        if resume { try await receive(.with { $0.fileAction.cancel.id = id }) }
        try await receive(.with { $0.fileAction.readDir.path = "/after" })
        await flush.value
        await s.writer?.value
        XCTAssertTrue(flushed)
      }
    }
  }

  func testPausedUploadCancelAndResumeOnWire() async throws {
    let s = try makeSession(TestBoard(), mode: .files)
    let files = s.files
    files.owner = s
    files.directory.path = "/test"
    let source = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let bytes = Data([1, 2, 3])
    try bytes.write(to: source)
    defer { try? FileManager.default.removeItem(at: source) }
    try await withLoopback(s) { _, receive in
      files.send(source)
      let preparing = try XCTUnwrap(files.preparing)
      XCTAssertEqual(files.transferState, "正在准备")
      XCTAssertNil(files.transferPercent)
      files.pauseQueue()
      try await Task.sleep(for: .milliseconds(50))
      XCTAssertEqual(files.transferState, "已暂停")
      XCTAssertNil(files.file)
      files.cancel()
      await preparing.value
      XCTAssertFalse(files.occupied)
      XCTAssertTrue(files.failures.isEmpty)

      // The first job never reached the host, so the next packet must be
      // the replacement's Receive, without a stale Cancel or Digest.
      for cancel in [true, false] {
        files.send(source)
        let id = files.job
        await files.preparing?.value
        XCTAssertEqual(files.transferState, "正在发送")
        XCTAssertEqual(files.transferPercent, 0)
        let entry = Hbb_FileEntry.with {
          $0.entryType = .file
          $0.name = source.lastPathComponent
          $0.size = 3
          $0.modifiedTime = files.modified
        }
        try await receive(.with {
          $0.fileAction.receive.id = id
          $0.fileAction.receive.path = "/test"
          $0.fileAction.receive.files = [entry]
          $0.fileAction.receive.totalSize = 3
        })
        try await receive(.with {
          $0.fileResponse.digest.id = id
          $0.fileResponse.digest.fileSize = 3
          $0.fileResponse.digest.lastModified = files.modified
        })
        files.pauseQueue()
        try files.handle(.with { $0.fileAction.sendConfirm.id = id })
        let sending = try XCTUnwrap(files.sending)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(files.progress, 0)
        if cancel {
          files.cancel()
          try await receive(.with { $0.fileAction.cancel.id = id })
        } else {
          files.pauseQueue()
          try await receive(.with {
            $0.fileResponse.block.id = id
            $0.fileResponse.block.data = bytes
          })
          try await receive(.with { $0.fileResponse.block.id = id })
          try await receive(.with {
            $0.fileResponse.done.id = id
            $0.fileResponse.done.fileNum = 1
          })
          XCTAssertEqual(files.transferPercent, 100)
        }
        await sending.value
      }
    }
  }

  func testTopologyResizeSendsFreshOfferRequestBeforeTimeout() async throws {
    let s = try makeSession(TestBoard())
    s.peer.meetdeskEmbeddedStream = true
    s.screen.width = 1920
    s.screen.height = 1080
    s.round = 3
    s.streaming = true
    let target = Hbb_Resolution.with { $0.width = 1280; $0.height = 720 }
    try await withLoopback(s) { _, receive in
      s.peer.displays = [s.screen, s.screen]
      s.budget = 4000
      let current = Hbb_Resolution.with { $0.width = 1920; $0.height = 1080 }
      s.peer.resolutions.resolutions = [current]
      XCTAssertTrue(s.changeResolution(current, on: 0))
      XCTAssertFalse(s.changeResolution(target, on: 0))
      s.peer.resolutions.resolutions.append(target)
      XCTAssertFalse(s.changeResolution(target, on: 1))
      s.pendingDisplay = 1
      XCTAssertFalse(s.changeResolution(target, on: 0))
      s.pendingDisplay = nil
      XCTAssertTrue(s.streaming)
      XCTAssertTrue(s.changeResolution(target, on: 0))
      try await receive(.with { $0.misc.meetdeskEmbeddedActive = 0 })
      try await receive(.with { $0.misc.changeDisplayResolution.resolution = target })
      try await s.handle(.with {
        $0.peerInfo.displays = [.with { $0.width = target.width; $0.height = target.height }]
      })
      try await receive(.with { $0.misc.refreshVideo = true })
      try await receive(.with { $0.misc.option = s.videoOptions() })
      try await receive(.with {
        $0.misc.meetdeskEmbeddedRequest.id = 4
        $0.misc.meetdeskEmbeddedRequest.batchVideo = true
        $0.misc.meetdeskEmbeddedRequest.h264Only444 = true
        $0.misc.meetdeskEmbeddedRequest.gamepad = s.requestedGamepad
        $0.misc.meetdeskEmbeddedRequest.touchscreen = true
      })
    }
  }

  func testSwitchDropsQueuedSunshineSetupButKeepsActivationOrder() async throws {
    for mode in [Mode.control, .view] {
      let s = try makeSession(TestBoard(), mode: mode)
      s.peer.meetdeskEmbeddedStream = true
      try await withLoopback(s) { _, receive in
        let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
        defer { gate.cancel() }
        s.writer = gate
        s.requestStream()
        for _ in 0..<100 where s.queuedStreamUpdate == nil { await Task.yield() }
        XCTAssertNotNil(s.queuedStreamUpdate)
        s.selectKernel(false)
        XCTAssertNil(s.queuedStreamUpdate)
        s.selectKernel(true)
        for _ in 0..<100 where s.queuedStreamUpdate == nil { await Task.yield() }
        XCTAssertNotNil(s.queuedStreamUpdate)
        gate.cancel()
        try await receive(.with {
          $0.misc.meetdeskEmbeddedRequest.id = s.round
          $0.misc.meetdeskEmbeddedRequest.batchVideo = true
          $0.misc.meetdeskEmbeddedRequest.h264Only444 = true
          $0.misc.meetdeskEmbeddedRequest.gamepad = s.requestedGamepad
          $0.misc.meetdeskEmbeddedRequest.touchscreen = mode == .control
        })
        let blocked = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
        defer { blocked.cancel() }
        s.writer = blocked
        s.streaming = true
        s.post(.with { $0.misc.meetdeskEmbeddedActive = s.round })
        for rate: UInt32 in [2000, 4000, 6000] {
          s.post(.with { $0.misc.meetdeskStreamProfile.bitrateKbps = rate })
        }
        blocked.cancel()
        try await receive(.with { $0.misc.meetdeskEmbeddedActive = s.round })
        try await receive(.with { $0.misc.meetdeskStreamProfile.bitrateKbps = 6000 })
        s.post(.with { $0.misc.meetdeskStreamProfile.bitrateKbps = 8000 })
        s.selectKernel(false)
        try await receive(.with { $0.misc.meetdeskEmbeddedActive = 0 })
      }
    }
  }

  func testRejectedSunshineStartupKeepsRustDeskAndAllowsFreshRetry() async throws {
    for mode in [Mode.control, .view] {
      let s = try makeSession(TestBoard(), mode: mode)
      s.peer.meetdeskEmbeddedStream = true
      try await withLoopback(s) { _, receive in
        s.requestStream()
        let first = s.round
        for attempt in 0...1 {
          try await receive(.with {
            $0.misc.meetdeskEmbeddedRequest.id = s.round
            $0.misc.meetdeskEmbeddedRequest.batchVideo = true
            $0.misc.meetdeskEmbeddedRequest.h264Only444 = true
            $0.misc.meetdeskEmbeddedRequest.gamepad = s.requestedGamepad
            $0.misc.meetdeskEmbeddedRequest.touchscreen = mode == .control
          })
          try await s.receive(.with { $0.misc.meetdeskStreamOffer.id = first })
          if attempt == 0 {
            XCTAssertEqual(s.streamIssue, "主机未能启动 Sunshine，继续使用 RustDesk")
            XCTAssertTrue(s.canRetryStream)
            XCTAssertFalse(s.streamStarting)
            XCTAssertNil(s.streamDeadline)
            s.selectKernel(true)
            XCTAssertEqual(s.round, first + 1)
          } else {
            XCTAssertTrue(s.streamStarting)
            XCTAssertFalse(s.canRetryStream)
            try await s.receive(.with {
              $0.misc.meetdeskStreamOffer.id = s.round
              $0.misc.meetdeskStreamOffer.port = 41000
            })
            XCTAssertEqual(s.streamIssue, "串流授权无效")
            XCTAssertTrue(s.canRetryStream)
          }
        }
      }
    }
  }

  func testUnexpectedStreamEndStillRequestsNewFrame() async throws {
    let s = try makeSession(TestBoard(), mode: .view)
    s.streaming = true
    try await withLoopback(s) { _, receive in
      s.streamEnded("断开")
      XCTAssertTrue(s.streamFailed)
      try await receive(.with { $0.misc.meetdeskEmbeddedActive = 0 })
      try await receive(.with { $0.misc.refreshVideo = true })
    }
  }
}
