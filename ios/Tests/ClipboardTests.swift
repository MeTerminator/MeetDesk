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
        case 0: s.clipboardForeground = !value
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

  func testClipboardWireAndQueuedCancellation() async throws {
    let board = TestBoard()
    board.string = "private"
    let s = try makeSession(board)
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
      let done = expectation(description: "matching clipboard packet")
      connection.receive(minimumIncompleteLength: bytes.count, maximumLength: bytes.count) {
        data, _, _, _ in
        XCTAssertEqual(data, bytes)
        done.fulfill()
      }
      await fulfillment(of: [done], timeout: 2)
    }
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
