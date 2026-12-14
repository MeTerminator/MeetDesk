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
    let session = Session(a, d, .control, false)
    try await capture("connecting", DesktopConnecting(session: session, cancel: {}))
    session.ready = true
    session.route = "加密中继"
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
    session.files.receiveDirectoryPath = "/test"
    try await capture("files", Browser(files: session.files))
    session.files.browsing = true
    try await capture("browse", Browser(files: session.files))
    session.files.directory.entries.append(
      .with {
        $0.name = "Documents"
        $0.entryType = .dir
      })
    try await capture("file-receive", Browser(files: session.files, choosing: .directory))
    try await capture("file-filter", Browser(files: session.files, query: " test ", filter: true))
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
    let transfers = Files()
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
      "file-save",
      DownloadReview(
        files: transfers, single: transfers.directory.entries[0], localName: "test.txt", started: {}
      ))
    transfers.history = [
      TransferRecord(
        id: UUID(), name: "test.txt", path: "/test", upload: true, size: 3, date: Date(),
        folder: nil)
    ]
    transfers.download(transfers.directory.entries[0])
    try transfers.handle(
      .with {
        $0.fileResponse.error.id = transfers.job
        $0.fileResponse.error.error = "文件已移动"
      })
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
