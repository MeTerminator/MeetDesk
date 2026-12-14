import SwiftUI
import XCTest

@testable import MeetDesk

final class Layout: XCTestCase {
  @MainActor func testPages() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    defer { window.isHidden = true }
    func capture<V: View>(_ name: String, _ content: V) async throws {
      let controller = UIHostingController(rootView: content.preferredColorScheme(.light))
      window.rootViewController = controller
      window.makeKeyAndVisible()
      try await Task.sleep(for: .milliseconds(350))
      let frame = window.bounds
      XCTAssertGreaterThan(frame.width, 300)
      let photo = UIGraphicsImageRenderer(bounds: frame).image { _ in
        window.drawHierarchy(in: frame, afterScreenUpdates: true)
      }
      let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
        path: "../../.build/ios")
      if FileManager.default.isWritableFile(atPath: dir.path) {
        try photo.pngData()?.write(to: dir.appending(path: "i-" + name + ".png"))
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
    try await capture("devices", Home(account: a, devices: list, restore: false))
    try await capture(
      "profile",
      Home(
        login: Login(server: "https://127.0.0.1:43781", user: "fixture"), account: a, profile: true,
        restore: false))
    try await capture(
      "detail",
      NavigationStack {
        DeviceDetails(
          account: a, d: d, user: "fixture", refresh: {}, start: { _, _ in }
        ).pageStyle()
      })
    try await capture(
      "more",
      NavigationStack {
        MoreTools(order: .constant(Tool.allCases), scope: "demo", open: { _ in }).pageStyle()
      })
    let session = Session(a, d, .control, false)
    session.ready = true
    session.route = "加密中继"
    session.peer.platform = "android"
    session.screen.width = 128
    session.screen.height = 96
    session.image =
      UIGraphicsImageRenderer(size: CGSize(width: 128, height: 96)).image { ctx in
        UIColor.blue.setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: 128, height: 96))
      }.cgImage
    try await capture("desktop", Desktop(s: session, exit: {}, switchRole: {}))
    try await capture("keyboard", Desktop(s: session, exit: {}, switchRole: {}, keyboard: true))
    try await capture("ops", Desktop(s: session, exit: {}, switchRole: {}, panel: true))
    try await capture("actions", Desktop(s: session, exit: {}, switchRole: {}, panel: true, tab: 2))
    session.files.owner = session
    session.files.directory.path = "/test"
    session.files.directory.entries = [
      .with {
        $0.name = "test.txt"
        $0.size = 3
        $0.entryType = .file
      }
    ]
    try await capture("files", Browser(files: session.files))
    session.files.browsing = true
    try await capture("browse", Browser(files: session.files))
    session.terminal.owner = session
    session.terminal.status = "已连接 · PID 42"
    try await capture("terminal", ShellView(t: session.terminal, hide: {}, exit: {}))
    session.tunnel.remote = ""
    session.status = "选择远端目标后添加映射"
    try await capture("tunnel", TunnelSetup(t: session.tunnel, parent: session, hide: {}, exit: {}))
    session.finish()
  }
  func testOrderAndPresets() {
    XCTAssertEqual(
      Tool.order("wake,wake,invalid,terminal"),
      [.terminal, .files, .view, .tunnel, .restart, .shutdown])
    XCTAssertEqual(Preset.all.map(\.id), [10, 15, 20, 30, 60, 90, 120, 144, 165, 180, 240, 0])
  }
}
