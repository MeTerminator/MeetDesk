import GameController
import Network
import SwiftUI
import WebKit
import XCTest

@testable import MeetDesk

final class Integration: XCTestCase {
  @MainActor func testWirelessDisplay() async throws {
    guard ProcessInfo.processInfo.environment["MEETDESK_WIRELESS"] == "1" else {
      throw XCTSkip("需要单独的无线副屏测试对端")
    }
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    let account = try Account("https://127.0.0.1:43781", ca: Data(contentsOf: path))
    try await account.login("fixture", "fixture-test", "iPhone")
    try await account.pulse()
    XCTAssertNil(account.invitation)
    for _ in 0..<30 where account.invitation == nil {
      try await account.pulse(wirelessDisplay: true)
      try await Task.sleep(for: .milliseconds(150))
    }
    let invite = try XCTUnwrap(account.invitation)
    XCTAssertEqual(invite.name, "Fixture Wireless")
    let receiver = WirelessDisplay(invite)
    let s = Session(account, invite.host, .control, false, wireless: receiver)
    let task = Task { await s.run() }
    defer { s.finish(); task.cancel() }
    func wait(_ condition: () -> Bool) async throws {
      for _ in 0..<200 {
        if condition() { return }
        if let reason = s.failure { throw Failure(reason) }
        try await Task.sleep(for: .milliseconds(50))
      }
      throw Failure("无线副屏超时 " + s.status)
    }
    try await wait { s.image != nil }
    XCTAssertTrue(receiver.connected && s.acceptsInput && !s.streaming)
    XCTAssertNil(s.hostPassword)
    XCTAssertFalse(s.canUnlock || s.canConfigureClipboard)
    XCTAssertEqual(s.index, 1)
    XCTAssertFalse(account.idle)
    let other = Session(account, invite.host, .files, false)
    await other.run()
    XCTAssertTrue(other.closed && !s.closed)
    s.selectDisplay(0)
    s.sendText("test")
    s.post(.with { $0.misc.restartRemoteDevice = true })
    s.post(.with { $0.misc.toggleVirtualDisplay.on = true })
    XCTAssertNil(s.pendingDisplay)
    for origin in [(128, 0), (-128, 0), (0, -96)] {
      try await wait { Int(s.screen.x) == origin.0 && Int(s.screen.y) == origin.1 }
      let rect = CGRect(x: 10, y: 50, width: 256, height: 192)
      s.wirelessTouch(.down, at: .zero, in: rect)
      for phase in [Hbb_MeetDeskTouch.Phase.down, .up] {
        s.wirelessTouch(phase, at: CGPoint(x: rect.midX, y: rect.midY), in: rect)
      }
    }
    try await wait { s.closed }
    XCTAssertNil(s.image)
    XCTAssertFalse(s.acceptsInput)
    XCTAssertTrue(account.idle)
    XCTAssertTrue(s.failure?.contains("404") == true)
    await task.value
    try await account.call("POST", "logout")
  }

  @MainActor func testClientLockRejectsStaleSessionsAndRestoresAfterRelaunch() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let ca = try? Data(contentsOf: path) else { throw XCTSkip("未启动本地测试环境") }
    let login = Login(server: "https://127.0.0.1:43781", user: "fixture", password: "fixture-test", ca: ca)
    let key = UUID().uuidString, loginKey = UUID().uuidString
    defer { try? Vault.save(key, nil); try? Vault.save(loginKey, nil) }
    let client = try Account(login.server, ca: ca)
    try await client.login(login.user, login.password, "iPhone")
    try await client.pulse()
    let old = "fixture-lock-1", new = "fixture-lock-2"
    let gate = ClientLockController(key: key, loginKey: loginKey)
    gate.restore()
    gate.attach(client, login: login)
    XCTAssertEqual(gate.state?.locked, false)
    let hosts = try JSONDecoder().decode([Device].self, from: await client.call("GET", "devices"))
    let peer = try XCTUnwrap(hosts.first { $0.name.hasPrefix("Fixture") })
    let session = Session(client, peer, .tunnel, false)
    let task = Task { await session.run(group: true) }
    defer { session.finish(); task.cancel() }
    for _ in 0..<80 where !session.ready { try await Task.sleep(for: .milliseconds(50)) }
    XCTAssertTrue(session.ready)
    try await gate.change(lock: true, current: "", password: old, confirmation: old)
    XCTAssertTrue(gate.locked && session.closed && client.blocked)
    XCTAssertTrue(try Vault.contains(key))
    let resumed = ClientLockController(key: key, loginKey: loginKey)
    resumed.restore()
    resumed.beginUnlock()
    XCTAssertTrue(resumed.locked && resumed.requiresLogin)
    await resumed.unlock(password: "incorrect", accountPassword: login.password)
    XCTAssertTrue(resumed.locked && resumed.message.contains("锁定密码不正确"))
    await resumed.unlock(password: old, accountPassword: "")
    XCTAssertFalse(resumed.locked)
    XCTAssertFalse(try Vault.contains(key))
    XCTAssertTrue(client.blocked)
    let fresh = try XCTUnwrap(resumed.account)
    try await fresh.pulse()
    try await resumed.change(lock: false, current: old, password: new, confirmation: new)
    try await resumed.change(lock: true, current: "", password: "", confirmation: "")
    XCTAssertTrue(resumed.locked)
    await resumed.unlock(password: new, accountPassword: "")
    XCTAssertFalse(resumed.locked)
    // Simulate a lock that arrives independently of the UI. A 423 from any
    // ordinary endpoint must close the gate before the caller gets the error.
    let active = try XCTUnwrap(resumed.account)
    try await active.call("POST", "client-lock", ["action": "lock"])
    do {
      try await active.call("GET", "devices")
      XCTFail("Broker accepted a locked device")
    } catch let error as Account.ServiceError { XCTAssertEqual(error.status, 423) }
    XCTAssertTrue(resumed.locked && active.blocked)
    try Vault.save(loginKey, JSONEncoder().encode(login))
    let saved = ClientLockController(key: key, loginKey: loginKey)
    saved.restore()
    saved.beginUnlock()
    XCTAssertFalse(saved.requiresLogin)
    await saved.unlock(password: new, accountPassword: "")
    XCTAssertFalse(saved.locked)
    let heartbeat = try XCTUnwrap(saved.account)
    try await heartbeat.call("POST", "client-lock", ["action": "lock"])
    do {
      try await heartbeat.pulse()
      XCTFail("A locked heartbeat must stop the session")
    } catch { XCTAssertEqual(error.localizedDescription, "客户端已锁定") }
    XCTAssertTrue(saved.locked && heartbeat.blocked)
    // Simulate an expired bearer. Only authentication of the original identity
    // followed by the lock password can release this installation.
    let replacement = try Account(login.server, ca: ca)
    try await replacement.login(login.user, login.password, "iPhone")
    XCTAssertTrue(replacement.blocked)
    await saved.unlock(password: new, accountPassword: "")
    XCTAssertTrue(saved.locked && saved.requiresLogin)
    XCTAssertTrue(try Vault.contains(key))
    await saved.unlock(password: new, accountPassword: login.password)
    XCTAssertFalse(saved.locked)
    try await XCTUnwrap(saved.account).call("POST", "logout")
  }

  @MainActor func testLockedTerminalVerification() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let ca = try? Data(contentsOf: path) else { throw XCTSkip("未启动本地测试环境") }
    let account = try Account("https://127.0.0.1:43781", ca: ca)
    try await account.login("fixture", "fixture-test", "iPhone")
    try await account.pulse()
    let devices = try JSONDecoder().decode([Device].self, from: await account.call("GET", "devices"))
    let peer = try XCTUnwrap(devices.first { $0.name.hasPrefix("Fixture") })
    // For this synthetic terminal the loopback fixture emulates a locked Mac.
    let host = Device(id: peer.id, name: peer.name, platform: peer.platform == "windows" ? "windows" : "macOS",
      arch: peer.arch, online: true, sharing: true)
    var identity: HostPassword?
    for answer in ["", "incorrect", "fixture-local-only"] {
      let session = Session(account, host, .terminal, false)
      let task = Task { await session.run() }
      defer { session.finish(); task.cancel() }
      for _ in 0..<160 {
        if let reason = session.failure { throw Failure(reason) }
        if session.terminalVerification.waiting && session.delay == 37 { break }
        try await Task.sleep(for: .milliseconds(50))
      }
      XCTAssertTrue(session.terminalVerification.waiting)
      let credential = try XCTUnwrap(session.hostPassword)
      if let identity { XCTAssertEqual(identity, credential) }
      identity = credential
      XCTAssertEqual(session.delay, 37)
      XCTAssertFalse(session.ready)
      XCTAssertNil(session.terminal.owner)
      XCTAssertFalse(session.verifyingPassword)
      session.setForeground(false)
      session.replyTerminalPassword(Data("background".utf8), save: false)
      XCTAssertTrue(session.terminalVerification.waiting)
      session.setForeground(true)
      session.replyTerminalPassword(Data(answer.utf8), save: answer == "incorrect")
      for _ in 0..<100 where !session.ready && !session.closed {
        try await Task.sleep(for: .milliseconds(50))
      }
      switch answer {
      case "": XCTAssertEqual(session.failure, "已取消终端验证")
      case "incorrect": XCTAssertEqual(session.failure, "验证失败")
      default:
        XCTAssertTrue(session.ready)
        XCTAssertTrue(session.terminal.owner === session)
        XCTAssertFalse(session.canUseHostPassword)
      }
      XCTAssertFalse(session.terminalVerification.waiting)
      XCTAssertFalse(try XCTUnwrap(session.hostPassword).contains())
    }
    try await account.call("POST", "logout")
  }

  @MainActor func testInterruptedBatchRetriesOnlyMatchingDownloadVersions() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let ca = try? Data(contentsOf: path) else { throw XCTSkip("未启动本地测试环境") }
    let account = try Account("https://127.0.0.1:43781", ca: ca)
    try await account.login("fixture", "fixture-test", "iPhone")
    do {
      try await account.pulse()
      let devices = try JSONDecoder().decode([Device].self, from: await account.call("GET", "devices"))
      let host = try XCTUnwrap(devices.first { $0.name == "Fixture" })
      let session = Session(account, host, .files, false)
      let task = Task { await session.run() }
      let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
      defer {
        session.finish()
        task.cancel()
        try? FileManager.default.removeItem(at: folder)
      }
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      let files = session.files
      func wait(_ test: () -> Bool) async throws {
        for _ in 0..<160 {
          if let reason = session.failure { throw Failure(reason) }
          if test() { return }
          try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure("等待下载超时：" + files.notice)
      }
      try await wait { files.directory.path == "/test" }
      let batch = ["short.bin", "changed.bin", "test.txt", "pause.bin"].map { name in
        Hbb_FileEntry.with {
          $0.entryType = .file
          $0.name = name
          $0.size = name == "test.txt" ? 3 : 6
        }
      }
      files.enqueueDownloads(batch, to: DownloadTarget(folder: folder))
      try await wait { files.filename == "pause.bin" && files.progress == 3 }
      XCTAssertEqual(files.failures.map { $0.source.name }, ["short.bin", "changed.bin"])
      XCTAssertTrue(files.failures.allSatisfy { $0.reason == "接收长度不完整" })
      XCTAssertEqual(files.batchSaved, 1)
      files.pauseQueue()
      XCTAssertTrue(files.paused && files.resumableProgress)
      files.pauseQueue()
      try await wait { files.pendingCount == 0 && files.batchSaved == 2 }
      for item in files.failures {
        files.retryFailed(item)
        try await wait { files.pendingCount == 0 }
      }
      XCTAssertTrue(files.failures.isEmpty)
      XCTAssertEqual(files.batchSaved, 4)
      XCTAssertEqual(files.receivedCount, 4)
      for (name, body) in [("test.txt", "abc"), ("short.bin", "abc123"),
                           ("changed.bin", "XYZ789"), ("pause.bin", "abc123")] {
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: name)), Data(body.utf8))
      }
      // Bad blocks are scoped to one job. Later files and retries keep the same session.
      let names = ["wrong-index.bin", "broken.zst", "grew.bin", "blank.bin", "valid.bin"]
      files.enqueueDownloads(names.map { name in
        .with { $0.entryType = .file; $0.name = name; $0.size = 3 }
      }, to: DownloadTarget(folder: folder))
      try await wait { files.pendingCount == 0 }
      XCTAssertEqual(files.batchSaved, 1)
      XCTAssertEqual(files.failures.map { $0.source.name }, Array(names.dropLast()))
      XCTAssertEqual(files.failures.map(\.reason), ["文件序号无效", "数据解压失败", "远端文件已改变", "未知错误"])
      for item in files.failures {
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appending(path: item.source.name).path))
        files.retryFailed(item)
        try await wait { files.pendingCount == 0 }
      }
      XCTAssertEqual(files.batchSaved, names.count)
      XCTAssertTrue(files.failures.isEmpty)
      for name in names {
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: name)), Data("abc".utf8))
      }

      // A Save As provider can disappear after the remote host has sent the file.
      let unavailable = folder.appending(path: "unavailable")
      try Data([9]).write(to: unavailable)
      let renamed = DownloadTarget(folder: unavailable, rename: "文档.txt")
      files.enqueueDownloads([batch[2]], to: renamed)
      let job = files.job
      try await wait { !files.saving && (files.needsSaveLocation || !files.busy) }
      XCTAssertTrue(files.needsSaveLocation)
      XCTAssertTrue(files.failures.isEmpty)
      guard files.needsSaveLocation else { throw Failure("另存为未保留本地副本") }
      session.finish("网络中断")
      XCTAssertTrue(files.recoveryGroups.isEmpty)
      let existing = folder.appending(path: "文档.txt")
      try Data([42]).write(to: existing)
      files.finishSavePicker(.success(folder), job: job)
      for _ in 0..<200 where files.saving { try await Task.sleep(for: .milliseconds(10)) }
      XCTAssertEqual(files.job, job)
      XCTAssertEqual(files.pendingCount, 0)
      XCTAssertEqual(files.history.first?.path, "/test")
      XCTAssertEqual(files.history.first?.name, "文档 (1).txt")
      XCTAssertEqual(try Data(contentsOf: existing), Data([42]))
      XCTAssertEqual(try Data(contentsOf: folder.appending(path: "文档 (1).txt")), Data("abc".utf8))
    } catch {
      _ = try? await account.call("POST", "logout")
      throw error
    }
    try await account.call("POST", "logout")
  }

  @MainActor func testHiddenBatchRecoveryAfterBrowsingAndSecondDisconnect() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let ca = try? Data(contentsOf: path) else { throw XCTSkip("未启动本地测试环境") }
    let account = try Account("https://127.0.0.1:43781", ca: ca)
    try await account.login("fixture", "fixture-test", "iPhone")
    addTeardownBlock { _ = try? await account.call("POST", "logout") }
    try await account.pulse()
    let devices = try JSONDecoder().decode([Device].self, from: await account.call("GET", "devices"))
    let host = try XCTUnwrap(devices.first { $0.name == "Fixture" })
    func wait(_ session: Session, _ check: () -> Bool) async throws {
      for _ in 0..<140 {
        if let failure = session.failure { throw Failure(failure) }
        if check() { return }
        try await Task.sleep(for: .milliseconds(50))
      }
      throw Failure("等待下载目录超时")
    }
    let first = Session(account, host, .files, false)
    let running = Task { await first.run() }
    defer { first.finish(); running.cancel() }
    let files = first.files
    try await wait(first) { files.directory.path == "/test" }
    files.browsing = true
    files.navigate("/hidden", hidden: true)
    try await wait(first) { files.directory.path == "/hidden" }
    let entry = try XCTUnwrap(files.directory.entries.first)
    XCTAssertTrue(entry.isHidden)
    files.browser.current.query = "notes"
    files.browser.current.filterOpen = true
    files.browser.current.order = .largest
    files.browser.current.position.top = entry.name
    let review = DownloadReviewState()
    review.query = "txt"
    review.checkedTop = entry.fileID
    files.activeReview = review
    files.enqueueDownloads([entry])
    try await wait(first) { files.failures.count == 1 }
    review.query = "changed"
    files.browser.current.position.top = nil
    files.navigate("/unicode", hidden: false)
    try await wait(first) { files.directory.path == "/unicode" }
    XCTAssertFalse(files.hidden)
    files.browser.current.order = .recent
    first.finish("连接中断")

    let second = first.replacement()
    second.files.reconnect(from: files, choice: .downloads, path: "/hidden")
    second.finish("再次断开")
    let last = second.replacement()
    last.files.reconnect(from: second.files, choice: .downloads, path: "/hidden")
    let retry = Task { await last.run() }
    defer { last.finish(); retry.cancel() }
    let restored = last.files
    try await wait(last) { restored.directory.path == "/hidden" }
    XCTAssertEqual(restored.selected, [entry.fileID])
    XCTAssertTrue(restored.selecting && restored.hidden)
    XCTAssertEqual(restored.activeReview?.query, "txt")
    XCTAssertEqual(restored.activeReview?.checkedTop, entry.fileID)
    XCTAssertEqual(restored.activeReview?.selectedOnly, true)
    XCTAssertEqual(restored.browser.current.position.top, entry.name)
    XCTAssertEqual(restored.browser.current.query, "notes")
    XCTAssertEqual(restored.browser.current.order, .largest)
    XCTAssertEqual(restored.browser.past.last?.path, "/test")
    XCTAssertEqual(restored.pendingCount, 0)
    XCTAssertTrue(restored.failures.isEmpty)
  }

  @MainActor func testFileReconnectKeepsBrowsingSeparateFromUploadTarget() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let ca = try? Data(contentsOf: path) else { throw XCTSkip("未启动本地测试环境") }
    let account = try Account("https://127.0.0.1:43781", ca: ca)
    try await account.login("fixture", "fixture-test", "iPhone")
    addTeardownBlock { _ = try? await account.call("POST", "logout") }
    let devices = try JSONDecoder().decode([Device].self, from: await account.call("GET", "devices"))
    let host = try XCTUnwrap(devices.first { $0.name == "Fixture" })
    func waitForDirectory(_ session: Session) async throws {
      for _ in 0..<140 {
        if let failure = session.failure { throw Failure(failure) }
        if !session.files.directory.path.isEmpty && !session.files.loadingDirectory { return }
        try await Task.sleep(for: .milliseconds(50))
      }
      throw Failure("等待读取目录超时")
    }
    let first = Session(account, host, .files, false)
    let running = Task { await first.run() }
    defer { first.finish(); running.cancel() }
    try await waitForDirectory(first)
    let files = first.files
    let target = try XCTUnwrap(files.receiveDirectoryPath)
    XCTAssertEqual(target, "/test")
    files.browsing = true
    files.navigate("/unicode")
    try await waitForDirectory(first)
    XCTAssertEqual(files.directory.path, "/unicode")
    files.browser.current.query = "txt"
    files.browser.current.filterOpen = true
    files.browser.current.position.top = "é.txt"
    files.browser.current.order = .recent
    // Disconnect before the provider can read the queued file.
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let item = folder.appending(path: "reconnect.bin")
    try Data("abc".utf8).write(to: item)
    XCTAssertTrue(files.enqueueUploads([item], to: target))
    first.finish("网络中断")
    XCTAssertEqual(files.recoveryGroups.first?.path, target)
    let reconnect = first.replacement()
    reconnect.files.reconnect(from: files, choice: .browse)
    let retry = Task { await reconnect.run() }
    defer { reconnect.finish(); retry.cancel() }
    try await waitForDirectory(reconnect)
    let restored = reconnect.files
    XCTAssertEqual(restored.directory.path, "/unicode")
    XCTAssertEqual(restored.browser.current.query, "txt")
    XCTAssertTrue(restored.browser.current.filterOpen)
    XCTAssertEqual(restored.browser.current.position.top, "é.txt")
    XCTAssertEqual(restored.browser.current.order, .recent)
    XCTAssertEqual(restored.receiveDirectoryPath, target)
    XCTAssertTrue(restored.browsing)
    XCTAssertEqual(restored.pendingCount, 0)
    restored.revisit(backward: true)
    try await waitForDirectory(reconnect)
    XCTAssertEqual(restored.directory.path, target)
    restored.revisit(backward: false)
    try await waitForDirectory(reconnect)
    XCTAssertEqual(restored.directory.path, "/unicode")
    XCTAssertEqual(restored.browser.current.query, "txt")
    reconnect.finish()

    // Take the other recovery action from the same interrupted queue.
    let upload = first.replacement()
    upload.files.reconnect(from: files, choice: .uploads, path: target)
    let sending = Task { await upload.run() }
    defer { upload.finish(); sending.cancel() }
    try await waitForDirectory(upload)
    for _ in 0..<140 where upload.files.pendingCount > 0 {
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertEqual(upload.files.directory.path, target)
    XCTAssertTrue(upload.files.browsing)
    XCTAssertFalse(upload.files.browser.current.filterOpen)
    XCTAssertEqual(upload.files.sentCount, 1)
    XCTAssertEqual(upload.files.history.first?.name, item.lastPathComponent)
    XCTAssertEqual(upload.files.history.first?.path, target)
    XCTAssertTrue(upload.files.failures.isEmpty)
  }

  @MainActor func testGrantFailureReasonsAndReconnect() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let ca = try? Data(contentsOf: path) else { throw XCTSkip("未启动本地测试环境") }
    let account = try Account("https://127.0.0.1:43781", ca: ca)
    do {
      try await account.pulse()
      XCTFail("匿名心跳不应成功")
    } catch {
      XCTAssertEqual(error.localizedDescription, "账号登录已失效，请重新登录（401）")
    }
    try await account.login("fixture", "fixture-test", "iPhone")
    addTeardownBlock { _ = try? await account.call("POST", "logout") }
    let list = try JSONDecoder().decode([Device].self, from: await account.call("GET", "devices"))
    let host = try XCTUnwrap(list.first { $0.name == "Fixture" })
    let missing = Device(id: String(repeating: "0", count: 64), name: "Removed", platform: "android",
      arch: "arm64", online: true, sharing: true)
    let stale = Session(account, missing, .control, false)
    await stale.run()
    XCTAssertEqual(stale.failure, "无法访问此设备，请返回设备列表刷新（404）")

    func waitForState(_ session: Session) async throws {
      for _ in 0..<140 {
        if session.ready || session.closed { return }
        try await Task.sleep(for: .milliseconds(50))
      }
      throw Failure("等待授权超时")
    }
    let group = Session(account, host, .tunnel, false)
    let running = Task { await group.run(group: true) }
    defer { group.finish(); running.cancel() }
    try await waitForState(group)
    let grant = try XCTUnwrap(group.mappingGrant)
    let duplicate = Session(account, host, .tunnel, false)
    let second = Task { await duplicate.run(group: true) }
    defer { duplicate.finish(); second.cancel() }
    try await waitForState(duplicate)
    XCTAssertEqual(duplicate.failure, "请确认两端在线、主机已开启共享，并关闭已有的同类会话后重试（409）")
    XCTAssertTrue(group.ready)
    try await account.call("DELETE", "sessions/" + grant.id)
    for _ in 0..<140 {
      if group.closed { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertTrue(group.closed)
    XCTAssertNil(group.mappingGrant)
    XCTAssertEqual(group.failure, "会话授权已失效，请重新连接（404）")

    let retry = Session(account, host, .tunnel, false)
    let reconnect = Task { await retry.run(group: true) }
    defer { retry.finish(); reconnect.cancel() }
    try await waitForState(retry)
    XCTAssertNotEqual(try XCTUnwrap(retry.mappingGrant).id, grant.id)
    XCTAssertNil(retry.failure)
  }

  @MainActor func testSessions() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let ca = try? Data(contentsOf: path) else { throw XCTSkip("未启动本地测试环境") }
    let account = try Account("https://127.0.0.1:43781", ca: ca)
    try await account.login("fixture", "fixture-test", "iPhone")
    try await account.pulse()
    let list = try JSONDecoder().decode([Device].self, from: await account.call("GET", "devices"))
    XCTAssertFalse(try XCTUnwrap(list.first { $0.id == account.welcome?.deviceId }).sharing)
    let host = try XCTUnwrap(list.first { $0.name == "Fixture" })
    for mode in Mode.allCases {
      let s = Session(account, host, mode, false)
      let task = Task { await s.run(group: mode == .tunnel) }
      defer {
        s.finish()
        task.cancel()
      }
      func wait(_ test: () async throws -> Bool) async throws {
        for _ in 0..<160 {
          if try await test() { return }
          if let failure = s.failure { throw Failure(mode.rawValue + " " + failure) }
          try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure(mode.rawValue + " timeout " + s.status)
      }
      try await wait { s.ready }
      switch mode {
      case .control, .view:
        try await wait { s.image != nil }
        XCTAssertEqual(s.metrics.codec, mode == .control ? "HEVC" : "H.264")
        XCTAssertEqual(s.image?.width, 128)
        s.post(
          .with {
            $0.keyEvent.seq = "远程输入测试\nMeetDesk"
            $0.keyEvent.press = true
          })
        let surface = RemoteInput.Surface()
        surface.s = s
        s.surface = surface
        surface.watch = mode == .view
        surface.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        surface.picture = surface.frame.size
        surface.transform(CGPoint(x: 200, y: 150), CGPoint(x: 200, y: 150), 2)
        if mode == .control { try await wait { s.cursor != nil } }
        surface.begin(CGPoint(x: 100, y: 150))
        surface.stroke(CGPoint(x: 300, y: 150))
        surface.finishStroke(CGPoint(x: 300, y: 150))
        if mode == .control {
          try await wait { s.cursor?.x == 79.0 / 127.0 }
          XCTAssertFalse(surface.buttonHeld)
          surface.trackpad = true
          surface.viewport = Viewport()
          surface.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
          let p = CGPoint(x: 20, y: 40)
          XCTAssertFalse(surface.rect.contains(p))
          surface.begin(p, timestamp: 1)
          surface.finishStroke(p, timestamp: 1.05)
          surface.begin(p, timestamp: 1.1)
          surface.finishStroke(p, timestamp: 1.2) { [CGPoint(x: 60, y: 40), p] }
          surface.begin(p, timestamp: 2)
          surface.finishStroke(p, timestamp: 2.55)
          s.post(.with { $0.keyEvent.seq = "check gestures"; $0.keyEvent.press = true })
          try await wait { s.cursor?.x == 32.0 / 127.0 }
          surface.forwardKeys = true
          surface.forwardKeyDown(228, characters: "", flags: .control)
          surface.forwardKeyDown(227, characters: "", flags: [.control, .command])
          surface.forwardKeyDown(21, characters: "", unmodified: "r", flags: [.control, .command])
          NotificationCenter.default.post(name: .GCKeyboardDidDisconnect, object: nil)
          NotificationCenter.default.post(name: .GCKeyboardDidDisconnect, object: nil)
          surface.forwardKeyDown(30, characters: "!", unmodified: "1", flags: .shift)
          surface.forwardKeyDown(8, characters: "e\u{301}", unmodified: "e", flags: [])
          surface.forwardKeyDown(27, characters: "x\u{301}", unmodified: "x", flags: [])
          surface.releaseAll()
          let platform = s.peer.platform
          s.peer.platform = "Windows"
          s.sendText("cancel\nthis")
          surface.forwardKeyDown(41, characters: "", flags: [])
          XCTAssertFalse(s.sendingText)
          surface.forwardKeyDown(41, characters: "", flags: [])
          surface.forwardKeyUp(41, flags: [])
          s.peer.platform = platform
          surface.forwardKeyDown(41, characters: "", flags: [.control, .shift])
          surface.forwardKeyUp(41, flags: [])
          s.post(.with { $0.keyEvent.seq = "check keyboard"; $0.keyEvent.press = true })
          try await wait { s.cursor?.x == 48.0 / 127.0 }
        } else {
          XCTAssertNil(s.writer)
          let original = s.image
          s.refreshPicture()
          try await wait { s.index == 1 && s.image != nil && s.image !== original }
          XCTAssertEqual(s.screen.name, "external")
          let external = s.image
          s.refreshPicture()
          try await wait { s.displayMissing }
          XCTAssertNil(s.image)
          try await wait { s.index == 0 && s.image != nil && s.image !== external }
          XCTAssertEqual(s.screen.name, "panel")
          XCTAssertEqual(s.metrics.codec, "H.264")
          XCTAssertFalse(s.acceptsInput)
          XCTAssertNil(s.pendingDisplay)
        }
      case .files:
        try await wait { !s.files.directory.entries.isEmpty }
        s.files.download(s.files.directory.entries[0])
        try await wait { s.files.saved != nil }
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(s.files.saved)), Data("abc".utf8))
        let url = try XCTUnwrap(s.files.saved)
        s.files.send(url)
        try await wait { !s.files.busy }
        XCTAssertEqual(s.files.notice, "已上传")
        let sent = try XCTUnwrap(s.files.history.first)
        XCTAssertTrue(sent.upload)
        try await wait { !s.files.loadingDirectory }
        let sources = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: sources) }
        let batch = try ["conflict.bin", "same.bin", "refused.bin", "invalid.bin", "fresh.bin"].map { name in
          let source = sources.appending(path: name)
          try Data("abc".utf8).write(to: source)
          return source
        }
        let previousSent = s.files.sentCount
        s.files.enqueueUploads(batch, to: "/test")
        s.files.pauseQueue()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(s.files.paused)
        XCTAssertFalse(s.files.overwrite)
        XCTAssertNil(s.files.file)
        XCTAssertEqual(s.files.pendingCount, batch.count)
        s.files.pauseQueue()
        try await wait { s.files.overwrite }
        XCTAssertEqual(s.files.filename, "conflict.bin")
        XCTAssertNil(s.files.sending)
        s.files.skipUpload(job: s.files.job)
        try await wait { s.files.pendingCount == 0 && !s.files.loadingDirectory }
        XCTAssertEqual(s.files.sentCount, previousSent + 2)
        XCTAssertEqual(s.files.history.prefix(2).map(\.name), ["fresh.bin", "same.bin"])
        XCTAssertEqual(s.files.failures.map(\.reason), ["主机未确认上传", "文件序号无效"])
        s.files.retryFailed(try XCTUnwrap(s.files.failures.first))
        try await wait { s.files.pendingCount == 0 && !s.files.loadingDirectory }
        XCTAssertEqual(s.files.sentCount, previousSent + 3)
        XCTAssertEqual(s.files.history.first?.name, "refused.bin")
        XCTAssertEqual(s.files.history.first?.size, 3)
        XCTAssertEqual(s.files.failures.map(\.reason), ["文件序号无效"])
        s.files.navigate("/unicode")
        try await wait { s.files.directory.path == "/unicode" }
        let entries = s.files.directory.entries
        XCTAssertEqual(Set(entries.map(\.fileID)).count, 2)
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let selection = DownloadSelection(
          entries: entries, selected: [], query: "", selectedOnly: false)
        let review = DownloadSelection(
          entries: entries, selected: selection.toggleVisible(), query: "", selectedOnly: true)
        s.files.enqueueDownloads(review.checked, to: DownloadTarget(folder: folder))
        try await wait { s.files.batchSaved == 2 }
        let saved = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(try Set(saved.map { try Data(contentsOf: $0) }), [Data("one".utf8), Data("two".utf8)])
        try await wait { s.files.canLocate }
        s.files.browsing = true
        s.files.browser.current.query = "txt"
        s.files.selected = [entries[1].fileID]
        let position = HistoryPosition(fromQueue: true, query: "test", top: sent.id)
        XCTAssertTrue(s.files.locate(sent, position: position))
        try await wait { s.files.highlighted == sent.name }
        s.finish("应用已进入后台")
        await task.value
        let replacement = s.replacement()
        let files = replacement.files
        files.reconnect(from: s.files, choice: .browse)
        let run = Task { await replacement.run() }
        defer { replacement.finish(); run.cancel() }
        func waitForListing(_ path: String) async throws {
          for _ in 0..<160 {
            if let failure = replacement.failure { throw Failure(failure) }
            if !files.loadingDirectory && files.directory.path == path { return }
            try await Task.sleep(for: .milliseconds(50))
          }
          throw Failure("未能重新读取目录 " + path)
        }
        try await waitForListing("/test")
        XCTAssertEqual(files.highlighted, sent.name)
        XCTAssertFalse(files.backVisitsDirectory)
        let restored = try XCTUnwrap(files.returnToHistory())
        XCTAssertTrue(restored.fromQueue)
        XCTAssertEqual(restored.query, "test")
        XCTAssertEqual(restored.top, sent.id)
        try await waitForListing("/unicode")
        XCTAssertTrue(files.browsing)
        XCTAssertEqual(files.browser.current.query, "txt")
        XCTAssertEqual(files.selected, [entries[1].fileID])
        XCTAssertNil(files.highlighted)
        XCTAssertEqual(files.pendingCount, 0)
        replacement.finish()
        await run.value
      case .terminal:
        let ui = UIHostingController(rootView: Console(terminal: s.terminal))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = ui
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await wait { s.terminal.status.contains("42") }
        let web = try XCTUnwrap(s.terminal.web)
        // The open acknowledgement and initial output arrive in separate packets.
        func waitForOutput(_ expected: String) async throws {
          try await wait {
            let output = try await web.evaluateJavaScript("readableOutput(1).text")
            return output as? String == expected
          }
        }
        try await waitForOutput("Fixture terminal ready")
        s.terminal.create()
        try await wait { s.terminal.active.contains(2) }
        try await wait {
          let result = try await web.evaluateJavaScript("readableOutput(2)?.text")
          return result as? String == "Fixture terminal ready"
        }
        s.terminal.select(1)
        try s.terminal.handle(.with {
          $0.data.terminalID = 2
          $0.data.data = Data("\u{1b}[5n".utf8)
        })
        try await wait {
          let result = try await web.evaluateJavaScript(
            "terms.get(2).buffer.active.getLine(1)?.translateToString(true)")
          return result as? String == "STATUS OK"
        }
        XCTAssertEqual(s.terminal.selected, 1)
        try await waitForOutput("Fixture terminal ready")
        try s.terminal.handle(
          .with {
            $0.data.terminalID = 1
            $0.data.data = Data("hello".utf8)
          })
        try await waitForOutput("Fixture terminal ready\nhello")
        let line = try await web.evaluateJavaScript(
          "active.buffer.active.getLine(1).translateToString(true)")
        XCTAssertEqual(line as? String, "hello")
        XCTAssertTrue(s.terminal.resumable)
        try s.terminal.handle(
          .with {
            $0.data.terminalID = 1
            $0.data.data = Data("\u{1b}[?2004h".utf8)
          })
        XCTAssertFalse(s.terminal.paste("stale", enter: true, to: 2))
        XCTAssertTrue(s.terminal.paste("测试\n粘贴", enter: false, to: 1))
        XCTAssertTrue(s.terminal.paste("发送", enter: true, to: 1))
        for _ in 0..<60 {
          let result = try await web.evaluateJavaScript("readableOutput(1).text")
          if (result as? String)?.hasSuffix("PASTE OK") == true { break }
          try await Task.sleep(for: .milliseconds(50))
        }
        s.finish("测试断开")
        XCTAssertTrue(s.terminal.frozen)
        try s.terminal.handle(
          .with {
            $0.data.terminalID = 1
            $0.data.data = Data("ignored".utf8)
          })
        let frozen = try await web.evaluateJavaScript(
          "active.options.disableStdin && active.buffer.active.getLine(1).translateToString(true)")
        XCTAssertEqual(frozen as? String, "hello")
        let text = try await web.evaluateJavaScript("readableOutput(1).text")
        XCTAssertEqual(text as? String, "Fixture terminal ready\nhello\nPASTE OK")
      case .tunnel:
        let first = try XCTUnwrap(s.addMapping())
        s.tunnel.remote = "43808"
        let second = try XCTUnwrap(s.addMapping())
        try await wait { first.tunnel.bound > 0 && second.tunnel.bound > 0 }
        XCTAssertNotEqual(first.tunnel.bound, second.tunnel.bound)
        let reserved = first.tunnel.bound
        s.tunnel.local = String(reserved)
        let conflict = try XCTUnwrap(s.addMapping())
        try await wait { conflict.closed }
        XCTAssertTrue(s.mappingError.contains("本机端口 \(reserved) 已被占用"), s.mappingError)
        XCTAssertEqual(s.mappings.count, 2)
        XCTAssertEqual(first.tunnel.bound, reserved)
        s.removeMapping(first)
        XCTAssertTrue(first.closed)
        XCTAssertEqual(s.mappings.count, 1)
        let replacement = try XCTUnwrap(s.addMapping())
        try await wait { replacement.closed || replacement.tunnel.bound == reserved }
        XCTAssertEqual(replacement.tunnel.bound, reserved)
        XCTAssertTrue(s.mappingError.isEmpty)
        s.removeMapping(replacement)
        XCTAssertTrue(second.ready)
        let refused = NWConnection(
          host: "127.0.0.1", port: try XCTUnwrap(NWEndpoint.Port(rawValue: second.tunnel.bound)), using: .tcp)
        refused.start(queue: .global())
        defer { refused.cancel() }
        try await wait { second.status == "无法连接目标端口" }
        XCTAssertTrue(second.tunnel.channels.isEmpty)
        XCTAssertTrue(second.ready)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: second.tunnel.bound))
        let clients = (0..<3).map { _ in
          NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        }
        defer { clients.forEach { $0.cancel() } }
        for client in clients { client.start(queue: .global()) }
        try await wait {
          second.tunnel.channels.count == clients.count
            && second.tunnel.channels.values.allSatisfy { $0.window.opened }
        }
        let ids = Set(second.tunnel.channels.keys)
        func echo(_ client: NWConnection, _ tag: UInt8, blocks: Int) -> XCTestExpectation {
          // Different patterns and tails expose misrouted frames, even at window boundaries.
          var payload = Data()
          for index in 0..<blocks {
            payload.append(Data(repeating: tag &+ UInt8(index), count: 32768))
          }
          payload.append(contentsOf: [0, tag, 255])
          let expected = payload
          let done = expectation(description: "mapped echo \(tag)")
          client.send(content: expected, completion: .idempotent)
          client.receive(minimumIncompleteLength: expected.count, maximumLength: expected.count) {
            data, _, _, error in
            XCTAssertNil(error)
            XCTAssertEqual(data, expected)
            done.fulfill()
          }
          return done
        }
        let transfers = clients.enumerated().map { index, client in
          echo(client, UInt8(index * 64), blocks: 32 + index)
        }
        await fulfillment(of: transfers, timeout: 12)
        if ProcessInfo.processInfo.environment["MEETDESK_TUNNEL_IDLE"] == "1" {
          print("Tunnel idle check started")
          try await Task.sleep(for: .seconds(125))
          print("Tunnel idle check resumed")
        }
        XCTAssertTrue(second.ready)
        XCTAssertEqual(Set(second.tunnel.channels.keys), ids)
        clients[1].cancel()
        try await wait { second.tunnel.channels.count == 2 }
        let reuse = [echo(clients[0], 42, blocks: 0), echo(clients[2], 255, blocks: 9)]
        await fulfillment(of: reuse, timeout: 8)
        XCTAssertEqual(second.status, "已连接")
        XCTAssertEqual(s.mappings.count, 1)
        let socket = clients[0]
        let ended = expectation(description: "Disconnect closes the active client socket")
        socket.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, eof, error in
          XCTAssertTrue(eof || error != nil)
          ended.fulfill()
        }
        s.finish()
        await fulfillment(of: [ended], timeout: 4)
        XCTAssertTrue(second.closed)
        XCTAssertTrue(second.tunnel.channels.isEmpty)
        XCTAssertEqual(second.tunnel.bound, 0)
      }
      if mode == .view {
        try await account.call("DELETE", XCTUnwrap(s.path))
        try await wait { s.closed }
        XCTAssertTrue(s.failure?.contains("授权") == true)
      }
      s.finish()
      await task.value
    }
    try await account.call("POST", "logout")
  }
}

extension Integration {
  func testMoonlightStandardVideo() async throws {
    let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios")
    let video = Video()
    for ext in ["h264", "hevc", "h264"] {
      guard let bytes = try? Data(contentsOf: base.appending(path: "test." + ext)) else {
        throw XCTSkip("未生成测试视频")
      }
      let result = try await video.decodeStream(bytes, hevc: ext == "hevc", color: .standard)
      guard case .picture(let image, let pq) = result else {
        return XCTFail("Missing standard frame")
      }
      XCTAssertEqual(image.width, 128)
      XCTAssertEqual(image.height, 96)
      XCTAssertFalse(pq)
    }
  }

  func testVideo() async throws {
    let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios")
    let video = Video()
    var frames = [Hbb_VideoFrame]()
    for ext in ["h264", "hevc", "vp9", "ivf"] {
      guard let bytes = try? Data(contentsOf: base.appending(path: "test." + ext)) else {
        throw XCTSkip("未生成测试视频")
      }
      var f = Hbb_VideoFrame()
      var packet = Hbb_EncodedVideoFrame()
      packet.data = (ext == "vp9" || ext == "ivf") ? Data(bytes.dropFirst(44)) : bytes
      packet.key = true
      if ext == "h264" {
        f.h264S.frames = [packet]
      } else if ext == "hevc" {
        f.h265S.frames = [packet]
      } else if ext == "ivf" {
        f.vp8S.frames = [packet]
      } else {
        f.vp9S.frames = [packet]
      }
      frames.append(f)
    }
    // Switch both ways between VideoToolbox and libvpx. A parameterless
    // keyframe after a switch must not reuse the previous stream's SPS/PPS.
    var firstIDR: Data?
    AnnexDecoder.forEachUnit(frames[0].h264S.frames[0].data) { unit in
      if firstIDR == nil && unit[0] & 31 == 5 { firstIDR = Data(unit) }
    }
    let idr = try XCTUnwrap(firstIDR)
    let bare = Hbb_VideoFrame.with {
      $0.h264S.frames = [.with { $0.data = Data([0, 0, 0, 1]) + idr }]
    }
    for _ in 0..<4 {
      for i in [0, 1, 0, 2, 3] {
        let image = try await video.decode(frames[i])
        XCTAssertEqual(image?.width, 128)
        XCTAssertEqual(image?.height, 96)
      }
      let stale = try await video.decode(bare)
      XCTAssertNil(stale)
    }
  }
}
extension Integration {
  @MainActor func testSecureWebSocket() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let ca = try? Data(contentsOf: path) else { throw XCTSkip("未启动本地测试环境") }
    let imported = try await Login.importCertificate(path)
    XCTAssertEqual(imported, ca)
    let account = try Account("https://127.0.0.1:43781", ca: imported)
    let wire = Wire()
    defer { wire.close() }
    try wire.connect("wss://127.0.0.1:43784/ws", 0, account.http)
    let packet = Hbb_Message.with { $0.misc.refreshVideo = true }
    try await wire.send(packet)
    let returned = try await wire.message()
    XCTAssertEqual(returned, packet)

    let stalled = Wire()
    defer { stalled.close() }
    try stalled.connect("wss://127.0.0.1:43784/ws", 0, account.http, seconds: 0.6)
    try await stalled.send(packet)
    let echoed = try await stalled.message()
    XCTAssertEqual(echoed, packet)
    do { _ = try await stalled.read(); XCTFail("握手超时后仍可读取") }
    catch { XCTAssertEqual(error.localizedDescription, "连接超时") }
  }
}

extension Integration {
  @MainActor func testCoveredProfilesAndTerminalIdentity() throws {
    let account = try Account("https://127.0.0.1", ca: nil)
    let device = Device(
      id: UUID().uuidString, name: "fixture", platform: "android",
      arch: "arm64", online: true, sharing: true)
    let s = Session(account, device, .control, false)
    s.fps = 165
    s.screen.width = 1920
    s.screen.height = 1080
    s.budget = 16000
    let normal = s.options()
    XCTAssertEqual(normal.customFps, 144)
    s.coverVideo(true)
    XCTAssertEqual(s.options().customFps, 5)
    XCTAssertEqual(s.options().customImageQuality, 12 << 8)
    XCTAssertEqual(s.liveProfile.fps, 165)
    s.peer.meetdeskLiveDisplay = true
    XCTAssertEqual(s.liveProfile.fps, 5)
    XCTAssertEqual(s.liveProfile.bitrateKbps, 1000)
    s.minLiveRate = 500
    XCTAssertEqual(s.liveProfile.bitrateKbps, 500)
    s.coverVideo(false)
    XCTAssertEqual(s.options(), normal)
    XCTAssertEqual(s.liveProfile.bitrateKbps, 16000)
    XCTAssertEqual(s.liveProfile.fps, 165)
    s.tunnel.host = "  "
    XCTAssertFalse(s.tunnel.valid)
    func open(_ pid: UInt32) throws -> Terminal {
      let t = Terminal()
      t.start(s)
      try t.handle(
        .with {
          $0.opened.terminalID = 1
          $0.opened.pid = pid
          $0.opened.success = true
          $0.opened.serviceID = "mdterm1-test"
          $0.opened.persistentSessions = [-1, 0, 1, 2, 2, 3, 4, 5, 6, 7, 8, 9, Int32.max]
        })
      return t
    }
    let output = OutputSnapshot(title: "Fixture", text: "📱A.b | a.B | abc")
    XCTAssertEqual(
      output.ranges("a.b"), [NSRange(location: 2, length: 3), NSRange(location: 8, length: 3)])
    XCTAssertTrue(output.ranges("").isEmpty)
    let original = try open(42)
    defer { UserDefaults.standard.removeObject(forKey: original.selectedKey) }
    XCTAssertEqual(original.ids, Array(1...8))
    original.rename("开发", in: 1)
    let resumed = try open(42)
    XCTAssertEqual(resumed.title(1), "开发")
    resumed.freeze()
    resumed.select(2)
    XCTAssertEqual(resumed.selected, 2)
    resumed.select(9)
    XCTAssertEqual(resumed.selected, 2)
    XCTAssertEqual(try open(43).title(1), "会话 1")
  }
}
