import CryptoKit
import GameController
import ImageIO
import LocalAuthentication
import Network
import Observation
import Security
import UIKit
import UniformTypeIdentifiers
import XCTest
import os

@testable import MeetDesk

private extension Video {
  // Hold the decoder actor while the simulated transport delivers control packets.
  func stall(_ started: XCTestExpectation, until release: DispatchSemaphore) {
    started.fulfill()
    _ = release.wait(timeout: .now() + 0.5)
  }
}

final class ClientTests: XCTestCase {
  @MainActor func testExternalDisplaySceneRegistration() throws {
    let manifest = try XCTUnwrap(Bundle.main.infoDictionary?["UIApplicationSceneManifest"] as? [String: Any])
    let configurations = try XCTUnwrap(manifest["UISceneConfigurations"] as? [String: [[String: Any]]])
    let role = UISceneSession.Role.windowExternalDisplayNonInteractive.rawValue
    let name = try XCTUnwrap(configurations[role]?.first?["UISceneDelegateClassName"] as? String)
    XCTAssertEqual(name, NSStringFromClass(DesktopDisplayDelegate.self))
    XCTAssertTrue(NSClassFromString(name) === DesktopDisplayDelegate.self)
    XCTAssertFalse(DesktopOutput.shared.screens.contains { $0.session.role == .windowApplication })
  }

  func testWirelessInboxBindsSceneAndExpiresOriginalInvite() {
    let id = String(repeating: "a", count: 64)
    let invite = WirelessInvitation(id: "A-1", device: id, name: "Work", platform: "macos")
    XCTAssertTrue(invite.valid(controller: "other"))
    XCTAssertFalse(invite.valid(controller: id))
    for invalid in [
      WirelessInvitation(id: "", device: id, name: "Work", platform: "macos"),
      WirelessInvitation(id: "A", device: id + "b", name: "Work", platform: "windows"),
      WirelessInvitation(id: "A", device: id, name: "Work", platform: "ios"),
      WirelessInvitation(id: "A", device: id, name: "", platform: "linux"),
    ] { XCTAssertFalse(invalid.valid(controller: "other")) }
    var inbox = WirelessInbox()
    let now = ContinuousClock.now, owner = UUID(), other = UUID()
    inbox.refresh(invite, in: owner, now: now)
    inbox.refresh(invite, in: other, now: now)
    XCTAssertEqual(inbox.offer(in: owner), invite)
    XCTAssertNil(inbox.offer(in: other))
    XCTAssertFalse(inbox.dismiss(invite, in: other))
    inbox.refresh(invite, in: owner, now: now + .seconds(44))
    XCTAssertFalse(inbox.dismiss(invite, in: owner, now: now + .seconds(45)))
    inbox.refresh(invite, in: owner)
    XCTAssertNil(inbox.pending)
    let fresh = WirelessInvitation(id: "A-2", device: id, name: "Work", platform: "macos")
    inbox.refresh(fresh, in: other)
    inbox.refresh(nil, in: other)
    XCTAssertFalse(inbox.dismiss(fresh, in: other))
    inbox.refresh(fresh, in: owner)
    XCTAssertTrue(inbox.dismiss(fresh, in: owner))
    XCTAssertFalse(inbox.dismiss(fresh, in: owner))
  }

  func testWirelessPanelRejectsPhysicalAndReplacedScreens() throws {
    let original = Hbb_DisplayInfo.with { $0.name = "primary"; $0.width = 128; $0.height = 96 }
    var extra = original
    extra.name = "new"
    extra.x = 128
    let info = Hbb_PeerInfo.with { $0.platform = "Mac OS"; $0.displays = [original] }
    let capabilities = HostControls(#"{"meetdesk_native_displays":true}"#)
    var panel = WirelessPanel()
    XCTAssertThrowsError(try panel.begin(info, platform: "macos", controls: HostControls()))
    XCTAssertThrowsError(try panel.begin(info, platform: "windows", controls: capabilities))
    try panel.begin(info, platform: "macos", controls: capabilities)
    XCTAssertNil(try panel.update([original, extra]))
    XCTAssertFalse(try panel.confirm(Hbb_SwitchDisplay()))
    for invalid: [String: Int32] in [[:], ["primary": 1], ["new": 0], ["new": 2, "other": 1]] {
      XCTAssertThrowsError(try panel.acknowledge(invalid))
    }
    try panel.acknowledge(["new": 2])
    XCTAssertThrowsError(try panel.acknowledge(["new": 3]))
    XCTAssertThrowsError(try panel.update([original, extra, extra]))
    XCTAssertNil(try panel.update([original]))
    XCTAssertEqual(try panel.update([original, extra]), 1)
    XCTAssertFalse(panel.accepts(1))
    var ack = Hbb_SwitchDisplay.with { $0.display = 1; $0.x = 128; $0.width = 128; $0.height = 96 }
    XCTAssertTrue(try panel.confirm(ack))
    XCTAssertTrue(panel.accepts(1))
    XCTAssertFalse(panel.accepts(0))
    XCTAssertTrue(panel.contains(x: 128, y: 0))
    XCTAssertFalse(panel.contains(x: 256, y: 0))
    XCTAssertThrowsError(try panel.confirm(Hbb_SwitchDisplay()))
    ack.width += 1
    XCTAssertThrowsError(try panel.confirm(ack))
    XCTAssertThrowsError(try panel.update([original]))
    XCTAssertThrowsError(try panel.update([extra, original]))
    XCTAssertThrowsError(try panel.update([original, original]))
    extra.height += 1
    XCTAssertThrowsError(try panel.update([original, extra]))
  }

  @MainActor func testWirelessSessionRequiresSwitchAndFrameBeforeInput() async throws {
    let offer = WirelessInvitation(id: "A", device: String(repeating: "b", count: 64),
      name: "Host", platform: "linux")
    let receiver = WirelessDisplay(offer)
    let account = try Account("https://localhost", ca: nil)
    let s = Session(account, offer.host, .control, false, wireless: receiver)
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = gate
    defer { s.finish(); gate.cancel() }
    let physical = Hbb_DisplayInfo.with { $0.name = "primary"; $0.width = 128; $0.height = 96 }
    var extra = physical
    extra.name = "extra"
    extra.x = -128
    try await s.handle(.with {
      $0.loginResponse.peerInfo = .with {
        $0.platform = "Linux"
        $0.platformAdditions = #"{"meetdesk_native_displays":true}"#
        $0.displays = [physical]
      }
    })
    XCTAssertTrue(receiver.panel.requested)
    XCTAssertTrue(s.replacement().closed)
    try await s.handle(.with { $0.peerInfo.displays = [physical, extra] })
    XCTAssertNil(s.pendingDisplay)
    try await s.handle(.with {
      $0.messageBox.msgtype = "meetdesk-display-updated"
      $0.messageBox.title = #"{"extra":8}"#
    })
    XCTAssertEqual(s.pendingDisplay, 1)
    XCTAssertEqual(s.index, -1)
    try await s.handle(blueFrame(display: 1))
    XCTAssertNil(s.image)
    XCTAssertFalse(s.acceptsInput)
    try await s.handle(.with {
      $0.misc.switchDisplay = .with { $0.display = 1; $0.x = -128; $0.width = 128; $0.height = 96 }
    })
    XCTAssertEqual(s.index, 1)
    try await s.handle(blueFrame(display: 0))
    XCTAssertNil(s.image)
    XCTAssertFalse(s.acceptsInput)
    XCTAssertFalse(receiver.allows(.with { $0.mouseEvent.x = -1 }, session: s))
    XCTAssertFalse(receiver.allows(.with { $0.misc.switchDisplay.display = 0 }, session: s))
    XCTAssertFalse(receiver.allows(.with { $0.misc.restartRemoteDevice = true }, session: s))
    XCTAssertFalse(receiver.allows(.with { $0.misc.toggleVirtualDisplay.on = true }, session: s))
    do {
      try await s.handle(.with { $0.peerInfo.displays = [physical] })
      XCTFail("The session must terminate when the owned display disappears")
    } catch { XCTAssertTrue(error.localizedDescription.contains("移除")) }
  }

  func testClientLockValidationAndPayloads() throws {
    let fresh = ClientLockState(locked: false, configured: false)
    let configured = ClientLockState(locked: false, configured: true)
    let key = String(repeating: "🌍", count: 8)
    XCTAssertTrue(ClientLockState.valid(key))
    XCTAssertTrue(ClientLockState.valid(String(repeating: "🌍", count: 128)))
    for bad in ["abcdefg", "        ", "password\t", "abc\0defgh", String(repeating: "a", count: 129)] {
      XCTAssertFalse(ClientLockState.valid(bad))
    }
    XCTAssertThrowsError(try fresh.change(lock: true, current: "", password: "1234567é",
      confirmation: "1234567e\u{301}"))
    XCTAssertEqual(try fresh.change(lock: true, current: "", password: key, confirmation: key),
      ["action": "lock", "password": key])
    XCTAssertEqual(try configured.change(lock: true, current: "old", password: key, confirmation: key),
      ["action": "lock"])
    XCTAssertEqual(try fresh.change(lock: false, current: "", password: key, confirmation: key),
      ["action": "setPassword", "password": key])
    XCTAssertThrowsError(try configured.change(lock: false, current: "", password: key, confirmation: key))
    XCTAssertEqual(try configured.change(lock: false, current: "old", password: key, confirmation: key),
      ["action": "setPassword", "password": key, "currentPassword": "old"])
    let legacy = Data(#"{"token":"t","deviceId":"id","transport":{"rendezvous":"","relay":"","key":""}}"#.utf8)
    XCTAssertNil(try JSONDecoder().decode(Welcome.self, from: legacy).clientLock)
    for (code, text) in [(403, "锁定密码"), (429, "稍后"), (423, "已锁定"), (404, "升级")] {
      XCTAssertTrue(Account.ServiceError(code, method: "POST", path: "client-lock")
        .localizedDescription.contains(text))
    }
  }

  @MainActor func testClientLockRestoreFailsClosedAndStoresNoPassword() throws {
    let key = UUID().uuidString
    defer { try? Vault.save(key, nil) }
    let gate = ClientLockController(key: key, loginKey: UUID().uuidString)
    try Vault.save(key, Data([0xff]))
    gate.restore()
    XCTAssertFalse(gate.ready)
    let identity = LockedClient(Login(server: "https://localhost", user: "fixture", password: "secret"),
      deviceID: "device")
    XCTAssertEqual(identity.masked, "f••••e")
    let data = try JSONEncoder().encode(identity)
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
    XCTAssertEqual(Set(object.keys), ["server", "user", "deviceID"])
    try Vault.save(key, data)
    gate.restore()
    XCTAssertTrue(gate.ready && gate.locked)
    gate.beginUnlock()
    XCTAssertTrue(gate.requiresLogin)
    gate.cancelUnlock()
    gate.setActive(false)
    XCTAssertTrue(gate.locked)
    XCTAssertNil(gate.account)
    XCTAssertTrue(try Vault.contains(key))
  }

  @MainActor func testClientLockStopsSessionsAndRejectsLateReplies() async throws {
    let account = try Account("https://localhost", ca: nil)
    let host = Device(id: "x", name: "test", platform: "windows", arch: "x64", online: true, sharing: true)
    let sessions = Mode.allCases.map { Session(account, host, $0, false) }
    for session in sessions { account.register(session) { session.finish("locked") } }
    account.updateLock(.init(locked: true, configured: true))
    account.updateLock(.init(locked: false, configured: true))
    XCTAssertTrue(account.blocked)
    XCTAssertEqual(account.clientLock?.locked, true)
    for session in sessions {
      XCTAssertTrue(session.closed)
      let next = session.replacement()
      await next.run()
      XCTAssertTrue(next.closed)
      XCTAssertEqual(next.failure, "客户端已锁定")
    }
    do {
      try await account.call("GET", "devices")
      XCTFail("Locked account may not fetch devices")
    } catch { XCTAssertEqual(error.localizedDescription, "客户端已锁定") }
  }

  @MainActor func testSessionPulseReusesOnlyFreshSuccessAndAlwaysRenews() async throws {
    let pulse = SessionPulse()
    let start = ContinuousClock.now
    var calls = 0
    let send: () async throws -> Void = { calls += 1 }
    try await pulse.send(starting: false, now: start, request: send)
    try await pulse.send(starting: true, now: start + .seconds(3), request: send)
    XCTAssertEqual(calls, 1)
    try await pulse.send(starting: true, now: start + .seconds(4), request: send)
    try await pulse.send(starting: false, now: start + .seconds(5), request: send)
    XCTAssertEqual(calls, 3)
    do {
      try await pulse.send(starting: false, now: start + .seconds(6)) { throw Failure("offline") }
      XCTFail("Failed pulse must reach the caller")
    } catch is Failure {}
    try await pulse.send(starting: true, now: start + .seconds(7), request: send)
    XCTAssertEqual(calls, 4)
  }

  @MainActor func testConcurrentSessionStartsSharePulse() async throws {
    let pulse = SessionPulse()
    var calls = 0
    let send: () async throws -> Void = {
      calls += 1
      try await Task.sleep(for: .milliseconds(40))
    }
    let refresh = Task { try await pulse.send(starting: false, request: send) }
    while calls == 0 { await Task.yield() }
    try await pulse.send(starting: true, request: send)
    try await refresh.value
    XCTAssertEqual(calls, 1)
  }

  func testDeviceLimitDoesNotInvalidateSavedPassword() {
    XCTAssertThrowsError(try Account.checkedResponse(Data(), status: 409, method: "POST", path: "login")) { error in
      XCTAssertFalse(error is LoginFailure)
      XCTAssertTrue(error.localizedDescription.contains("账号设备上限"))
    }
    XCTAssertThrowsError(try Account.checkedResponse(Data(), status: 409, method: "POST", path: "sessions")) { error in
      XCTAssertTrue(error.localizedDescription.contains("会话"))
    }
    XCTAssertThrowsError(try Account.checkedResponse(Data(), status: 401, method: "POST", path: "login")) { error in
      XCTAssertTrue(error is LoginFailure)
    }
  }

  func testOnlyLeaseRenewalReportsExpiredAuthorization() {
    for (method, path) in [("GET", "sessions/abc/direct"), ("DELETE", "sessions/abc"),
                           ("GET", "devices/abc"), ("GET", "sessions/")] {
      let error = Account.ServiceError(404, method: method, path: path)
      XCTAssertEqual(error.localizedDescription, "账号服务返回 404")
    }
    XCTAssertEqual(Account.ServiceError(409, method: "DELETE", path: "devices/abc").localizedDescription,
      "账号服务返回 409，设备或会话状态已改变")
  }

  @MainActor func testFraming() async throws {
    for count in [0, 1, 63, 64, 16383, 16384, 4_194_303, 4_194_304] {
      let frame = Wire.frame(Data(count: count))
      let n = Int(frame[0] & 3) + 1
      XCTAssertEqual(frame.count, count + n)
      XCTAssertEqual(frame.prefix(n).reversed().reduce(0) { ($0 << 8) + Int($1) } >> 2, count)
    }
  }
  @MainActor func testSignature() async throws {
    let key = Curve25519.Signing.PrivateKey()
    var peer = Hbb_IdPk()
    peer.id = "test"
    peer.pk = Data(repeating: 1, count: 32)
    let data = try peer.serializedData()
    let signed = try key.signature(for: data) + data
    let pub = key.publicKey.rawRepresentation
    XCTAssertEqual(try Wire.identity("test", pub, signed), peer)
    XCTAssertThrowsError(try Wire.identity("other", pub, signed))
    XCTAssertThrowsError(try Wire.identity("test", pub, signed + Data([1])))
  }
  func testDeviceRequestsKeepIdentifierInOnePathComponent() throws {
    let account = try Account("https://localhost/desk", ca: nil)
    for id in ["", ".", ".."] {
      XCTAssertThrowsError(try account.deviceURL(id))
    }
    let endpoint = "https://localhost/desk/v1/devices/office%2Fdesk%3F%23%252F"
    XCTAssertEqual(try account.deviceURL("office/desk?#%2F").absoluteString, endpoint)
    XCTAssertEqual(try account.deviceURL("office/desk?#%2F", wallpaper: true).absoluteString,
      endpoint + "/wallpaper")
    XCTAssertEqual(try account.deviceURL("abc-123", wallpaper: true).absoluteString,
      "https://localhost/desk/v1/devices/abc-123/wallpaper")
  }

  func testInvalidEndpoint() throws {
    for s in [
      "http://localhost", "https://user@localhost", "https://localhost/?x",
      "https://localhost/#test",
    ] { XCTAssertThrowsError(try Account(s, ca: nil)) }
    XCTAssertThrowsError(try Account("https://localhost", ca: Data([1])))
  }
  @MainActor func testViewOnly() async throws {
    let s = Session(
      try Account("https://localhost", ca: nil),
      Device(id: "x", name: "x", platform: "android", arch: "arm64", online: true, sharing: true),
      .view, false)
    s.ready = true
    s.post(.with { $0.keyEvent.seq = "x" })
    s.post(.with { $0.mouseEvent.mask = 9 })
    s.post(.with { $0.misc.meetdeskShutdown = true })
    s.post(.with { $0.clipboard.content = Data([1]) })
    XCTAssertNil(s.writer)
    s.finish()
  }
}

extension ClientTests {
  func testUploadVersionIdentifiesContentAcrossExports() {
    let now: UInt64 = 2_000_000
    let first = UploadVersion(hash: "a", previous: nil, now: now, original: 120)
    XCTAssertFalse(first.matching)
    let exported = UploadVersion(hash: "a", previous: first.value, now: now + 10, original: 999)
    XCTAssertTrue(exported.matching)
    XCTAssertEqual(exported.modified, now)
    let edited = UploadVersion(hash: "b", previous: first.value, now: now, original: 120)
    XCTAssertFalse(edited.matching)
    XCTAssertEqual(edited.modified, now + 1)
    let old = UploadVersion(hash: "a", previous: first.value, now: now + 172800, original: 120)
    XCTAssertFalse(old.matching)
    let legacy = UploadVersion(hash: "a", previous: "a", now: now, original: 120)
    XCTAssertTrue(legacy.matching)
    XCTAssertEqual(legacy.modified, 120)
  }

  @MainActor func testTransferResumeCapabilitiesAndOldHostFallback() throws {
    let session = try padSession(.files)
    defer { session.finish() }
    let f = session.files
    f.owner = session
    for platform in ["Windows", "Linux", "macOS", "Android"] {
      session.peer.platform = platform
      for version in ["1.4.1", "1.4.2", "1.5.0-beta"] {
        session.peer.version = version
        let supported = platform != "Android" && version != "1.4.1"
        XCTAssertEqual(session.supportsUploadResume, supported)
        XCTAssertEqual(session.supportsDownloadResume, supported)
      }
    }
    f.download(.with { $0.name = UUID().uuidString; $0.size = 5 })
    try f.handle(.with {
      $0.fileResponse.digest.id = f.job
      $0.fileResponse.digest.fileSize = 5
      $0.fileResponse.digest.lastModified = 100
    })
    XCTAssertNil(f.checkpoint)
    try f.handle(.with {
      $0.fileResponse.block.id = f.job
      $0.fileResponse.block.data = Data([1, 2])
    })
    XCTAssertFalse(f.resumableProgress)
    f.pauseQueue()
    XCTAssertFalse(f.resumableProgress)
    f.cancel()
    session.peer.platformAdditions = #"{"meetdesk_download_offsets":true}"#
    XCTAssertTrue(session.supportsDownloadResume)
    XCTAssertFalse(session.supportsUploadResume)
    f.download(.with { $0.name = "invalid"; $0.size = 5 })
    try f.handle(.with {
      $0.fileResponse.digest.id = f.job
      $0.fileResponse.digest.fileNum = 2
    })
    XCTAssertFalse(f.busy)
    XCTAssertEqual(f.failures.first?.reason, "文件序号无效")
  }

  @MainActor func testInterruptedDownload() throws {
    let owner = try padSession(.files)
    defer { owner.finish() }
    owner.peer.platform = "Android"
    owner.peer.platformAdditions = #"{"meetdesk_download_offsets":true}"#
    let f = Files()
    f.owner = owner
    let file = Hbb_FileEntry.with {
      $0.name = UUID().uuidString
      $0.size = 6
      $0.entryType = .file
    }
    func begin() throws {
      f.download(file)
      try f.handle(
        .with {
          $0.fileResponse.digest.id = f.job
          $0.fileResponse.digest.fileSize = 6
          $0.fileResponse.digest.lastModified = 1234
        })
    }
    try begin()
    let slot = try XCTUnwrap(f.checkpoint)
    f.cancel()
    for expired in [false, true] {
      try Data(repeating: 1, count: expired ? 3 : 7).write(to: slot)
      if expired {
        try FileManager.default.setAttributes(
          [.modificationDate: Date(timeIntervalSinceNow: -172801)], ofItemAtPath: slot.path)
      }
      try begin()
      XCTAssertEqual(f.progress, 0)
      XCTAssertFalse(FileManager.default.fileExists(atPath: slot.path))
      f.cancel()
    }
    try begin()
    try f.handle(
      .with {
        $0.fileResponse.block.id = f.job
        $0.fileResponse.block.data = Data("abc".utf8)
      })
    f.stop()
    try begin()
    XCTAssertEqual(f.progress, 3)
    XCTAssertTrue(f.resumableProgress)
    XCTAssertTrue(f.notice.contains("已恢复下载"))
    try f.handle(.with {
      $0.fileResponse.digest.id = f.job
      $0.fileResponse.digest.fileSize = 1
    })
    XCTAssertEqual(f.size, 6)
    try f.handle(
      .with {
        $0.fileResponse.block.id = f.job
        $0.fileResponse.block.data = Data("def".utf8)
      })
    try f.handle(.with { $0.fileResponse.done.id = f.job })
    let saved = try XCTUnwrap(f.saved)
    XCTAssertEqual(try Data(contentsOf: saved), Data("abcdef".utf8))
    try FileManager.default.removeItem(at: saved)
  }
  @MainActor func testFileBoundaries() throws {
    let f = Files()
    for bad in ["/etc", "..", "folder/file", "folder\\file", ""] {
      f.download(.with { $0.name = bad })
      XCTAssertFalse(f.busy)
      XCTAssertNil(f.temp)
    }
    XCTAssertThrowsError(try unpack(Data(repeating: 0, count: 4_194_305), false))
    XCTAssertThrowsError(try unpack(Data([1, 2, 3]), true))
  }
  @MainActor func testLANCandidatesRankBeforeApplyingAttemptLimit() {
    let subnet = LANSubnet(
      address: IPv4Address("192.168.19.23")!, mask: IPv4Address("255.255.252.0")!)
    let other = ["10.1.1.1:1", "192.168.20.1:2", "172.16.1.1:3", "192.168.15.1:4"]
    let nearby = ["192.168.16.1:5", "192.168.18.1:6"]
    let invalid = [
      "127.0.0.1:1", "host:2", "8.8.8.8:3", "10.0.0.1:0", "10.0.0.1:65536", "10.0.0.1",
    ]
    let all = invalid + other + nearby
    XCTAssertEqual(Wire.lanCandidates(all, networks: [subnet]), nearby + other.prefix(2))
    XCTAssertEqual(Wire.lanCandidates(all, networks: []), other)
    let zero = LANSubnet(address: subnet.address, mask: IPv4Address("0.0.0.0")!)
    XCTAssertFalse(zero.contains(subnet.address))
  }

  @MainActor func testRepeatedAddressesDoNotCrowdOutDirectRoutes() {
    let endpoints = ["10.0.0.1:10", "10.0.0.1:10", "[fd00::1]:10", "[FD00:0:0:0:0:0:0:1]:10",
      "10.0.0.1:11", "192.168.1.5:10"]
    XCTAssertEqual(Wire.lanCandidates(endpoints, networks: []),
      ["10.0.0.1:10", "[fd00::1]:10", "10.0.0.1:11", "192.168.1.5:10"])
  }

  @MainActor func testIPv6LANCandidates() {
    let mask = IPv6Address("ffff:ffff:ffff:ffff::")!
    let networks = [
      LANSubnet(address: IPv6Address("2001:db8:1:2::a")!, mask: mask),
      LANSubnet(address: IPv6Address("fd12:3456::a")!, mask: mask),
      LANSubnet(address: IPv4Address("192.168.1.1")!, mask: IPv4Address("255.255.255.0")!),
    ]
    let nearby = ["[2001:db8:1:2::1]:3000", "192.168.1.8:10", "[fd12:3456::4]:65535"]
    let other = ["[fc00::5]:80", "10.0.0.1:80"]
    let invalid = [
      "[::1]:1", "[::]:2", "[::ffff:192.168.1.2]:2", "[fe80::1%en0]:3", "[ff02::1]:4",
      "[2001:db8:1:3::1]:80", "[fd12:3456::4%en0]:2", "fd12:3456::4:123",
      "[fd12::1]:0", "[fd12::1]:65536", "[fd12::1]", "[fd12::1]:80/path",
    ]
    XCTAssertEqual(
      Wire.lanCandidates(invalid + other + nearby, networks: networks), nearby + other.prefix(1))
    XCTAssertEqual(
      Wire.lanCandidates(invalid + other + nearby, networks: []), other + nearby.suffix(2))
  }

  @MainActor private func withLocalWire(
    seconds: Double = 8, _ check: (Wire, NWConnection) async throws -> Void
  ) async throws {
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: params)
    let ready = expectation(description: "local endpoint ready")
    let accepted = expectation(description: "local connection accepted")
    let peer = OSAllocatedUnfairLock<NWConnection?>(initialState: nil)
    let client = Wire()
    defer {
      client.close()
      peer.withLock { $0 }?.cancel()
      listener.cancel()
    }
    listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
    listener.newConnectionHandler = { connection in
      peer.withLock { $0 = connection }
      connection.start(queue: .main)
      accepted.fulfill()
    }
    listener.start(queue: .main)
    await fulfillment(of: [ready], timeout: 3)
    try client.connect("127.0.0.1", XCTUnwrap(listener.port).rawValue, .shared, seconds: seconds)
    await fulfillment(of: [accepted], timeout: 3)
    let server = try XCTUnwrap(peer.withLock { $0 })
    try await check(client, server)
  }

  @MainActor func testDirectSkipsSilentAndWrongPeersBeforeHandshakeDeadline() async throws {
    let key = Curve25519.Signing.PrivateKey()
    func greeting(_ id: String) throws -> Data {
      let payload = try Hbb_IdPk.with {
        $0.id = id
        $0.pk = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        $0.kxVersion = 1
      }.serializedData()
      let signed = try key.signature(for: payload) + payload
      return try Wire.frame(Hbb_Message.with { $0.signedID.id = signed }.serializedData())
    }
    let wrong = try greeting("another-host")
    let valid = try greeting("target")
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: params)
    let ready = expectation(description: "listener ready")
    let completed = expectation(description: "each peer received data or disconnected")
    completed.expectedFulfillmentCount = 4
    let recipients = OSAllocatedUnfairLock<[Int]>(initialState: [])
    let peers = OSAllocatedUnfairLock<[NWConnection]>(initialState: [])
    defer {
      listener.cancel()
      peers.withLock { $0.forEach { $0.cancel() } }
    }
    listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
    listener.newConnectionHandler = { connection in
      let index = peers.withLock { $0.append(connection); return $0.count }
      connection.start(queue: .main)
      if index == 2 {
        connection.send(content: wrong, completion: .idempotent)
      } else if index == 4 {
        // A busy simulator may start both valid dials before either greeting
        // arrives. Force this race and check the actual exchange on all sockets.
        for candidate in peers.withLock({ Array($0.suffix(2)) }) {
          candidate.send(content: valid, completion: .idempotent)
        }
      }
      connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, _, _ in
        if let data, !data.isEmpty { recipients.withLock { $0.append(index) } }
        completed.fulfill()
      }
    }
    listener.start(queue: .main)
    await fulfillment(of: [ready], timeout: 2)
    let port = try XCTUnwrap(listener.port).rawValue
    let parent = Wire()
    defer { parent.close() }
    var started = [String]()
    let start = ContinuousClock.now
    let winner = await parent.direct(["silent", "wrong", "valid", "alternate"], target: "target",
      key: key.publicKey.rawRepresentation) { wire, name in
        started.append(name)
        try wire.connect("127.0.0.1", port, .shared, seconds: 4)
      }
    defer { winner?.close() }
    XCTAssertNotNil(winner)
    XCTAssertEqual(winner?.hostSigningKey, key.publicKey.rawRepresentation)
    XCTAssertNil(parent.hostSigningKey)
    XCTAssertEqual(started, ["silent", "wrong", "valid", "alternate"])
    let elapsed = start.duration(to: .now)
    print("Direct fallback after silent and wrong peers", elapsed)
    XCTAssertLessThan(elapsed, .seconds(2))
    await fulfillment(of: [completed], timeout: 2)
    let sent = recipients.withLock { $0 }
    XCTAssertEqual(sent.count, 1)
    XCTAssertTrue(sent == [3] || sent == [4])
  }

  @MainActor func testSilentLANCandidatesShareOneDeadlineBeforeRelay() async throws {
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: params)
    let ready = expectation(description: "listener ready")
    let disconnected = expectation(description: "all candidates closed without client data")
    disconnected.expectedFulfillmentCount = 4
    let peers = OSAllocatedUnfairLock<[NWConnection]>(initialState: [])
    let parent = Wire()
    defer {
      parent.close()
      listener.cancel()
      peers.withLock { $0.forEach { $0.cancel() } }
    }
    listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
    listener.newConnectionHandler = { connection in
      peers.withLock { $0.append(connection) }
      connection.start(queue: .main)
      connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { bytes, _, _, _ in
        XCTAssertTrue(bytes?.isEmpty ?? true)
        disconnected.fulfill()
      }
    }
    listener.start(queue: .main)
    await fulfillment(of: [ready], timeout: 2)
    let port = try XCTUnwrap(listener.port).rawValue
    let start = ContinuousClock.now
    let winner = await parent.direct(["a", "b", "c", "d"], target: "target",
      key: Data(repeating: 1, count: 32)) { wire, _ in
        try wire.connect("127.0.0.1", port, .shared, seconds: 12)
      }
    let elapsed = start.duration(to: .now)
    print("Silent LAN fallback", elapsed)
    XCTAssertNil(winner)
    XCTAssertGreaterThanOrEqual(elapsed, .seconds(4.9))
    XCTAssertLessThan(elapsed, .seconds(7))
    await fulfillment(of: [disconnected], timeout: 2)
  }

  @MainActor func testDirectStopsAfterCancellationOrFourFailures() async throws {
    for cancel in [true, false] {
      let parent = Wire()
      var started = [String]()
      let winner = await parent.direct(["a", "b", "c", "d", "e"], target: "target", key: Data()) {
        _, address in
        started.append(address)
        if cancel { parent.close() }
        throw Failure("unavailable")
      }
      XCTAssertNil(winner)
      XCTAssertEqual(started, cancel ? ["a"] : ["a", "b", "c", "d"])
    }
  }

  @MainActor func testLocalDialDeadlineEndsBeforeSlowHandshake() async throws {
    try await withLocalWire { client, server in
      try await Task.sleep(for: .milliseconds(4250))
      server.send(content: Wire.frame(Data([42])), completion: .idempotent)
      let reply = try await client.read()
      XCTAssertEqual(reply, Data([42]))
    }
  }

  @MainActor func testWireCloseReasons() async throws {
    try await withLocalWire(seconds: 0.5) { client, server in
      // Leave the body of the first packet incomplete until the handshake deadline.
      server.send(content: Data([8, 1]), completion: .idempotent)
      do { _ = try await client.read(); XCTFail("短帧不应成功") }
      catch { XCTAssertEqual(error.localizedDescription, "连接超时") }
      client.close()
      do { _ = try await client.read(); XCTFail("超时后仍可读取") }
      catch { XCTAssertEqual(error.localizedDescription, "连接超时") }
    }
    try await withLocalWire { client, server in
      server.send(content: Wire.frame(Data([7])), contentContext: .finalMessage,
        isComplete: true, completion: .idempotent)
      let reply = try await client.read()
      XCTAssertEqual(reply, Data([7]))
      do { _ = try await client.read(); XCTFail("远端已关闭") }
      catch { XCTAssertEqual(error.localizedDescription, "远端已关闭连接") }
    }
    try await withLocalWire { client, _ in
      let pending = Task { try await client.read() }
      await Task.yield()
      client.close()
      do { _ = try await pending.value; XCTFail("取消后仍可读取") }
      catch { XCTAssertTrue(error is CancellationError, error.localizedDescription) }
    }
  }

  @MainActor func testInputScaling() throws {
    XCTAssertTrue(Wire.local(IPv4Address("192.168.0.4")!))
    XCTAssertFalse(Wire.local(IPv4Address("127.0.0.1")!))
    let surface = RemoteInput.Surface()
    surface.frame = CGRect(x: 0, y: 0, width: 400, height: 250)
    XCTAssertEqual(surface.normalize(CGPoint(x: 200, y: 125)), CGPoint(x: 0.5, y: 0.5))
    XCTAssertEqual(surface.normalize(CGPoint(x: -30, y: 600)), CGPoint(x: 0, y: 1))
  }
}

extension ClientTests {
  @MainActor func testPowerAlertsKeepInputOffCanvasAfterClosingPanel() throws {
    let session = try padSession()
    defer { session.finish() }
    XCTAssertTrue(Desktop(s: session, exit: {}, switchRole: {}).canvasFocused)
    XCTAssertFalse(Desktop(s: session, exit: {}, switchRole: {}, restart: true).canvasFocused)
    XCTAssertFalse(Desktop(s: session, exit: {}, switchRole: {}, shutdown: true).canvasFocused)
  }

  @MainActor func testEditingPinsPreservesHiddenHostActionsAndSeparateViewingChoices() throws {
    let name = "pins-" + UUID().uuidString
    let store = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { store.removePersistentDomain(forName: name) }
    let s = try padSession()
    let viewer = try padSession(.view)
    defer { s.finish(); viewer.finish() }
    let panel = Desktop(s: s, exit: {}, switchRole: {}, pinStore: store)
    let watch = Desktop(s: viewer, exit: {}, switchRole: {}, pinStore: store)
    s.peer.meetdeskStartMenuSupported = true
    XCTAssertEqual(panel.pinChoices, [
      "display", "rotate", "pip", "sound", "watch", "pointer", "peripherals", "security",
      "system", "pad", "tools", "exit", "multi", "mouse", "auto", "mic", "files", "terminal",
      "mapping", "tunnel", "guide", "layout", "direction", "shortcuts", "profiles", "apps",
    ])
    store.set(["keyboard", "refresh"], forKey: panel.pinKey)
    XCTAssertEqual(panel.pinChoices.suffix(2), ["keyboard", "refresh"])
    XCTAssertEqual(panel.savePins(["refresh"]), ["refresh"])
    XCTAssertEqual(panel.legacyPins, ["refresh"])
    XCTAssertEqual(panel.savePins(["apps", "mic"]), ["mic", "apps"])
    XCTAssertTrue(panel.legacyPins.isEmpty)
    s.peer.meetdeskStartMenuSupported = false
    XCTAssertFalse(panel.pinChoices.contains("apps"))
    XCTAssertFalse(panel.toolItems.contains("apps"))
    XCTAssertEqual(panel.savePins(["profiles"]), ["profiles", "apps"])
    XCTAssertEqual(watch.savePins(["guide"]), ["guide"])
    s.peer.meetdeskStartMenuSupported = true
    XCTAssertEqual(store.stringArray(forKey: panel.pinKey), ["profiles", "apps"])
    XCTAssertEqual(panel.savePins(["profiles"]), ["profiles"])
    XCTAssertEqual(panel.savePins([]), [])
    XCTAssertEqual(store.stringArray(forKey: watch.pinKey), ["guide"])
  }

  @MainActor func testInterruptedNativeTouchCanExitFromPinOrFirstContact() throws {
    let s = try padSession()
    defer { s.finish() }
    s.ready = true
    let panel = Desktop(s: s, exit: {}, switchRole: {})
    s.pointerMode = .tablet
    XCTAssertFalse(panel.nativeTouch)
    XCTAssertTrue(panel.available("multi"))
    XCTAssertEqual(panel.pinnedTitle("multi"), "退出平板触控")
    XCTAssertTrue(panel.gestureGuide.contains("原生触控已中断"))
    panel.perform("multi")
    XCTAssertEqual(s.pointerMode, .screen)
    XCTAssertFalse(panel.available("multi"))
    panel.perform("multi")
    XCTAssertEqual(s.pointerMode, .screen)
    s.pointerMode = .tablet
    let surface = RemoteInput.Surface()
    surface.s = s
    surface.multitouch = true
    surface.watch = true
    XCTAssertFalse(surface.exitInterruptedTablet())
    XCTAssertEqual(s.pointerMode, .tablet)
    surface.watch = false
    XCTAssertTrue(surface.exitInterruptedTablet())
    XCTAssertEqual(s.pointerMode, .screen)
    XCTAssertFalse(surface.exitInterruptedTablet())
    XCTAssertNil(s.writer)
  }

  @MainActor func testOperationGroupsFollowPinsAndWindowsSupport() throws {
    let s = try padSession(.control)
    let viewer = try padSession(.view)
    defer { s.finish(); viewer.finish() }
    let panel = Desktop(s: s, exit: {}, switchRole: {})
    let watch = Desktop(s: viewer, exit: {}, switchRole: {})
    XCTAssertEqual(watch.groups(excluding: []), [])
    XCTAssertEqual(watch.sessionItems, watch.pinChoices)
    XCTAssertEqual(panel.groups(excluding: []), [.method, .settings, .tools])
    XCTAssertEqual(panel.groups(excluding: panel.sessionItems), [.method, .tools])
    XCTAssertEqual(panel.groups(excluding: panel.toolItems), [.method, .settings])
    XCTAssertEqual(panel.groups(excluding: panel.pinChoices), [.method])
    let pins = panel.pinChoices
    s.peer.meetdeskStartMenuSupported = true
    XCTAssertEqual(panel.groups(excluding: pins), [.method, .tools])
    XCTAssertEqual(panel.groups(excluding: pins + ["apps"]), [.method])
    XCTAssertEqual(panel.toolItems, ["files", "terminal", "tunnel", "system", "apps", "tools", "exit"])
  }

  func testAdaptiveOperationPanelSize() {
    func panel(_ width: CGFloat, _ height: CGFloat) -> CGSize {
      OperationGroup.panelSize(in: CGSize(width: width, height: height))
    }
    XCTAssertEqual(panel(390, 844), CGSize(width: 390, height: 565))
    XCTAssertEqual(panel(844, 390), CGSize(width: 304, height: 390))
    XCTAssertEqual(panel(540, 320), CGSize(width: 270, height: 320))
    XCTAssertEqual(panel(720, 390), CGSize(width: 300, height: 390))
    XCTAssertEqual(panel(1366, 1024), CGSize(width: 420, height: 1024))
  }

  @MainActor func testWatchTrackpadPansWhileWheelZoomsAtPointer() {
    let f = RemoteInput.Surface()
    f.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    f.picture = f.bounds.size
    f.watch = true
    let kinds = f.gestureRecognizers?.compactMap { ($0 as? UIPanGestureRecognizer)?.allowedScrollTypesMask }
    XCTAssertEqual(kinds, [.continuous, .discrete])
    let point = CGPoint(x: 240, y: 140)
    let original = f.normalize(point)
    f.hardwareScroll(CGPoint(x: 0, y: 24), discrete: true, focus: point)
    XCTAssertEqual(f.viewport.zoom, 1.25)
    XCTAssertEqual(f.normalize(point), original)
    let rect = f.rect
    f.hardwareScroll(CGPoint(x: 8, y: -12), discrete: false, focus: point)
    XCTAssertEqual(f.viewport.zoom, 1.25)
    XCTAssertEqual(f.rect.minX, rect.minX + 8, accuracy: 0.001)
    XCTAssertEqual(f.rect.minY, rect.minY - 12, accuracy: 0.001)
  }

  @MainActor func testOperationPanelTracksHostPermissionWithoutChangingRole() async throws {
    let s = try padSession(.control)
    defer { s.finish() }
    s.ready = true
    s.peer.platform = "Android"
    let panel = Desktop(s: s, exit: {}, switchRole: {})
    let deny = Hbb_Message.with {
      $0.misc.permissionInfo.permission = .keyboard
      $0.misc.permissionInfo.enabled = false
    }
    var allow = deny
    allow.misc.permissionInfo.enabled = true
    XCTAssertTrue(panel.control && panel.controlSession)
    XCTAssertFalse(panel.inputRestricted)
    XCTAssertEqual(panel.touchTitle, "平板多点触控（需使用 Moonlight + Sunshine）")
    XCTAssertEqual(panel.pinnedTitle("multi"), panel.touchTitle)
    s.streaming = true
    XCTAssertEqual(panel.touchTitle, "平板多点触控（被控端未提供原生触控）")
    XCTAssertEqual(panel.pinnedTitle("multi"), panel.touchTitle)
    s.streaming = false
    try await s.handle(deny)
    XCTAssertTrue(panel.controlSession && panel.inputRestricted)
    XCTAssertFalse(panel.control)
    XCTAssertEqual(panel.gestureHint, "双指缩放，放大后可单指拖动画面。")
    XCTAssertEqual(panel.touchTitle, "平板多点触控")
    XCTAssertEqual(panel.pinnedTitle("multi"), panel.touchTitle)
    for id in ["pointer", "system", "pad", "multi", "mouse", "mapping", "layout", "direction",
      "shortcuts", "profiles", "keyboard", "apps"] {
      XCTAssertFalse(panel.available(id), id)
    }
    for id in ["files", "terminal", "tunnel", "tools", "display", "guide", "exit"] {
      XCTAssertTrue(panel.available(id), id)
    }
    s.post(.with { $0.keyEvent.press = true })
    s.post(.with { $0.mouseEvent.mask = 9 })
    XCTAssertNil(s.writer)
    s.status = "测试状态"
    try await s.handle(deny)
    XCTAssertEqual(s.status, "测试状态")
    try await s.handle(allow)
    XCTAssertTrue(panel.control && panel.available("system"))
    XCTAssertFalse(panel.inputRestricted)
    let viewer = try padSession(.view)
    defer { viewer.finish() }
    viewer.ready = true
    viewer.peer.platform = "Android"
    let watch = Desktop(s: viewer, exit: {}, switchRole: {})
    try await viewer.handle(deny)
    try await viewer.handle(allow)
    XCTAssertFalse(watch.controlSession || watch.control || watch.inputRestricted)
    XCTAssertFalse(watch.available("keyboard"))
  }

  // One blue 128 x 96 VP9 keyframe from the ffmpeg fixture in test.sh, without the IVF header.
  private func blueFrame(display: Int32) throws -> Hbb_Message {
    let data = try XCTUnwrap(Data(base64Encoded: "gkmDQgAH8AX2ADgkHBhKAAAwYAAAZz///v9O/////9R2H////V8dRUjNOA=="))
    return .with {
      $0.videoFrame.display = display
      $0.videoFrame.vp9S.frames = [.with { $0.key = true; $0.data = data }]
    }
  }

  @MainActor func testRustDeskDecoderLifetimeAcrossSunshineAndDisconnect() async throws {
    let s = try padSession(.view)
    defer { s.finish() }
    s.ready = true
    s.peer.meetdeskEmbeddedStream = true
    s.screen.width = 128
    s.screen.height = 96
    let writer = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = writer
    defer { writer.cancel() }
    try await s.handle(blueFrame(display: 0))
    let picture = try XCTUnwrap(s.image)
    let original = { [weak decoder = s.video] in decoder }
    s.requestStream()
    XCTAssertTrue(s.streamStarting)
    XCTAssertTrue(original() === s.video)
    s.streaming = true
    XCTAssertNil(original())
    XCTAssertTrue(s.image === picture)
    s.stopStream()
    try await s.handle(blueFrame(display: 0))
    XCTAssertEqual(s.image?.width, 128)
    XCTAssertFalse(s.image === picture)
    let fallback = { [weak decoder = s.video] in decoder }
    s.finish()
    XCTAssertNil(fallback())
  }

  @MainActor func testStreamOfferDuringRustDeskDecode() async throws {
    let s = try padSession(.view)
    s.ready = true
    s.peer.meetdeskEmbeddedStream = true
    s.screen.width = 128
    s.screen.height = 96
    let writer = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = writer
    let release = DispatchSemaphore(value: 0)
    defer { release.signal(); s.finish(); writer.cancel() }
    s.requestStream()
    let round = s.round
    let started = expectation(description: "RustDesk decoder busy")
    let stall = Task.detached { [decoder = s.video] in await decoder.stall(started, until: release) }
    await fulfillment(of: [started], timeout: 2)
    let start = ContinuousClock.now
    try await s.receive(blueFrame(display: 0))
    // A rejected offer must also reach the fallback path immediately.
    try await s.receive(.with { $0.misc.meetdeskStreamOffer.id = round })
    print("Stream offer while decoder busy", ContinuousClock.now - start)
    XCTAssertTrue(s.streamFailed)
    XCTAssertNil(s.image)
    try await s.receive(.with { $0.cursorPosition.x = 63; $0.cursorPosition.y = 45 })
    XCTAssertNotNil(s.cursor)
    release.signal()
    await stall.value
    await s.pendingFrame?.value
    XCTAssertEqual(s.image?.width, 128)
  }

  @MainActor func testStreamOfferBehindSecondRustDeskGroup() async throws {
    let s = try padSession(.view)
    s.ready = true
    s.peer.meetdeskEmbeddedStream = true
    s.screen.width = 128
    s.screen.height = 96
    let writer = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = writer
    let release = DispatchSemaphore(value: 0)
    defer { release.signal(); s.finish(); writer.cancel() }
    s.requestStream()
    let round = s.round
    let started = expectation(description: "RustDesk decoder busy")
    let stall = Task.detached { [decoder = s.video] in await decoder.stall(started, until: release) }
    await fulfillment(of: [started], timeout: 2)
    let old = s.video
    let start = ContinuousClock.now
    for _ in 0..<6 { try await s.receive(blueFrame(display: 0)) }
    try await s.receive(.with { $0.misc.meetdeskStreamOffer.id = round })
    let elapsed = ContinuousClock.now - start
    print("Stream offer behind six video groups", elapsed)
    XCTAssertLessThan(elapsed, .milliseconds(300))
    XCTAssertTrue(s.streamFailed)
    XCTAssertTrue(old === s.video)
    let pending = s.pendingFrame
    release.signal()
    await stall.value
    await pending?.value
    XCTAssertFalse(old === s.video)
    try await s.receive(blueFrame(display: 0))
    await s.pendingFrame?.value
    XCTAssertEqual(s.image?.width, 128)
    XCTAssertEqual(s.metrics.window(at: ProcessInfo.processInfo.systemUptime).outputs, 1)
  }

  @MainActor func testSwitchWhileReaderAlreadyWaitsForDesktopFrame() async throws {
    for active in [true, false] {
      let s = try padSession(.view)
      s.ready = true
      s.preferStream = false
      s.peer.meetdeskEmbeddedStream = true
      let writer = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      s.writer = writer
      let release = DispatchSemaphore(value: 0)
      defer { release.signal(); s.finish(); writer.cancel() }
      let started = expectation(description: "desktop decoder busy")
      let stall = Task.detached { [decoder = s.video] in await decoder.stall(started, until: release) }
      await fulfillment(of: [started], timeout: 2)
      try await s.receive(blueFrame(display: 0))
      let old = try XCTUnwrap(s.pendingFrame)
      let second = try blueFrame(display: 0)
      let reader = Task { try await s.receive(second) }
      try await Task.sleep(for: .milliseconds(15))
      let start = ContinuousClock.now
      s.selectKernel(true)
      if active { s.streaming = true }
      try await reader.value
      XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(300))
      XCTAssertEqual(old.isCancelled, active)
      if !active { s.selectKernel(false) }
      release.signal()
      await stall.value
      await old.value
      XCTAssertNil(s.pendingFrame)
      if active { XCTAssertNil(s.image) }
      XCTAssertFalse(s.closed)
    }
  }

  @MainActor func testQueuedDesktopFramesRespectOrderAndDisplayChanges() async throws {
    let s = try padSession()
    let writer = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = writer
    defer { s.finish(); writer.cancel() }
    s.ready = true
    s.preferStream = false
    s.screen.width = 128
    s.screen.height = 96
    s.peer.displays = [s.screen, s.screen]
    for _ in 0..<12 { try await s.receive(blueFrame(display: 0)) }
    await s.pendingFrame?.value
    XCTAssertEqual(s.metrics.window(at: ProcessInfo.processInfo.systemUptime).outputs, 12)

    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    let started = expectation(description: "old display decoding")
    let stall = Task.detached { [decoder = s.video] in await decoder.stall(started, until: release) }
    await fulfillment(of: [started], timeout: 2)
    try await s.receive(blueFrame(display: 0))
    let old = try XCTUnwrap(s.pendingFrame)
    try await s.receive(.with {
      $0.misc.switchDisplay.display = 1
      $0.misc.switchDisplay.width = 128
      $0.misc.switchDisplay.height = 96
    })
    XCTAssertTrue(old.isCancelled)
    XCTAssertNil(s.pendingFrame)
    XCTAssertNil(s.image)
    try await s.receive(blueFrame(display: 0))
    XCTAssertNil(s.pendingFrame)
    try await s.receive(blueFrame(display: 1))
    await s.pendingFrame?.value
    release.signal()
    await stall.value
    await old.value
    XCTAssertEqual(s.image?.width, 128)
    XCTAssertEqual(s.metrics.window(at: ProcessInfo.processInfo.systemUptime).outputs, 1)
  }

  @MainActor func testQueuedFrameErrorClosesOnlyCurrentDecoder() async throws {
    let s = try padSession(.view)
    s.ready = true
    try await s.receive(.with { $0.videoFrame.display = 0 })
    await s.pendingFrame?.value
    XCTAssertTrue(s.closed)
    XCTAssertEqual(s.failure, "主机未提供支持的视频格式")
    XCTAssertNil(s.pendingFrame)
  }

  @MainActor func testStreamOutputFollowsDecodedFormatAndClearsOnFallback() throws {
    let s = try padSession(.view)
    let writer = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = writer
    defer { s.finish(); writer.cancel() }
    s.ready = true
    s.streaming = true
    s.activeColor = .main10
    s.hostHDR = false
    s.streamOutput = StreamColor.main10.outputDescription(requested: .main10, pq: true)
    XCTAssertTrue(s.diagnostics(at: 0).contains("HEVC Main10 · 主机 SDR · 解码输出 PQ"))
    s.hostHDR = true
    s.streamOutput = StreamColor.main10.outputDescription(requested: .main10, pq: false)
    XCTAssertTrue(s.diagnostics(at: 0).contains("HEVC Main10 · 主机 HDR"))
    XCTAssertFalse(s.diagnostics(at: 0).contains("PQ"))
    s.activeColor = .standard
    s.streamOutput = StreamColor.standard.outputDescription(requested: .main10, pq: false)
    XCTAssertTrue(s.diagnostics(at: 0).contains("码流 SDR · 8 位 · 已请求 Main10，实际收到 8 位码流"))
    s.streamOutput = StreamColor.standard.outputDescription(requested: .high444, pq: false)
    XCTAssertTrue(s.diagnostics(at: 0).contains("已请求 4:4:4，实际收到 4:2:0"))
    XCTAssertTrue(StreamColor.high444.outputDescription(requested: .high444, pq: false).isEmpty)
    s.stopStream()
    XCTAssertTrue(s.streamOutput.isEmpty)
    XCTAssertFalse(s.diagnostics(at: 0).contains("4:4:4"))
  }

  func testPictureTimingIgnoresFallbackFramesAndCancelledSwitches() {
    var timing = PictureTiming()
    timing.begin(at: 1)
    timing.submit(false, at: 1.321)
    timing.select(true, active: false, at: 2)
    timing.submit(false, at: 2.05)
    XCTAssertNil(timing.change)
    timing.submit(true, at: 2.234)
    timing.submit(true, at: 2.5)
    XCTAssertEqual(timing.first, "会话首帧提交 · RustDesk 321 ms")
    XCTAssertEqual(timing.change, "上次手动切换至 Sunshine · 首帧提交 234 ms")
    timing.select(false, active: true, at: 3)
    timing.submit(false, at: 3.12)
    timing.select(true, active: false, at: 4)
    timing.cancel()
    timing.submit(true, at: 6)
    XCTAssertEqual(timing.change, "上次手动切换至 RustDesk · 首帧提交 120 ms")
  }

  @MainActor func testSlowDesktopNetworkReadoutUsesTwoSecondWindow() throws {
    let s = try padSession(.view)
    defer { s.finish() }
    s.metrics.record("VP9", stream: false, bytes: 250_000, inputs: 3,
      start: 0, now: 0.1, delivered: true)
    XCTAssertTrue(s.diagnostics(at: 0.2).contains("等待视频采样"))
    XCTAssertTrue(s.diagnostics(at: 2).contains("送入解码器 1.5 FPS · 输出 0.5 FPS"))
    XCTAssertTrue(s.diagnostics(at: 2).contains("视频数据 1.0 Mbps"))
    XCTAssertTrue(s.videoSummary(at: 2).contains("0.5 FPS · 1.0 Mbps"))
    XCTAssertTrue(s.videoSummary(at: 2.2).contains("0.0 FPS · 0 kbps"))
    s.metrics.record("HEVC", stream: true, bytes: 125, start: 2.3, now: 2.4, delivered: true)
    s.streaming = true
    XCTAssertTrue(s.diagnostics(at: 2.5).contains("等待视频采样"))
    XCTAssertFalse(s.videoSummary(at: 2.5).contains("VP9"))
    XCTAssertTrue(s.videoSummary(at: 4.3).contains("0.5 FPS · <1 kbps"))
  }

  @MainActor func testNetworkReadoutCountsGroupedFramesAndKeepsActiveKernel() async throws {
    let s = try padSession(.view)
    // Hold the active-to-zero notification until the synthetic session is closed.
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = gate
    defer { s.finish(); gate.cancel() }
    s.ready = true
    var message = try blueFrame(display: 0)
    let frame = try XCTUnwrap(message.videoFrame.vp9S.frames.first)
    message.videoFrame.vp9S.frames = [frame, .init(), frame, frame]
    try await s.handle(message)
    let now = ProcessInfo.processInfo.systemUptime
    let rates = s.metrics.window(at: now)
    XCTAssertEqual(rates.inputs, 3)
    XCTAssertEqual(rates.outputs, 1)
    XCTAssertEqual(rates.bytes, frame.data.count * 3)
    XCTAssertTrue(s.diagnostics(at: now).contains("等待视频采样"))
    XCTAssertTrue(s.videoSummary(at: now).contains("128 × 96"))

    var startup = VideoMetrics()
    s.metrics.recordSunshine("HEVC", bytes: 200, start: now, now: now + 0.01,
      delivered: false, startup: &startup)
    XCTAssertTrue(s.videoSummary(at: now + 0.01).contains("RustDesk VP9"))
    XCTAssertEqual(s.metrics.window(at: now + 0.01).inputs, 3)
    s.metrics.recordSunshine("HEVC", bytes: 300, start: now + 0.01, now: now + 0.02,
      delivered: true, startup: &startup)
    s.streaming = true
    XCTAssertTrue(s.videoSummary(at: now + 0.02).contains("Sunshine HEVC"))
    XCTAssertEqual(s.metrics.window(at: now + 0.02).inputs, 2)
    XCTAssertEqual(s.metrics.window(at: now + 0.02).outputs, 1)
    XCTAssertEqual(s.metrics.window(at: now + 0.02).bytes, 500)
    XCTAssertTrue(startup.path.isEmpty)
    s.selectKernel(false)
    XCTAssertNotNil(s.image)
    XCTAssertFalse(s.diagnostics(at: now + 0.03).contains("串流 128 × 96"))
    XCTAssertTrue(s.videoSummary(at: now + 0.03).contains("等待画面尺寸"))
    try await s.handle(blueFrame(display: 0))
    XCTAssertTrue(s.videoSummary(at: now + 0.04).contains("RustDesk VP9"))
    XCTAssertEqual(s.metrics.window(at: now + 0.04).inputs, 1)
  }

  @MainActor func testSameSlotReplacementAndLateMonitorIdentity() async throws {
    let s = try padSession(.view)
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = gate
    defer { s.finish(); gate.cancel() }
    s.ready = true
    s.peer.meetdeskEmbeddedStream = true
    s.screen = .with { $0.name = "Panel"; $0.width = 128; $0.height = 96 }
    s.peer.displays = [s.screen]
    s.peer.resolutions.resolutions = [.with { $0.width = 1920; $0.height = 1080 }]
    try await s.handle(blueFrame(display: 0))
    s.cursor = CGPoint(x: 0.9, y: 0.3)
    s.viewport.key(46, picture: CGSize(width: 128, height: 96), in: CGSize(width: 128, height: 96))
    let original = s.video
    var info = s.screen
    info.friendlyName = "New label"
    try await s.handle(.with { $0.peerInfo.displays = [info] })
    XCTAssertTrue(original === s.video)
    XCTAssertNotNil(s.image)
    XCTAssertGreaterThan(s.viewport.zoom, 1)
    let round = s.round
    info.name = "External"
    try await s.handle(.with { $0.peerInfo.displays = [info] })
    XCTAssertFalse(original === s.video)
    XCTAssertNil(s.image)
    XCTAssertNil(s.cursor)
    XCTAssertEqual(s.viewport, Viewport())
    XCTAssertTrue(s.peer.resolutions.resolutions.isEmpty)
    XCTAssertEqual(s.round, round + 1)
    try await s.handle(.with {
      $0.misc.switchDisplay.display = 1
      $0.misc.switchDisplay.width = 128
      $0.misc.switchDisplay.height = 96
    })
    XCTAssertTrue(s.screen.name.isEmpty)
    let switched = s.video
    try await s.handle(.with { $0.peerInfo.displays = [info, .with {
      $0.name = "Virtual"; $0.width = 128; $0.height = 96
    }] })
    XCTAssertTrue(switched === s.video)
    XCTAssertEqual(s.screen.name, "Virtual")
    try await s.handle(.with {
      $0.misc.switchDisplay.display = 1
      $0.misc.switchDisplay.width = 1920
      $0.misc.switchDisplay.height = 1080
    })
    XCTAssertEqual(s.displayTitle(1), "显示屏 2 · 1920 × 1080 · 当前")
  }

  @MainActor func testSameSizeMonitorChangeStartsIndependentDecoder() async throws {
    let s = try padSession(.view)
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = gate
    defer { s.finish(); gate.cancel() }
    s.ready = true
    s.preferStream = false
    s.screen.width = 128
    s.screen.height = 96
    s.peer.displays = [s.screen, s.screen]
    s.peer.resolutions.resolutions = [.with { $0.width = 1920; $0.height = 1080 }]
    try await s.handle(blueFrame(display: 0))
    XCTAssertEqual(s.image?.width, 128)
    let original = s.video
    s.stalledFrames = 59
    s.cursor = CGPoint(x: 0.4, y: 0.3)
    let switched = Hbb_Message.with {
      $0.misc.switchDisplay.display = 1
      $0.misc.switchDisplay.width = 128
      $0.misc.switchDisplay.height = 96
      $0.misc.switchDisplay.x = 128
    }
    try await s.handle(switched)
    XCTAssertFalse(original === s.video)
    XCTAssertNil(s.image)
    XCTAssertNil(s.cursor)
    XCTAssertEqual(s.stalledFrames, 0)
    XCTAssertTrue(s.metrics.codec.isEmpty)
    XCTAssertTrue(s.peer.resolutions.resolutions.isEmpty)
    try await s.handle(blueFrame(display: 0))
    XCTAssertNil(s.image)
    try await s.handle(blueFrame(display: 1))
    XCTAssertEqual(s.image?.height, 96)
    let next = s.video
    try await s.handle(switched)
    XCTAssertTrue(next === s.video)
    XCTAssertEqual(s.image?.width, 128)
    var screens = s.peer.displays
    screens[1].width = 1920
    screens[1].height = 1080
    try await s.handle(.with { $0.peerInfo.displays = screens })
    XCTAssertFalse(next === s.video)
    XCTAssertEqual(s.screen.width, 1920)
  }

  @MainActor func testDesktopCodecPreference() async throws {
    for mode in [Mode.control, .view] {
      let s = try padSession(mode)
      defer { s.finish() }
      let auto = s.options().supportedDecoding
      XCTAssertEqual(auto.prefer, .h265)
      XCTAssertEqual(auto.abilityH265, 1)
      XCTAssertEqual(auto.abilityH264, 1)
      s.peer.platform = "Linux"
      XCTAssertEqual(s.options().supportedDecoding.prefer, .h264)
      s.ready = true
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      defer { gate.cancel() }
      s.writer = gate
      try await s.handle(.with { $0.misc.supportedEncoding.h265 = true })
      XCTAssertEqual(s.options().supportedDecoding.prefer, .h265)
      try await s.handle(.with { $0.misc.supportedEncoding.h265 = false })
      XCTAssertEqual(s.options().supportedDecoding.prefer, .h264)
      s.preferSoftware = true
      let software = s.options().supportedDecoding
      XCTAssertEqual(software.prefer, .vp9)
      XCTAssertEqual(software.abilityH264, 0)
      XCTAssertEqual(software.abilityH265, 0)
    }
  }

  @MainActor func testSoftwareFallbackIgnoresLateHardwareFramesAndRecoversVP9() async throws {
    let s = try padSession()
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = gate
    defer { s.finish(); gate.cancel() }
    s.ready = true
    s.peer.meetdeskEmbeddedStream = true
    s.streamPreparation = Task { try? await Task.sleep(for: .seconds(10)) }
    s.stalledFrames = 59
    let original = s.video
    let avc = Hbb_Message.with { $0.videoFrame.h264S.frames = [.init()] }
    let hevc = Hbb_Message.with { $0.videoFrame.h265S.frames = [.init()] }
    try await s.handle(avc)
    XCTAssertTrue(s.software)
    XCTAssertFalse(original === s.video)
    XCTAssertFalse(s.streamStarting)
    XCTAssertEqual(s.stalledFrames, 0)
    let decoder = s.video
    for _ in 0..<35 {
      try await s.handle(avc)
      try await s.handle(hevc)
    }
    XCTAssertTrue(decoder === s.video)
    XCTAssertEqual(s.stalledFrames, 0)
    XCTAssertTrue(s.videoSummary(at: 0).contains("VP9"))
    XCTAssertTrue(s.diagnostics(at: 0).contains("软件解码不支持"))
    XCTAssertTrue(s.metrics.codec.isEmpty)
    try await s.handle(blueFrame(display: 0))
    XCTAssertEqual(s.image?.width, 128)
    XCTAssertEqual(s.metrics.codec, "VP9")
    XCTAssertTrue(s.decoderNotice.isEmpty)
    XCTAssertFalse(s.closed)
  }

  @MainActor func testReconnectDoesNotInheritTemporarySoftwareDecoder() async throws {
    let key = "decoder-retry." + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
    defer { defaults.removePersistentDomain(forName: key) }
    for mode in [Mode.control, .view] {
      let s = try padSession(mode)
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      s.writer = gate
      defer { s.finish(); gate.cancel() }
      s.ready = true
      s.peer.meetdeskEmbeddedStream = true
      s.preferStream = true
      s.stalledFrames = 59
      try await s.handle(.with { $0.videoFrame.h264S.frames = [.init()] })
      XCTAssertTrue(s.software)
      XCTAssertFalse(s.streamStartRequirement.isEmpty)
      XCTAssertEqual(s.options().supportedDecoding.abilityH264, 0)

      for next in [s.replacement(), s.replacement(toggleRelay: true),
        s.replacement(mode: mode == .view ? .control : .view)]
      {
        defer { next.finish() }
        next.ready = true
        next.peer.meetdeskEmbeddedStream = true
        XCTAssertFalse(next.software)
        XCTAssertEqual(next.options().supportedDecoding.abilityH264, 1)
        XCTAssertEqual(next.options().supportedDecoding.abilityH265, 1)
        XCTAssertTrue(next.streamStartRequirement.isEmpty)
        next.requestStream()
        XCTAssertTrue(next.streamStarting)
      }
      // Explicitly choosing the already active fallback should save it without restarting.
      let decoder = s.video
      s.selectDecoder(software: true, defaults: defaults)
      XCTAssertTrue(s.video === decoder)
      XCTAssertTrue(defaults.bool(forKey: "software"))
      let manual = s.replacement()
      defer { manual.finish() }
      XCTAssertTrue(manual.software)
      XCTAssertEqual(manual.options().supportedDecoding.prefer, .vp9)
    }
  }

  @MainActor func testInvalidMonitorReplyDoesNotReplaceDesktop() async throws {
    let s = try padSession(.view)
    s.ready = true
    defer { s.finish() }
    let decoder = s.video
    for (id, width, height): (Int32, Int32, Int32) in [(-1, 128, 96), (1, 0, 96), (1, 128, 16385)] {
      do {
        try await s.handle(.with {
          $0.misc.switchDisplay.display = id
          $0.misc.switchDisplay.width = width
          $0.misc.switchDisplay.height = height
        })
        XCTFail("Invalid display accepted")
      } catch is Failure {}
      XCTAssertEqual(s.index, 0)
      XCTAssertTrue(decoder === s.video)
      XCTAssertNil(s.writer)
    }
  }

  @MainActor func testManualDecoderChoicePersistsAndResetsOnlyOnChange() throws {
    let key = "decoder-test." + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
    defer { defaults.removePersistentDomain(forName: key) }
    for mode in [Mode.control, .view] {
      let s = try padSession(mode)
      defer { s.finish() }
      s.ready = true
      s.peer.meetdeskEmbeddedStream = true
      s.stalledFrames = 59
      let initial = s.video
      s.selectDecoder(software: true, defaults: defaults)
      XCTAssertTrue(defaults.bool(forKey: "software"))
      XCTAssertEqual(s.options().supportedDecoding.prefer, .vp9)
      XCTAssertEqual(s.options().supportedDecoding.abilityH264, 0)
      XCTAssertEqual(s.stalledFrames, 0)
      XCTAssertFalse(initial === s.video)
      XCTAssertNil(s.streamPreparation)
      let active = s.video
      defaults.removeObject(forKey: "software")
      s.selectDecoder(software: true, defaults: defaults)
      XCTAssertTrue(defaults.bool(forKey: "software"))
      XCTAssertTrue(active === s.video)
      s.selectDecoder(software: false, defaults: defaults)
      XCTAssertEqual(defaults.object(forKey: "software") as? Bool, false)
      XCTAssertEqual(s.options().supportedDecoding.abilityH264, 1)
      XCTAssertNotNil(s.streamPreparation)
      let round = s.round
      s.selectDecoder(software: false, defaults: defaults)
      XCTAssertEqual(s.round, round)
      s.finish()
      s.selectDecoder(software: true, defaults: defaults)
      XCTAssertFalse(defaults.bool(forKey: "software"))
    }
  }

  @MainActor func testCancelledMoonlightHandshakeReleasesWorker() async throws {
    // A second handshake must not inherit the first one's interrupt.
    for _ in 0..<2 { try await cancelPendingHandshake() }
  }

  @MainActor private func cancelPendingHandshake() async throws {
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: params)
    let ready = expectation(description: "RTSP listener ready")
    let received = expectation(description: "RTSP OPTIONS received")
    let released = expectation(description: "next Moonlight start can run")
    let finished = OSAllocatedUnfairLock(initialState: false)
    let peer = OSAllocatedUnfairLock<NWConnection?>(initialState: nil)
    defer {
      peer.withLock { $0 }?.cancel()
      listener.cancel()
    }
    listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
    listener.newConnectionHandler = { connection in
      connection.start(queue: .main)
      connection.receive(minimumIncompleteLength: 7, maximumLength: 4096) { data, _, _, _ in
        guard let data, data.starts(with: "OPTIONS".utf8) else { connection.cancel(); return }
        peer.withLock { $0 = connection }
        received.fulfill()
      }
    }
    listener.start(queue: .main)
    await fulfillment(of: [ready], timeout: 3)
    let url = "rtsp://127.0.0.1:\(try XCTUnwrap(listener.port).rawValue)"
    Moonlight.worker.async {
      let bytes = [UInt8](repeating: 0, count: 16)
      let code = mdStart(
        "7.1.431.-1", "", url, 1, 1280, 720, 60, 5000, 0, bytes, bytes,
        { ptr, _, _, _, _, _, _, _, _ in free(ptr); return 1 }, { _, _, _ in }, { _ in })
      mdStop(code == 0 ? 1 : 0, 1)
      XCTAssertNotEqual(code, 0)
    }
    Moonlight.worker.async {
      finished.withLock { $0 = true }
      released.fulfill()
    }
    await fulfillment(of: [received], timeout: 3)
    // Several poll intervals without data must not trigger a premature timeout.
    try await Task.sleep(for: .milliseconds(175))
    XCTAssertFalse(finished.withLock { $0 })
    // Keep the socket open. A delayed FIN must not hold up the next session.
    let start = ContinuousClock.now
    mdInterrupt()
    await fulfillment(of: [released], timeout: 0.5)
    print("Moonlight handshake cancellation", start.duration(to: .now))
  }

  func testSunshineDesktopCanAppearAnywhereInLegacyList() throws {
    let other = "<App><AppTitle>Editor</AppTitle><ID>91</ID></App>"
    let desktop = "<App><ID>42</ID><IsHdrSupported>1</IsHdrSupported><AppTitle>Desk&#116;op</AppTitle></App>"
    for body in [desktop + other, other + desktop, other + desktop + other,
      desktop + "<App><AppTitle>Desktop</AppTitle><ID>55</ID></App>"]
    {
      let xml = "<root status_code='200'>" + body + "</root>"
      XCTAssertEqual(try SunshineResponse.parse(Data(xml.utf8)).desktopID, 42)
    }
  }

  func testSunshineKeepsEachAppSeparateFromServerFields() throws {
    let xml = """
      <root status_code="200"><meetdeskDesktopAppId>17</meetdeskDesktopAppId>
      <App><ID>7</ID><meetdeskDesktopAppId>1</meetdeskDesktopAppId></App>
      <App><AppTitle>Desktop</AppTitle></App>
      <App><AppTitle>Desktop</AppTitle><ID>-4</ID></App>
      <App><AppTitle>Desktop</AppTitle><ID>2147483648</ID></App>
      <App><AppTitle>Desktop Tools</AppTitle><ID>74</ID></App>
      <sessionUrl0>rtsp://127.0.0.1:44021</sessionUrl0></root>
      """
    let response = try SunshineResponse.parse(Data(xml.utf8))
    XCTAssertNil(response.desktopID)
    XCTAssertEqual(response.fields, ["meetdeskDesktopAppId": "17", "sessionUrl0": "rtsp://127.0.0.1:44021"])
    for invalid in ["<root status_code='403'/>", "<root status_code='200'>", "<other status_code='200'/>"] {
      XCTAssertThrowsError(try SunshineResponse.parse(Data(invalid.utf8)))
    }
  }

  @MainActor func testSunshineLaunchAndResumeRequests() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/host.pem")
    guard let pem = try? String(contentsOf: path, encoding: .utf8) else { throw XCTSkip("未启动本地测试环境") }
    let session = try padSession()
    defer { session.finish() }
    // The fixture deliberately stops successful negotiations before native RTSP.
    let endpoint = "串流协商地址无效"
    for (key, calls, error) in [
      ("a", "serverinfo,launch-17", endpoint),
      ("b", "serverinfo,applist,resume-17", endpoint),
      ("c", "serverinfo", "主机串流忙"),
      ("d", "serverinfo", "串流主机返回的应用状态无效"),
      ("e", "serverinfo,launch-17", endpoint),
      ("f", "serverinfo", "串流主机返回的编码能力无效"),
      ("0", "serverinfo", "串流主机返回的应用状态无效"),
      ("1", "serverinfo", "串流主机返回的应用状态无效"),
    ] {
      let relay = try Moonlight(session, .with {
        $0.id = 1
        $0.port = 43790
        $0.certificate = pem
        $0.token = String(repeating: key, count: 64)
      })
      defer { relay.stop() }
      do {
        try await relay.launch()
        XCTFail("Unexpected RTSP connection")
      } catch let failure as Failure {
        XCTAssertEqual(failure.errorDescription, error, key)
      }
      let trace = try await relay.request("trace")
      XCTAssertEqual(trace.fields["calls"], calls, key)
      XCTAssertEqual(trace.fields["connections"], key == "e" ? "2" : "1", key)
    }
  }

  @MainActor func testSunshineResumeRetainsOnlyMatchingPinnedSession() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios")
    guard let pem = try? String(contentsOf: root.appending(path: "host.pem"), encoding: .utf8)
    else { throw XCTSkip("未启动本地测试环境") }
    let s = try padSession()
    let other = try padSession()
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(20)) }
    s.writer = gate
    defer { s.finish(); other.finish(); gate.cancel() }
    let offer = Hbb_MeetdeskStreamOffer.with {
      $0.id = 7
      $0.port = 43790
      $0.token = String(repeating: "a", count: 64)
      $0.certificate = pem
    }
    let first = try Moonlight(s, offer)
    _ = try await first.request("serverinfo")
    _ = try await first.request("launch?appid=17")
    s.peer.meetdeskEmbeddedStream = true
    s.ready = true
    s.round = offer.id
    s.moon = first
    s.streaming = true
    s.hdr = false
    let pin = try XCTUnwrap(first.handshake)
    s.selectKernel(false)
    XCTAssertNil(first.handshake)
    XCTAssertTrue(s.pausedStream?.handshake === pin)
    s.selectKernel(true)
    let resumed = try XCTUnwrap(s.moon)
    XCTAssertTrue(resumed.handshake === pin)
    XCTAssertNotEqual(resumed.relayID, first.relayID)
    // Stop before the newly scheduled relay binds the fixture's own HTTPS port.
    resumed.stop()
    let next = try Moonlight(s, offer, reusing: pin)
    defer { next.stop() }
    _ = try await next.request("serverinfo")
    _ = try await next.request("resume?appid=17")
    let trace = try await next.request("trace")
    XCTAssertEqual(trace.fields["calls"], "serverinfo,resume-17")
    do {
      _ = try await first.request("serverinfo")
      XCTFail("A retired relay cannot reuse the transferred session")
    } catch is CancellationError {}
    var rotated = offer
    rotated.token = String(repeating: "b", count: 64)
    let renewed = try Moonlight(s, rotated, reusing: pin)
    defer { renewed.stop() }
    XCTAssertFalse(renewed.handshake === pin)
    let isolated = try Moonlight(other, offer, reusing: pin)
    defer { isolated.stop() }
    XCTAssertFalse(isolated.handshake === pin)
    var wrong = offer
    wrong.certificate = try String(contentsOf: root.appending(path: "ca.pem"), encoding: .utf8)
    let replacement = try Moonlight(s, wrong, reusing: pin)
    defer { replacement.stop() }
    XCTAssertFalse(replacement.handshake === pin)
    do {
      _ = try await replacement.request("serverinfo")
      XCTFail("A changed pin must not inherit the old TLS session")
    } catch is URLError {}
  }

  @MainActor func testPausedHandshakeExpiresWithoutAnotherSwitch() async throws {
    let s = try padSession()
    defer { s.finish() }
    s.pausedStream = PausedStream(offer: .with { $0.id = 3 }, display: 0,
      hdrPreference: false, requestedHDR: false, pausedAt: .now - .seconds(61))
    for _ in 0..<100 where s.pausedStream != nil { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertNil(s.pausedStream)
  }

  @MainActor func testMoonlightRelayListeners() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let pem = try? String(contentsOf: path, encoding: .utf8) else { throw XCTSkip("未启动本地测试环境") }
    let session = try padSession()
    defer { session.finish() }
    func makeRelay(_ base: UInt32) throws -> Moonlight {
      try Moonlight(session, .with {
        $0.id = 1
        $0.token = String(repeating: "a", count: 64)
        $0.certificate = pem
        $0.port = base
      })
    }
    for _ in 0..<10 {
      let base = UInt32.random(in: 35005...48000)
      for attempt in 0...3 {
        let relay = try makeRelay(base)
        defer { relay.stop() }
        do {
          try await relay.prepareListeners()
        } catch NWError.posix(.EADDRINUSE) where attempt == 0 { break }
        XCTAssertEqual(relay.listeners.count, 5)
        XCTAssertTrue(relay.listeners.allSatisfy { $0.state == .ready })
        if attempt == 0 {
          let duplicate = try makeRelay(base)
          defer { duplicate.stop() }
          do {
            try await duplicate.prepareListeners()
            XCTFail("Expected a collision on the occupied relay ports")
          } catch NWError.posix(.EADDRINUSE) {}
          XCTAssertTrue(duplicate.listeners.isEmpty)
          XCTAssertTrue(relay.listeners.allSatisfy { $0.state == .ready })
          let resumed = try makeRelay(base)
          defer { resumed.stop() }
          let restart = Task { try await resumed.prepareListeners() }
          // Hold the old sockets until the new relay starts binding.
          for _ in 0..<200 where resumed.listeners.isEmpty { await Task.yield() }
          try await Task.sleep(for: .milliseconds(5))
          relay.stop()
          try await restart.value
          XCTAssertEqual(resumed.listeners.count, 5)
          XCTAssertTrue(resumed.listeners.allSatisfy { $0.state == .ready })
        }
        if attempt == 3 {
          let cancelled = try makeRelay(base)
          let task = Task { try await cancelled.prepareListeners() }
          for _ in 0..<200 where cancelled.listeners.isEmpty { await Task.yield() }
          cancelled.stop()
          do {
            try await task.value
            XCTFail("Stopped relay must not finish starting")
          } catch is CancellationError {}
          do {
            try await cancelled.prepareListeners()
            XCTFail("Stopped relay must not bind new ports")
          } catch is CancellationError {}
          XCTAssertTrue(cancelled.listeners.isEmpty)
          return
        }
      }
    }
    XCTFail("无法分配本地串流端口")
  }

  @MainActor func testSilentSunshineLaunchReleasesRelayAndAllowsRetry() async throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let pem = try? String(contentsOf: path, encoding: .utf8) else { throw XCTSkip("未启动本地测试环境") }
    for resume in [false, true] {
      let s = try padSession(.view)
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      defer { s.finish(); gate.cancel() }
      s.writer = gate
      s.ready = true
      s.peer.meetdeskEmbeddedStream = true
      s.round = 7
      let relay = try Moonlight(s, .with {
        $0.id = 7
        $0.port = UInt32.random(in: 35005...47000)
        $0.certificate = pem
        $0.token = String(repeating: "a", count: 64)
      })
      s.moon = relay
      // The local relay accepts HTTPS but the gated writer never forwards the request.
      relay.start()
      for _ in 0..<200 where relay.sockets.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
      XCTAssertFalse(relay.sockets.isEmpty)
      s.armStreamDeadline(resume: resume, timeout: .milliseconds(10))
      for _ in 0..<100 where !relay.stopped { try await Task.sleep(for: .milliseconds(5)) }
      XCTAssertTrue(relay.stopped)
      XCTAssertTrue(relay.listeners.isEmpty && relay.sockets.isEmpty)
      XCTAssertNil(s.moon)
      XCTAssertNil(s.streamDeadline)
      XCTAssertEqual(s.round, resume ? 8 : 7)
      XCTAssertEqual(s.streamStarting, resume)
      XCTAssertEqual(s.canRetryStream, !resume)
      if !resume { XCTAssertEqual(s.streamIssue, "Sunshine 连接超时，未收到首帧") }
      XCTAssertFalse(s.closed)
    }
  }

  @MainActor func testNativeTerminationBeforeCleanupCannotPauseOrReplaceNewStream() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios")
    guard let pem = try? String(contentsOf: root.appending(path: "host.pem"), encoding: .utf8)
    else { throw XCTSkip("未启动本地测试环境") }
    let s = try padSession()
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(20)) }
    s.writer = gate
    defer { s.finish(); gate.cancel() }
    s.ready = true
    s.peer.meetdeskEmbeddedStream = true
    let offer = Hbb_MeetdeskStreamOffer.with {
      $0.id = 7
      $0.port = 43790
      $0.certificate = pem
      $0.token = String(repeating: "a", count: 64)
    }
    let old = try Moonlight(s, offer)
    s.moon = old
    s.streaming = true
    XCTAssertFalse(old.ended)
    old.terminated(-101)
    XCTAssertTrue(old.ended)
    XCTAssertEqual(old.stopSignal.wait(timeout: .now()), .success)
    s.selectKernel(false)
    XCTAssertNil(s.pausedStream)
    let current = try Moonlight(s, offer)
    s.preferStream = true
    s.moon = current
    s.streaming = true
    old.nativeEnded(0)
    XCTAssertTrue(s.moon === current && s.streaming)
    current.terminated(-101)
    current.nativeEnded(0)
    XCTAssertTrue(current.stopped)
    XCTAssertNil(s.moon)
    XCTAssertFalse(s.streaming)
    XCTAssertTrue(s.canRetryStream)
    XCTAssertEqual(s.streamIssue, StreamWatchdog.reason(-101))
  }

  @MainActor func testSupersededStreamDeadlineCannotAbortNextAttempt() async throws {
    let s = try padSession()
    defer { s.finish() }
    s.ready = true
    s.peer.meetdeskEmbeddedStream = true
    s.round = 2
    s.armStreamDeadline(resume: true, timeout: .milliseconds(1))
    s.armStreamDeadline(resume: false)
    try await Task.sleep(for: .milliseconds(30))
    XCTAssertEqual(s.streamDeadline?.resume, false)
    XCTAssertEqual(s.round, 2)
    XCTAssertFalse(s.streamFailed)
    s.clearStreamDeadline()
    XCTAssertNil(s.streamDeadline)
  }

  @MainActor func testPausedStreamScopeAndFailedReuse() throws {
    let now = ContinuousClock.now
    let paused = PausedStream(offer: .with { $0.id = 7 }, display: 1, hdrPreference: true,
      requestedHDR: false, pausedAt: now)
    XCTAssertTrue(paused.matches(round: 7, display: 1, hdr: true, now: now + .seconds(59)))
    XCTAssertFalse(paused.matches(round: 7, display: 1, hdr: true, now: now + .seconds(60)))
    XCTAssertFalse(paused.matches(round: 7, display: 1, hdr: true, now: now - .seconds(1)))
    XCTAssertFalse(paused.matches(round: 8, display: 1, hdr: true, now: now))
    XCTAssertFalse(paused.matches(round: 7, display: 0, hdr: true, now: now))
    XCTAssertFalse(paused.matches(round: 7, display: 1, hdr: false, now: now))
    let s = try padSession()
    defer { s.finish() }
    s.peer.meetdeskEmbeddedStream = true
    s.round = 7
    s.index = 1
    s.hdr = true
    s.ready = true
    s.preferStream = false
    s.pausedStream = PausedStream(offer: paused.offer, display: 1,
      hdrPreference: s.supportsDisplayHDR, requestedHDR: false, pausedAt: now)
    // No certificate or ports. A failed resume must request a new offer exactly once.
    s.selectKernel(true)
    XCTAssertNil(s.pausedStream)
    XCTAssertNil(s.streamDeadline)
    XCTAssertTrue(s.streamStarting)
    XCTAssertEqual(s.round, 8)
    s.selectKernel(true)
    XCTAssertEqual(s.round, 8)
  }

  @MainActor func testWarmResumeChecksDisplayBeforeReusingHDROffer() throws {
    let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(
      path: "../../.build/ios/ca.pem")
    guard let pem = try? String(contentsOf: path, encoding: .utf8) else { throw XCTSkip("未启动本地测试环境") }
    let offer = Hbb_MeetdeskStreamOffer.with {
      $0.id = 7
      $0.port = 41532
      $0.certificate = pem
      $0.token = String(repeating: "a", count: 64)
    }
    for changed in [false, true] {
      let s = try padSession(.view)
      defer { s.finish() }
      s.ready = true
      s.peer.meetdeskEmbeddedStream = true
      s.hdr = true
      s.round = offer.id
      s.preferStream = false
      s.pausedStream = PausedStream(offer: offer, display: s.index,
        hdrPreference: changed != s.supportsDisplayHDR, requestedHDR: false, pausedAt: .now)
      s.selectKernel(true)
      XCTAssertNil(s.pausedStream)
      XCTAssertEqual(s.streamHDRPreference, s.supportsDisplayHDR)
      if changed {
        XCTAssertEqual(s.round, offer.id + 1)
        XCTAssertNil(s.moon)
        XCTAssertNil(s.streamDeadline)
        XCTAssertNotNil(s.streamPreparation)
      } else {
        XCTAssertEqual(s.round, offer.id)
        XCTAssertNotNil(s.moon)
        XCTAssertEqual(s.streamDeadline?.resume, true)
        XCTAssertEqual(s.streamNote,
          s.supportsDisplayHDR ? "本机解码器不支持 HDR10" : "当前显示屏不支持 HDR")
      }
    }
  }

  @MainActor func testHDRDisplayChangeRestartsOnlyAffectedNegotiation() throws {
    let s = try padSession()
    defer { s.finish() }
    s.ready = true
    s.peer.meetdeskEmbeddedStream = true
    s.hdr = true
    s.requestStream()
    let initial = s.round
    XCTAssertEqual(s.streamHDRPreference, s.supportsDisplayHDR)
    s.refreshStreamDisplay()
    XCTAssertEqual(s.round, initial)
    // Simulate an in-flight offer negotiated on the opposite kind of screen.
    s.streamHDRPreference.toggle()
    s.refreshStreamDisplay()
    XCTAssertEqual(s.round, initial + 1)
    XCTAssertEqual(s.streamHDRPreference, s.supportsDisplayHDR)
    s.refreshStreamDisplay()
    XCTAssertEqual(s.round, initial + 1)
    s.selectKernel(false)
    s.refreshStreamDisplay()
    XCTAssertFalse(s.streamStarting)
    s.hdr = false
    s.selectKernel(true)
    let standard = s.round
    s.refreshStreamDisplay()
    XCTAssertEqual(s.round, standard)
    XCTAssertFalse(s.streamHDRPreference)
  }

  @MainActor func testColorPickerKeepsLiveStreamAndRejectsStaleSelection() throws {
    let name = "color." + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let s = try padSession()
    defer { s.finish() }
    s.peer.meetdeskEmbeddedStream = true
    s.ready = true
    s.streaming = true
    s.hdr = false
    s.chroma444 = false
    let round = s.round
    XCTAssertTrue(s.selectColor(.hdr, enabled: false, defaults: defaults))
    XCTAssertTrue(s.selectColor(.chroma444, enabled: false, defaults: defaults))
    XCTAssertTrue(s.streaming)
    XCTAssertEqual(s.round, round)
    if !s.supportsDisplayHDR {
      s.negotiationNote = "原有提示"
      XCTAssertTrue(s.selectColor(.hdr, enabled: true, defaults: defaults))
      XCTAssertTrue(defaults.bool(forKey: "sunshineHdr"))
      XCTAssertEqual(s.streamNote, "当前显示屏不支持 HDR · 原有提示")
      XCTAssertTrue(s.selectColor(.hdr, enabled: false, defaults: defaults))
      XCTAssertEqual(s.streamNote, "原有提示")
      XCTAssertTrue(s.streaming)
      XCTAssertEqual(s.round, round)
    }
    XCTAssertTrue(s.selectColor(.chroma444, enabled: true, defaults: defaults))
    XCTAssertEqual(s.round, round + 1)
    XCTAssertTrue(s.streamStarting)
    XCTAssertFalse(s.selectColor(.chroma444, enabled: false, defaults: defaults))
    XCTAssertTrue(s.chroma444)
    XCTAssertTrue(defaults.bool(forKey: "sunshineTrueColor"))
    XCTAssertEqual(s.round, round + 1)
  }

  @MainActor func testManualFallbackRetryBelongsToOneSwitch() throws {
    let s = try padSession(.view)
    defer { s.finish() }
    s.ready = true
    s.peer.meetdeskEmbeddedStream = true
    s.screen.width = 128
    s.screen.height = 96
    // Cancelling an offer while RustDesk is still playing needs no refresh.
    s.requestStream()
    s.selectKernel(false)
    XCTAssertNil(s.fallbackRefresh)
    s.selectKernel(true)
    s.stopStream()
    s.streaming = true
    s.selectKernel(false)
    let pending = try XCTUnwrap(s.fallbackRefresh)
    s.selectKernel(false)
    XCTAssertEqual(s.fallbackRefresh, pending)
    s.selectKernel(true)
    XCTAssertTrue(pending.isCancelled)
    XCTAssertNil(s.fallbackRefresh)
    s.stopStream()
    s.streaming = true
    s.selectKernel(false)
    let last = try XCTUnwrap(s.fallbackRefresh)
    s.finish()
    XCTAssertTrue(last.isCancelled)
    XCTAssertNil(s.fallbackRefresh)
  }

  @MainActor func testRepeatedKernelSelectionAndDisplayEventsKeepNegotiation() async throws {
    let s = try padSession()
    defer { s.finish() }
    s.peer.meetdeskEmbeddedStream = true
    s.screen.width = 1920
    s.screen.height = 1080
    s.ready = true
    s.requestStream()
    let round = s.round
    XCTAssertTrue(s.streamStarting)
    s.selectKernel(true)
    try await s.handle(.with { $0.misc.meetdeskSecureDesktop = false })
    try await s.handle(.with {
      $0.misc.switchDisplay.width = 1920
      $0.misc.switchDisplay.height = 1080
      $0.misc.switchDisplay.cursorEmbedded = true
    })
    XCTAssertEqual(s.round, round)
    XCTAssertTrue(s.screen.cursorEmbedded)
    try await s.handle(.with {
      $0.misc.switchDisplay.display = 1
      $0.misc.switchDisplay.width = 1920
      $0.misc.switchDisplay.height = 1080
    })
    XCTAssertEqual(s.round, round + 1)
    s.selectKernel(false)
    XCTAssertFalse(s.streamStarting)
    s.selectKernel(true)
    XCTAssertEqual(s.round, round + 2)
  }

  @MainActor func testSameDisplayResizeCancelsOnlyPendingSwitchTiming() async throws {
    for topology in [true, false] {
      for resize in [true, false] {
        let s = try padSession()
        let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
        s.writer = gate
        defer { s.finish(); gate.cancel() }
        s.ready = true
        s.peer.meetdeskEmbeddedStream = true
        s.screen.width = 1920
        s.screen.height = 1080
        s.peer.displays = [s.screen]
        s.pictureTiming.select(false, active: true, at: 1)
        s.pictureTiming.submit(false, at: 1.25)
        let last = s.pictureTiming.change
        s.pictureTiming.select(true, active: false, at: 2)
        var info = s.screen
        if resize { info.width = 1280; info.height = 720 }
        try await s.handle(.with {
          if topology { $0.peerInfo.displays = [info] }
          else {
            $0.misc.switchDisplay.width = info.width
            $0.misc.switchDisplay.height = info.height
          }
        })
        s.pictureTiming.submit(true, at: 2.75)
        XCTAssertEqual(s.pictureTiming.change,
          resize ? last : "上次手动切换至 Sunshine · 首帧提交 750 ms")
      }
    }
  }

  @MainActor func testHDRNoticeSurvivesFallback() throws {
    let s = try padSession()
    defer { s.finish() }
    s.hdr = true
    s.streaming = true
    s.negotiationNote = "旧串流提示"
    s.selectKernel(false)
    XCTAssertFalse(s.streaming)
    XCTAssertFalse(s.diagnostics(at: 0).contains("旧串流提示"))
    let notice = "当前显示屏不支持 HDR"
    XCTAssertEqual(s.diagnostics(at: 0).contains(notice), !s.supportsDisplayHDR)
    s.hdr = false
    XCTAssertFalse(s.diagnostics(at: 0).contains(notice))
  }

  @MainActor func testResolutionChangeResumesOnFirstSizeNotification() async throws {
    for topologyFirst in [true, false] {
      let s = try padSession()
      let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
      s.writer = gate
      defer { s.finish(); gate.cancel() }
      s.ready = true
      s.peer.meetdeskEmbeddedStream = true
      s.screen.width = 1920
      s.screen.height = 1080
      s.peer.displays = [s.screen]
      s.cursor = CGPoint(x: 0.25, y: 0.5)
      s.requestStream()
      let round = s.round
      let old = s.video
      let size = Hbb_Resolution.with { $0.width = 1280; $0.height = 720 }
      s.peer.resolutions.resolutions = [size]
      XCTAssertTrue(s.changeResolution(size, on: 0))
      try await s.handle(.with { $0.peerInfo.displays = [s.screen, s.screen] })
      XCTAssertNotNil(s.resolutionTimeout)
      XCTAssertEqual(s.round, round)
      XCTAssertFalse(s.streamStarting)
      let topology = Hbb_Message.with {
        $0.peerInfo.displays = [.with { $0.width = 1280; $0.height = 720 }]
      }
      let switched = Hbb_Message.with {
        $0.misc.switchDisplay.width = 1280
        $0.misc.switchDisplay.height = 720
      }
      try await s.handle(topologyFirst ? topology : switched)
      XCTAssertNil(s.resolutionTimeout)
      XCTAssertTrue(s.streamStarting)
      XCTAssertEqual(s.round, round + 1)
      XCTAssertNil(s.cursor)
      XCTAssertFalse(old === s.video)
      let resumed = s.video
      try await s.handle(topologyFirst ? switched : topology)
      XCTAssertTrue(resumed === s.video)
      XCTAssertEqual(s.round, round + 1)
      XCTAssertTrue(s.streamStarting)
    }
  }

  @MainActor func testStreamOfferRetryAndStaleReply() throws {
    let a = try Account("https://127.0.0.1", ca: nil)
    let d = Device(
      id: "abc", name: "test", platform: "windows", arch: "x64", online: true, sharing: true)
    let s = Session(a, d, .control, false)
    s.peer.meetdeskEmbeddedStream = true
    s.ready = true
    s.requestStream()
    let initial = s.round
    XCTAssertFalse(s.canRetryStream)
    s.retryStreamPort()
    s.retryStreamPort()
    XCTAssertEqual(s.round, initial + 2)
    s.retryStreamPort()
    XCTAssertTrue(s.canRetryStream)
    XCTAssertTrue(s.streamIssue.contains("端口"))
    s.launch(.with { $0.id = s.round })
    XCTAssertTrue(s.streamIssue.contains("端口"))
    s.selectKernel(true)
    XCTAssertEqual(s.round, initial + 3)
    s.launch(.with { $0.id = initial })
    XCTAssertFalse(s.canRetryStream)
    s.selectKernel(false)
    XCTAssertFalse(s.preferStream)
    XCTAssertNil(s.streamPreparation)
    s.secure = true
    s.selectKernel(true)
    XCTAssertFalse(s.preferStream)
    s.secure = false
    s.selectKernel(true)
    s.screen.width = 1920
    s.screen.height = 1080
    s.peer.displays = [s.screen]
    let current = Hbb_Resolution.with { $0.width = 1920; $0.height = 1080 }
    let target = Hbb_Resolution.with { $0.width = 1280; $0.height = 720 }
    s.peer.resolutions.resolutions = [current, target]
    XCTAssertTrue(s.changeResolution(current, on: 0))
    XCTAssertNil(s.resolutionTimeout)
    XCTAssertTrue(s.changeResolution(target, on: 0))
    XCTAssertNotNil(s.resolutionTimeout)
    XCTAssertNil(s.streamPreparation)
    s.finish()
    XCTAssertNil(s.resolutionTimeout)
    XCTAssertFalse(s.canRetryStream)
  }
  @MainActor func testRefreshRequestsKeepRemoteAndLocalLimitsSeparate() throws {
    let s = try padSession(.view)
    defer { s.finish() }
    s.fps = 240
    XCTAssertEqual(s.displayFPS, 144)
    XCTAssertEqual(s.options().customFps, 144)
    s.streaming = true
    XCTAssertEqual(s.displayFPS, 240)
    XCTAssertEqual(s.liveProfile.fps, 240)
    s.index = 2
    let packet = try Hbb_MeetdeskStreamProfile(serializedBytes: s.liveProfile.serializedData())
    XCTAssertEqual(packet.selectedDisplay, 0)
    XCTAssertEqual(packet.fps, 240)
    XCTAssertEqual(DesktopRefresh.target(fps: Int(s.displayFPS), maximum: 120), 120)
    XCTAssertEqual(DesktopRefresh.target(fps: 90, maximum: 120), 90)
    XCTAssertEqual(DesktopRefresh.target(fps: 120, maximum: 60), 0)
    XCTAssertEqual(DesktopRefresh.target(fps: 60, maximum: 120), 0)
    s.screen.meetdeskPhysicalFpsLimit = 90
    XCTAssertEqual(s.displayFPS, 90)
    s.coverVideo(true)
    XCTAssertEqual(s.displayFPS, 5)
    XCTAssertTrue(s.diagnostics(at: 0).contains("目标 90 FPS"))
    s.peer.meetdeskLiveDisplay = true
    XCTAssertTrue(s.diagnostics(at: 0).contains("目标 5 FPS · 1 Mbps"))
    XCTAssertEqual(s.liveProfile.selectedDisplay, 0)
    s.streaming = false
    XCTAssertTrue(s.diagnostics(at: 0).contains("目标 5 FPS · 参考码率 500 kbps"))
    s.coverVideo(false)
    XCTAssertEqual(s.displayFPS, 90)
  }

  @MainActor func testVideoPresetAndRateChanges() throws {
    let a = try Account("https://127.0.0.1", ca: nil)
    let d = Device(
      id: "abc", name: "test", platform: "windows", arch: "x64", online: true, sharing: true)
    let s = Session(a, d, .control, false)
    s.screen.width = 2560
    s.screen.height = 1440
    s.screen.meetdeskPhysicalFpsLimit = 120
    s.route = "局域网直连"
    s.selectPreset(Preset.get(240))
    XCTAssertEqual(s.liveProfile.fps, 120)
    XCTAssertEqual(s.liveProfile.bitrateKbps, 49000)
    XCTAssertEqual(s.options().customFps, 120)
    s.setVideoRate(12001)
    s.selectPreset(Preset.get(30))
    XCTAssertEqual(s.customKbps, 12001)
    s.selectPreset(Preset.get(10))
    XCTAssertEqual(s.customKbps, 0)
    XCTAssertEqual(s.streamRate, 500)
    s.setVideoRate(1555)
    s.selectPreset(Preset.get(10))
    XCTAssertEqual(s.streamRate, 1555)
    s.setVideoRate(0)
    XCTAssertEqual(s.streamRate, 500)
    s.selectPreset(Preset.get(60))
    XCTAssertEqual(s.budget, 0)
    XCTAssertEqual(s.streamRate, 35000)
    XCTAssertTrue(s.diagnostics(at: 0).contains("自动码率"))
    s.streaming = true
    XCTAssertTrue(s.diagnostics(at: 0).contains("35 Mbps"))
    s.setVideoRate(500001)
    XCTAssertEqual(s.customKbps, 0)
    s.finish()
  }

  @MainActor func testControllerPresets() throws {
    let a = try Account("https://127.0.0.1", ca: nil)
    let d = Device(
      id: "abc", name: "test", platform: "windows", arch: "x64", online: true, sharing: true)
    let s = Session(a, d, .control, false)
    Preset.get(10).apply(s)
    XCTAssertEqual(s.budget, 500)
    XCTAssertEqual(s.options().customFps, 10)
    Preset.get(30).apply(s)
    XCTAssertEqual(s.options().imageQuality, .balanced)
    Preset.get(0).apply(s)
    XCTAssertTrue(s.followDisplay)
    s.peer.platform = "Windows"
    s.peer.version = "1.5.0"
    XCTAssertFalse(s.canUnlock)
    s.peer.version = "1.5.1"
    XCTAssertTrue(s.canUnlock)
    let v = Session(a, d, .view, false)
    v.peer = s.peer
    XCTAssertFalse(v.canUnlock)
    XCTAssertNil(v.addMapping())
    s.finish()
    v.finish()
  }
  @MainActor func testQueuePauseAndCancel() throws {
    let files = Files()
    let entry = Hbb_FileEntry.with {
      $0.name = "queue.txt"
      $0.size = 8
      $0.entryType = .file
    }
    files.download(entry)
    files.pauseQueue()
    XCTAssertTrue(files.paused)
    XCTAssertFalse(files.busy)
    XCTAssertEqual(files.pendingCount, 1)
    XCTAssertEqual(files.downloads.first?.name, "queue.txt")
    files.cancel()
    XCTAssertFalse(files.paused)
    XCTAssertEqual(files.pendingCount, 0)
  }
  @MainActor func testSimultaneousPadKeys() {
    let pad = PadMapping()
    pad.touch("up", [8], true)
    pad.touch("A", [0], true)
    XCTAssertEqual(pad.pressed, ["↑", "空格"])
    pad.touch("A", [0], false)
    XCTAssertEqual(pad.pressed, ["↑"])
    pad.release()
    XCTAssertTrue(pad.pressed.isEmpty)
  }
}

extension ClientTests {
  func testCompactKeyboardKeepsFocusedFunctionAndSymbolKeys() {
    var state = KeyboardState()
    XCTAssertEqual(state.restoreFocus("F10", wide: false, mac: false), "F10")
    XCTAssertEqual(state.page, .function)
    state.page = .letters
    XCTAssertEqual(state.restoreFocus(";", wide: false, mac: true), ";")
    XCTAssertEqual(state.page, .symbols)
    state.page = .letters
    for key in ["Meta", "Alt", "a", "Shift"] {
      XCTAssertEqual(state.restoreFocus(key, wide: false, mac: true), key)
      XCTAssertEqual(state.page, .letters)
    }
    XCTAssertEqual(state.spokenLabel("Meta", platform: "macOS"), "Command")
    XCTAssertEqual(state.spokenLabel("Alt", platform: "Mac OS"), "Option")
    XCTAssertEqual(state.spokenLabel("←", platform: "Windows"), "向左")
    XCTAssertEqual(state.spokenLabel("Esc", platform: "Android"), "发送 Esc 到远端")
  }

  @MainActor func testDraftSurvivesDeniedInputWithoutAutomaticSend() async throws {
    let s = try padSession()
    defer { s.finish() }
    s.peer.platform = "Android"
    let body = "草稿第一行\n第二行"
    var draft = RemoteTextDraft(text: body, composing: true)
    XCTAssertFalse(draft.send(to: s))
    s.ready = true
    XCTAssertTrue(draft.canSend(to: s))
    var permission = Hbb_Message.with {
      $0.misc.permissionInfo.permission = .keyboard
      $0.misc.permissionInfo.enabled = false
    }
    try await s.handle(permission)
    XCTAssertFalse(draft.send(to: s))
    XCTAssertTrue(draft.composing)
    XCTAssertEqual(draft.text, body)
    XCTAssertNil(s.writer)
    permission.misc.permissionInfo.enabled = true
    try await s.handle(permission)
    XCTAssertTrue(draft.canSend(to: s))
    XCTAssertNil(s.writer)
    XCTAssertTrue(draft.send(to: s))
    XCTAssertNotNil(s.writer)
    XCTAssertTrue(draft.text.isEmpty)
    XCTAssertFalse(draft.composing)
    XCTAssertFalse(draft.send(to: s))
  }

  func testKeyboardLayouts() throws {
    var state = KeyboardState()
    XCTAssertEqual(state.rows(wide: false, mac: false).map(\.count), [11, 11, 10, 9, 6, 7])
    XCTAssertEqual(state.rows(wide: true, mac: true)[0].last, "F12")
    XCTAssertEqual(state.rows(wide: true, mac: true).last?[1], "Alt")
    XCTAssertEqual(state.rows(wide: false, mac: false)[4][1], "Meta")
    XCTAssertNil(state.press("Shift", platform: "Android"))
    let a = try XCTUnwrap(state.press("a", platform: "Android"))
    XCTAssertEqual(a.chr, 65)
    XCTAssertEqual(a.modifiers, [.shift])
    XCTAssertTrue(state.modifiers.isEmpty)
    _ = state.press("Caps", platform: "Windows")
    _ = state.press("Shift", platform: "Windows")
    XCTAssertEqual(state.press("a", platform: "Windows")?.chr, 97)
    _ = state.press("Caps", platform: "Windows")
    _ = state.press("Fn", platform: "MacOS")
    XCTAssertEqual(state.press("复制", platform: "MacOS")?.modifiers, [.meta])
    XCTAssertEqual(state.press("剪切", platform: "linux")?.modifiers, [.control])
    XCTAssertEqual(state.press("F12", platform: "linux")?.controlKey, .f12)
    _ = state.press("数字区", platform: "Windows")
    XCTAssertEqual(state.press("7", platform: "Windows")?.controlKey, .numpad7)
    XCTAssertEqual(state.press("回车", platform: "Windows")?.modifiers, [.numLock])
    _ = state.press("符号", platform: "Windows")
    XCTAssertEqual(state.press("{", platform: "Windows")?.unicode, 123)
    XCTAssertEqual(state.rows(wide: false, mac: false)[1][6], "{")
    for row in state.rows(wide: false, mac: false) { XCTAssertEqual(Set(row).count, row.count) }
  }
  @MainActor func testPictureModeReleasesInput() throws {
    let s = Session(
      try Account("https://localhost", ca: nil),
      Device(id: "x", name: "x", platform: "android", arch: "arm64", online: true, sharing: true),
      .control, false)
    s.ready = true
    s.mapping.touch("A", [0], true)
    s.setPictureMode(true)
    XCTAssertFalse(s.acceptsInput)
    XCTAssertTrue(s.mapping.pressed.isEmpty)
    s.post(.with { $0.keyEvent.seq = "test" })
    XCTAssertNil(s.writer)
    s.setPictureMode(false)
    XCTAssertTrue(s.acceptsInput)
    s.finish()
  }
}

extension ClientTests {
  @MainActor private func padSession(_ mode: Mode = .control) throws -> Session {
    Session(
      try Account("https://localhost", ca: nil),
      Device(id: "x", name: "x", platform: "windows", arch: "x64", online: true, sharing: true),
      mode, false)
  }

  @MainActor func testPadChordsAndModifierRelease() {
    let keys: Set<String> = ["Ctrl", "Shift", "A"]
    let down = PadMapping.events(from: [], to: keys)
    XCTAssertEqual(down.count, 3)
    XCTAssertEqual(down.first?.controlKey, .control)
    XCTAssertEqual(down.map(\.modifiers), [[], [.control], [.control, .shift]])
    XCTAssertEqual(down.last?.chr, 97)
    XCTAssertTrue(down.allSatisfy(\.down))
    let up = PadMapping.events(from: keys, to: [])
    XCTAssertEqual(up.first?.chr, 97)
    XCTAssertEqual(up.map(\.modifiers), [[.control, .shift], [.shift], []])
    XCTAssertFalse(up.contains(where: \.down))
    let swap = PadMapping.events(from: ["Ctrl", "A"], to: ["Ctrl", "B"])
    XCTAssertEqual(swap.map(\.chr), [97, 98])
    XCTAssertEqual(swap.map(\.modifiers), [[.control], [.control]])
    XCTAssertTrue(PadMapping.events(from: keys, to: keys).isEmpty)
    XCTAssertTrue(PadMapping.events(from: [], to: ["无"]).isEmpty)
  }

  @MainActor func testGamepadNegotiatedOnlyOnDemand() throws {
    let controller = GCController.withExtendedGamepad()
    let pad = try XCTUnwrap(controller.extendedGamepad)
    let s = try padSession()
    defer { s.finish() }
    s.ready = true
    s.peer.meetdeskEmbeddedStream = true
    s.requestStream()
    let initial = s.round
    XCTAssertFalse(s.requestedGamepad)
    s.mapping.enabled = true
    s.updateControllers([pad])
    XCTAssertFalse(s.needsGamepad)
    XCTAssertEqual(s.round, initial)
    s.mapping.enabled = false
    s.updateControllers([pad])
    XCTAssertTrue(s.requestedGamepad)
    XCTAssertEqual(s.round, initial + 1)
    s.updateControllers([])
    s.updateControllers([pad])
    XCTAssertEqual(s.round, initial + 1)
    s.selectKernel(false)
    s.updateControllers([pad])
    XCTAssertFalse(s.streamStarting)
    s.selectKernel(true)
    XCTAssertTrue(s.requestedGamepad)
    s.setPictureMode(true)
    XCTAssertFalse(s.needsGamepad)
    let viewer = try padSession(.view)
    defer { viewer.finish() }
    viewer.updateControllers([pad])
    XCTAssertFalse(viewer.needsGamepad)
  }

  @MainActor func testControllerConnectedWhileOnRustDeskInvalidatesUnpreparedOffer() throws {
    let s = try padSession()
    defer { s.finish() }
    s.ready = true
    s.peer.meetdeskEmbeddedStream = true
    s.preferStream = false
    s.round = 4
    s.pausedStream = PausedStream(offer: .with { $0.id = 4 }, display: 0,
      hdrPreference: s.hdr, requestedHDR: false, pausedAt: .now)
    s.controllerConnected = true
    s.selectKernel(true)
    XCTAssertTrue(s.requestedGamepad)
    XCTAssertNil(s.pausedStream)
    XCTAssertEqual(s.round, 5)
  }

  @MainActor func testPerDevicePadHoldsAndStaleCallback() async throws {
    let s = try padSession()
    let p = s.mapping
    p.session = s
    p.enabled = true
    defer { s.finish() }
    let a = GCController.withExtendedGamepad()
    let b = GCController.withExtendedGamepad()
    let first = try XCTUnwrap(a.extendedGamepad)
    let second = try XCTUnwrap(b.extendedGamepad)
    first.buttonA.setValue(1)
    first.buttonX.setValue(1)
    second.buttonA.setValue(1)
    second.buttonY.setValue(1)
    p.attach([first, second])
    XCTAssertEqual(p.connectedCount, 2)
    XCTAssertEqual(p.pressed, ["空格", "E", "R"])
    p.press("modifier", ["Alt"])
    let old = try XCTUnwrap(first.valueChangedHandler)
    p.attach([second])
    XCTAssertNil(first.valueChangedHandler)
    XCTAssertEqual(p.pressed, ["空格", "R", "Alt"])
    first.buttonX.setValue(0)
    p.attach([second, first])
    p.attach([first])
    XCTAssertEqual(p.pressed, ["空格", "Alt"])
    first.valueChangedHandler = nil
    first.buttonB.setValue(1)
    old(first, first.buttonB)
    await Task.yield()
    XCTAssertEqual(p.pressed, ["空格", "Alt"])
    p.attach([])
    XCTAssertEqual(p.pressed, ["Alt"])
    s.setPictureMode(true)
    XCTAssertTrue(p.pressed.isEmpty)
    p.attach([first])
    XCTAssertEqual(p.connectedCount, 0)
    let viewer = try padSession(.view)
    defer { viewer.finish() }
    viewer.mapping.session = viewer
    viewer.mapping.enabled = true
    viewer.mapping.attach([first])
    XCTAssertEqual(viewer.mapping.connectedCount, 0)
  }

  @MainActor func testPadCallbacksAndThresholds() async throws {
    let s = try padSession()
    let p = s.mapping
    p.session = s
    p.enabled = true
    defer { s.finish() }
    let controller = GCController.withExtendedGamepad()
    let pad = try XCTUnwrap(controller.extendedGamepad)
    p.bindings[16] = "E"
    p.attach([pad])
    pad.leftTrigger.setValue(0.49)
    pad.leftThumbstick.xAxis.setValue(0.44)
    XCTAssertTrue(PadMapping.activeSlots(pad).isEmpty)
    pad.leftTrigger.setValue(0.51)
    pad.leftThumbstick.xAxis.setValue(0.46)
    XCTAssertEqual(PadMapping.activeSlots(pad), [15, 16])
    // Snapshot setters mutate state without generating hardware events.
    let callback = try XCTUnwrap(pad.valueChangedHandler)
    callback(pad, pad.leftTrigger)
    await Task.yield()
    XCTAssertEqual(p.pressed, ["D", "E"])
    pad.leftTrigger.setValue(0)
    pad.leftThumbstick.xAxis.setValue(0)
    callback(pad, pad.leftThumbstick)
    await Task.yield()
    XCTAssertTrue(p.pressed.isEmpty)
  }

  @MainActor func testSavedPadKeysAndKeyboardMode() throws {
    let suite = UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { prefs.removePersistentDomain(forName: suite) }
    let s = try padSession(.view)
    defer { s.finish() }
    let p = PadMapping(preferences: prefs)
    p.start(s)
    XCTAssertFalse(p.enabled)
    XCTAssertEqual(PadMapping.labels.count, 25)
    XCTAssertEqual(PadMapping.choices.count, 63)
    XCTAssertEqual(p.bindings[3], "R")
    p.copyProfile("布局一")
    p.changeBinding(3, to: "Q")
    p.choose("默认方案")
    XCTAssertEqual(p.bindings[3], "Q")
    p.choose("布局一")
    p.set(true)
    let next = PadMapping(preferences: prefs)
    next.start(s)
    XCTAssertTrue(next.enabled)
    XCTAssertEqual(next.bindings[3], "Q")
    next.resetBindings()
    XCTAssertEqual(next.bindings[3], "R")
    next.removeProfile()
    XCTAssertEqual(next.current, "默认方案")
    XCTAssertEqual(next.profileNames, ["默认方案"])
    XCTAssertEqual(next.bindings[3], "R")
    XCTAssertNil(prefs.data(forKey: "pad.screen.布局一"))
    next.set(false)
    XCTAssertFalse(prefs.bool(forKey: "pad.enabled"))
  }

  @MainActor func testPadDirectionsAndSharedHolds() throws {
    let p = PadMapping()
    XCTAssertTrue(PadProfile.directions(0.1, 0.1).isEmpty)
    for (i, expected) in [[15], [13, 15], [13], [13, 14], [14], [12, 14], [12], [12, 15]]
      .enumerated()
    {
      let angle = CGFloat(i) * .pi / 4
      let slots = PadProfile.directions(cos(angle), sin(angle))
      XCTAssertEqual(slots, expected)
      p.touch("pad", slots, true)
      XCTAssertEqual(p.pressed, Set(expected.map { p.bindings[$0] }))
    }
    let s = try padSession()
    defer { s.finish() }
    p.session = s
    p.enabled = true
    let controller = GCController.withExtendedGamepad()
    let gamepad = try XCTUnwrap(controller.extendedGamepad)
    gamepad.rightShoulder.setValue(1)
    gamepad.leftThumbstick.yAxis.setValue(1)
    p.attach([gamepad])
    XCTAssertEqual(p.pressed, ["W", "D", "Ctrl"])
    p.clearScreen()
    XCTAssertEqual(p.pressed, ["W", "Ctrl"])
    p.touch("up", [12], true)
    p.attach([])
    XCTAssertEqual(p.pressed, ["W"])
    p.release()
    XCTAssertTrue(p.pressed.isEmpty)
    XCTAssertEqual(PadMapping.special["F12"], .f12)
  }

  @MainActor func testPadButtonTitlesFollowBindings() throws {
    let pad = PadMapping()
    pad.screen.selected = ["Ctrl"]
    let keys = pad.screen.keys
    let a = try XCTUnwrap(keys.first { $0.id == "A" })
    XCTAssertEqual(a.title(pad), "A → 空格")
    pad.bindings[0] = "F8"
    XCTAssertEqual(a.title(pad), "A → F8")
    XCTAssertEqual(keys.first?.title(pad), "左摇杆上 → W")
    XCTAssertEqual(keys.last?.title(pad), "Ctrl")
  }

  func testPadResetPreservesHiddenShortcutsAndAlternateDirections() {
    var profile = PadProfile()
    profile.selected = ["Ctrl"]
    let style = PadProfile.Style(x: 0.4, y: 0.3, percent: 125, lock: true)
    var draft = ["A": style, "Ctrl": style, "Alt": style, "↑": style, "八向方向盘": style]
    profile.eight = true
    profile.resetVisibleKeys(in: &draft)
    XCTAssertEqual(draft, ["Alt": style, "↑": style])
    profile.eight = false
    profile.resetVisibleKeys(in: &draft)
    XCTAssertEqual(draft, ["Alt": style])
  }

  func testPadOrientationAndScale() throws {
    var profile = PadProfile()
    let size = CGSize(width: 390, height: 700)
    XCTAssertEqual(
      profile.keys.first?.frame(size, .init()), CGRect(x: 52, y: 608, width: 40, height: 40))
    profile.eight = true
    profile.selected = ["Ctrl", "左键", "滚轮"]
    profile.portrait["A"] = .init(x: 0.5, y: 1, percent: 200, lock: true)
    let saved = try JSONDecoder().decode(PadProfile.self, from: JSONEncoder().encode(profile))
    XCTAssertEqual(saved, profile)
    XCTAssertEqual(saved.keys.count, 8)
    XCTAssertEqual(
      saved.keys[0].frame(size, .init()), CGRect(x: 8, y: 580, width: 112, height: 112))
    let a = saved.keys[1]
    XCTAssertEqual(a.id, "A")
    XCTAssertEqual(
      a.frame(size, saved.portrait["A"]!), CGRect(x: 155, y: 620, width: 80, height: 80))
    XCTAssertNil(saved.landscape["A"])
    XCTAssertEqual(saved.keys[5].frame(size, .init()).origin, CGPoint(x: 8, y: 52))
  }
}

extension ClientTests {
  @MainActor func testWatchAccessibilityHonorsPictureBounds() {
    let f = RemoteInput.Surface()
    f.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
    f.picture = CGSize(width: 400, height: 200)
    f.watch = true
    f.refreshNavigation()
    func names() -> Set<String> { Set(f.accessibilityCustomActions?.map(\.name) ?? []) }
    XCTAssertEqual(names(), ["放大画面"])
    XCTAssertFalse(f.accessibilityScroll(.down))
    f.transform(CGPoint(x: 200, y: 400), CGPoint(x: 200, y: 400), 4)
    XCTAssertEqual(names(), ["缩小画面", "向左查看", "向右查看"])
    XCTAssertEqual(f.accessibilityValue, "400%")
    XCTAssertFalse(f.accessibilityScroll(.up))
    XCTAssertTrue(f.accessibilityScroll(.left))
    XCTAssertEqual(f.rect.minX, -400, accuracy: 0.001)
    XCTAssertTrue(f.accessibilityScroll(.left))
    XCTAssertTrue(f.accessibilityScroll(.left))
    XCTAssertFalse(f.accessibilityScroll(.left))
    XCTAssertEqual(names(), ["缩小画面", "向右查看"])
    f.frame = CGRect(x: 0, y: 0, width: 800, height: 400)
    f.picture = f.bounds.size
    f.refreshNavigation()
    XCTAssertTrue(f.accessibilityScroll(.down))
    XCTAssertEqual(f.rect.minY, -800, accuracy: 0.001)
    f.watch = false
    f.refreshNavigation()
    XCTAssertTrue(names().isEmpty)
    XCTAssertFalse(f.accessibilityScroll(.right))
    f.accessibilityDecrement()
    XCTAssertEqual(f.viewport.zoom, 4)
  }

  @MainActor func testPinchResumesFromRemainingContacts() {
    let f = RemoteInput.Surface()
    f.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    f.picture = f.bounds.size
    for watch in [true, false] {
      f.watch = watch
      f.viewport = Viewport()
      let a = CGPoint(x: 100, y: 150), b = CGPoint(x: 300, y: 150)
      let c = CGPoint(x: 150, y: 150), d = CGPoint(x: 250, y: 150)
      f.pair([c, d], reset: true)
      f.pair([a, b], reset: false)
      XCTAssertEqual(f.viewport.zoom, 2)
      let before = f.rect
      f.pair([a, b, c], reset: true)
      f.continueGesture(afterLift: [c, a])
      f.pair([a, c], reset: false)
      XCTAssertEqual(f.rect, before)
      f.pair([CGPoint(x: 120, y: 150), CGPoint(x: 170, y: 150)], reset: false)
      XCTAssertEqual(f.rect.minX, before.minX + 20, accuracy: 0.001)
      f.pair([a, a], reset: false)
      f.pair([a, b], reset: false)
      XCTAssertEqual(f.viewport.zoom, 2)
    }
  }

  @MainActor func testFitEndsLocalPinchAndPanUntilNextGesture() {
    let f = RemoteInput.Surface()
    f.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    f.picture = f.bounds.size
    f.watch = true
    let center = CGPoint(x: 200, y: 150)
    func pair(_ radius: CGFloat) -> [CGPoint] {
      [CGPoint(x: 200 - radius, y: 150), CGPoint(x: 200 + radius, y: 150)]
    }
    for key in [39, 98] {
      f.beginPair(pair(40), fresh: true)
      f.pair(pair(80), reset: false)
      XCTAssertEqual(f.viewport.zoom, 2)
      f.localKey(key)
      XCTAssertEqual(f.viewport, Viewport())
      f.pair(pair(100), reset: false)
      f.pair(pair(120), reset: false)
      XCTAssertEqual(f.viewport, Viewport())
      f.transform(center, center, 2)
      f.begin(center, mouse: true)
      f.localKey(key)
      f.localKey(46)
      let before = f.rect
      f.stroke(CGPoint(x: 218, y: 152))
      XCTAssertEqual(f.rect, before)
      f.begin(center, mouse: true)
      f.stroke(CGPoint(x: 218, y: 152))
      XCTAssertEqual(f.rect.minX, before.minX + 18, accuracy: 0.001)
      f.localKey(key)
    }
  }

  @MainActor func testFitInControlEndsPinchButPreservesRemoteDrag() throws {
    let s = try padSession()
    defer { s.finish() }
    let f = RemoteInput.Surface()
    f.s = s
    f.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    f.picture = f.bounds.size
    f.changed = { s.viewport = $0 }
    let pair = [CGPoint(x: 160, y: 150), CGPoint(x: 240, y: 150)]
    let spread = [CGPoint(x: 120, y: 150), CGPoint(x: 280, y: 150)]
    f.beginPair(pair, fresh: true)
    f.pair(spread, reset: false)
    XCTAssertEqual(s.viewport.zoom, 2)
    f.fitDesktop()
    f.pair([.zero, CGPoint(x: 400, y: 300)], reset: false)
    XCTAssertEqual(s.viewport, Viewport())
    f.beginPair(pair, fresh: true)
    f.pair(spread, reset: false)
    XCTAssertEqual(s.viewport.zoom, 2)
    f.begin(pair[0], mouse: true)
    XCTAssertTrue(f.buttonHeld)
    f.fitDesktop()
    XCTAssertTrue(f.buttonHeld)
    f.stroke(pair[1])
    XCTAssertEqual(s.cursor, CGPoint(x: 0.6, y: 0.5))
    f.finishStroke(pair[1])
    XCTAssertFalse(f.buttonHeld)
  }

  @MainActor func testWatchMousePansOnlyOnPrimaryDrag() {
    let f = RemoteInput.Surface()
    f.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    f.picture = f.bounds.size
    f.watch = true
    let start = CGPoint(x: 200, y: 150), end = CGPoint(x: 222, y: 157)
    f.transform(start, start, 2)
    let before = f.rect
    for mask in [0, 2, 4, 1] {
      f.begin(start, mouse: true, mask: mask)
      f.stroke(end)
      f.finishStroke(end)
      XCTAssertEqual(f.rect.minX, before.minX + (mask == 1 ? 22 : 0), accuracy: 0.001)
      XCTAssertFalse(f.buttonHeld)
    }
  }

  func testNativeTouchAfterStreamSwitchRequiresFreshGesture() throws {
    var contacts = NativeContacts<Int>()
    XCTAssertTrue(contacts.acceptsDown(continuing: false))
    let first = try XCTUnwrap(contacts.id(for: 1, kind: 1))
    XCTAssertTrue(contacts.acceptsDown(continuing: true))
    let second = try XCTUnwrap(contacts.id(for: 2, kind: 1))
    XCTAssertNotEqual(first, second)
    XCTAssertNil(contacts.id(for: 2, kind: 1))
    XCTAssertEqual(contacts.id(for: 1, kind: 4), first)
    XCTAssertNil(contacts.id(for: 1, kind: 3))
    XCTAssertEqual(contacts.id(for: 2, kind: 3), second)
    XCTAssertTrue(contacts.cancel())
    XCTAssertFalse(contacts.cancel())
    XCTAssertFalse(contacts.acceptsDown(continuing: true))
    XCTAssertNil(contacts.id(for: 2, kind: 3))
    XCTAssertNil(contacts.id(for: 2, kind: 2))
    XCTAssertTrue(contacts.acceptsDown(continuing: false))
    let resumed = try XCTUnwrap(contacts.id(for: 2, kind: 1))
    XCTAssertNotEqual(resumed, second)
    XCTAssertEqual(contacts.id(for: 2, kind: 2), resumed)
    XCTAssertTrue(contacts.isEmpty)
  }

  @MainActor func testNativeTouchIgnoresBarsAndInterruptsTextInsidePicture() throws {
    let s = try padSession()
    defer { s.finish() }
    s.ready = true
    s.peer.platform = "Windows"
    s.streaming = true
    let f = RemoteInput.Surface()
    f.s = s
    f.multitouch = true
    f.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
    f.picture = CGSize(width: 400, height: 200)
    s.sendText("one\ntwo")
    XCTAssertFalse(f.beginContact(CGPoint(x: 200, y: 50)))
    XCTAssertFalse(f.beginContact(CGPoint(x: 200, y: 750)))
    XCTAssertTrue(s.sendingText)
    XCTAssertTrue(f.beginContact(CGPoint(x: 200, y: 400)))
    XCTAssertFalse(s.sendingText)
    s.inputAllowed = false
    XCTAssertFalse(f.beginContact(CGPoint(x: 200, y: 400)))
  }

  @MainActor func testDesktopShortcutMenuFollowsFocusAndPermissions() throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIViewController()
    window.rootViewController = host
    window.makeKeyAndVisible()
    let s = try padSession()
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = gate
    defer { s.finish(); gate.cancel(); window.isHidden = true; previous?.makeKeyAndVisible() }
    let f = RemoteInput.Surface()
    f.s = s
    s.surface = f
    f.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
    f.picture = CGSize(width: 1920, height: 1080)
    f.wantsKeyboard = true
    host.view.addSubview(f)
    XCTAssertTrue(f.becomeFirstResponder())
    XCTAssertNil(f.keyCommands)
    s.ready = true
    s.peer.platform = "Windows"
    func key(_ name: String) throws -> UIKeyCommand {
      try XCTUnwrap(f.keyCommands?.first { $0.discoverabilityTitle == name })
    }
    func run(_ item: UIKeyCommand) {
      XCTAssertTrue(UIApplication.shared.sendAction(try XCTUnwrap(item.action), to: nil, from: item, for: nil))
    }
    var entered = 0
    f.toolbar = { entered += 1 }
    let control = try key("进入工具栏")
    XCTAssertEqual(control.modifierFlags, [.control, .shift])
    XCTAssertEqual(f.keyCommands?.count, 1)
    s.sendText("a\nb")
    try run(key("停止发送文字"))
    XCTAssertFalse(s.sendingText)
    XCTAssertEqual(f.keyCommands?.count, 1)
    s.inputAllowed = false
    run(control)
    XCTAssertEqual(entered, 0)
    f.watch = true
    run(control)
    XCTAssertEqual(entered, 0)
    let zoom = try key("放大画面")
    run(zoom)
    XCTAssertEqual(f.viewport.zoom, 1.25)
    try run(key("放大后向右查看"))
    XCTAssertLessThan(f.rect.minX, -40)
    try run(key("适应屏幕"))
    XCTAssertEqual(f.viewport.zoom, 1)
    let watch = try key("进入工具栏")
    XCTAssertEqual(watch.modifierFlags, [])
    run(watch)
    XCTAssertEqual(entered, 1)
    f.toolbarFocused = true
    var actions = [Int]()
    f.toolbarInput = { code, _, released in
      if released { actions.append(code) }
      return true
    }
    run(zoom)
    XCTAssertEqual(f.viewport.zoom, 1)
    XCTAssertEqual(f.keyCommands?.count, 1)
    s.peer.displays = [.init(), .init()]
    let next = try key("下一块显示屏")
    run(next)
    s.pendingDisplay = 1
    run(next)
    try run(key("返回观看画面"))
    XCTAssertEqual(actions, [78, 41])
    f.toolbarFocused = false
    s.setForeground(false)
    XCTAssertNil(f.keyCommands)
    s.setForeground(true)
    f.wantsKeyboard = false
    run(zoom)
    XCTAssertNil(f.keyCommands)
    XCTAssertEqual(f.viewport.zoom, 1)
    s.finish()
    f.wantsKeyboard = true
    XCTAssertNil(f.keyCommands)
  }

  @MainActor func testToolbarShortcutCommitsOnceOnRelease() throws {
    let s = try padSession()
    defer { s.finish() }
    let f = RemoteInput.Surface()
    f.s = s
    var activations = 0
    f.toolbar = { activations += 1 }
    for watch in [true, false] {
      f.watch = watch
      let flags: UIKeyModifierFlags = watch ? [] : [.control, .shift]
      XCTAssertFalse(f.beginToolbarKey(63, flags: .shift))
      XCTAssertTrue(f.beginToolbarKey(63, flags: flags))
      f.releaseAll()
      XCTAssertFalse(f.endToolbarKey(63))
      XCTAssertTrue(f.beginToolbarKey(63, flags: flags))
      XCTAssertTrue(f.beginToolbarKey(63, flags: flags))
      XCTAssertFalse(f.endToolbarKey(62))
      XCTAssertEqual(activations, watch ? 0 : 1)
      XCTAssertTrue(f.endToolbarKey(63))
      XCTAssertFalse(f.endToolbarKey(63))
    }
    XCTAssertEqual(activations, 2)
  }

  @MainActor func testAnchoredViewportAndNavigation() {
    let view = CGSize(width: 400, height: 600)
    let picture = Viewport.fit(CGSize(width: 800, height: 600), in: view)
    let f = RemoteInput.Surface()
    f.frame = CGRect(origin: .zero, size: view)
    f.picture = picture
    f.watch = true
    let focus = CGPoint(x: 250, y: 300)
    XCTAssertEqual(f.rect, CGRect(x: 0, y: 150, width: 400, height: 300))
    let origin = f.normalize(focus)
    f.transform(focus, focus, 2)
    XCTAssertEqual(f.normalize(focus), origin)
    XCTAssertEqual(f.viewport.zoom, 2)
    f.localKey(79)
    XCTAssertEqual(f.rect.minX, -298, accuracy: 0.001)
    f.transform(.zero, CGPoint(x: 900, y: -900), 10)
    XCTAssertEqual(f.viewport.zoom, 4)
    XCTAssertEqual(f.rect.minX, 0, accuracy: 0.001)
    XCTAssertEqual(f.rect.maxY, 600, accuracy: 0.001)
    f.localKey(39)
    XCTAssertEqual(f.viewport, Viewport())
    f.accessibilityIncrement()
    XCTAssertEqual(f.viewport.zoom, 1.25)
    f.accessibilityDecrement()
    XCTAssertEqual(f.viewport.zoom, 1)
    f.watch = false
    f.localKey(46)
    XCTAssertEqual(f.viewport.zoom, 1)
  }
  @MainActor func testMouseWheelTargetsPointerInNativeMultitouchMode() throws {
    let session = try padSession()
    defer { session.finish() }
    let surface = RemoteInput.Surface()
    surface.s = session
    surface.multitouch = true
    surface.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    surface.hardwareScroll(CGPoint(x: 0, y: 24), discrete: true, focus: CGPoint(x: 100, y: 240))
    XCTAssertEqual(session.cursor, CGPoint(x: 0.25, y: 0.8))
    surface.hardwareScroll(CGPoint(x: 0, y: -24), discrete: true, focus: CGPoint(x: -1, y: 0))
    XCTAssertEqual(session.cursor, CGPoint(x: 0.25, y: 0.8))
  }

  func testCapturedMouseAccumulatesFractionalMotionPerDevice() {
    var first = MouseDelta(), second = MouseDelta()
    XCTAssertNil(first.consume(0.75, -0.75))
    XCTAssertNil(first.consume(.nan, 100))
    XCTAssertNil(second.consume(0.5, -0.5))
    let step = first.consume(0.5, -0.5)
    XCTAssertEqual(step?.0, 1)
    XCTAssertEqual(step?.1, 1)
    let reverse = first.consume(-2.5, 3.5)
    XCTAssertEqual(reverse?.0, -2)
    XCTAssertEqual(reverse?.1, -3)
    XCTAssertEqual(second.consume(1, 0)?.0, 1)
  }

  @MainActor func testEscapeKeepsInitialDestinationThroughRepeatsAndRelease() throws {
    let s = try padSession()
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = gate
    defer { s.finish(); gate.cancel() }
    s.ready = true
    s.peer.platform = "Windows"
    let f = RemoteInput.Surface()
    f.s = s
    f.forwardKeys = true
    func escape(_ flags: UIKeyModifierFlags = []) {
      f.forwardKeyDown(41, characters: "", flags: flags)
    }
    s.sendText("first\nsecond")
    let first = s.writer
    escape(.alphaShift)
    XCTAssertFalse(s.sendingText)
    escape()
    XCTAssertEqual(s.writer, first)
    s.sendText("new\ntext")
    let next = s.writer
    escape(.control)
    f.forwardKeyUp(41, flags: [])
    XCTAssertTrue(s.sendingText)
    XCTAssertEqual(s.writer, next)

    escape([.control, .shift])
    XCTAssertNotEqual(s.writer, next)
    escape()
    let down = s.writer
    f.forwardKeyUp(41, flags: [])
    XCTAssertNotEqual(s.writer, down)
    XCTAssertTrue(s.sendingText)
    s.post(.with {
      $0.keyEvent.controlKey = .escape
      $0.keyEvent.modifiers = [.control, .shift]
      $0.keyEvent.press = true
    })
    XCTAssertTrue(s.sendingText)
    f.forwardKeys = false
    escape()
    XCTAssertFalse(s.sendingText)
    f.releaseAll()
    f.forwardKeys = true
    escape()
    s.sendText("late\ntext")
    let pending = s.writer
    f.forwardKeyUp(41, flags: [])
    XCTAssertTrue(s.sendingText)
    XCTAssertNotEqual(s.writer, pending)
  }

  @MainActor func testCaptureToolbarCommandTracksFocusAndReleasesHeldMouse() throws {
    let s = try padSession()
    defer { s.finish() }
    s.ready = true
    s.peer.platform = "Windows"
    s.peer.version = "1.5.1"
    let f = RemoteInput.Surface()
    f.s = s
    s.surface = f
    f.wantsKeyboard = true
    var opened = 0
    f.toolbar = { opened += 1 }
    let capture = MouseCapture()
    capture.surface = f
    f.capture = capture
    XCTAssertEqual(capture.keyCommands?.count, 1)
    s.mouseCaptured = true
    let item = try XCTUnwrap(capture.keyCommands?.first { $0.discoverabilityTitle == "进入工具栏" })
    XCTAssertEqual(item.input, UIKeyCommand.f6)
    XCTAssertEqual(item.modifierFlags, [.control, .shift])
    let action = try XCTUnwrap(item.action)
    func invoke() {
      XCTAssertTrue(UIApplication.shared.sendAction(action, to: capture, from: item, for: nil))
    }
    f.wantsKeyboard = false
    invoke()
    f.wantsKeyboard = true
    s.ready = false
    invoke()
    s.ready = true
    XCTAssertEqual(opened, 0)
    f.updateButtons("capture-0-0", mask: 1)
    XCTAssertTrue(f.buttonHeld)
    invoke()
    XCTAssertFalse(f.buttonHeld)
    XCTAssertFalse(s.mouseCaptured)
    XCTAssertNil(f.capture)
    invoke()
    XCTAssertEqual(opened, 1)
  }

  @MainActor func testCapturedEscapeStopsTextBeforeReleasingPointer() throws {
    let s = try padSession()
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = gate
    defer { s.finish(); gate.cancel() }
    s.ready = true
    s.peer.platform = "Windows"
    let f = RemoteInput.Surface()
    f.s = s
    let capture = MouseCapture()
    f.capture = capture
    capture.surface = f
    let release = try XCTUnwrap(capture.keyCommands?.first)
    s.sendText("first\nsecond")
    let cancel = try XCTUnwrap(capture.keyCommands?.first)
    XCTAssertEqual(cancel.discoverabilityTitle, "停止发送文字")
    XCTAssertTrue(UIApplication.shared.sendAction(try XCTUnwrap(release.action), to: capture,
      from: release, for: nil))
    XCTAssertTrue(f.capture === capture && s.sendingText)
    XCTAssertTrue(UIApplication.shared.sendAction(try XCTUnwrap(cancel.action), to: capture,
      from: cancel, for: nil))
    XCTAssertFalse(s.sendingText)
    XCTAssertTrue(f.capture === capture)
    s.sendText("third\nfourth")
    capture.beginEscape([])
    XCTAssertFalse(s.sendingText)
    capture.beginEscape([])
    capture.endEscape()
    XCTAssertTrue(f.capture === capture)
    capture.beginEscape([])
    NotificationCenter.default.post(name: .GCKeyboardDidDisconnect, object: nil)
    capture.endEscape()
    XCTAssertTrue(f.capture === capture)
    capture.beginEscape([])
    XCTAssertTrue(f.capture === capture)
    capture.endEscape()
    XCTAssertNil(f.capture)
    XCTAssertNil(capture.keyCommands)
  }

  @MainActor func testCaptureTimeoutRestoresCanvasWithoutMouse() async throws {
    guard GCMouse.mice().isEmpty else { throw XCTSkip("Requires a device without an attached mouse") }
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIViewController()
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      previous?.makeKeyAndVisible()
    }
    let s = try padSession()
    defer { s.finish() }
    s.ready = true
    s.peer.platform = "Windows"
    s.peer.version = "1.5.1"
    let surface = RemoteInput.Surface()
    surface.s = s
    s.surface = surface
    host.view.addSubview(surface)
    surface.startCapture()
    XCTAssertNil(surface.capture)
    // Simulate losing the device between the menu action and UIKit presentation.
    let controller = MouseCapture()
    controller.surface = surface
    surface.capture = controller
    controller.modalPresentationStyle = .overFullScreen
    host.present(controller, animated: false)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertTrue(host.presentedViewController === controller)
    XCTAssertEqual(controller.keyCommands?.first?.discoverabilityTitle, "释放鼠标")
    XCTAssertFalse(s.mouseCaptured)
    let release = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UIButton }.first)
    XCTAssertEqual(release.configuration?.title, "释放鼠标 · Esc")
    XCTAssertEqual(release.titleLabel?.text, "释放鼠标 · Esc")
    XCTAssertTrue(release.isEnabled && !release.isHidden && release.bounds.height >= 44)
    try await Task.sleep(for: .milliseconds(1650))
    XCTAssertNil(host.presentedViewController)
    XCTAssertNil(surface.capture)
    XCTAssertFalse(s.hostControls.notice.isEmpty)
  }

  @MainActor func testMouseCaptureEligibilityAndRelease() throws {
    for mode in [Mode.view, .control] {
      let s = try padSession(mode)
      defer { s.finish() }
      s.peer.platform = "Windows"
      s.peer.version = "1.4.5"
      XCTAssertFalse(s.canCaptureMouse)
      s.ready = true
      for platform in ["Windows", "Mac OS", "macOS", "Linux", "Android"] {
        s.peer.platform = platform
        for version in ["1.4.4", "1.4.5-beta", "1.5.0", "1.4"] {
          s.peer.version = version
          XCTAssertEqual(s.canCaptureMouse, mode == .control
            && ["Windows", "Mac OS", "macOS"].contains(platform)
            && ["1.4.5-beta", "1.5.0"].contains(version))
        }
      }
      s.peer.platform = "Windows"
      s.peer.version = "1.5.1"
      let surface = RemoteInput.Surface()
      surface.s = s
      s.surface = surface
      let controller = MouseCapture()
      controller.surface = surface
      surface.capture = controller
      XCTAssertTrue(controller.prefersPointerLocked)
      s.cursor = CGPoint(x: 0.5, y: 0.5)
      s.mouseCaptured = true
      XCTAssertNil(s.visibleCursor)
      s.ready = false
      surface.updateButtons("capture-0-0", mask: 1)
      XCTAssertEqual(surface.buttonHeld, mode == .control)
      s.ready = true
      s.setPictureMode(true)
      XCTAssertFalse(s.canCaptureMouse)
      XCTAssertFalse(surface.buttonHeld)
      XCTAssertNil(surface.capture)
      XCTAssertFalse(controller.prefersPointerLocked)
      XCTAssertEqual(s.visibleCursor, s.cursor)
      controller.stop()
      s.setPictureMode(false)
      s.inputAllowed = false
      XCTAssertFalse(s.canCaptureMouse)
    }
  }

  func testWheelFractions() {
    var wheel = WheelSteps()
    XCTAssertNil(wheel.consume(CGPoint(x: 0, y: 15), windows: false))
    XCTAssertNil(wheel.consume(CGPoint(x: 0, y: -10), windows: false))
    let step = wheel.consume(CGPoint(x: -24, y: 19), windows: false)
    XCTAssertEqual(step?.0, 3)
    XCTAssertEqual(step?.1, -1)
    XCTAssertEqual(step?.2, 1)
    let precise = wheel.consume(CGPoint(x: 0, y: 24), windows: true)
    XCTAssertEqual(precise?.0, 4)
    XCTAssertEqual(precise?.2, 120)
  }
  @MainActor func testCursorBitmapAndMovement() async throws {
    let s = try padSession()
    defer { s.finish() }
    s.screen.width = 1920
    s.screen.height = 1080
    s.screen.x = -1920
    s.ready = true
    // Zstandard frame with one raw block containing two RGBA pixels.
    let data = Hbb_CursorData.with {
      $0.id = UInt64.max
      $0.width = 2
      $0.height = 1
      $0.hotx = 1
      $0.colors = Data([40, 181, 47, 253, 32, 8, 65, 0, 0, 255, 0, 0, 255, 0, 0, 0, 0])
    }
    try await s.handle(.with { $0.cursorData = data })
    let shape = try XCTUnwrap(s.cursorShape)
    XCTAssertEqual(shape.frame(at: CGPoint(x: 10, y: 20), scale: CGSize(width: 0.5, height: 0.5)),
      CGRect(x: 9.5, y: 20, width: 1, height: 0.5))
    try await s.handle(.with { $0.cursorID = 12 })
    XCTAssertNil(s.cursorShape)
    try await s.handle(.with { $0.cursorID = data.id })
    XCTAssertTrue(s.cursorShape === shape)
    var invalid = data
    invalid.width = 257
    XCTAssertNil(CursorBitmap(invalid))
    invalid.width = 3
    XCTAssertNil(CursorBitmap(invalid))
    try await s.handle(.with { $0.cursorPosition.x = -1; $0.cursorPosition.y = 1079 })
    XCTAssertEqual(s.visibleCursor, CGPoint(x: 1, y: 1))
    s.screen.cursorEmbedded = true
    XCTAssertNil(s.visibleCursor)
    s.streaming = true
    XCTAssertEqual(s.visibleCursor, CGPoint(x: 1, y: 1))
    s.cursor = CGPoint(x: -0.1, y: 0.5)
    XCTAssertNil(s.visibleCursor)
  }

  @MainActor func testPortraitTrackpadStartsAtHostCursor() async throws {
    let s = try padSession()
    defer { s.finish() }
    s.ready = true
    s.screen.width = 1001
    s.screen.height = 501
    s.screen.x = -1000
    let pad = RemoteInput.Surface()
    pad.s = s
    s.surface = pad
    pad.trackpad = true
    pad.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
    pad.picture = CGSize(width: 400, height: 200)
    for streaming in [false, true] {
      s.streaming = streaming
      try await s.handle(.with { $0.cursorPosition.x = -750; $0.cursorPosition.y = 100 })
      pad.begin(CGPoint(x: 10, y: 50))
      pad.stroke(CGPoint(x: 50, y: 70))
      XCTAssertEqual(pad.last.x, 0.35, accuracy: 0.0001)
      XCTAssertEqual(pad.last.y, 0.3, accuracy: 0.0001)
      try await s.handle(.with { $0.cursorPosition.x = -750; $0.cursorPosition.y = 100 })
      pad.finishStroke(CGPoint(x: 90, y: 70))
      XCTAssertEqual(pad.last.x, 0.45, accuracy: 0.0001)
      try await s.handle(.with { $0.cursorPosition.x = 123; $0.cursorPosition.y = 100 })
      pad.begin(CGPoint(x: 90, y: 750))
      pad.finishStroke(CGPoint(x: 130, y: 750))
      XCTAssertEqual(pad.last.x, 0.55, accuracy: 0.0001)
    }
  }

  @MainActor func testQueuedTrackpadSamples() throws {
    let s = try padSession()
    defer { s.finish() }
    let pad = RemoteInput.Surface()
    pad.s = s
    s.surface = pad
    pad.trackpad = true
    pad.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
    pad.picture = CGSize(width: 400, height: 200)
    let p = CGPoint(x: 10, y: 740)
    let q = CGPoint(x: 50, y: 740)
    func doubleDown(_ t: TimeInterval) {
      pad.begin(p, timestamp: t)
      pad.finishStroke(p, timestamp: t + 0.05)
      pad.begin(p, timestamp: t + 0.1)
    }
    doubleDown(1)
    pad.sample(p, timestamp: 1.2) { [p, q, p] }
    XCTAssertTrue(pad.buttonHeld)
    XCTAssertEqual(pad.last.x, 0.5, accuracy: 0.0001)
    pad.finishStroke(p, timestamp: 1.25)
    XCTAssertFalse(pad.buttonHeld)
    doubleDown(2)
    pad.sample(p, timestamp: 2.65) { [p] }
    XCTAssertTrue(pad.buttonHeld)
    pad.finishStroke(p, timestamp: 2.7)
    XCTAssertFalse(pad.buttonHeld)
    pad.begin(p, timestamp: 3)
    pad.finishStroke(p, timestamp: 3.05)
    pad.begin(p, timestamp: 4)
    pad.stroke(q)
    XCTAssertFalse(pad.buttonHeld, "Two distant taps in the event queue are not a double tap")
    pad.finishStroke(q, timestamp: 4.1)
    XCTAssertEqual(pad.last.x, 0.6, accuracy: 0.0001)
  }

  @MainActor func testToolbarExtendsIdleTimeForHardwareAndMappedMouse() throws {
    let s = try padSession()
    defer { s.finish() }
    let canvas = RemoteInput.Surface()
    canvas.s = s
    s.surface = canvas
    s.mapping.session = s
    XCTAssertEqual(canvas.remainingToolbarDelay(), .zero)
    canvas.scroll(CGPoint(x: 0, y: 0.01), source: .hardware)
    XCTAssertGreaterThan(canvas.remainingToolbarDelay(), .seconds(5))
    let future = ContinuousClock.now + .seconds(10)
    XCTAssertEqual(canvas.remainingToolbarDelay(at: future), .zero)
    let drag = UUID()
    s.mapping.beginMouse("滚轮", id: drag)
    XCTAssertEqual(canvas.remainingToolbarDelay(at: future), .milliseconds(5500))
    s.mapping.endMouse("滚轮", id: drag)
    XCTAssertEqual(canvas.remainingToolbarDelay(at: future), .zero)
    canvas.updateButtons("capture-0-1", mask: 2)
    XCTAssertTrue(canvas.pointerActive)
    let beforeRelease = ContinuousClock.now
    canvas.updateButtons("capture-0-1", mask: 0)
    XCTAssertFalse(canvas.pointerActive)
    XCTAssertGreaterThanOrEqual(canvas.remainingToolbarDelay(at: beforeRelease), .milliseconds(5500))
  }

  @MainActor func testToolbarWaitsForLastPointerRelease() throws {
    let s = try padSession()
    let canvas = RemoteInput.Surface()
    s.surface = canvas
    canvas.s = s
    s.ready = true
    defer { s.finish() }
    XCTAssertFalse(canvas.pointerActive)
    canvas.button(false, down: true, source: "mouse")
    canvas.button(true, down: true, source: "overlay")
    XCTAssertTrue(canvas.pointerActive)
    canvas.button(false, down: false, source: "mouse")
    XCTAssertTrue(canvas.pointerActive)
    canvas.button(true, down: false, source: "overlay")
    XCTAssertFalse(canvas.pointerActive)
    canvas.button(false, down: true, source: "mouse")
    canvas.releaseAll()
    XCTAssertFalse(canvas.pointerActive)
  }

  @MainActor func testTrackpadSourceHandoff() async throws {
    let s = try padSession()
    let canvas = RemoteInput.Surface()
    let mini = RemoteInput.Surface()
    s.surface = canvas
    mini.small = true
    for pad in [canvas, mini] {
      pad.trackpad = true
      pad.s = s
      pad.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
      pad.picture = Viewport.fit(CGSize(width: 1920, height: 1080), in: pad.bounds.size)
    }
    s.ready = true
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = gate
    defer { s.finish(); gate.cancel() }
    let p = CGPoint(x: 32, y: 26)
    let q = CGPoint(x: 54, y: 26)
    XCTAssertFalse(canvas.rect.contains(p))
    for (first, next) in [(mini, canvas), (canvas, mini)] {
      first.begin(p)
      first.finishStroke(p)
      next.begin(p)
      next.finishStroke(q)
      let afterMove = s.writer
      XCTAssertNotEqual(afterMove, gate)
      try await Task.sleep(for: .milliseconds(400))
      XCTAssertEqual(s.writer, afterMove, "The previous pad must not click at the new position")

      first.begin(p)
      first.finishStroke(p)
      first.begin(p)
      first.stroke(q)
      XCTAssertTrue(canvas.buttonHeld)
      next.begin(p)
      XCTAssertFalse(canvas.buttonHeld)
      let anchor = canvas.last
      first.finishStroke(CGPoint(x: 90, y: 26))
      XCTAssertEqual(canvas.last, anchor)
      next.finishStroke(q)
      XCTAssertGreaterThan(canvas.last.x, anchor.x)
    }
  }

  @MainActor func testMiniPadDoesNotReleasePhysicalMouseAfterCanvasTap() throws {
    let s = try padSession()
    defer { s.finish() }
    let canvas = RemoteInput.Surface()
    let mini = RemoteInput.Surface()
    s.surface = canvas
    canvas.s = s
    canvas.trackpad = true
    canvas.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    mini.s = s
    mini.trackpad = true
    mini.small = true
    let p = CGPoint(x: 100, y: 100)
    canvas.begin(p)
    canvas.finishStroke(p)
    canvas.begin(p, mouse: true)
    XCTAssertTrue(canvas.buttonHeld)
    mini.begin(.zero)
    mini.finishStroke(CGPoint(x: 20, y: 0))
    XCTAssertTrue(canvas.buttonHeld)
    canvas.finishStroke(p)
    XCTAssertFalse(canvas.buttonHeld)
  }

  @MainActor func testNativeContactCancelsPendingMiniPadTap() async throws {
    let s = try padSession()
    s.ready = true
    s.streaming = true
    let canvas = RemoteInput.Surface()
    canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
    canvas.picture = CGSize(width: 400, height: 200)
    s.surface = canvas
    canvas.s = s
    let mini = RemoteInput.Surface()
    mini.s = s
    mini.trackpad = true
    mini.small = true
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = gate
    defer { s.finish(); gate.cancel() }
    mini.begin(.zero)
    mini.finishStroke(.zero)
    XCTAssertTrue(canvas.beginContact(CGPoint(x: 200, y: 400)))
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertEqual(s.writer, gate)
    withExtendedLifetime(mini) {}
  }

  @MainActor func testCanvasReleaseCancelsMiniPadTap() async throws {
    let s = try padSession()
    let canvas = RemoteInput.Surface()
    let mini = RemoteInput.Surface()
    s.surface = canvas
    canvas.s = s
    mini.s = s
    mini.trackpad = true
    mini.small = true
    s.ready = true
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = gate
    defer { s.finish(); gate.cancel() }
    mini.begin(.zero)
    mini.finishStroke(.zero)
    canvas.releaseAll()
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertEqual(s.writer, gate)
  }

  @MainActor func testMouseSourcesAndTrackpadDrag() throws {
    let account = try Account("https://127.0.0.1", ca: nil)
    let device = Device(
      id: "local", name: "fixture", platform: "android", arch: "arm64", online: true, sharing: true)
    let s = Session(account, device, .control, false)
    let f = RemoteInput.Surface()
    f.s = s
    s.surface = f
    f.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    let p = CGPoint(x: 100, y: 100)
    f.begin(p)
    f.stroke(CGPoint(x: 140, y: 150))
    XCTAssertFalse(f.buttonHeld, "An unsupported peer must not receive a simulated drag")
    f.finishStroke(CGPoint(x: 140, y: 150))
    XCTAssertFalse(f.buttonHeld)
    XCTAssertEqual(f.last, CGPoint(x: 0.5, y: 0.5))
    f.trackpad = true
    f.begin(p)
    f.finishStroke(p)
    f.begin(p)
    f.stroke(CGPoint(x: 120, y: 100))
    XCTAssertTrue(f.buttonHeld)
    f.cancelStroke()
    XCTAssertFalse(f.buttonHeld)
    f.button(false, down: true, source: "virtual")
    f.button(false, down: true, source: "mapped")
    f.button(false, down: false, source: "mapped")
    let mini = RemoteInput.Surface()
    mini.s = s
    mini.trackpad = true
    mini.small = true
    for _ in 0..<2 {
      mini.begin(p)
      mini.finishStroke(CGPoint(x: 120, y: 100))
      XCTAssertTrue(f.buttonHeld)
    }
    XCTAssertEqual(f.last.x, 0.65, accuracy: 0.0001)
    s.setPictureMode(true)
    XCTAssertFalse(f.buttonHeld)
    f.button(false, down: true, source: "virtual")
    XCTAssertFalse(f.buttonHeld)
  }
}

extension ClientTests {
  func testDeviceSearchLayoutWithKeyboard() {
    let wide = CGSize(width: 632, height: 299)
    XCTAssertEqual(DeviceSearchLayout(size: wide, searching: true).searchWidth, 200)
    XCTAssertFalse(DeviceSearchLayout(size: wide, searching: false).compact)
    XCTAssertFalse(DeviceSearchLayout(size: CGSize(width: 720, height: 300), searching: true).compact)
    let narrow = DeviceSearchLayout(size: CGSize(width: 599, height: 230), searching: true)
    XCTAssertTrue(narrow.compact)
    XCTAssertNil(narrow.searchWidth)
  }

  func testDeviceSearchRefreshAndOfflineFocus() {
    func host(_ id: String, online: Bool = true, shared: Bool = true) -> Device {
      Device(
        id: id, name: id, platform: "windows", arch: "x64", online: online, sharing: shared)
    }
    let a = host("Desk"), b = host("Desk2", online: false)
    let initial = DeviceGroups([a], query: " Desk ", onlyOnline: true)
    let same = DeviceGroups([a, b, host("phone")], query: "desk", onlyOnline: true)
    XCTAssertEqual(initial.searchResults, same.searchResults)
    XCTAssertNil(DeviceGroups([a], query: " ", onlyOnline: false).searchResults)
    let revealed = DeviceGroups([a, b], query: "desk", onlyOnline: false)
    XCTAssertNotEqual(initial.searchResults, revealed.searchResults)
    let shared = DeviceGroups([host("Desk", shared: false)], query: "desk", onlyOnline: true)
    XCTAssertNotEqual(initial.searchResults, shared.searchResults)
    let hidden = DeviceGroups([b], query: "desk", onlyOnline: true)
    XCTAssertEqual(hidden.restored(.revealOffline, collapsed: []), .revealOffline)
    let offline = DeviceGroups([b], query: "desk", onlyOnline: false)
    XCTAssertEqual(offline.restored(.revealOffline, collapsed: []), .heading(false))
    XCTAssertEqual(initial.restored(.revealOffline, collapsed: []), .heading(true))
  }

  func testDeviceSearchUsesLiteralNamesForMatchingBadgesAndRefresh() {
    func host(_ id: String, _ name: String) -> Device {
      Device(id: id, name: name, platform: "ios", arch: "arm64", online: true, sharing: true)
    }
    let first = host("phone1", "Café")
    let second = host("phone2", "Cafe\u{301}")
    let devices = [first, second]
    let all = DeviceGroups(devices, query: "", onlyOnline: false)
    XCTAssertFalse(all.duplicate(first))
    XCTAssertFalse(all.duplicate(second))
    let repeated = DeviceGroups(devices + [host("phone3", "Café")], query: "caf", onlyOnline: true)
    XCTAssertTrue(repeated.duplicate(first))
    XCTAssertFalse(repeated.duplicate(second))
    XCTAssertEqual(DeviceGroups(devices, query: " CAFÉ\t", onlyOnline: false).online.map(\.id), ["phone1"])
    XCTAssertEqual(DeviceGroups(devices, query: "cafe", onlyOnline: false).online.map(\.id), ["phone2"])
    XCTAssertEqual(DeviceGroups(devices, query: "e\u{301}", onlyOnline: false).online.map(\.id), ["phone2"])
    XCTAssertTrue(DeviceGroups(devices, query: "\u{a0}caf", onlyOnline: false).empty)
    let before = DeviceGroups([first], query: "phone", onlyOnline: false)
    let after = DeviceGroups([host(first.id, second.name)], query: "phone", onlyOnline: false)
    XCTAssertNotEqual(before.searchResults, after.searchResults)
  }

  func testDeviceGroupsAndDetailAvailability() {
    func device(_ id: String, online: Bool, sharing: Bool) -> Device {
      Device(
        id: id, name: "Desk", platform: "windows", arch: "x64",
        online: online, sharing: sharing)
    }
    let a = device("homeABC", online: true, sharing: true)
    let b = device("workDEF", online: false, sharing: true)
    let c = device("offXYZ", online: true, sharing: false)
    let all = DeviceGroups([a, b], query: "  dESk ", onlyOnline: false)
    let results = DeviceGroups([c, b, a], query: "desk", onlyOnline: false)
    XCTAssertEqual(results.firstCard(collapsed: []), .card(a.id))
    XCTAssertNil(results.firstCard(collapsed: [true]))
    XCTAssertEqual(results.restored(.card(a.id), collapsed: []), .card(a.id))
    XCTAssertEqual(results.restored(.card(c.id), collapsed: []), .heading(true))
    XCTAssertEqual(results.restored(.card("gone"), collapsed: []), .heading(true))
    let offline = DeviceGroups([b], query: "", onlyOnline: false)
    XCTAssertNil(offline.firstCard(collapsed: []))
    XCTAssertEqual(offline.restored(.card(a.id), collapsed: []), .heading(false))
    XCTAssertNil(DeviceGroups([], query: "", onlyOnline: false).restored(.card(a.id), collapsed: []))
    XCTAssertTrue(all.duplicate(a))
    XCTAssertEqual(all.online, [a])
    XCTAssertEqual(all.offline, [b])
    let visible = DeviceGroups([a, b], query: " ", onlyOnline: true)
    XCTAssertFalse(visible.duplicate(a))
    XCTAssertEqual(visible.hidden, 1)
    let filtered = DeviceGroups([a, b], query: " DeF ", onlyOnline: true)
    XCTAssertTrue(filtered.empty)
    XCTAssertEqual(filtered.hidden, 1)
    let match = DeviceGroups([a, b], query: "ABC", onlyOnline: false)
    XCTAssertFalse(match.duplicate(a))
    XCTAssertNil(DeviceGroups.unavailable(a.id, in: [a, b, c]))
    XCTAssertEqual(DeviceGroups.unavailable(b.id, in: [a, b, c]), "Desk 已离线")
    XCTAssertEqual(DeviceGroups.unavailable(c.id, in: [a, b, c]), "Desk 已停止共享")
    XCTAssertEqual(DeviceGroups.unavailable(a.id, in: [b, c]), "设备已从列表中移除")
    XCTAssertEqual(DeviceGroups.unavailable(b.id, in: [b], retry: true), "设备当前离线")
    XCTAssertEqual(DeviceGroups.unavailable(c.id, in: [c], retry: true), "设备当前未开启共享")
    XCTAssertNil(DeviceGroups.unavailable(a.id, in: [a], retry: true))
  }
}

extension ClientTests {
  func testWindowsTextScalars() {
    let keys = Array(WindowsText("甲\r\n😊\n\r乙"))
    XCTAssertEqual(keys.count, 6)
    guard keys.count == 6 else { return }
    XCTAssertTrue(keys.allSatisfy(\.press))
    XCTAssertEqual(keys[0].unicode, 0x7532)
    XCTAssertEqual(keys[2].unicode, 0x1F60A)
    XCTAssertEqual(keys[5].unicode, 0x4E59)
    for i in [1, 3, 4] {
      XCTAssertEqual(keys[i].controlKey, .return)
      XCTAssertEqual(keys[i].modifiers, [.shift])
    }
    XCTAssertTrue(Array(WindowsText("")).isEmpty)
  }

  @MainActor func testWindowsTextCancellation() async throws {
    let device = Device(
      id: "host", name: "example", platform: "windows", arch: "x64",
      online: true, sharing: true)
    let account = try Account("https://127.0.0.1", ca: nil)
    let s = Session(account, device, .control, false)
    s.ready = true
    s.peer.platform = "Windows"
    s.sendText("a\nb")
    s.sendText("c\rd")
    XCTAssertTrue(s.sendingText)
    s.post(.with { $0.keyEvent.controlKey = .escape; $0.keyEvent.press = true })
    XCTAssertFalse(s.sendingText)
    s.sendText("e\nf")
    s.setPictureMode(true)
    XCTAssertFalse(s.sendingText)
    s.setPictureMode(false)
    s.sendText("g\nh")
    s.inputAllowed = false
    XCTAssertFalse(s.sendingText)
    await s.writer?.value
    XCTAssertFalse(s.closed)
    s.finish()
    let view = Session(account, device, .view, false)
    view.ready = true
    view.peer.platform = "Windows"
    view.sendText("a\nb")
    XCTAssertNil(view.writer)
    view.finish()
  }
}

extension ClientTests {
  @MainActor func testTerminalCanOpenDesktopWithoutReplacingShell() throws {
    let start = try padSession(.terminal)
    start.preferStream = false
    start.preferSoftware = true
    start.fps = 120
    start.terminal.owner = start
    start.terminal.active.insert(1)
    let flow = SessionFlow(start)
    defer { flow.tools.finish(); flow.current.finish() }
    XCTAssertEqual(flow.tools.visible, .terminal)
    XCTAssertTrue(flow.tools.terminal === start)
    flow.showDesktop()
    let desktop = flow.current
    XCTAssertEqual(desktop.mode, .control)
    XCTAssertEqual(desktop.fps, 120)
    XCTAssertTrue(desktop.software)
    XCTAssertFalse(desktop.preferStream)
    XCTAssertTrue(desktop.account === start.account)
    XCTAssertEqual(desktop.device.id, start.device.id)
    XCTAssertNil(flow.tools.visible)
    XCTAssertFalse(start.closed)
    flow.tools.visible = .terminal
    flow.showDesktop()
    XCTAssertTrue(flow.current === desktop)
    XCTAssertTrue(flow.leaveDesktop())
    XCTAssertTrue(desktop.closed)
    XCTAssertTrue(flow.current === start)
    XCTAssertEqual(flow.tools.visible, .terminal)
    XCTAssertFalse(start.closed || start.terminal.frozen)
    XCTAssertEqual(start.terminal.active, [1])
    XCTAssertFalse(flow.leaveDesktop())
    flow.showDesktop()
    XCTAssertFalse(flow.current === desktop)
    XCTAssertFalse(flow.current.closed)
  }

  @MainActor func testTerminalRemembersPendingSelectionAcrossFailedReconnect() throws {
    let session = try padSession(.terminal)
    let t = session.terminal
    t.owner = session
    let defaults = UserDefaults.standard
    let key = t.selectedKey
    let saved = defaults.object(forKey: key)
    defaults.removeObject(forKey: key)
    defer {
      session.finish()
      defaults.set(saved, forKey: key)
    }
    t.start(session)
    try t.handle(.with {
      $0.opened.terminalID = 1
      $0.opened.success = true
      $0.opened.serviceID = "mdterm1-test"
      $0.opened.persistentSessions = [7]
    })
    t.select(7)
    XCTAssertEqual(defaults.integer(forKey: key), 7)
    session.finish("连接中断")
    t.select(1)
    XCTAssertEqual(defaults.integer(forKey: key), 7)

    let retry = session.replacement()
    defer { retry.finish() }
    retry.terminal.pendingReconnect = true
    retry.terminal.start(retry)
    XCTAssertEqual(retry.terminal.selected, 7)
    try retry.terminal.handle(.with {
      $0.opened.terminalID = retry.terminal.selected
      $0.opened.success = false
      $0.opened.message = "暂时无法连接"
    })
    XCTAssertEqual(retry.terminalRetry, .failed("暂时无法连接"))
    XCTAssertEqual(defaults.integer(forKey: key), 7)
    let next = session.replacement()
    defer { next.finish() }
    next.terminal.start(next)
    XCTAssertEqual(next.terminal.selected, 7)
  }

  @MainActor func testReconnectDoesNotSubstituteRestoredBackgroundShell() throws {
    for early in [true, false] {
      let session = try padSession(.terminal)
      defer { session.finish() }
      let t = session.terminal
      t.pendingReconnect = true
      try t.handle(.with {
        $0.opened.terminalID = 1
        $0.opened.success = true
        $0.opened.persistentSessions = [2]
      })
      let background = Hbb_TerminalResponse.with {
        $0.opened.terminalID = 2
        $0.opened.success = true
      }
      if early { try t.handle(background) }
      try t.handle(.with { $0.closed.terminalID = 1; $0.closed.exitCode = 9 })
      if !early { try t.handle(background) }
      t.select(2)
      t.activateReconnect()
      XCTAssertEqual(session.terminalRetry, .failed("会话 1 已退出 · 9"))
      XCTAssertTrue(t.pendingReconnect)
      XCTAssertFalse(t.accepts(2))
      XCTAssertFalse(t.canClose(2))
    }
  }
  @MainActor func testRetryDisconnectBeforeTranscriptSwap() throws {
    for transportEnded in [false, true] {
      let session = try padSession(.terminal)
      defer { session.finish() }
      let t = session.terminal
      t.pendingReconnect = true
      XCTAssertEqual(session.terminalRetry, .waiting)
      try t.handle(.with { $0.opened.terminalID = 1; $0.opened.success = true })
      XCTAssertEqual(session.terminalRetry, .ready)
      if transportEnded {
        session.finish("连接中断")
        XCTAssertEqual(session.terminalRetry, .failed("连接中断"))
      } else {
        try t.handle(.with { $0.closed.terminalID = 1; $0.closed.exitCode = 5 })
        XCTAssertEqual(session.terminalRetry, .failed("会话 1 已退出 · 5"))
      }
      t.activateReconnect()
      XCTAssertTrue(t.pendingReconnect)
    }
  }

  @MainActor func testTerminalReconnectTracksReplacementWhileDesktopIsOpen() throws {
    let desktop = try padSession(.control)
    let flow = SessionFlow(desktop)
    XCTAssertFalse(flow.leaveDesktop())
    let original = desktop.replacement(mode: .terminal)
    flow.tools.terminal = original
    flow.tools.visible = .terminal
    original.finish("连接中断")
    let resumed = original.replacement()
    flow.reconnected(resumed)
    XCTAssertTrue(flow.current === desktop)
    XCTAssertTrue(flow.tools.terminal === resumed)
    desktop.finish("连接中断")
    flow.showDesktop()
    XCTAssertFalse(flow.current === desktop)
    XCTAssertTrue(flow.leaveDesktop())
    XCTAssertTrue(flow.current === resumed)
    resumed.finish()
    let latest = resumed.replacement()
    flow.reconnected(latest)
    XCTAssertTrue(flow.current === latest && flow.tools.terminal === latest)
    flow.tools.finish()
    XCTAssertTrue(latest.closed)
  }

  @MainActor func testDesktopToolsStayUntilDismissed() throws {
    let account = try Account("https://127.0.0.1", ca: nil)
    let device = Device(
      id: "test", name: "Fixture", platform: "windows", arch: "x64", online: true, sharing: true)
    let desktop = Session(account, device, .control, false)
    let terminal = Session(account, device, .terminal, false)
    let port = Session(account, device, .tunnel, false)
    let windows = TunnelSessions { _ in }
    let tools = DesktopTools(tunnels: windows, device: device.id)
    tools.terminal = terminal
    windows.open(port)
    desktop.finish("断开")
    tools.visible = .terminal
    XCTAssertTrue(tools.terminal === terminal)
    XCTAssertFalse(terminal.closed)
    XCTAssertFalse(port.closed)
    tools.finish()
    XCTAssertNil(tools.visible)
    XCTAssertNil(tools.terminal)
    XCTAssertTrue(terminal.closed)
    XCTAssertTrue(tools.port === port)
    XCTAssertFalse(port.closed)
    let anotherDesktop = DesktopTools(tunnels: windows, device: device.id)
    XCTAssertTrue(anotherDesktop.port === port)
    XCTAssertTrue(windows.open(port.replacement()) === port)
    windows.disconnect(port)
    XCTAssertNil(anotherDesktop.port)
    XCTAssertTrue(port.closed)
  }
}

extension ClientTests {
  @MainActor func testWindowsUploadStillRequiresExactDirectoryOnRetry() throws {
    let s = try padSession(.files)
    defer { s.finish() }
    s.peer.platform = "Windows"
    let previous = Files()
    previous.directory.path = "C:\\Work"
    let file = URL.temporaryDirectory.appending(path: "waiting")
    previous.uploads = [file]
    let f = s.files
    f.reconnect(from: previous, choice: .uploads)
    f.start(s)
    try f.receiveDirectory(.with { $0.path = "C:\\work" })
    XCTAssertTrue(f.loadingDirectory && f.recovering)
    XCTAssertNil(f.activeUpload)
    XCTAssertEqual(f.uploads, [file])
    s.ready = true
    try f.receiveDirectory(.with { $0.path = previous.directory.path })
    XCTAssertEqual(f.activeUpload, file)
    XCTAssertEqual(f.transferPath, previous.directory.path)
    f.cancel()
  }

  @MainActor func testUploadWaitsForOriginalDirectoryAfterHomeListing() throws {
    let owner = try padSession(.files)
    defer { owner.finish() }
    let previous = Files()
    previous.directory.path = "/inbox"
    let file = URL.temporaryDirectory.appending(path: "waiting")
    previous.uploads = [file]
    let next = owner.files
    next.reconnect(from: previous, choice: .uploads)
    next.start(owner)
    try next.receiveDirectory(.with { $0.path = "/home" })
    XCTAssertTrue(next.recovering)
    XCTAssertTrue(next.loadingDirectory)
    XCTAssertFalse(next.busy)
    XCTAssertEqual(next.uploads, [file])
    XCTAssertTrue(next.directory.path.isEmpty)
    owner.ready = true
    try next.receiveDirectory(.with { $0.path = "/inbox" })
    XCTAssertEqual(next.activeUpload, file)
    XCTAssertEqual(next.transferPath, "/inbox")
    next.cancel()
  }

  @MainActor func testUploadRecoveryRequiresOriginalDirectory() async throws {
    let f = Files()
    f.directory.path = "/inbox"
    f.hidden = true
    f.browser.past = [.init(path: "/")]
    let urls = ["first", "second"].map { URL.temporaryDirectory.appending(path: $0) }
    f.uploads = [urls[1]]
    f.send(urls[0])
    f.interrupt()
    XCTAssertEqual(f.uploads, urls)
    let retry = Files()
    retry.reconnect(from: f, choice: .uploads)
    XCTAssertTrue(retry.hidden)
    XCTAssertEqual(retry.browser.past.map(\.path), ["/"])
    XCTAssertThrowsError(try retry.receiveDirectory(.with { $0.path = "/other" }))
    XCTAssertFalse(retry.busy)
    retry.interrupt()
    let again = Files()
    again.reconnect(from: retry, choice: .uploads)
    XCTAssertEqual(again.initial, "/inbox")
    XCTAssertEqual(again.uploads, urls)
    try again.receiveDirectory(f.directory)
    XCTAssertFalse(again.recovering)
    again.cancel()
    again.interrupt()
    XCTAssertEqual(again.pendingCount, 0)
    let browse = Files()
    browse.reconnect(from: f, choice: .browse)
    XCTAssertEqual(browse.initial, "/inbox")
    XCTAssertEqual(browse.pendingCount, 0)
  }

  @MainActor func testDownloadDraftRestoresOnlyInOriginalDirectory() throws {
    let files = Files()
    let entries = ["é.txt", "e\u{301}.txt", "missing.txt"].map { name in
      Hbb_FileEntry.with { $0.name = name; $0.entryType = .file }
    }
    let review = DownloadReviewState()
    review.query = "txt"
    review.selectedOnly = true
    review.top = entries[1].fileID
    files.directory.path = "/source"
    files.browser.current.query = "different"
    files.activeReview = review
    files.selecting = true
    files.selected = [entries[1].fileID, entries[2].fileID]
    files.interrupt()
    review.query = ""
    let retry = Files()
    retry.reconnect(from: files, choice: .browse)
    XCTAssertTrue(retry.browsing)
    XCTAssertFalse(retry.selecting)
    XCTAssertEqual(retry.initial, "/source")
    retry.interrupt()
    let next = Files()
    next.reconnect(from: retry, choice: .browse)
    try next.receiveDirectory(.with {
      $0.path = "/source"
      $0.entries = Array(entries.prefix(2))
    })
    XCTAssertTrue(next.selecting)
    XCTAssertEqual(next.selected, [entries[1].fileID])
    XCTAssertEqual(next.activeReview?.query, "txt")
    XCTAssertEqual(next.activeReview?.top, entries[1].fileID)
    XCTAssertEqual(next.activeReview?.selectedOnly, true)
    XCTAssertEqual(next.browser.current.query, "different")
    XCTAssertEqual(next.notice, "已重选 1 项，1 项已不可用")
    XCTAssertEqual(next.pendingCount, 0)
    let other = Files()
    other.reconnect(from: files, choice: .browse)
    try other.receiveDirectory(.with { $0.path = "/elsewhere"; $0.entries = entries })
    XCTAssertFalse(other.selecting)
    XCTAssertTrue(other.selected.isEmpty)
    let gone = Files()
    gone.reconnect(from: files, choice: .browse)
    try gone.receiveDirectory(.with { $0.path = "/source"; $0.entries = [entries[0]] })
    XCTAssertTrue(gone.selecting)
    XCTAssertTrue(gone.selected.isEmpty)
    XCTAssertEqual(gone.activeReview?.selectedOnly, false)
  }

  @MainActor func testDownloadRecoveryOnlyReselectsAvailableFiles() async throws {
    let f = Files()
    f.directory.path = "/outbox"
    let items = ["available", "missing", "folder"].map { name in
      Hbb_FileEntry.with {
        $0.name = name
        $0.entryType = .file
      }
    }
    f.downloads = Array(items.dropFirst())
    f.download(items[0])
    f.interrupt()
    XCTAssertEqual(f.downloads, items)
    let retry = Files()
    retry.reconnect(from: f, choice: .downloads)
    try retry.handle(
      .with {
        $0.fileResponse.dir.path = f.directory.path
        $0.fileResponse.dir.entries = [
          items[0],
          .with {
            $0.name = "folder"
            $0.entryType = .dir
          },
        ]
      })
    XCTAssertTrue(retry.browsing && retry.selecting)
    XCTAssertEqual(retry.selected, ["available"])
    XCTAssertEqual(retry.activeReview?.selectedOnly, true)
    XCTAssertEqual(retry.pendingCount, 0)
    XCTAssertFalse(retry.busy)
  }
}

extension ClientTests {
  @MainActor func testDirectoryHistoryCommitsOnlyAfterSuccess() throws {
    let f = Files()
    f.directory.path = "/old"
    f.browser.current = .init(
      path: "/old", query: "notes", filterOpen: true, hidden: true,
      order: .recent)
    f.browser.current.position.top = "notes5"
    f.browser.current.position.index = 5
    f.navigate("/new")
    f.navigate("/ignored")
    XCTAssertEqual(f.browser.pending?.target, "/new")
    XCTAssertTrue(f.browser.past.isEmpty)
    try f.receiveDirectory(.with { $0.path = "/new" })
    XCTAssertEqual(f.browser.past.map(\.path), ["/old"])
    XCTAssertTrue(f.browser.current.query.isEmpty)
    XCTAssertFalse(f.browser.current.filterOpen)
    f.browser.current.query = "work"
    f.browser.current.order = .largest
    f.hidden = false
    f.revisit(backward: true)
    XCTAssertEqual(f.browser.pending?.hidden, true)
    try f.handle(.with { $0.fileResponse.error.error = "unavailable" })
    XCTAssertFalse(f.loadingDirectory)
    XCTAssertEqual(f.browser.past.count, 1)
    XCTAssertEqual(f.browser.current.query, "work")
    f.revisit(backward: true)
    try f.receiveDirectory(.with { $0.path = "/old" })
    XCTAssertTrue(f.browser.current.filterOpen)
    XCTAssertTrue(f.hidden)
    XCTAssertEqual(f.browser.current.query, "notes")
    XCTAssertEqual(f.browser.current.order, .recent)
    XCTAssertEqual(f.browser.current.position.top, "notes5")
    let reconnect = Files()
    reconnect.reconnect(from: f, choice: .browse)
    try reconnect.receiveDirectory(.with { $0.path = "/old" })
    XCTAssertEqual(reconnect.browser.current.position.top, "notes5")
    reconnect.revisit(backward: false)
    try reconnect.receiveDirectory(.with { $0.path = "/new" })
    XCTAssertEqual(reconnect.browser.current.query, "work")
    XCTAssertFalse(reconnect.hidden)
    XCTAssertEqual(reconnect.browser.current.order, .largest)
    for i in 0..<72 {
      f.navigate("/dir-\(i)")
      try f.receiveDirectory(.with { $0.path = "/dir-\(i)" })
    }
    XCTAssertTrue(f.browser.future.isEmpty)
    XCTAssertEqual(f.browser.past.count, 64)
    XCTAssertEqual(f.browser.past.first?.path, "/dir-7")
  }

  @MainActor func testEditRevealsConfirmedNameAndKeepsMatchingFilter() throws {
    let f = Files()
    f.browsing = true
    f.directory.path = "/test"
    f.browser.current.query = "old"
    f.browser.current.filterOpen = true
    let folder = Hbb_FileEntry.with { $0.name = ".new"; $0.entryType = .dir }
    f.submitName(folder.name, replacing: nil, at: "/test")
    XCTAssertNil(f.highlighted)
    try f.handle(.with { $0.fileResponse.done.id = f.serial })
    XCTAssertTrue(f.loadingDirectory)
    XCTAssertEqual(f.browser.pending?.hidden, true)
    XCTAssertEqual(f.browser.current.query, "old")
    try f.receiveDirectory(.with { $0.path = "/test"; $0.entries = [folder] })
    XCTAssertEqual(f.highlighted, ".new")
    XCTAssertEqual(f.browser.current.query, ".new")
    XCTAssertTrue(f.hidden && f.browser.current.filterOpen)
    XCTAssertTrue(f.browser.past.isEmpty)
    var renamed = folder
    renamed.name = ".new-name"
    f.submitName(renamed.name, replacing: folder, at: "/test")
    try f.handle(.with { $0.fileResponse.done.id = f.serial })
    try f.receiveDirectory(.with { $0.path = "/test"; $0.entries = [renamed] })
    XCTAssertEqual(f.highlighted, ".new-name")
    XCTAssertEqual(f.browser.current.query, ".new")
    f.removeEntry(renamed, at: "/test")
    try f.handle(.with { $0.fileResponse.done.id = f.serial })
    try f.receiveDirectory(.with { $0.path = "/test" })
    XCTAssertNil(f.highlighted)
    XCTAssertFalse(f.notice.contains(renamed.name))
  }

  @MainActor func testDirectoryEntriesExcludePathComponentsButKeepDrives() throws {
    let f = Files()
    let drive = Hbb_FileEntry.with { $0.name = "D:\\"; $0.entryType = .dirDrive }
    let names = [".", "..", "a/b", "sub\\name", "", "ok.txt"]
    try f.receiveDirectory(.with {
      $0.path = "/"
      $0.entries = [drive] + names.map { name in Hbb_FileEntry.with { $0.name = name } }
    })
    XCTAssertEqual(f.directory.entries.map(\.name), [drive.name, "ok.txt"])
  }

  @MainActor func testLateEditRepliesDoNotRedirectOrReplaceFilter() throws {
    let f = Files()
    f.browsing = true
    f.directory.path = "/a"
    f.submitName("target", replacing: nil, at: "/a")
    f.navigate("/b")
    try f.handle(.with { $0.fileResponse.done.id = f.serial })
    XCTAssertEqual(f.browser.pending?.target, "/b")
    try f.receiveDirectory(.with { $0.path = "/b" })
    try f.receiveDirectory(.with { $0.path = "/b" })
    XCTAssertEqual(f.directory.path, "/b")
    XCTAssertNil(f.highlighted)
    let target = Hbb_FileEntry.with { $0.name = "target"; $0.entryType = .dir }
    f.submitName("target", replacing: nil, at: "/b")
    try f.handle(.with { $0.fileResponse.done.id = f.serial })
    f.browser.current.query = "changed"
    try f.receiveDirectory(.with { $0.path = "/b"; $0.entries = [target] })
    XCTAssertEqual(f.browser.current.query, "changed")
    XCTAssertNil(f.highlighted)
    let id = f.serial
    f.removeEntry(target, at: "/a")
    f.directory.entries[0].modifiedTime = 987
    f.submitName("other", replacing: target, at: "/b")
    f.removeEntry(target, at: "/b")
    XCTAssertEqual(f.serial, id)
    f.submitName("blocked", replacing: nil, at: "/b")
    try f.handle(.with {
      $0.fileResponse.error.id = f.serial
      $0.fileResponse.error.error = "禁止写入"
    })
    XCTAssertNil(f.pendingEdit)
    XCTAssertFalse(f.loadingDirectory)
    XCTAssertEqual(f.notice, "禁止写入")
  }

  @MainActor func testDirectoryRefreshCoalescesAcrossNavigation() throws {
    let f = Files()
    f.directory.path = "/old"
    f.navigate("/next")
    f.refresh()
    f.refresh()
    XCTAssertEqual(f.browser.pending?.target, "/next")
    let next = Hbb_FileDirectory.with {
      $0.path = "/next"
      $0.entries = [.with { $0.name = "readme"; $0.entryType = .file }]
    }
    try f.receiveDirectory(next)
    XCTAssertTrue(f.loadingDirectory)
    XCTAssertNil(f.browser.pending)
    XCTAssertEqual(f.directory.path, "/next")
    f.highlighted = "readme"
    try f.receiveDirectory(next)
    XCTAssertFalse(f.loadingDirectory)
    XCTAssertEqual(f.highlighted, "readme")
    f.navigate("/missing")
    f.refresh()
    f.directoryError("denied")
    XCTAssertTrue(f.loadingDirectory)
    XCTAssertEqual(f.directory.path, "/next")
    XCTAssertEqual(f.browser.past.map(\.path), ["/old"])
    try f.receiveDirectory(.with { $0.path = "/next" })
    XCTAssertNil(f.highlighted)
    XCTAssertFalse(f.loadingDirectory)
    XCTAssertEqual(f.notice, "denied")
  }

  @MainActor func testAddressSelectionChecksParentAndHiddenStatus() throws {
    let owner = try padSession(.files)
    owner.peer.platform = "Windows"
    let f = owner.files
    f.owner = owner
    f.directory.path = "C:\\home"
    f.browser.current.query = "prior"
    let error = Hbb_Message.with { $0.fileResponse.error.error = "not a directory" }
    f.navigate("C:/work/Readme.txt", address: true)
    try f.handle(error)
    XCTAssertTrue(f.loadingDirectory)
    try f.receiveDirectory(.with { $0.path = "C:\\wrong" })
    XCTAssertEqual(f.directory.path, "C:\\home")
    XCTAssertTrue(f.browser.past.isEmpty)
    XCTAssertEqual(f.notice, "not a directory")
    f.navigate("C:/work/Readme.txt", address: true)
    try f.handle(error)
    try f.receiveDirectory(
      .with {
        $0.path = "C:\\work"
        $0.entries = [
          .with {
            $0.name = "README.TXT"; $0.entryType = .file; $0.isHidden = true
          }
        ]
      })
    XCTAssertTrue(f.hidden)
    XCTAssertEqual(f.highlighted, "README.TXT")
    XCTAssertFalse(f.busy)
    XCTAssertTrue(f.browser.current.query.isEmpty)
    XCTAssertEqual(f.browser.past.first?.query, "prior")
    XCTAssertEqual(f.browser.past.first?.hidden, false)
    f.navigate("C:/work/absent", address: true)
    try f.handle(error)
    try f.receiveDirectory(.with { $0.path = "C:\\work" })
    XCTAssertFalse(f.loadingDirectory)
    XCTAssertEqual(f.directory.entries.first?.name, "README.TXT")
    XCTAssertEqual(f.notice, "not a directory")
  }

  @MainActor func testRenameSelectionAndNativeHostPaths() throws {
    for (name, selected) in [
      ("test.txt", "test"), ("文📦.tar.gz", "文📦.tar"), (".env", ".env"),
      ("e\u{301}.txt", "e\u{301}"), ("name.", "name."), ("README", "README"),
    ] {
      var item = Hbb_FileEntry.with { $0.entryType = .file; $0.name = name }
      XCTAssertEqual(item.renameSelection, NSRange(location: 0, length: selected.utf16.count))
      item.entryType = .dir
      XCTAssertEqual(item.renameSelection.length, name.utf16.count)
    }
    let owner = try padSession(.files)
    defer { owner.finish() }
    let f = owner.files
    f.owner = owner
    owner.peer.platform = "Windows"
    f.directory.path = "C:/Users/Test/"
    XCTAssertEqual(f.hostPath(f.directory.path), "C:\\Users\\Test\\")
    XCTAssertEqual(f.child("文📦.txt"), "C:\\Users\\Test\\文📦.txt")
    XCTAssertEqual(f.hostPath("//host/share/work"), "\\\\host\\share\\work")
    XCTAssertEqual(f.hostPath("/"), "/")
    let child = Hbb_FileEntry.with { $0.name = "Projects"; $0.entryType = .dir }
    XCTAssertEqual(child.browsePath(in: f.directory.path, separator: "\\"), "C:\\Users\\Test\\Projects")
    owner.peer.platform = "Linux"
    XCTAssertEqual(f.child("doc", in: "/home/a"), "/home/a/doc")
  }

  @MainActor func testExplorerPathNavigation() async {
    XCTAssertEqual(Files.enteredDirectory("  \"C:\\My Docs\"  ", windows: true), "C:\\My Docs")
    XCTAssertEqual(Files.enteredDirectory("\"/tmp\"", windows: false), "\"/tmp\"")
    XCTAssertEqual(Files.parentDirectory("C:/one/two//", windows: true), "C:\\one")
    XCTAssertEqual(Files.parentDirectory("C:\\one", windows: true), "C:\\")
    XCTAssertEqual(Files.parentDirectory("C:\\", windows: true), "/")
    XCTAssertEqual(Files.parentDirectory("\\\\host\\share\\", windows: true), "/")
    XCTAssertEqual(Files.parentDirectory("\\\\host\\share\\dir", windows: true), "\\\\host\\share")
    XCTAssertEqual(Files.parentDirectory("/one/two///", windows: false), "/one")
    XCTAssertEqual(Files.parentDirectory("/", windows: false), "/")
  }
  @MainActor func testFilePickerCancellationFailureAndQueueAdmission() {
    let f = Files()
    f.notice = "previous"
    let url = URL.temporaryDirectory.appending(path: "one")
    for error: Error in [CocoaError(.userCancelled), URLError(.cancelled), CancellationError()] {
      XCTAssertFalse(f.finishUploadPicker(.failure(error), to: "/target"))
      XCTAssertNil(Files.pickerError(error, folder: true))
      XCTAssertEqual(f.notice, "previous")
    }
    XCTAssertFalse(f.finishUploadPicker(.failure(CocoaError(.fileReadNoPermission)), to: "/target"))
    XCTAssertEqual(f.notice, "文件读取权限已失效")
    XCTAssertFalse(f.finishUploadPicker(.failure(Failure("offline")), to: "/target"))
    XCTAssertTrue(f.notice.contains("offline"))
    XCTAssertFalse(f.finishUploadPicker(.success([]), to: "/target"))
    XCTAssertFalse(f.finishUploadPicker(.success([url]), to: ""))
    XCTAssertEqual(f.pendingCount, 0)
    XCTAssertTrue(f.finishUploadPicker(.success([url]), to: "/target"))
    f.notice = "queued"
    XCTAssertFalse(f.finishUploadPicker(.failure(CocoaError(.fileReadNoSuchFile)), to: "/other"))
    XCTAssertFalse(f.finishUploadPicker(.success([url, url]), to: "/other"))
    XCTAssertEqual(f.notice, "queued")
    XCTAssertEqual(f.uploads, [url])
  }

  func testCoordinatedSourceCopyUsesStableSnapshot() throws {
    let dir = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let source = dir.appending(path: "云端文件.txt")
    let copy = dir.appending(path: "copy")
    let bytes = Data("abc".utf8)
    try bytes.write(to: source)
    XCTAssertEqual(try Files.copySource(source, copy, fingerprint: true),
      "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0=")
    try Data([0]).write(to: source)
    XCTAssertEqual(try Data(contentsOf: copy), bytes)
    try FileManager.default.removeItem(at: source)
    XCTAssertThrowsError(try Files.copySource(source, copy, fingerprint: false))
    XCTAssertThrowsError(try Files.copySource(dir, source, fingerprint: false))
    XCTAssertEqual(try Data(contentsOf: copy), bytes)
  }

  @MainActor func testSkipConflictContinuesOnlyRemainingUploads() throws {
    let owner = try padSession(.files)
    owner.ready = true
    defer { owner.finish() }
    let files = owner.files
    files.owner = owner
    files.directory.path = "C:\\other"
    let urls = ["one", "two", "three"].map { URL.temporaryDirectory.appending(path: $0) }
    files.enqueueUploads(urls, to: "C:\\target")
    let first = files.job
    files.overwrite = true
    files.skipUpload(job: first)
    XCTAssertEqual(files.activeUpload, urls[1])
    XCTAssertEqual(files.uploads, [urls[2]])
    XCTAssertEqual(files.transferPath, "C:\\target")
    files.skipUpload(job: first)
    XCTAssertEqual(files.activeUpload, urls[1])
    files.cancel()
    XCTAssertEqual(files.pendingCount, 0)
    XCTAssertEqual(files.transferPath, "C:\\other")
    files.confirm()
    XCTAssertNil(files.sending)
  }

  @MainActor func testDisconnectGroupsFailedAndPendingFilesByOriginalPath() throws {
    let files = Files()
    let source = URL.temporaryDirectory.appending(path: "one")
    let later = URL.temporaryDirectory.appending(path: "two")
    let entry = Hbb_FileEntry.with {
      $0.name = "download"; $0.entryType = .file
    }
    files.directory.path = "/browse"
    files.enqueueUploads([source, later, source], to: "/target")
    files.failures = [
      .init(source: .upload(source), path: "/target", reason: "busy", batch: nil, destination: nil),
      .init(source: .upload(source), path: "/other", reason: "busy", batch: nil, destination: nil),
      .init(
        source: .download(entry), path: "/other", reason: "offline", batch: nil, destination: nil),
    ]
    files.interrupt()
    let groups = files.recoveryGroups
    XCTAssertEqual(groups.map(\.path), ["/target", "/other"])
    XCTAssertEqual(groups.first?.uploads, [source, later])
    XCTAssertEqual(groups.last?.downloads, [entry])
    let again = Files()
    again.reconnect(from: files, choice: .uploads, path: "/target")
    XCTAssertTrue(again.browsing)
    XCTAssertEqual(again.initial, "/target")
    XCTAssertEqual(again.uploads, [source, later])
    XCTAssertEqual(again.failures.count, 2)
    XCTAssertThrowsError(try again.receiveDirectory(.with { $0.path = "/other" }))
    again.interrupt()
    let other = Files()
    other.reconnect(from: again, choice: .downloads, path: "/other")
    XCTAssertEqual(other.initial, "/other")
    XCTAssertEqual(other.failures.count, 3)
    try other.receiveDirectory(
      .with {
        $0.path = "/other"; $0.entries = [entry]
      })
    XCTAssertEqual(other.selected, ["download"])
    XCTAssertFalse(other.busy)
  }

  @MainActor func testCancelRemovesOnlyOwnedCheckpoint() throws {
    let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let slot = root.appending(path: "part")
    let files = Files()
    func partial() throws {
      files.download(
        .with {
          $0.name = "partial"; $0.size = 8
        })
      files.checkpoint = slot
      try files.handle(
        .with {
          $0.fileResponse.block.id = files.job; $0.fileResponse.block.data = Data([1, 2])
        })
    }
    try partial()
    files.pauseQueue()
    XCTAssertTrue(FileManager.default.fileExists(atPath: slot.path))
    files.cancel()
    XCTAssertFalse(FileManager.default.fileExists(atPath: slot.path))
    try partial()
    files.cancel()
    XCTAssertFalse(FileManager.default.fileExists(atPath: slot.path))
    let longer = Data([1, 2, 3])
    try longer.write(to: slot)
    try partial()
    files.pauseQueue()
    files.cancel()
    XCTAssertEqual(try Data(contentsOf: slot), longer)
    try partial()
    files.interrupt()
    XCTAssertEqual(try Data(contentsOf: slot), longer)
  }

  @MainActor func testFailedDownloadRetryUsesOriginalDirectory() async throws {
    let files = Files()
    files.directory.path = "/original"
    let entry = Hbb_FileEntry.with {
      $0.name = "item.txt"
      $0.entryType = .file
    }
    files.download(entry)
    let oldJob = files.job
    try files.handle(
      .with {
        $0.fileResponse.error.id = oldJob
        $0.fileResponse.error.error = "failed"
      })
    XCTAssertFalse(files.busy)
    let failure = try XCTUnwrap(files.failures.first)
    XCTAssertEqual(failure.reason, "failed")
    files.directory.path = "/elsewhere"
    files.retryFailed(failure)
    XCTAssertTrue(files.busy)
    XCTAssertEqual(files.transferPath, "/original")
    XCTAssertEqual(files.activeDownload, entry)
    XCTAssertTrue(files.failures.isEmpty)
    try files.handle(.with { $0.fileResponse.error.id = oldJob })
    XCTAssertTrue(files.busy)
    files.interrupt()
    let again = Files()
    again.reconnect(from: files, choice: .downloads)
    XCTAssertEqual(again.initial, "/original")
    files.cancel()
    XCTAssertEqual(files.transferPath, "/elsewhere")
  }
  @MainActor func testMediaFailureDoesNotDiscardOtherSelections() async throws {
    let owner = try padSession(.files)
    owner.ready = true
    // Keep writes queued until teardown. This fixture has no connected transport.
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    owner.writer = gate
    defer { gate.cancel() }
    let f = owner.files
    f.owner = owner
    f.directory.path = "/other"
    let original = URL.temporaryDirectory.appending(path: UUID().uuidString + ".png")
    try Data([1, 2, 3]).write(to: original)
    defer { f.cancel(); owner.finish(); try? FileManager.default.removeItem(at: original) }
    var attempts = 0
    let bad = Files.MediaSelection(name: "missing") {
      attempts += 1
      if attempts == 1 { throw Failure("unavailable") }
      return try PickedMedia(copying: original)
    }
    let good = Files.MediaSelection(name: "photo") { try PickedMedia(copying: original) }
    f.enqueueMedia([bad, good], to: "/target")
    XCTAssertEqual(f.pendingCount, 2)
    XCTAssertTrue(f.loadingMedia)
    for _ in 0..<100 where f.activeUpload == nil { try await Task.sleep(for: .milliseconds(10)) }
    let failed = try XCTUnwrap(f.failures.first)
    XCTAssertEqual(failed.source.name, "missing")
    XCTAssertEqual(failed.path, "/target")
    let copy = try XCTUnwrap(f.activeUpload)
    XCTAssertEqual(try Data(contentsOf: copy), Data([1, 2, 3]))
    XCTAssertEqual(f.transferPath, "/target")
    XCTAssertEqual(f.pendingCount, 1)
    f.skipUpload(job: f.job)
    XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    f.retryFailed(failed)
    for _ in 0..<100 where f.activeUpload == nil { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(attempts, 2)
    XCTAssertTrue(f.failures.isEmpty)
    XCTAssertEqual(f.transferPath, "/target")
    let retry = try XCTUnwrap(f.activeUpload)
    f.interrupt()
    XCTAssertFalse(FileManager.default.fileExists(atPath: retry.path))
    let next = Files()
    next.reconnect(from: f, choice: .uploads, path: "/target")
    XCTAssertEqual(next.initial, "/target")
    XCTAssertEqual(next.mediaQueue.first?.id, bad.id)
    XCTAssertTrue(next.recovering)
    XCTAssertEqual(try Data(contentsOf: original), Data([1, 2, 3]))
  }

  @MainActor func testMediaCancellationIgnoresLateProviderReply() async throws {
    let owner = try padSession(.files)
    owner.ready = true
    let f = owner.files
    f.owner = owner
    defer { f.cancel(); owner.finish() }
    var replies = [CheckedContinuation<Void, Never>]()
    let slow = Files.MediaSelection(name: "slow") {
      await withCheckedContinuation { replies.append($0) }
      throw Failure("late")
    }
    f.enqueueMedia([slow], to: "/target")
    for _ in 0..<50 where replies.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    f.pauseQueue()
    XCTAssertTrue(f.paused)
    XCTAssertFalse(f.loadingMedia)
    XCTAssertEqual(f.pendingCount, 1)
    f.pauseQueue()
    for _ in 0..<50 where replies.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(replies.count, 2)
    f.cancel()
    for reply in replies { reply.resume() }
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertTrue(f.failures.isEmpty)
    XCTAssertEqual(f.pendingCount, 0)
    XCTAssertFalse(f.occupied)
  }

  @MainActor func testInvalidUploadKeepsRemainingFiles() async throws {
    let files = Files()
    let remaining = URL.temporaryDirectory.appending(path: "remaining")
    files.uploads = [remaining]
    let missing = URL.temporaryDirectory.appending(path: UUID().uuidString)
    files.send(missing)
    await files.preparing?.value
    XCTAssertFalse(files.busy)
    XCTAssertEqual(files.uploads, [remaining])
    let failure = try XCTUnwrap(files.failures.first)
    XCTAssertEqual(failure.source.name, missing.lastPathComponent)
    files.retryFailed(failure)
    XCTAssertEqual(files.failures.count, 1)
    files.cancel()
    files.retryFailed(failure)
    XCTAssertEqual(files.activeUpload, missing)
    files.cancel()
  }
  @MainActor func testSimultaneousFileSessionsShareHistoryOnlyForSameHost() throws {
    let account = try Account("https://localhost", ca: nil)
    func connection(_ id: String) -> Session {
      let device = Device(id: id, name: "fixture", platform: "windows", arch: "x64", online: true, sharing: true)
      let s = Session(account, device, .files, false)
      s.files.start(s)
      return s
    }
    let id = UUID().uuidString
    let first = connection(id), second = connection(id), other = connection(UUID().uuidString)
    let key = "history." + first.files.scope
    defer {
      first.finish()
      second.finish()
      other.finish()
      UserDefaults.standard.removeObject(forKey: key)
    }
    let changed = OSAllocatedUnfairLock(initialState: false)
    withObservationTracking {
      XCTAssertTrue(second.files.history.isEmpty)
    } onChange: {
      changed.withLock { $0 = true }
    }
    first.files.filename = "first.txt"
    first.files.directory.path = "C:\\reports"
    first.files.upload = true
    first.files.record()
    XCTAssertTrue(changed.withLock { $0 })
    XCTAssertEqual(second.files.history.first?.name, "first.txt")
    second.files.filename = "second.txt"
    second.files.record()
    XCTAssertEqual(first.files.history.map(\.name), ["second.txt", "first.txt"])
    XCTAssertEqual(first.files.history.map(\.upload), [false, true])
    XCTAssertEqual(first.files.sentCount, 0)
    XCTAssertTrue(other.files.history.isEmpty)
    let data = try XCTUnwrap(UserDefaults.standard.data(forKey: key))
    let stored = try JSONDecoder().decode([TransferRecord].self, from: data)
    XCTAssertEqual(stored.map(\.id), first.files.history.map(\.id))
  }

  @MainActor func testHistoryLimitDoesNotRemoveLocalDownload() throws {
    let folder = URL.documentsDirectory.appending(path: "Downloads").appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "retained.txt")
    let contents = Data("kept".utf8)
    try contents.write(to: file)
    let history = TransferHistory()
    history.prepend(TransferRecord(id: UUID(), name: file.lastPathComponent, path: "/test",
      upload: false, size: 4, date: Date(), folder: folder.lastPathComponent))
    XCTAssertEqual(history.records.first?.url?.path, file.path)
    for n in 1...101 {
      history.prepend(TransferRecord(id: UUID(), name: String(n), path: "/test",
        upload: true, size: 0, date: Date(), folder: nil))
    }
    XCTAssertEqual(history.records.count, 100)
    XCTAssertEqual(history.records.first?.name, "101")
    XCTAssertEqual(history.records.last?.name, "2")
    XCTAssertEqual(try Data(contentsOf: file), contents)
  }

  @MainActor func testExportDoesNotBlockNavigationAndRemoteChangesRefresh() async throws {
    let owner = try padSession(.files)
    owner.ready = true
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    owner.writer = gate
    let f = owner.files
    f.owner = owner
    defer { gate.cancel(); f.cancel(); owner.finish() }
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    f.directory.path = "/source"
    let entries = ["one", "two"].map { name in
      Hbb_FileEntry.with { $0.name = name; $0.entryType = .file }
    }
    f.enqueueDownloads(entries, to: DownloadTarget(folder: folder))
    for entry in entries {
      XCTAssertEqual(f.activeDownload?.name, entry.name)
      try f.handle(.with { $0.fileResponse.done.id = f.job })
      for _ in 0..<100 where f.saving { try await Task.sleep(for: .milliseconds(10)) }
      XCTAssertFalse(f.loadingDirectory)
    }
    XCTAssertEqual(f.batchSaved, 2)
    f.navigate("/target")
    XCTAssertEqual(f.browser.pending?.target, "/target")
    try f.receiveDirectory(.with { $0.path = "/target"; $0.entries = entries })
    f.removeEntry(entries[0], at: "/target")
    try f.handle(.with { $0.fileResponse.done.id = f.serial })
    XCTAssertTrue(f.loadingDirectory)
    try f.receiveDirectory(.with { $0.path = "/target" })
    XCTAssertFalse(f.loadingDirectory)
    try f.begin("upload.txt", 0, true)
    try f.handle(.with { $0.fileResponse.done.id = f.job })
    XCTAssertTrue(f.loadingDirectory)
  }

  @MainActor func testUploadRefreshWaitsForLastItemEvenOnCancelOrFailure() throws {
    for outcome in ["cancel", "failure", "success"] {
      let f = Files()
      f.directory.path = "/remote"
      f.uploads = [URL(fileURLWithPath: "/tmp/next")]
      try f.begin("first", 0, true)
      try f.handle(.with { $0.fileResponse.done.id = f.job })
      XCTAssertFalse(f.loadingDirectory)
      f.uploads.removeAll()
      try f.begin("next", 0, true)
      switch outcome {
      case "cancel": f.cancel()
      case "failure":
        try f.handle(.with {
          $0.fileResponse.error.id = f.job
          $0.fileResponse.error.error = "failed"
        })
      default: try f.handle(.with { $0.fileResponse.done.id = f.job })
      }
      XCTAssertTrue(f.loadingDirectory)
      try f.receiveDirectory(.with { $0.path = "/remote" })
      XCTAssertFalse(f.loadingDirectory)
    }
  }

  @MainActor func testSingleDownloadAfterBatchKeepsIndependentProgress() throws {
    let owner = try padSession(.files)
    owner.ready = true
    defer { owner.finish() }
    let f = owner.files
    f.owner = owner
    f.directory.path = "/test"
    let entry = Hbb_FileEntry.with { $0.name = UUID().uuidString; $0.entryType = .file }
    func complete() throws {
      try f.handle(.with { $0.fileResponse.done.id = f.job })
      let saved = try XCTUnwrap(f.saved)
      try FileManager.default.removeItem(at: saved.deletingLastPathComponent())
      XCTAssertFalse(f.loadingDirectory)
    }
    XCTAssertNil(f.directoryTransferTitle)
    f.enqueueDownloads([entry])
    XCTAssertEqual(f.directoryTransferTitle, "本批已保存 0 / 1 项 · 查看传输")
    f.pauseQueue()
    f.pauseQueue()
    try complete()
    XCTAssertEqual(f.directoryTransferTitle, "本批已保存 1 / 1 项 · 查看传输")
    f.download(entry)
    XCTAssertEqual(f.directoryTransferTitle, "传输中 · 1 · 查看传输")
    f.pauseQueue()
    XCTAssertEqual(f.directoryTransferTitle, "已暂停 · 查看传输")
    f.pauseQueue()
    try complete()
    XCTAssertEqual(f.batchSaved, 1)
    XCTAssertEqual(f.directoryTransferTitle, "本次已接收 2 项 · 查看传输")
    f.download(entry)
    try f.handle(.with {
      $0.fileResponse.error.id = f.job
      $0.fileResponse.error.error = "文件已移动"
    })
    XCTAssertEqual(f.queueTitle, "传输中 · 0 · 失败 1")
    XCTAssertEqual(f.directoryTransferTitle, "本次已接收 2 项 · 失败 1 · 查看传输")
  }

  @MainActor func testHistoryReturnRestoresFilteredQueueAndDirectory() throws {
    let f = Files()
    f.browsing = true
    f.directory.path = "/origin"
    f.browser.current = .init(path: "/origin", query: "old", filterOpen: true, hidden: true)
    f.browser.current.position.top = "old.txt"
    let record = TransferRecord(id: UUID(), name: "doc", path: "/target", upload: true,
      size: 0, date: Date(), folder: nil)
    let position = HistoryPosition(fromQueue: true, query: "tar", top: UUID(), clipped: 12, height: 80)
    XCTAssertTrue(f.locate(record, position: position))
    XCTAssertFalse(f.canLocate)
    try f.receiveDirectory(.with { $0.path = "/target"; $0.entries = [.with { $0.name = "doc" }] })
    XCTAssertFalse(f.backVisitsDirectory)
    f.navigate("/target/sub")
    try f.receiveDirectory(.with { $0.path = "/target/sub" })
    XCTAssertTrue(f.backVisitsDirectory)
    f.revisit(backward: true)
    try f.receiveDirectory(.with { $0.path = "/target" })
    XCTAssertFalse(f.backVisitsDirectory)
    let restored = try XCTUnwrap(f.returnToHistory())
    XCTAssertTrue(restored.fromQueue)
    XCTAssertEqual(restored.query, "tar")
    XCTAssertEqual(restored.top, position.top)
    XCTAssertEqual(restored.anchor(viewHeight: 320).y, -0.05, accuracy: 0.0001)
    XCTAssertEqual(f.directory.path, "/origin")
    XCTAssertEqual(f.browser.current.position.top, "old.txt")
    XCTAssertEqual(f.browser.current.query, "old")
    XCTAssertTrue(f.browser.current.filterOpen)
    XCTAssertTrue(f.browser.past.isEmpty && f.browser.future.isEmpty)
    XCTAssertNil(f.returnToHistory())
  }

  @MainActor func testLocatedHistoryReconnectRespectsDirectoryAndExactFilename() throws {
    let files = Files()
    files.directory.path = "/origin"
    let record = TransferRecord(id: UUID(), name: "é.txt", path: "/target", upload: true,
      size: 1, date: Date(), folder: nil)
    XCTAssertTrue(files.locate(record))
    let target = Hbb_FileDirectory.with {
      $0.path = record.path
      $0.entries = [.with { $0.name = record.name; $0.entryType = .file }]
    }
    try files.receiveDirectory(target)
    files.interrupt()
    let retry = Files()
    retry.reconnect(from: files, choice: .browse)
    XCTAssertNil(retry.highlighted)
    retry.interrupt()
    for path in ["/target", "/unrelated"] {
      let next = Files()
      next.reconnect(from: retry, choice: .browse)
      var reply = target
      reply.path = path
      if path == record.path { reply.entries[0].name = "e\u{301}.txt" }
      try next.receiveDirectory(reply)
      XCTAssertNil(next.highlighted)
      try next.receiveDirectory(target)
      XCTAssertNil(next.highlighted)
    }
    let resumed = Files()
    resumed.reconnect(from: retry, choice: .browse)
    try resumed.receiveDirectory(target)
    XCTAssertEqual(resumed.highlighted, record.name)
    resumed.navigate("/target/sub")
    try resumed.receiveDirectory(.with { $0.path = "/target/sub" })
    resumed.interrupt()
    let sub = Files()
    sub.reconnect(from: resumed, choice: .browse)
    try sub.receiveDirectory(.with { $0.path = "/target/sub"; $0.entries = target.entries })
    XCTAssertNil(sub.highlighted)
    XCTAssertTrue(sub.backVisitsDirectory)
    sub.revisit(backward: true)
    try sub.receiveDirectory(target)
    XCTAssertFalse(sub.backVisitsDirectory)
    XCTAssertNotNil(sub.returnToHistory())
    XCTAssertFalse(sub.browsing)
    XCTAssertEqual(sub.directory.path, "/origin")
  }

  @MainActor func testHistoryReturnDuringReadAndTransfer() throws {
    let f = Files()
    f.directory.path = "/before"
    let record = TransferRecord(id: UUID(), name: "doc", path: "/target", upload: true,
      size: 0, date: Date(), folder: nil)
    XCTAssertTrue(f.locate(record))
    XCTAssertNotNil(f.returnToHistory())
    XCTAssertFalse(f.browsing)
    try f.receiveDirectory(.with { $0.path = "/target" })
    XCTAssertEqual(f.directory.path, "/before")
    XCTAssertTrue(f.canLocate)
    XCTAssertTrue(f.locate(record))
    try f.receiveDirectory(.with { $0.path = "/target" })
    f.download(.with { $0.name = "doc"; $0.size = 42 })
    XCTAssertNotNil(f.returnToHistory())
    XCTAssertEqual(f.transferPath, "/target")
    f.cancel()
    XCTAssertEqual(f.directory.path, "/before")
    XCTAssertNil(f.highlighted)
    XCTAssertTrue(f.canLocate)
  }

  @MainActor func testLocateSentFileChecksDirectory() async throws {
    let f = Files()
    f.directory.path = "/before"
    let item = TransferRecord(
      id: UUID(), name: ".hidden", path: "/after", upload: true, size: 1, date: Date(), folder: nil)
    f.locate(item)
    XCTAssertTrue(f.browsing)
    XCTAssertTrue(f.browser.past.isEmpty)
    var d = Hbb_FileDirectory.with {
      $0.path = "/other"
      $0.entries = [.with { $0.name = item.name }]
    }
    try f.receiveDirectory(d)
    XCTAssertNil(f.highlighted)
    XCTAssertEqual(f.directory.path, "/before")
    XCTAssertTrue(f.browser.past.isEmpty)
    f.locate(item)
    d.path = item.path
    try f.receiveDirectory(d)
    XCTAssertEqual(f.highlighted, item.name)
    XCTAssertNil(f.reveal)
  }
}

extension ClientTests {
  @MainActor func testRemoteNamesAndHistorySearch() async {
    for bad in ["NUL", "cOn .txt", "LPT².txt", "COM1", "?", "a.", "a ", "a:b", "a\n"] {
      XCTAssertNotNil(Files.nameError(bad, windows: true))
      XCTAssertNil(Files.nameError(bad, windows: false))
    }
    for valid in ["COM10", ".hidden", "试用.txt", "console"] {
      XCTAssertNil(Files.nameError(valid, windows: true))
    }
    let f = Files()
    f.directory.entries = [.with { $0.name = "report" }]
    XCTAssertNotNil(f.editError("report", replacing: nil))
    XCTAssertNil(f.editError("report", replacing: "report"))
    let sent = TransferRecord(
      id: UUID(), name: "Report.md", path: "D:\\Docs\\", upload: true, size: 2, date: Date(),
      folder: nil)
    XCTAssertTrue(sent.matches(.path("docs/report")))
    XCTAssertTrue(sent.matches(.path("D:\\DOCS")))
    XCTAssertFalse(sent.matches(.path("other")))
  }
}

extension ClientTests {
  @MainActor func testRemoteNamesPreserveDistinctUnicodeSpellings() throws {
    let a = Hbb_FileEntry.with { $0.entryType = .file; $0.name = "\u{e9}.txt"; $0.size = 12 }
    let b = Hbb_FileEntry.with { $0.entryType = .file; $0.name = "e\u{301}.txt"; $0.size = 12 }
    XCTAssertEqual(a.name, b.name)
    XCTAssertNotEqual(a.fileID, b.fileID)
    let one = DownloadSelection(
      entries: [a, b], selected: [a.fileID], query: b.name.uppercased(), selectedOnly: false)
    XCTAssertEqual(one.visible.map(\.fileID), [b.fileID])
    XCTAssertEqual(one.checked.map(\.fileID), [a.fileID])
    XCTAssertEqual(one.bytes, 12)
    XCTAssertEqual(one.toggleVisible(), [a.fileID, b.fileID])
    let all = DownloadSelection(
      entries: [a, b], selected: one.toggleVisible(), query: b.name, selectedOnly: false)
    XCTAssertEqual(all.toggleVisible(), [a.fileID])

    let files = Files()
    let first = "/" + a.name
    let second = "/" + b.name
    try files.receiveDirectory(.with { $0.path = first; $0.entries = [a, b] })
    files.selected = [a.fileID]
    files.highlighted = a.name
    try files.receiveDirectory(.with { $0.path = first; $0.entries = [b] })
    XCTAssertTrue(files.selected.isEmpty)
    XCTAssertNil(files.highlighted)
    let serial = files.serial
    files.removeEntry(a, at: first)
    files.submitName("renamed", replacing: a, at: first)
    XCTAssertEqual(files.serial, serial)
    XCTAssertNil(files.editError(a.name, replacing: b.name))
    files.selected = [b.fileID]
    files.navigate(second)
    try files.receiveDirectory(.with { $0.path = second; $0.entries = [b] })
    XCTAssertTrue(files.selected.isEmpty)
    XCTAssertEqual(files.browser.past.last.map { RemoteFileID($0.path) }, RemoteFileID(first))
    XCTAssertEqual(RemoteFileID(files.browser.current.path), RemoteFileID(second))
    files.downloads = [a]
    let retry = Files()
    retry.reconnect(from: files, choice: .downloads)
    try retry.receiveDirectory(.with { $0.path = second; $0.entries = [b] })
    XCTAssertTrue(retry.selected.isEmpty)
    XCTAssertFalse(retry.selecting)
  }

  func testDownloadSelectionKeepsFilteredItems() {
    let entries: [Hbb_FileEntry] = [
      .with {
        $0.name = "a.txt"
        $0.entryType = .file
        $0.size = 12
      },
      .with {
        $0.name = "b.PNG"
        $0.entryType = .fileLink
        $0.size = 34
      },
      .with {
        $0.name = "pictures"
        $0.entryType = .dir
      },
    ]
    XCTAssertFalse(
      DownloadSelection.eligible(
        .with {
          $0.entryType = .file
          $0.name = "../bad"
        }))
    XCTAssertTrue(
      DownloadSelection.eligible(
        .with {
          $0.entryType = .fileLink
          $0.name = "link"
        }))
    let one = DownloadSelection(
      entries: entries, selected: ["a.txt", "pictures", "missing"], query: " png ",
      selectedOnly: false)
    XCTAssertEqual(one.visible.map(\.name), ["b.PNG"])
    XCTAssertEqual(one.actionTitle, "全选匹配项")
    XCTAssertEqual(one.bytes, 12)
    let both = DownloadSelection(
      entries: entries, selected: one.toggleVisible(), query: "PNG", selectedOnly: false)
    XCTAssertEqual(both.bytes, 46)
    XCTAssertEqual(both.toggleVisible(), ["a.txt"])
    let review = DownloadSelection(
      entries: entries, selected: both.toggleVisible(), query: "png", selectedOnly: true)
    XCTAssertEqual(review.visible.map(\.name), ["a.txt"])
  }
  func testDownloadTargetPreservesExistingFiles() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    let manager = FileManager.default
    try manager.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: folder) }
    let source = folder.appending(path: "source")
    try Data("new".utf8).write(to: source)
    let original = folder.appending(path: "文档.md")
    try Data("old".utf8).write(to: original)
    let target = DownloadTarget(folder: folder, rename: "文档.md")
    let output = try target.save(source, original: "remote.md")
    XCTAssertEqual(output.url.lastPathComponent, "文档 (1).md")
    XCTAssertEqual(try Data(contentsOf: original), Data("old".utf8))
    XCTAssertEqual(try Data(contentsOf: output.url), Data("new".utf8))
    let record = TransferRecord(
      id: UUID(), name: output.url.lastPathComponent, path: "/host", upload: false, size: 3,
      date: Date(), folder: nil, externalFolder: folder.lastPathComponent, bookmark: output.bookmark
    )
    let restored = try JSONDecoder().decode(TransferRecord.self, from: JSONEncoder().encode(record))
    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(restored.url)), Data("new".utf8))
    XCTAssertTrue(restored.matches(.path(folder.lastPathComponent + "/文档")))
    XCTAssertThrowsError(
      try DownloadTarget(folder: folder, rename: "../outside").save(source, original: "remote"))
    XCTAssertThrowsError(try DownloadTarget(folder: source).save(source, original: "bad"))
    let cancelled = Task { () throws -> Void in
      while !Task.isCancelled { await Task.yield() }
      _ = try DownloadTarget(folder: folder).save(source, original: "cancelled")
    }
    cancelled.cancel()
    do {
      try await cancelled.value
      XCTFail("取消后仍执行保存")
    } catch is CancellationError {}
    XCTAssertFalse(manager.fileExists(atPath: folder.appending(path: "cancelled").path))
  }
}

extension ClientTests {
  @MainActor func testEarlyDestinationPickerOnlyCommitsOnConfirmation() throws {
    for purpose in [Files.DestinationChoice.directory, .media, .documents] {
      let f = Files()
      let page = Browser(files: f)
      page.choose(purpose)
      XCTAssertTrue(f.browsing)
      try f.receiveDirectory(.with { $0.path = "/home" })
      XCTAssertNil(f.receiveDirectoryPath)
      f.browsing = false
      XCTAssertNil(f.destinationChoice)
      XCTAssertNil(f.receiveDirectoryPath)
      page.choose(.directory)
      f.navigate("/chosen")
      page.useFolder()
      XCTAssertNil(f.receiveDirectoryPath)
      try f.receiveDirectory(.with { $0.path = "/chosen" })
      page.useFolder()
      XCTAssertFalse(f.browsing)
      XCTAssertNil(f.destinationChoice)
      XCTAssertEqual(f.receiveDirectoryPath, "/chosen")
    }
  }

  @MainActor func testBrowseReconnectAcceptsWindowsSpellingOnlyForSameFolder() throws {
    for platform in ["Windows", "Linux"] {
      let s = try padSession(.files)
      defer { s.finish() }
      s.peer.platform = platform
      let f = s.files
      f.initial = platform == "Windows" ? "c:/Work" : "/Work"
      f.start(s)
      try f.receiveDirectory(.with { $0.path = "C:\\Home" })
      XCTAssertTrue(f.loadingDirectory)
      XCTAssertNil(f.receiveDirectoryPath)
      XCTAssertFalse(f.sameBrowserPath("/", "\\"))
      if platform == "Windows" {
        try f.receiveDirectory(.with { $0.path = "C:\\work" })
        XCTAssertEqual(f.directory.path, "C:\\work")
      } else {
        try f.receiveDirectory(.with { $0.path = "/work" })
        XCTAssertTrue(f.loadingDirectory)
        try f.receiveDirectory(.with { $0.path = "/Work" })
        XCTAssertEqual(f.directory.path, "/Work")
      }
      XCTAssertFalse(f.loadingDirectory)
    }
  }

  @MainActor func testReceiveDirectorySurvivesBrowsingAndReconnect() async throws {
    let f = Files()
    try f.receiveDirectory(.with { $0.path = "/inbox" })
    f.list("/browse")
    XCTAssertFalse(f.canReceiveHere)
    try f.receiveDirectory(.with { $0.path = "/browse" })
    XCTAssertTrue(f.canReceiveHere)
    XCTAssertEqual(f.receiveDirectoryPath, "/inbox")
    f.receiveDirectoryPath = "/chosen"
    let again = Files()
    again.reconnect(from: f, choice: .browse)
    try again.receiveDirectory(.with { $0.path = "/another" })
    XCTAssertEqual(again.receiveDirectoryPath, "/chosen")
    again.enqueueUploads([URL.temporaryDirectory.appending(path: "one")], to: "")
    XCTAssertEqual(again.pendingCount, 0)
  }
}

extension ClientTests {
  func testLiteralSearchAcrossCatalogDownloadsAndHistory() throws {
    let names = ["Straße", "STRASSE", "Café", "Cafe\u{301}", "报告", "\u{a0}报告"]
    XCTAssertTrue(RemoteSearch("ος").matches("ΟΣ.txt"))
    XCTAssertFalse(RemoteSearch("οσ").matches("ΟΣ.txt"))
    let apps = names.enumerated().map { index, name in
      WindowsApp(id: String(repeating: String(index), count: 64), name: name)
    }
    var menu = StartMenu()
    menu.state = .listing
    menu.receive(String(decoding: try JSONEncoder().encode(["apps": apps]), as: UTF8.self))
    menu.pinned = [apps[3], apps[1]]
    let files = names.map { name in Hbb_FileEntry.with { $0.entryType = .file; $0.name = name } }
    let records = names.map {
      TransferRecord(id: UUID(), name: $0, path: "D:\\Docs", upload: true, size: 1, date: Date(), folder: nil)
    }
    for (query, index) in [(" STRASSE\t", 1), ("straße", 0), ("cafÉ", 2), ("Cafe\u{301}", 3),
      ("\u{a0}报告", 5)] {
      for editing in [false, true] {
        XCTAssertEqual(menu.choices(editing: editing, query: query).map(\.id), [apps[index].id])
      }
      let selection = DownloadSelection(entries: files, selected: [files[2].fileID],
        query: query, selectedOnly: false)
      XCTAssertEqual(selection.visible.map(\.fileID), [files[index].fileID])
      XCTAssertEqual(selection.checked.map(\.fileID), [files[2].fileID])
      XCTAssertEqual(records.filter { $0.matches(.path(query)) }.map(\.id), [records[index].id])
    }
  }

  func testStartMenuPinOrderAndMigration() throws {
    let scope = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: scope))
    defer { defaults.removePersistentDomain(forName: scope) }
    let a = WindowsApp(id: String(repeating: "a", count: 64), name: "A")
    let b = WindowsApp(id: String(repeating: "b", count: 64), name: "Beta")
    let old = WindowsApp(id: String(repeating: "c", count: 64), name: "Removed")
    let invalid = WindowsApp(id: "list", name: "invalid")
    defaults.set(["#i": "设置", b.id: "B", invalid.id: "invalid"], forKey: "apps." + scope)
    XCTAssertEqual(WindowsApp.load(scope: scope, defaults: defaults).map(\.id), ["#i", b.id])
    defaults.set(try JSONEncoder().encode([old, b, a]), forKey: "apps." + scope)
    var menu = StartMenu()
    menu.pinned = WindowsApp.load(scope: scope, defaults: defaults)
    menu.state = .listing
    let data = try JSONEncoder().encode(["apps": [a, invalid, b, a]])
    menu.receive(String(decoding: data, as: UTF8.self))
    XCTAssertEqual(menu.choices(editing: false), [b, a])
    XCTAssertEqual(menu.choices(editing: true), [a, b, old])
    XCTAssertEqual(menu.choices(editing: false, query: " BET "), [b])
    XCTAssertTrue(menu.choices(editing: false, query: "removed").isEmpty)
  }
  @MainActor func testCatalogDeadlineIncludesLoginAndDoesNotLeaveSessionOpen() async throws {
    let s = try padSession()
    s.deviceCommand = .catalog
    s.startAppTimeout(after: .milliseconds(10))
    await s.appTimeout?.value
    XCTAssertTrue(s.closed)
    XCTAssertNil(s.appTimeout)
    XCTAssertEqual(s.menu.state, .failed("主机未返回应用目录，请重试"))
    let old = try padSession()
    old.deviceCommand = .catalog
    try await old.handle(.with { $0.loginResponse.peerInfo.platform = "Windows" })
    XCTAssertTrue(old.closed)
    XCTAssertEqual(old.menu.state, .failed("此主机版本未提供应用目录"))
  }

  @MainActor func testSecureDesktopInterruptsWindowsCatalogAndQuickLaunch() async throws {
    let secure = Hbb_Message.with { $0.misc.meetdeskSecureDesktop = true }
    let catalog = try padSession()
    catalog.deviceCommand = .catalog
    try await catalog.handle(.with { $0.loginResponse.peerInfo.meetdeskStartMenuSupported = true })
    XCTAssertTrue(catalog.menu.state.pending)
    try await catalog.handle(secure)
    XCTAssertTrue(catalog.closed)
    XCTAssertNil(catalog.appTimeout)
    XCTAssertEqual(catalog.menu.state, .failed(StartMenu.secureDesktopNotice))

    let s = try padSession()
    defer { s.finish() }
    s.ready = true
    s.peer.meetdeskStartMenuSupported = true
    let app = WindowsApp(id: String(repeating: "a", count: 64), name: "Demo")
    s.requestApps(app, quickLaunch: true)
    try await s.handle(secure)
    XCTAssertEqual(s.hostControls.notice, StartMenu.secureDesktopNotice)
    XCTAssertNil(s.queuedAppRequest)
    XCTAssertNil(s.appTimeout)
    XCTAssertFalse(s.closed)
    s.requestApps()
    XCTAssertEqual(s.menu.state, .failed(StartMenu.secureDesktopNotice))
    try await s.handle(.with { $0.misc.meetdeskSecureDesktop = false })
    s.requestApps()
    XCTAssertEqual(s.menu.state, .listing)
    try await s.handle(.with { $0.misc.meetdeskStartMenuReply = #"{"apps":[]}"# })
    XCTAssertEqual(s.menu.state, .loaded)
  }

  @MainActor func testDeviceCommandsDoNotRunDesktopHandlers() async throws {
    for purpose in [Session.DeviceCommand.catalog, .power] {
      let s = try padSession()
      defer { s.finish() }
      s.deviceCommand = purpose
      s.ready = true
      s.clipboard = true
      XCTAssertFalse(s.acceptsInput)
      XCTAssertEqual(s.options().disableAudio, .yes)
      XCTAssertEqual(s.options().disableClipboard, .yes)
      XCTAssertFalse(s.options().hasSupportedDecoding)
      s.post(.with { $0.keyEvent.chr = 65 })
      s.post(.with { $0.misc.meetdeskStartMenuRequest = "invalid" })
      XCTAssertNil(s.writer)
      try await s.handle(.with { $0.misc.switchDisplay.display = 3 })
      XCTAssertNotEqual(s.index, 3)
      XCTAssertNil(s.writer)
      if purpose == .catalog {
        s.menu.state = .listing
        try await s.handle(.with { $0.misc.meetdeskStartMenuReply = #"{"apps":[]}"# })
        XCTAssertEqual(s.menu.state, .loaded)
        XCTAssertTrue(s.closed)
      } else {
        s.requestApps()
        XCTAssertNil(s.writer)
      }
    }
  }

  @MainActor func testQuickLaunchFailuresReachDesktopOnlyForPinnedLaunch() async throws {
    let s = try padSession()
    defer { s.finish() }
    s.ready = true
    let app = WindowsApp(id: String(repeating: "a", count: 64), name: "Demo")
    s.requestApps(app, quickLaunch: true)
    XCTAssertEqual(s.hostControls.notice, "此主机版本未提供应用目录")
    s.peer.meetdeskStartMenuSupported = true
    s.requestApps(app, quickLaunch: true)
    try await s.handle(.with { $0.misc.meetdeskStartMenuReply = #"{"error":"已卸载"}"# })
    XCTAssertEqual(s.hostControls.notice, "已卸载")
    XCTAssertFalse(s.quickLaunchPending)
    XCTAssertNil(s.appTimeout)
    s.requestApps()
    try await s.handle(.with { $0.misc.meetdeskStartMenuReply = #"{"error":"未授权"}"# })
    XCTAssertEqual(s.menu.state, .failed("未授权"))
    XCTAssertEqual(s.hostControls.notice, "已卸载")
  }

  func testStartMenuReplyLifecycle() {
    var menu = StartMenu()
    menu.state = .listing
    menu.receive("invalid")
    XCTAssertEqual(menu.state, .failed("无法读取主机回复"))
    menu.state = .launching("Demo")
    menu.receive(#"{"apps":[]}"#)
    XCTAssertTrue(menu.state.pending)
    menu.timeout()
    menu.receive(#"{"launched":true}"#)
    XCTAssertEqual(menu.state, .failed("主机未确认启动 Demo"))
    menu.state = .launching("Demo")
    menu.receive(#"{"launched":true}"#)
    XCTAssertEqual(menu.state, .launched)
    menu.state = .listing
    menu.receive(#"{"error":"Unavailable"}"#)
    XCTAssertEqual(menu.state, .failed("Unavailable"))
    menu.state = .listing
    menu.timeout()
    XCTAssertEqual(menu.state, .failed("主机未返回应用目录，请重试"))
  }
  func testTerminalExtraKeySequences() {
    XCTAssertEqual(TerminalKeys.extra.count, 18)
    XCTAssertEqual(
      TerminalKeys.extra.prefix(2).compactMap { TerminalKeys.cursors[$0] }, ["H", "F"])
    let expected = [
      "[5~", "[6~", "[2~", "[3~", "OP", "OQ", "OR", "OS", "[15~", "[17~", "[18~",
      "[19~", "[20~", "[21~", "[23~", "[24~",
    ]
    XCTAssertEqual(
      TerminalKeys.extra.dropFirst(2).compactMap { TerminalKeys.sequences[$0] },
      expected.map { "\u{1b}" + $0 })
    XCTAssertEqual(TerminalKeys.sequences["Ctrl+C"], "\u{3}")
    XCTAssertEqual(TerminalKeys.sequences["Ctrl+Z"], "\u{1a}")
    XCTAssertNil(TerminalKeys.sequences["Ctrl+V"])
  }

  @MainActor func testTerminalPromptsCannotFollowSelectionAfterProcessExit() throws {
    let session = try padSession(.terminal)
    session.ready = true
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    session.writer = gate
    defer { session.finish(); gate.cancel() }
    let t = session.terminal
    t.owner = session
    t.ids = [1, 2]
    t.active = [1, 2]
    let target = t.selected
    try t.handle(.with { $0.closed.terminalID = target })
    XCTAssertEqual(t.selected, 2)
    t.rename("stale", in: target)
    XCTAssertEqual(t.title(2), "会话 2")
    t.endProcess(target)
    XCTAssertEqual(session.writer, gate)
    t.rename("开发", in: 2)
    t.rename("  ", in: 2)
    XCTAssertEqual(t.title(2), "开发")
    t.endProcess(2)
    XCTAssertNotEqual(session.writer, gate)
    t.freeze()
    t.rename("frozen", in: 2)
    XCTAssertEqual(t.title(2), "开发")
  }

  @MainActor func testTerminalCanCloseOnlySelectedOpeningSession() throws {
    let session = try padSession(.terminal)
    session.ready = true
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    defer { session.finish(); gate.cancel() }
    let t = session.terminal
    t.owner = session
    XCTAssertFalse(t.canClose(1))
    t.active = [1]
    t.create()
    let pending = t.selected
    XCTAssertTrue(t.canClose(pending))
    XCTAssertFalse(t.accepts(pending))
    t.select(1)
    session.writer = gate
    t.endProcess(pending)
    XCTAssertEqual(session.writer, gate)
    t.select(pending)
    t.endProcess(pending)
    XCTAssertNotEqual(session.writer, gate)
    try t.handle(.with { $0.closed.terminalID = pending })
    XCTAssertEqual(t.selected, 1)
    XCTAssertFalse(t.canClose(pending))
    t.create()
    t.freeze()
    XCTAssertFalse(t.canClose(t.selected))
  }

  @MainActor func testTerminalIgnoresLateResizeAndClosedTab() throws {
    let t = Terminal()
    t.select(1)
    t.create()
    XCTAssertFalse(t.canClose(1))
    XCTAssertEqual(t.ids, [1])
    t.resize(1, columns: 0, lines: 1, initial: true)
    XCTAssertEqual(t.cols, 10)
    XCTAssertEqual(t.rows, 2)
    try t.handle(
      .with {
        $0.opened.success = true
        $0.opened.terminalID = 1
        $0.opened.persistentSessions = [5, 8]
      })
    t.create()
    XCTAssertEqual(t.selected, 9)
    t.resize(9, columns: 999, lines: 999, initial: false)
    t.resize(1, columns: 80, lines: 24, initial: false)
    XCTAssertEqual(t.cols, 500)
    XCTAssertEqual(t.rows, 300)
    try t.handle(.with { $0.closed.terminalID = 9 })
    t.select(9)
    XCTAssertEqual(t.ids, [1, 5, 8])
    XCTAssertEqual(t.selected, 1)
    let status = t.status
    try t.handle(.with { $0.error.terminalID = 9; $0.error.message = "expired" })
    XCTAssertEqual(t.status, status)
    t.create()
    XCTAssertEqual(t.selected, 10)
    try t.handle(.with { $0.closed.terminalID = 9 })
    XCTAssertEqual(t.selected, 10)
    for _ in 0..<12 { t.create() }
    XCTAssertEqual(t.ids.count, 8)
    let previous = t.selected
    t.freeze()
    t.create()
    t.resize(previous, columns: 80, lines: 24, initial: false)
    XCTAssertEqual(t.cols, 500)
    XCTAssertEqual(t.selected, previous)
  }

  @MainActor func testTerminalSessionStatesAndReplay() async throws {
    let t = Terminal()
    try t.handle(
      .with {
        $0.opened.success = true
        $0.opened.terminalID = 1
        $0.opened.message = "Terminal opened"
        $0.opened.pid = 44
        $0.opened.persistentSessions = [2, 3]
      })
    try t.handle(
      .with {
        $0.opened.success = true
        $0.opened.terminalID = 2
        $0.opened.pid = 55
        $0.opened.replayTerminalOutput = true
      })
    XCTAssertEqual(t.state(1), "新建进程 · PID 44")
    XCTAssertEqual(t.state(2), "已接回原进程 · PID 55")
    t.select(2)
    XCTAssertEqual(t.status, t.state(2))
    XCTAssertTrue(t.sessionLabel(2).contains("当前"))
    try t.handle(.with { $0.error.terminalID = 1; $0.error.message = "后台错误" })
    XCTAssertEqual(t.notice, "会话 1 · 后台错误")
    XCTAssertEqual(t.status, t.state(2))
    try t.handle(
      .with {
        $0.opened.terminalID = 3
        $0.opened.success = false
      })
    XCTAssertEqual(t.ids, [1, 2])
    XCTAssertNil(t.openError)
    XCTAssertEqual(t.notice, "会话 3 · 主机未能打开终端")
    XCTAssertEqual(t.status, t.state(2))
    try t.handle(.with { $0.closed.terminalID = 1 })
    XCTAssertEqual(t.notice, "会话 1 已退出 · 0")
    XCTAssertEqual(t.status, t.state(2))
    XCTAssertEqual(t.ids, [2])
    t.freeze()
    XCTAssertEqual(t.state(2), "只读记录 · PID 55")
  }
  @MainActor func testProfileNameValidation() {
    let pad = PadMapping()
    pad.profiles = ["测试": PadMapping.defaults, "默认方案": PadMapping.defaults]
    XCTAssertEqual(pad.profileNames, ["默认方案", "测试"])
    XCTAssertNotNil(pad.profileError(" 默认方案 "))
    XCTAssertNotNil(pad.profileError(" 测试\n"))
    XCTAssertNotNil(pad.profileError("  "))
    XCTAssertNil(pad.profileError(" 新方案 "))
  }
}

extension ClientTests {
  @MainActor func testReconnectKeepsPresentationButDoesNotReplayCommands() throws {
    let account = try Account("https://127.0.0.1", ca: nil)
    let device = Device(
      id: "test", name: "Fixture", platform: "windows", arch: "x64", online: true, sharing: true)
    let original = Session(account, device, .control, false)
    original.launchID = "#task"
    original.menu.pinned = WindowsApp.shortcuts
    original.hdr = true
    original.preferSoftware = true
    original.preferStream = false
    original.muted = true
    original.budget = 3456
    original.fps = 120
    let frame = try XCTUnwrap(UIGraphicsImageRenderer(size: CGSize(width: 32, height: 18))
      .image { _ in }.cgImage)
    original.peer.displays = [.with { $0.name = "Panel" }]
    original.display(frame)
    original.viewport.key(
      46, picture: CGSize(width: 320, height: 180), in: CGSize(width: 320, height: 180))
    original.finish("test")
    let next = original.replacement(toggleRelay: true)
    XCTAssertTrue(next.forceRelay)
    XCTAssertEqual(next.viewport, Viewport())
    next.peer.displays = original.peer.displays
    next.display(frame)
    XCTAssertEqual(next.viewport, original.viewport)
    XCTAssertEqual(next.menu.pinned, WindowsApp.shortcuts)
    XCTAssertTrue(next.muted && next.hdr && next.software)
    XCTAssertFalse(next.preferStream)
    XCTAssertEqual(next.budget, 3456)
    XCTAssertEqual(next.fps, 120)
    XCTAssertNil(next.launchID)
    XCTAssertNil(next.failure)
    XCTAssertFalse(next.closed || next.ready)
    XCTAssertEqual(DesktopConnecting.message(next), "正在连接远控桌面")
    let watch = next.replacement(mode: .view)
    watch.peer.displays = original.peer.displays
    watch.display(frame)
    XCTAssertEqual(watch.viewport, original.viewport)
    XCTAssertEqual(watch.menu.pinned, original.menu.pinned)
    XCTAssertEqual(DesktopConnecting.message(watch), "正在连接观看会话")
    watch.ready = true
    XCTAssertEqual(DesktopConnecting.message(watch), "已连接，正在等待首帧")
    next.finish()
    watch.finish()
  }

  @MainActor func testDesktopPositionFollowsFirstFrameAndDisplayIdentity() async throws {
    let desktop = try padSession()
    let panel = Hbb_DisplayInfo.with { $0.name = "Panel"; $0.width = 320; $0.height = 180 }
    let external = Hbb_DisplayInfo.with { $0.name = "External"; $0.width = 640; $0.height = 360 }
    let size = CGSize(width: 320, height: 180)
    let frame = try XCTUnwrap(UIGraphicsImageRenderer(size: size).image { _ in }.cgImage)
    desktop.peer.displays = [panel, external]
    desktop.index = 1
    desktop.display(frame)
    desktop.viewport.move(
      size, in: size, from: CGPoint(x: 160, y: 90), to: CGPoint(x: 90, y: 45), scale: 2)
    let saved = desktop.viewport
    XCTAssertNotEqual(saved.pan, .zero)
    desktop.finish("断开")

    // Login succeeded on a different display but playback never started.
    let interrupted = desktop.replacement(mode: .view)
    interrupted.peer.displays = [panel]
    interrupted.finish("首帧前断开")
    let resumed = interrupted.replacement(toggleRelay: true)
    defer { resumed.finish() }
    resumed.peer.displays = [panel, external]
    resumed.index = 1
    resumed.peer.displays[1].width = 1280
    resumed.peer.displays[1].height = 720
    XCTAssertEqual(resumed.viewport, Viewport())
    resumed.display(frame)
    XCTAssertEqual(resumed.viewport, saved)
    resumed.viewport = Viewport()
    resumed.display(frame)
    XCTAssertEqual(resumed.viewport, Viewport())

    for (index, displays) in [(0, [external]), (1, [external, panel]), (1, [panel])] {
      let other = desktop.replacement()
      other.index = index
      other.peer.displays = displays
      other.display(frame)
      XCTAssertEqual(other.viewport, Viewport())
      other.peer.displays = desktop.peer.displays
      other.index = 1
      other.display(frame)
      XCTAssertEqual(other.viewport, Viewport())
      other.finish()
    }
    resumed.viewport = saved
    resumed.ready = true
    try await resumed.handle(.with {
      $0.misc.switchDisplay.display = 0
      $0.misc.switchDisplay.width = 320
      $0.misc.switchDisplay.height = 180
    })
    XCTAssertEqual(resumed.viewport, Viewport())
  }

  @MainActor func testFailedMappingReleasesSlot() throws {
    let account = try Account("https://127.0.0.1", ca: nil)
    let device = Device(
      id: "test", name: "Fixture", platform: "windows", arch: "x64", online: true, sharing: true)
    let parent = Session(account, device, .tunnel, false)
    let failed = Session(account, device, .tunnel, false)
    let sibling = Session(account, device, .tunnel, false)
    parent.mappings = [failed, sibling]
    failed.mappingParent = parent
    failed.finish("远端不支持端口映射")
    XCTAssertEqual(parent.mappings.count, 1)
    XCTAssertTrue(parent.mappings.first === sibling)
    XCTAssertTrue(parent.mappingError.contains("远端不支持端口映射"))
    parent.finish()
    XCTAssertTrue(sibling.closed)
  }

  @MainActor func testCancelledMappingReleasesSlotWithoutAnError() throws {
    let parent = try padSession(.tunnel)
    let cancelled = try padSession(.tunnel)
    parent.mappings = [cancelled]
    cancelled.mappingParent = parent
    cancelled.finish()
    XCTAssertTrue(parent.mappings.isEmpty)
    XCTAssertTrue(parent.mappingError.isEmpty)
    XCTAssertFalse(parent.closed)
    parent.finish()
  }

  func testDisplayGestureAndPageKey() {
    XCTAssertEqual(DisplayGesture.resolve(CGSize(width: 8, height: -6)), .choose)
    XCTAssertNil(DisplayGesture.resolve(CGSize(width: 0, height: 27)))
    XCTAssertNil(DisplayGesture.resolve(CGSize(width: 42, height: -42)))
    XCTAssertNil(DisplayGesture.resolve(CGSize(width: 42, height: 29)))
    XCTAssertEqual(DisplayGesture.resolve(CGSize(width: 15, height: -28)), .next)
    XCTAssertEqual(DisplayGesture.resolve(CGSize(width: 1, height: 28)), .previous)
    var key = DisplayPageKey()
    XCTAssertFalse(key.end(78, modified: false))
    key.begin(78, modified: true)
    XCTAssertFalse(key.end(78, modified: false))
    key.begin(75, modified: false)
    XCTAssertFalse(key.end(75, modified: true))
    XCTAssertFalse(key.end(75, modified: false))
    key.begin(78, modified: false)
    key.begin(78, modified: false)
    XCTAssertFalse(key.end(75, modified: false))
    XCTAssertTrue(key.end(78, modified: false))
    XCTAssertFalse(key.end(78, modified: false))
  }

  @MainActor func testDisplayPickerRejectsReplacedOrRemovedScreen() throws {
    let s = try padSession(.view)
    defer { s.finish() }
    s.ready = true
    let panel = Hbb_DisplayInfo.with { $0.name = "panel" }
    let external = Hbb_DisplayInfo.with { $0.name = "external" }
    s.peer.displays = [panel, external]
    s.peer.displays[1].name = "replacement"
    XCTAssertFalse(s.selectDisplay(1, matching: external))
    XCTAssertNil(s.pendingDisplay)
    s.peer.displays.removeLast()
    XCTAssertFalse(s.selectDisplay(1, matching: external))
    XCTAssertNil(s.pendingDisplay)
    s.peer.displays.append(external)
    XCTAssertTrue(s.selectDisplay(1, matching: external))
    XCTAssertEqual(s.pendingDisplay, 1)
  }

  @MainActor func testDisplaySwitchPendingAndCleanup() throws {
    let account = try Account("https://127.0.0.1", ca: nil)
    let device = Device(
      id: "test", name: "Fixture", platform: "windows", arch: "x64", online: true, sharing: true)
    let s = Session(account, device, .view, false)
    s.peer.displays = [
      .with {
        $0.width = 1920
        $0.height = 1080
        $0.meetdeskRefreshRate = 60
        $0.friendlyName = "Panel"
      }, .init(),
    ]
    XCTAssertEqual(s.displayTitle(0), "显示屏 1 · 1920 × 1080 · 60 Hz · 当前\nPanel")
    XCTAssertEqual(s.displayTitle(2), "暂无可用显示屏")
    s.ready = true
    s.selectDisplay(0)
    XCTAssertNil(s.pendingDisplay)
    s.selectDisplay(1)
    XCTAssertEqual(s.pendingDisplay, 1)
    s.selectDisplay(0)
    XCTAssertEqual(s.pendingDisplay, 1)
    XCTAssertFalse(s.displayNotice.isEmpty)
    s.finish()
    XCTAssertNil(s.pendingDisplay)
    XCTAssertTrue(s.displayNotice.isEmpty)
  }

  func testToolbarOrderFocusAndCompactTitles() {
    XCTAssertNil(DesktopAction.adjacentDisplay(0, count: 1, next: true))
    XCTAssertNil(DesktopAction.adjacentDisplay(-1, count: 2, next: true))
    XCTAssertEqual(DesktopAction.adjacentDisplay(2, count: 3, next: true), 0)
    XCTAssertEqual(DesktopAction.adjacentDisplay(0, count: 3, next: false), 2)
    let portrait = DesktopAction.items(
      control: true, android: false, terminal: true, tunnel: false, landscape: false)
    XCTAssertEqual(portrait, [.pointer, .windows, .desktop, .keyboard, .terminal, .controls])
    let side = DesktopAction.items(
      control: true, android: false, terminal: true, tunnel: false, landscape: true)
    XCTAssertEqual(side, Array(portrait.reversed()))
    XCTAssertEqual(DesktopAction.controls.move(1, in: side), .terminal)
    XCTAssertEqual(DesktopAction.controls.move(-1, in: side), .pointer)
    XCTAssertEqual(
      DesktopAction.items(
        control: false, android: false, terminal: false, tunnel: false, landscape: true),
      [.controls])
    XCTAssertEqual(
      DesktopAction.items(
        control: true, android: true, terminal: false, tunnel: false, landscape: false),
      [.pointer, .back, .keyboard, .controls])
    XCTAssertEqual(
      DesktopAction.pointer.label(short: false, trackpad: false, nativeTouch: true), "多点触控")
    XCTAssertEqual(
      DesktopAction.windows.label(short: true, trackpad: false, nativeTouch: false), "窗口")
  }

  func testTunnelCreditLimits() {
    var window = TunnelWindow()
    XCTAssertEqual(window.readLimit, 0)
    XCTAssertFalse(window.accept(1))
    window.open(0)
    XCTAssertEqual(window.credit, 65536)
    window.advance(1)
    window.open(.max)
    XCTAssertEqual(window.credit, 65536 - 64)
    window.advance(32768)
    window.advance(32703)
    XCTAssertEqual(window.readLimit, 0)
    window.grant(63)
    XCTAssertEqual(window.readLimit, 64)
    window.grant(.max)
    XCTAssertEqual(window.credit, 262144)
    XCTAssertFalse(window.accept(0))
    XCTAssertFalse(window.accept(65537))
    for _ in 0..<4 { XCTAssertTrue(window.accept(65536)) }
    XCTAssertFalse(window.accept(1))
    XCTAssertNil(window.written(65536))
    XCTAssertEqual(window.written(65536), 131072)
    XCTAssertTrue(window.accept(1))
    XCTAssertEqual(window.remaining, 131072 - 64)
  }

  @MainActor func testTunnelGroupsDoNotCrossDevicesOrLogins() throws {
    let first = try Account("https://127.0.0.1", ca: nil)
    let second = try Account("https://127.0.0.1", ca: nil)
    var starts = 0
    let windows = TunnelSessions { _ in starts += 1 }
    func group(_ id: String, _ account: Account) -> Session {
      Session(account, Device(id: id, name: "Fixture", platform: "windows", arch: "x64",
        online: true, sharing: true), .tunnel, false)
    }
    let a = windows.open(group("one", first))
    let b = windows.open(group("two", first))
    a.tunnel.remote = "443"
    XCTAssertTrue(windows.open(group("one", first)) === a)
    XCTAssertEqual(starts, 2)
    XCTAssertEqual(windows.existing(for: "one")?.tunnel.remote, "443")
    a.finish("授权已结束")
    let retry = windows.open(a.replacement())
    windows.disconnect(a)
    XCTAssertTrue(windows.existing(for: "one") === retry)
    XCTAssertEqual(retry.tunnel.remote, "443")
    let replacement = windows.open(group("one", second))
    XCTAssertTrue(retry.closed)
    XCTAssertFalse(b.closed)
    XCTAssertEqual(starts, 4)
    windows.finishAll("应用已进入后台")
    XCTAssertTrue(b.closed && replacement.closed)
    XCTAssertNil(windows.existing(for: "one"))
    XCTAssertNil(windows.existing(for: "two"))
  }

  @MainActor func testTunnelIndependentLoopbackConnections() async throws {
    let session = Session(
      try Account("https://127.0.0.1", ca: nil),
      Device(
        id: "fixture", name: "test", platform: "windows", arch: "arm64", online: true, sharing: true
      ), .tunnel, false)
    let tunnel = Tunnel()
    XCTAssertThrowsError(try tunnel.start(session))
    session.peer.features.portForwardMux = true
    try tunnel.start(session)
    defer { tunnel.stop() }
    func waitFor(_ condition: () -> Bool) async throws {
      for _ in 0..<200 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(15))
      }
      throw Failure("等待本机映射超时")
    }
    try await waitFor { tunnel.bound > 0 }
    let port = try XCTUnwrap(NWEndpoint.Port(rawValue: tunnel.bound))
    var sockets = [NWConnection]()
    defer { for socket in sockets { socket.cancel() } }
    for id in 1...2 {
      let local = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
      sockets.append(local)
      local.start(queue: .global())
      try await waitFor { tunnel.channels.count == id }
      tunnel.handle(
        .with {
          $0.opened.channelID = Int32(id)
          $0.opened.success = true
          $0.opened.window = 262144
        })
    }
    let data = Data(repeating: 42, count: 65536)
    for _ in 0..<4 {
      tunnel.handle(
        .with {
          $0.data.channelID = 1
          $0.data.data = data
        })
    }
    let done = expectation(description: "Second connection drains before remote close")
    sockets[1].receive(minimumIncompleteLength: data.count, maximumLength: data.count) {
      payload, _, _, error in
      XCTAssertNil(error)
      XCTAssertEqual(payload?.count, data.count)
      XCTAssertTrue(payload == data)
      done.fulfill()
    }
    tunnel.handle(
      .with {
        $0.data.channelID = 2
        $0.data.data = data
      })
    tunnel.handle(.with { $0.close.channelID = 2 })
    await fulfillment(of: [done], timeout: 4)
    try await waitFor { tunnel.channels[2] == nil }
    XCTAssertNotNil(tunnel.channels[1])
    tunnel.handle(
      .with {
        $0.data.channelID = 1
        $0.data.data = Data(count: 65537)
      })
    XCTAssertTrue(tunnel.channels.isEmpty)
    tunnel.stop()
    XCTAssertEqual(tunnel.bound, 0)
  }
}

extension ClientTests {
  func testModifierPacketsNeverSynthesizeTheirOwnKey() throws {
    let sides: [(Int, Hbb_ControlKey, Hbb_ControlKey)] = [
      (224, .control, .rcontrol), (225, .shift, .rshift), (226, .alt, .ralt), (227, .meta, .rwin),
    ]
    for (usage, left, right) in sides {
      for (code, key) in [(usage, left), (usage + 4, right)] {
        var keyboard = HardwareKeyboard()
        func down(_ code: Int) -> Hbb_KeyEvent? {
          keyboard.down(code, characters: "", flags: [left], platform: "Windows")
        }
        let modifier = try XCTUnwrap(down(code))
        XCTAssertEqual(modifier.controlKey, key)
        XCTAssertTrue(modifier.down)
        XCTAssertTrue(modifier.modifiers.isEmpty)
        XCTAssertEqual(down(code)?.modifiers, [])
        let letter = keyboard.down(21, characters: "r", flags: [left], platform: "Windows")
        XCTAssertEqual(letter?.modifiers, [key])
        XCTAssertEqual(keyboard.up(21, flags: [left])?.modifiers, [key])
        XCTAssertEqual(keyboard.up(code, flags: [left])?.modifiers, [])
        XCTAssertTrue(keyboard.releaseAll().isEmpty)
      }
    }
  }

  @MainActor func testKeyboardDisconnectReleasesKeysWithoutEndingMouseDrag() throws {
    let s = try padSession()
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = gate
    s.ready = true
    defer { s.finish(); gate.cancel() }
    let f = RemoteInput.Surface()
    f.s = s
    s.surface = f
    f.forwardKeys = true
    f.updateButtons("mouse", mask: 1)
    f.forwardKeyDown(227, characters: "", flags: .command)
    f.forwardKeyDown(21, characters: "r", flags: .command)
    XCTAssertTrue(f.beginToolbarKey(63, flags: [.control, .shift]))
    let before = s.writer
    NotificationCenter.default.post(name: .GCKeyboardDidDisconnect, object: nil)
    XCTAssertNotEqual(before, s.writer)
    XCTAssertFalse(f.endToolbarKey(63))
    let released = s.writer
    NotificationCenter.default.post(name: .GCKeyboardDidDisconnect, object: nil)
    XCTAssertEqual(released, s.writer)
    f.updateButtons("mouse", mask: 0)
    XCTAssertNotEqual(released, s.writer)
  }

  func testPhysicalModifiersTrackCurrentSidesAndPointerState() {
    var keyboard = HardwareKeyboard()
    func press(_ usage: Int, _ text: String = "", _ flags: [Hbb_ControlKey] = []) -> Hbb_KeyEvent? {
      keyboard.down(usage, characters: text, flags: flags, platform: "Windows")
    }
    XCTAssertEqual(press(228, "", [.control])?.modifiers, [])
    XCTAssertEqual(press(225)?.modifiers, [.rcontrol])
    XCTAssertEqual(keyboard.mouseModifiers([.control, .meta, .meta]), [.control, .shift, .meta])
    XCTAssertEqual(press(4, "a")?.modifiers, [.rcontrol, .shift])
    XCTAssertEqual(keyboard.up(225, flags: [])?.modifiers, [.rcontrol])
    let repeated = press(4, "A")
    XCTAssertEqual(repeated?.chr, 97)
    XCTAssertEqual(repeated?.modifiers, [.rcontrol])
    XCTAssertEqual(press(224)?.modifiers, [.rcontrol])
    XCTAssertEqual(keyboard.up(228, flags: [.control])?.modifiers, [.control])
    XCTAssertEqual(keyboard.up(224, flags: [])?.modifiers, [])
    XCTAssertEqual(keyboard.up(4, flags: [])?.modifiers, [])
    XCTAssertTrue(keyboard.mouseModifiers([]).isEmpty)
    XCTAssertEqual(press(133)?.controlKey, .separator)
    XCTAssertEqual(press(133)?.modifiers, [.numLock])
    XCTAssertEqual(press(5, "b", [.capsLock])?.modifiers, [.capsLock])
    XCTAssertEqual(keyboard.releaseAll().count, 2)
    XCTAssertTrue(keyboard.releaseAll().isEmpty)
  }

  func testPhysicalLayoutCharactersAndShortcutIdentity() throws {
    var keys = HardwareKeyboard()
    func press(_ code: Int, _ text: String, _ base: String, _ flags: [Hbb_ControlKey]) -> Hbb_KeyEvent? {
      keys.down(code, characters: text, unmodified: base, flags: flags, platform: "Linux")
    }
    XCTAssertEqual(press(30, "!", "1", [.shift])?.chr, 33)
    XCTAssertEqual(press(30, "1", "1", [])?.chr, 33)
    XCTAssertEqual(keys.up(30, flags: [])?.chr, 33)
    XCTAssertEqual(press(4, "A", "a", [.capsLock])?.chr, 65)
    XCTAssertEqual(keys.up(4, flags: [.capsLock])?.modifiers, [.capsLock])
    XCTAssertEqual(press(4, "a", "a", [.capsLock, .shift])?.chr, 97)
    _ = keys.releaseAll()
    XCTAssertNil(press(52, "", "'", []))
    XCTAssertNil(keys.up(52, flags: []))
    XCTAssertEqual(press(8, "e\u{301}", "e", [])?.chr, 0xe9)
    XCTAssertEqual(keys.up(8, flags: [])?.chr, 0xe9)
    let sequence = try XCTUnwrap(press(27, "x\u{301}", "x", []))
    XCTAssertEqual(sequence.seq, "x\u{301}")
    XCTAssertTrue(sequence.press)
    XCTAssertNil(keys.up(27, flags: []))
    XCTAssertNil(press(6, "\u{3}", "c", []))
    XCTAssertEqual(press(6, "\u{3}", "c", [.control])?.chr, 99)
    XCTAssertEqual(keys.up(6, flags: [])?.chr, 99)
    XCTAssertEqual(press(21, "", "r", [.meta])?.chr, 114)
    _ = keys.releaseAll()
    XCTAssertEqual(press(8, "´", "e", [.alt])?.chr, 101)
  }

  func testPhysicalEditKeysAndSharedCharacters() {
    var keyboard = HardwareKeyboard()
    for platform in ["Mac OS", "macOS", "Windows", "Linux"] {
      for (usage, letter) in [(123, 120), (124, 99), (125, 118)] {
        let edit = keyboard.down(usage, characters: "", flags: [], platform: platform)
        XCTAssertEqual(edit?.chr, UInt32(letter))
        XCTAssertEqual(
          edit?.modifiers, platform.lowercased().hasPrefix("mac") ? [.meta] : [.control])
        XCTAssertEqual(edit?.press, true)
        XCTAssertNil(keyboard.down(usage, characters: "", flags: [], platform: platform))
        XCTAssertNil(keyboard.up(usage, flags: []))
      }
    }
    XCTAssertNotNil(keyboard.down(49, characters: "|", flags: [], platform: "Linux"))
    XCTAssertNil(keyboard.down(100, characters: "|", flags: [], platform: "Linux"))
    XCTAssertNil(keyboard.up(49, flags: []))
    XCTAssertEqual(keyboard.up(100, flags: [])?.chr, 124)
  }

  @MainActor func testMappedMouseDragSharesCursorAndRejectsStaleTouches() throws {
    let s = try padSession()
    defer { s.finish() }
    let f = RemoteInput.Surface()
    f.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
    f.picture = CGSize(width: 400, height: 200)
    f.s = s
    s.surface = f
    s.cursor = CGPoint(x: 0.25, y: 0.4)
    let pad = s.mapping
    pad.session = s
    let first = UUID(), second = UUID()
    pad.beginMouse("左键", id: first)
    XCTAssertTrue(f.buttonHeld)
    pad.dragMouse("左键", id: first, delta: CGPoint(x: 40, y: 20))
    XCTAssertEqual(f.last.x, 0.35, accuracy: 0.0001)
    XCTAssertEqual(f.last.y, 0.5, accuracy: 0.0001)
    pad.beginMouse("右键", id: second)
    pad.endMouse("左键", id: first)
    XCTAssertTrue(f.buttonHeld)
    pad.dragMouse("右键", id: second, delta: CGPoint(x: 40, y: -20))
    XCTAssertEqual(f.last.x, 0.45, accuracy: 0.0001)
    pad.clearScreen()
    XCTAssertFalse(f.buttonHeld)
    let current = UUID()
    pad.beginMouse("右键", id: current)
    pad.dragMouse("右键", id: second, delta: CGPoint(x: 80, y: 20))
    pad.endMouse("右键", id: second)
    XCTAssertTrue(f.buttonHeld)
    XCTAssertEqual(f.last.x, 0.45, accuracy: 0.0001)
    f.releaseAll()
    XCTAssertTrue(pad.mouseDrags.isEmpty)
    XCTAssertFalse(f.buttonHeld)
    pad.beginMouse("滚轮", id: first)
    XCTAssertFalse(f.buttonHeld)
    s.setPictureMode(true)
    XCTAssertTrue(pad.mouseDrags.isEmpty)
  }

  func testMappedWheelUsesBothAxesAndHostUnits() {
    var wheel = WheelSteps()
    let d = CGPoint(x: 8, y: -16)
    let precise = wheel.consume(d, windows: true, source: .mapped)
    XCTAssertEqual(precise?.0, 4)
    XCTAssertEqual(precise?.1, -30)
    XCTAssertEqual(precise?.2, 60)
    XCTAssertNil(wheel.consume(d, windows: false, source: .mapped))
    let other = wheel.consume(CGPoint(x: 24, y: -16), windows: false, source: .mapped)
    XCTAssertEqual(other?.0, 3)
    XCTAssertEqual(other?.1, 1)
    XCTAssertEqual(other?.2, 1)
  }

  func testWheelDoesNotLeakFractionsAcrossModifiersOrSources() {
    var wheel = WheelSteps()
    let small = CGPoint(x: 13, y: 0)
    XCTAssertNil(wheel.consume(small, windows: false))
    XCTAssertNil(wheel.consume(small, windows: false, modifiers: [.control]))
    XCTAssertNil(wheel.consume(small, windows: false, source: .hardware, modifiers: [.control]))
    XCTAssertEqual(
      wheel.consume(small, windows: false, source: .hardware, modifiers: [.control])?.1, 1)
    let step = CGPoint(x: 24, y: -24)
    XCTAssertEqual(wheel.consume(step, windows: true, source: .hardware)?.1, -120)
    XCTAssertEqual(wheel.consume(step, windows: true, source: .hardware)?.2, -120)
    XCTAssertEqual(wheel.consume(step, windows: true)?.1, 120)
    XCTAssertEqual(wheel.consume(step, windows: false, source: .hardware)?.1, 1)
  }
}

extension ClientTests {
  func testMouseButtonMaskOverlappingSourcesAndExtraButtons() {
    var buttons = PointerButtons()
    XCTAssertEqual(buttons.update("physical", mask: 1 | 4 | 8 | 16), [9, 33, 65, 129])
    XCTAssertTrue(buttons.update("virtual", mask: 1).isEmpty)
    XCTAssertEqual(buttons.update("physical", mask: 2 | 4), [17, 66, 130])
    XCTAssertEqual(buttons.update("physical", mask: 0), [18, 34])
    XCTAssertTrue(buttons.held)
    XCTAssertEqual(buttons.releaseAll(), [10])
    XCTAssertFalse(buttons.held)
    XCTAssertTrue(buttons.update("physical", mask: 32).isEmpty)
    XCTAssertFalse(buttons.held)
  }
}

extension ClientTests {
  func testVirtualDisplayOwnershipFollowsTopologyAndHostReplies() {
    var controls = HostControls(
      #"{"meetdesk_native_displays":true,"meetdesk_extra_active":true,"meetdesk_owned_displays":{"ext":12}}"#
    )
    let screens: [Hbb_DisplayInfo] = [.with { $0.name = "main" }, .with { $0.name = "ext" }]
    XCTAssertTrue(controls.extended)
    XCTAssertNil(controls.selectedKey(screens, index: 0))
    XCTAssertNil(controls.selectedKey(screens, index: 2))
    XCTAssertEqual(controls.selectedKey(screens, index: 1), 12)
    XCTAssertNil(controls.selectedKey(screens.reversed(), index: 1))
    XCTAssertTrue(
      controls.receive(
        "meetdesk-display-updated", title: #"{"ext":2147483645,"main":2147483646}"#, text: "已更新"))
    XCTAssertNil(controls.selectedKey(screens, index: 0))
    XCTAssertEqual(controls.selectedKey(screens, index: 1).map { -3 - $0 }, Int32.min)
    XCTAssertTrue(controls.receive("meetdesk-virtual-display-error", title: "", text: "驱动未安装"))
    XCTAssertEqual(controls.error, "驱动未安装")
    XCTAssertTrue(controls.extended)
    XCTAssertTrue(controls.receive("meetdesk-displays-removed", title: "", text: "已移除"))
    XCTAssertNil(controls.selectedKey(screens, index: 1))
    XCTAssertFalse(controls.extended)
    XCTAssertTrue(controls.receive("meetdesk-display-updated", title: "invalid", text: ""))
    XCTAssertTrue(controls.extended)
    XCTAssertNil(controls.selectedKey(screens, index: 1))
  }
  func testHostMuteAvailabilityAndFailureRecovery() {
    XCTAssertNil(HostControls().muted)
    XCTAssertNil(HostControls("{}").muted)
    var controls = HostControls(#"{"meetdesk_host_mute":false,"meetdesk_privacy_curtain":true}"#)
    XCTAssertEqual(controls.muted, false)
    XCTAssertTrue(controls.curtain)
    XCTAssertTrue(controls.receive("meetdesk-mute-updated", title: "true", text: ""))
    XCTAssertEqual(controls.muted, true)
    XCTAssertEqual(controls.notice, "被控端已静音")
    XCTAssertTrue(controls.receive("meetdesk-mute-error", title: "true", text: "音频设备不可用"))
    XCTAssertEqual(controls.muted, true)
    XCTAssertEqual(controls.error, "音频设备不可用")
    XCTAssertTrue(controls.receive("meetdesk-super-on", title: "", text: ""))
    XCTAssertTrue(controls.privacy)
    XCTAssertTrue(controls.receive("meetdesk-super-off", title: "", text: ""))
    XCTAssertFalse(controls.privacy)
    XCTAssertFalse(controls.receive("other", title: "", text: ""))
  }
}

extension ClientTests {
  func testLoginCertificateRejectsOversizeAndMalformedFiles() throws {
    let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    for size in [0, 65535, 65536, 70000] {
      try Data(repeating: 0, count: size).write(to: file)
      XCTAssertThrowsError(try Login.readCertificate(file)) {
        XCTAssertEqual($0.localizedDescription, size < 65536 ? "CA 证书格式无效" : "证书文件过大")
      }
    }
  }

  @MainActor func testMacDevicePlatformAliases() throws {
    let account = try Account("https://localhost", ca: nil)
    for name in ["mac os", "Mac OS", "macOS"] {
      let device = Device(id: "desktop", name: "Mac", platform: name, arch: "arm64",
        online: true, sharing: false)
      XCTAssertEqual(Card(a: account, d: device, duplicate: false).detail, "macOS · 未开启共享")
    }
  }

  func testVaultDistinguishesMissingItemsFromReadFailures() throws {
    XCTAssertFalse(try Vault.found(errSecItemNotFound))
    XCTAssertTrue(try Vault.found(errSecSuccess))
    for status in [errSecInteractionNotAllowed, errSecNotAvailable, errSecDecode] {
      XCTAssertThrowsError(try Vault.found(status))
    }
    let key = "test." + UUID().uuidString
    defer { try? Vault.save(key, nil) }
    XCTAssertFalse(try Vault.contains(key))
    XCTAssertNil(try Vault.get(key))
    for value in [Data([1]), Data([2, 3])] {
      try Vault.save(key, value)
      XCTAssertTrue(try Vault.contains(key))
      XCTAssertEqual(try Vault.get(key), value)
    }
    try Vault.save(key, nil)
    XCTAssertFalse(try Vault.contains(key))
  }

  func testConcurrentLoginsReuseOneInstallationKey() async throws {
    let key = "test." + UUID().uuidString
    defer { try? Vault.save(key, nil) }
    let values = try await withThrowingTaskGroup(of: Data.self) { group in
      for _ in 0..<8 { group.addTask { try Vault.installationKey(key) } }
      var values = Set<Data>()
      for try await item in group { values.insert(item) }
      return values
    }
    XCTAssertEqual(values.count, 1)
    XCTAssertEqual(values.first?.count, 32)
    XCTAssertTrue(values.contains(try Vault.installationKey(key)))
  }

  func testHostPasswordBoundToBrokerTrustControllerAndMachine() throws {
    let url = try XCTUnwrap(URL(string: "https://example.invalid/v1"))
    func item(_ server: URL, _ ca: Data? = nil, _ controller: String = "a", _ target: String = "b",
      _ system: String = "macOS", transport: Data = Data(repeating: 1, count: 32),
      signing: Data = Data(repeating: 2, count: 32)) -> HostPassword? {
      HostPassword(server: server, ca: ca, controller: controller, target: target, platform: system,
        transportKey: transport, hostSigningKey: signing)
    }
    let expected = try XCTUnwrap(item(url))
    XCTAssertEqual(expected, item(url, nil, "a", "b", "Mac OS"))
    XCTAssertNotEqual(expected, item(url.appending(path: "different")))
    XCTAssertNotEqual(expected, item(url, Data([3])))
    XCTAssertNotEqual(expected, item(url, nil, "other"))
    XCTAssertNotEqual(expected, item(url, nil, "a", "other"))
    XCTAssertNotEqual(expected, item(url, nil, "a", "b", "Windows"))
    XCTAssertNotEqual(expected, item(url, transport: Data(repeating: 5, count: 32)))
    XCTAssertNotEqual(expected, item(url, signing: Data(repeating: 5, count: 32)))
    XCTAssertNil(item(url, transport: Data()))
    XCTAssertNil(item(url, signing: Data()))
    XCTAssertNotEqual(item(url, nil, "a|b", "c"), item(url, nil, "a", "b|c"))
    XCTAssertNil(item(url, nil, "", "b"))
    XCTAssertNil(item(url, nil, "a", ""))
    XCTAssertNil(item(url, nil, "a", "b", "Linux"))
  }

  func testProtectedHostPasswordMetadataAllowsVerification() throws {
    typealias Availability = HostPassword.Availability
    XCTAssertEqual(try Availability(status: errSecInteractionNotAllowed), .requiresAuthentication)
    XCTAssertEqual(try Availability(status: errSecItemNotFound), .missing)
    XCTAssertEqual(try Availability(status: errSecSuccess), .saved)
    XCTAssertThrowsError(try Availability(status: errSecMissingEntitlement))
  }

  @MainActor func testHostPasswordDenialNeverReachesSecretQuery() async throws {
    var verified = false
    var reads = 0
    func load() -> Data {
      reads += 1
      XCTAssertTrue(verified)
      return Data([7])
    }
    do {
      _ = try await HostPassword.afterAuthentication(verify: { false }, load: load)
      XCTFail("A refused verification must not return a value")
    } catch is Failure {}
    do {
      _ = try await HostPassword.afterAuthentication(verify: { throw LAError(.userCancel) }, load: load)
      XCTFail("A cancelled authentication must not return a value")
    } catch is CancellationError {}
    XCTAssertEqual(reads, 0)
    let value = try await HostPassword.afterAuthentication(verify: { verified = true; return true }, load: load)
    XCTAssertEqual(value, Data([7]))
    XCTAssertEqual(reads, 1)
  }

  @MainActor func testHostPasswordRequiresLocalPasscodeAndDoesNotReadAfterCancellation() async throws {
    let item = try XCTUnwrap(HostPassword(server: XCTUnwrap(URL(string: "https://example.invalid")),
      ca: nil, controller: UUID().uuidString, target: "test", platform: "Windows",
      transportKey: Data(repeating: 1, count: 32), hostSigningKey: Data(repeating: 2, count: 32)))
    defer { try? item.remove() }
    XCTAssertFalse(try item.contains())
    if LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) {
      try item.save("local-only-fixture")
      XCTAssertTrue(try item.contains())
      try item.save("replacement-local-only-fixture")
      XCTAssertTrue(try item.contains())
      // The simulator returns synthetic Keychain data without enforcing the
      // hardware ACL. Exercise that independent protection on devices only.
      #if !targetEnvironment(simulator)
      let context = LAContext()
      context.interactionNotAllowed = true
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.meetdesk.mobile.host-password.v1",
        kSecAttrAccount as String: item.key, kSecReturnData as String: true,
        kSecUseAuthenticationContext as String: context,
      ]
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      XCTAssertTrue([errSecInteractionNotAllowed, errSecAuthFailed].contains(status))
      XCTAssertNil(result)
      #endif
    } else {
      XCTAssertThrowsError(try item.save("local-only-fixture"))
      XCTAssertFalse(try item.contains())
    }
    let abortedSave = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await item.saveAfterAuthentication("not-saved", reason: "Cancelled") {
        XCTFail("Cancelled save must never authorize a keychain write")
      }
    }
    do {
      try await abortedSave.value
      XCTFail("Cancelled save must report cancellation")
    } catch is CancellationError {}
    let read = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await item.read(reason: "Cancelled") { XCTFail("Cancelled authorization") }
    }
    do {
      _ = try await read.value
      XCTFail("A cancelled request must never access the password")
    } catch is CancellationError {}
    try item.remove()
    XCTAssertFalse(try item.contains())
  }

  @MainActor func testKeychainCleanupRemovesOnlyExactLegacyWindowsEntries() throws {
    let service = UUID().uuidString
    let base = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
      as [String: Any]
    defer { SecItemDelete(base as CFDictionary) }
    let old = ["windows." + Files.digest("old-a"), "windows." + Files.digest("old-b")]
    let keep = ["login", "install", "windows.", old[0] + "a", old[1].uppercased(),
      "windows." + String(repeating: "X", count: 64), "windowsX" + Files.digest("old-a")]
    func query(_ name: String) -> [String: Any] {
      var item = base
      item[kSecAttrAccount as String] = name
      return item
    }
    for name in old + keep {
      var item = query(name)
      item[kSecValueData as String] = Data([0xff])
      XCTAssertEqual(SecItemAdd(item as CFDictionary, nil), errSecSuccess)
    }
    XCTAssertEqual(try HostPassword.removeLegacyPasswords(service: service), old.count)
    XCTAssertEqual(try HostPassword.removeLegacyPasswords(service: service), 0)
    for name in old + keep {
      XCTAssertEqual(SecItemCopyMatching(query(name) as CFDictionary, nil),
        old.contains(name) ? errSecItemNotFound : errSecSuccess)
    }
  }

  func testTerminalVerificationRejectsDuplicateOrForeignChallenge() throws {
    var first = TerminalVerification(), other = TerminalVerification()
    XCTAssertFalse(other.offer(platform: "Linux"))
    XCTAssertThrowsError(try first.challenge("Windows"))
    XCTAssertTrue(first.offer(platform: "windows"))
    XCTAssertFalse(first.offer(platform: "macOS"))
    XCTAssertThrowsError(try first.challenge("macOS"))
    XCTAssertThrowsError(try first.challenge("windows"))
    try first.challenge("Windows")
    XCTAssertTrue(first.waiting)
    XCTAssertThrowsError(try first.challenge("Windows"))
    XCTAssertThrowsError(try other.reply(Data("test".utf8), save: true))
    XCTAssertThrowsError(try first.complete(platform: "Windows"))
    XCTAssertFalse(first.waiting)
    XCTAssertThrowsError(try first.reply(Data("test".utf8), save: true))
    XCTAssertNil(try other.complete(platform: "Linux"))
  }

  func testTerminalPasswordRequiresSuccessfulLoginAndExplicitSave() throws {
    let bytes = Data(" 密碼 ".utf8)
    for save in [true, false] {
      var check = TerminalVerification()
      XCTAssertTrue(check.offer(platform: "macOS"))
      try check.challenge("macOS")
      let message = try check.reply(bytes, save: save)
      let decoded = try Hbb_Message(serializedBytes: message.serializedData())
      guard case .meetdeskTerminalPassword(let value) = decoded.misc.union else {
        return XCTFail("Response must use the dedicated credential field")
      }
      XCTAssertEqual(value, bytes)
      XCTAssertFalse(check.waiting)
      XCTAssertThrowsError(try check.reply(bytes, save: true))
      XCTAssertEqual(try check.complete(platform: "Mac OS"), save ? bytes : nil)
      XCTAssertNil(try check.complete(platform: "macOS"))
    }
    var failed = TerminalVerification()
    XCTAssertTrue(failed.offer(platform: "windows"))
    try failed.challenge("Windows")
    _ = try failed.reply(bytes, save: true)
    XCTAssertThrowsError(try failed.complete(platform: "macOS"))
    XCTAssertNil(try failed.complete(platform: "Windows"))
    XCTAssertTrue(failed.offer(platform: "Windows"))
    XCTAssertNil(try failed.complete(platform: "Windows"))
  }

  func testTerminalPasswordLimitsAndExplicitCancellation() throws {
    var check = TerminalVerification()
    XCTAssertTrue(check.offer(platform: "Windows"))
    try check.challenge("Windows")
    XCTAssertTrue(HostPassword.valid(String(repeating: "é", count: 512)))
    for invalid in ["\0", "a\n", "\r", "x\ty", String(repeating: "é", count: 513)] {
      XCTAssertThrowsError(try check.reply(Data(invalid.utf8), save: false))
    }
    XCTAssertThrowsError(try check.reply(Data([0xff]), save: false))
    let message = try check.reply(Data(), save: true)
    let decoded = try Hbb_Message(serializedBytes: message.serializedData())
    guard case .meetdeskTerminalPassword(let bytes) = decoded.misc.union else {
      return XCTFail("Cancellation must explicitly send the empty credential field")
    }
    XCTAssertTrue(bytes.isEmpty)
    XCTAssertThrowsError(try check.complete(platform: "Windows"))
  }

  @MainActor func testHostPasswordRequiresEncryptedAuthorizedSession() async throws {
    let device = Device(id: UUID().uuidString, name: "Fixture", platform: "macOS", arch: "arm64",
      online: true, sharing: true)
    for mode in Mode.allCases {
      let s = Session(try Account("https://localhost", ca: nil), device, mode, false)
      defer { s.finish() }
      XCTAssertTrue(s.terminalVerification.offer(platform: "macOS"))
      do {
        try await s.handle(.with { $0.misc.meetdeskTerminalChallenge = "macOS" })
        XCTFail("Challenge accepted without authorized terminal transport")
      } catch is Failure {}
      XCTAssertFalse(s.terminalVerification.waiting)
      s.useSavedPassword()
      XCTAssertFalse(s.verifyingPassword)
      XCTAssertNil(s.passwordTask)
      XCTAssertNil(s.hostPassword)
      s.peer.platform = "Mac OS"
      s.peer.version = "1.5.1"
      XCTAssertEqual(s.canUnlock, mode == .control)
      s.peer.platform = "Windows"
      XCTAssertFalse(s.canUnlock)
    }
  }

  @MainActor func testUnauthenticatedSessionNeverUsesLegacyWindowsPassword() async throws {
    let device = Device(id: UUID().uuidString, name: "Fixture", platform: "windows", arch: "x64",
      online: true, sharing: true)
    let s = Session(try Account("https://localhost", ca: nil), device, .control, false)
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    s.writer = gate
    let legacyKey = "windows." + Files.digest("https://localhost/v1||" + device.id)
    defer { s.finish(); gate.cancel(); try? Vault.save(legacyKey, nil) }
    try Vault.save(legacyKey, Data([0xff]))
    try await s.handle(.with {
      $0.loginResponse.peerInfo.platform = "Windows"
      $0.loginResponse.peerInfo.version = "1.5.1"
      $0.loginResponse.peerInfo.meetdeskLogonScreen = true
      $0.loginResponse.peerInfo.displays = [.with { $0.width = 128; $0.height = 96 }]
    })
    XCTAssertTrue(s.ready && !s.closed)
    XCTAssertFalse(s.verifyingPassword)
    XCTAssertTrue(s.hostControls.notice.isEmpty)
    XCTAssertTrue(try Vault.contains(legacyKey))
    XCTAssertTrue(s.peer.meetdeskLogonScreen)
    XCTAssertFalse(s.showsDesktopUnlock)
    s.verifyingPassword = true
    let unlocked = Hbb_Message.with { $0.misc.meetdeskLogonScreen = false }
    try await s.handle(Hbb_Message(serializedBytes: unlocked.serializedData()))
    XCTAssertFalse(s.peer.meetdeskLogonScreen)
    XCTAssertFalse(s.verifyingPassword)
    try await s.handle(.with { $0.misc.meetdeskLogonScreen = true })
    XCTAssertTrue(s.peer.meetdeskLogonScreen)
    XCTAssertFalse(s.verifyingPassword)
    XCTAssertFalse(s.showsDesktopUnlock)
  }

  func testLoginScannerAcceptsOnlyMeetDeskChallenges() {
    let code = String(repeating: "A", count: 41) + "_-"
    XCTAssertEqual(LoginScanner.challenge("meetdesk:login:" + code), code)
    XCTAssertNil(LoginScanner.challenge("https://example.invalid/" + code))
    XCTAssertNil(LoginScanner.challenge("meetdesk:login:" + code + "x"))
    XCTAssertNil(LoginScanner.challenge("meetdesk:login:" + code.dropLast() + "/"))
  }

  func testSavedLoginMatchesExactBrokerIdentity() throws {
    let saved = Login(server: "https://example.invalid/café", user: "café", deviceId: "id", refreshToken: "fixture")
    let data = try JSONEncoder().encode(saved)
    var form = saved.withoutPassword
    form.user = "cafe\u{301}"
    XCTAssertEqual(form.user, saved.user)
    XCTAssertThrowsError(try form.savedAttempt(data))
    form = saved.withoutPassword
    form.server = "https://example.invalid/cafe\u{301}"
    XCTAssertEqual(form.server, saved.server)
    XCTAssertThrowsError(try form.savedAttempt(data))
  }

  func testLoginRetryBoundToSavedServerAccountAndCertificate() throws {
    let saved = Login(
      server: "  https://example.invalid/base/// ", user: "  demo  ",
      ca: Data([1, 2]), deviceId: "id", refreshToken: "secret")
    let data = try JSONEncoder().encode(saved)
    let form = saved.withoutPassword.normalized
    XCTAssertEqual(form.server, "https://example.invalid/base")
    XCTAssertEqual(form.user, "demo")
    XCTAssertTrue(form.password.isEmpty)
    XCTAssertEqual(try form.savedAttempt(data).refreshToken, "secret")
    var changed = form
    changed.server += "2"
    XCTAssertThrowsError(try changed.savedAttempt(data))
    changed = form
    changed.ca = nil
    XCTAssertThrowsError(try changed.savedAttempt(data))
    changed = form
    changed.user = "other"
    XCTAssertThrowsError(try changed.savedAttempt(data))
    changed = form
    changed.password = "manual"
    XCTAssertThrowsError(try changed.savedAttempt(data))
    XCTAssertThrowsError(try form.savedAttempt(nil))
    XCTAssertThrowsError(try form.savedAttempt(Data([0])))
    XCTAssertThrowsError(try form.savedAttempt(JSONEncoder().encode(form)))
  }
  func testRefreshTokenAndFailedWriteCleanup() throws {
    let login = Login(
      server: "https://example.invalid", user: "fixture", password: "temporary", ca: Data([4]), deviceId: "id", refreshToken: "secret")
    var stored: Data?
    try login.persist(remember: true) { stored = $0 }
    let restored = try login.withoutPassword.savedAttempt(stored)
    XCTAssertTrue(restored.password.isEmpty)
    XCTAssertEqual(restored.refreshToken, "secret")
    XCTAssertThrowsError(try login.withoutPassword.savedAttempt(JSONEncoder().encode(login)))
    try login.persist(remember: false) { stored = $0 }
    XCTAssertEqual(
      try JSONDecoder().decode(Login.self, from: XCTUnwrap(stored)), login.withoutPassword)
    try login.persist(remember: true) { stored = $0 }
    XCTAssertThrowsError(
      try login.persist(remember: false) { value in
        if value != nil { throw CocoaError(.fileWriteNoPermission) }
        stored = value
      })
    XCTAssertNil(stored)
    XCTAssertThrowsError(
      try login.persist(remember: true) { _ in throw CocoaError(.fileWriteUnknown) })
  }
}

extension ClientTests {
  func testDeviceDetailMeasurementsAndNameRules() {
    let narrow = DeviceLayout(CGSize(width: 390, height: 844))
    XCTAssertFalse(narrow.wide)
    XCTAssertEqual(narrow.cover.width, 354)
    XCTAssertEqual(narrow.cover.height, 354 * 9 / 16)
    let wide = DeviceLayout(CGSize(width: 596, height: 350))
    XCTAssertTrue(wide.wide)
    XCTAssertEqual(wide.cover.width, 274)
    XCTAssertEqual(wide.cover.height, 274 * 9 / 16)
    XCTAssertEqual(DeviceLayout(CGSize(width: 1100, height: 360)).cover.height, 180)
    XCTAssertEqual(DeviceLayout.columns(width: 224, label: 52), 4)
    XCTAssertEqual(DeviceLayout.columns(width: 223, label: 52), 2)
    XCTAssertEqual(DeviceLayout.columns(width: 111, label: 52), 1)
    XCTAssertFalse(DeviceLayout.validName("  "))
    XCTAssertFalse(DeviceLayout.validName("a\tb"))
    XCTAssertTrue(DeviceLayout.validName(String(repeating: "中", count: 64)))
    XCTAssertFalse(DeviceLayout.validName(String(repeating: "e\u{301}", count: 33)))
  }

  func testToolEscapeClosesOnlyTheCurrentLevel() {
    var moving: Tool? = .tunnel
    var draft = Tool.allCases
    XCTAssertTrue(Tool.move(.tunnel, to: 2, in: &draft))
    XCTAssertTrue(Tool.cancelEdit(moving: &moving, draft: &draft))
    XCTAssertNil(moving)
    XCTAssertEqual(draft[2], .tunnel)
    XCTAssertTrue(Tool.cancelEdit(moving: &moving, draft: &draft))
    XCTAssertTrue(draft.isEmpty)
    XCTAssertFalse(Tool.cancelEdit(moving: &moving, draft: &draft))
  }

  func testToolMovesAcrossShortcutBoundary() {
    var order = Tool.order("files,unknown,view,files")
    XCTAssertEqual(order, Tool.allCases)
    XCTAssertFalse(Tool.move(.files, to: -1, in: &order))
    XCTAssertFalse(Tool.move(.files, to: order.count, in: &order))
    XCTAssertTrue(Tool.move(.tunnel, to: 2, in: &order))
    XCTAssertEqual(Array(order.prefix(3)), [.files, .view, .tunnel])
    XCTAssertEqual(Tool.position(2), "第 3 位 · 设备详情")
    XCTAssertEqual(Tool.position(3), "第 4 位 · 更多工具")
    XCTAssertEqual(Tool.order(order.map(\.id).joined(separator: ",")), order)
    XCTAssertTrue(Tool.move(.tunnel, to: 3, in: &order))
    XCTAssertEqual(order, Tool.allCases)
  }

  private func wallpaper(_ width: Int, type: UTType = .jpeg) throws -> (Data, String) {
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: width, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.fill(CGRect(x: 0, y: 0, width: width, height: 16))
    let image = try XCTUnwrap(context.makeImage())
    let data = NSMutableData()
    let output = try XCTUnwrap(
      CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(output, image, nil)
    XCTAssertTrue(CGImageDestinationFinalize(output))
    let bytes = data as Data
    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    return (bytes.base64EncodedData(), digest)
  }

  func testWallpaperChecksVersionFormatAndDimensions() throws {
    let (good, hash) = try wallpaper(640)
    XCTAssertEqual(WallpaperStore.decode(good, version: hash)?.width, 640)
    XCTAssertNil(WallpaperStore.decode(good, version: String(repeating: "f", count: 64)))
    let (png, pngHash) = try wallpaper(16, type: .png)
    XCTAssertNil(WallpaperStore.decode(png, version: pngHash))
    let (large, largeHash) = try wallpaper(641)
    XCTAssertNil(WallpaperStore.decode(large, version: largeHash))
  }

  func testWallpaperBurstLeavesRoomForSessionRequests() async throws {
    actor Downloads {
      var active = 0
      var peak = 0
      var requested = Set<String>()
      func fetch(_ id: String, bytes: Data, gate: AsyncStream<Void>) async -> Data {
        requested.insert(id)
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        for await _ in gate { break }
        return bytes
      }
    }
    let store = WallpaperStore()
    let downloads = Downloads()
    let (gate, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    var cards = [Task<CGImage?, Never>]()
    for index in 0..<8 {
      let (bytes, version) = try wallpaper(32 + index)
      let id = "device-\(index)"
      cards.append(Task {
        await store.image(.init(device: id, version: version)) {
          await downloads.fetch(id, bytes: bytes, gate: gate)
        }
      })
      if index == 1 {
        for _ in 0..<100 where await downloads.active < 2 {
          try await Task.sleep(for: .milliseconds(5))
        }
      }
    }
    try await Task.sleep(for: .milliseconds(100))
    cards[3].cancel()
    cards[6].cancel()
    release.finish()
    for (index, card) in cards.enumerated() {
      let result = await card.value
      XCTAssertEqual(result?.width, [3, 6].contains(index) ? nil : 32 + index)
    }
    let peak = await downloads.peak
    let requested = await downloads.requested
    XCTAssertEqual(peak, 2)
    XCTAssertEqual(requested, Set([0, 1, 2, 4, 5, 7].map { "device-\($0)" }))
  }

  func testWallpaperCardsShareAnInflightDigestAndLeaveRoomForAnotherImage() async throws {
    actor Requests {
      var ids = [String]()
      func record(_ id: String) { ids.append(id) }
    }
    let store = WallpaperStore()
    let requests = Requests()
    let (data, digest) = try wallpaper(32)
    let (different, otherDigest) = try wallpaper(48)
    let (gate, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let first = Task {
      await store.image(.init(device: "first", version: digest)) {
        await requests.record("first")
        for await _ in gate { break }
        return data
      }
    }
    for _ in 0..<100 where await requests.ids.isEmpty {
      try await Task.sleep(for: .milliseconds(5))
    }
    let duplicate = Task {
      await store.image(.init(device: "second", version: digest)) {
        await requests.record("second")
        return data
      }
    }
    let distinct = await store.image(.init(device: "third", version: otherDigest)) {
      await requests.record("third")
      return different
    }
    XCTAssertEqual(distinct?.width, 48)
    try await Task.sleep(for: .milliseconds(50))
    release.finish()
    let original = await first.value
    let copy = await duplicate.value
    XCTAssertEqual(original?.width, 32)
    XCTAssertTrue(original === copy)
    let ids = await requests.ids
    XCTAssertEqual(ids, ["first", "third"])
  }

  func testWallpaperFailureDoesNotBlockAnotherDeviceWithTheSameDigest() async throws {
    let store = WallpaperStore()
    let (data, digest) = try wallpaper(32)
    let (gate, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let fetching = expectation(description: "first device fetch")
    let first = Task {
      await store.image(.init(device: "first", version: digest)) {
        fetching.fulfill()
        for await _ in gate { break }
        throw URLError(.resourceUnavailable)
      }
    }
    await fulfillment(of: [fetching], timeout: 2)
    let second = Task {
      await store.image(.init(device: "second", version: digest)) { data }
    }
    try await Task.sleep(for: .milliseconds(50))
    first.cancel()
    release.finish()
    let failed = await first.value
    let recovered = await second.value
    XCTAssertNil(failed)
    XCTAssertEqual(recovered?.width, 32)
  }

  func testWallpaperRetryDeduplicationAndAccountIsolation() async throws {
    actor Counter {
      var count = 0
      func next() -> Int {
        count += 1
        return count
      }
    }
    let (bytes, hash) = try wallpaper(32)
    let key = WallpaperStore.Key(device: "a", version: hash)
    let store = WallpaperStore()
    let counter = Counter()
    let fetch: @Sendable () async throws -> Data = {
      let number = await counter.next()
      try await Task.sleep(for: .milliseconds(25))
      if number == 1 { throw URLError(.networkConnectionLost) }
      return bytes
    }
    async let card = store.image(key, fetch: fetch)
    async let detail = store.image(key, fetch: fetch)
    let images = await [card, detail]
    XCTAssertEqual(images.compactMap { $0?.width }, [32, 32])
    let calls = await counter.count
    XCTAssertEqual(calls, 2)
    _ = await store.image(.init(device: "b", version: hash), fetch: fetch)
    let cachedCalls = await counter.count
    XCTAssertEqual(cachedCalls, 2)
    _ = await WallpaperStore().image(key, fetch: fetch)
    let total = await counter.count
    XCTAssertEqual(total, 3)
  }
}

extension ClientTests {
  @MainActor func testCancelledAuthorizationReleasesLateGrantBeforeRetry() async throws {
    let pool = SessionGrants()
    let key = SessionGrants.Key(target: "desk", mode: "control")
    let grant = Grant(id: "first", target: "desk", controller: "mobile", secret: "fixture")
    let (stream, gate) = AsyncStream<Void>.makeStream()
    let (releasing, allowDelete) = AsyncStream<Void>.makeStream()
    var events = [String]()
    let initial = pool.request(
      key,
      create: {
        events.append("started")
        for await _ in stream { break }
        events.append("granted")
        return grant
      },
      revoke: { value in
        events.append("delete " + value.id)
        for await _ in releasing { break }
        events.append("deleted")
      })
    initial.finish()
    initial.finish()
    let retry = pool.request(
      key,
      create: {
        events.append("retry")
        return grant
      }, revoke: { _ in })
    let view = pool.request(
      .init(target: "desk", mode: "view"), create: { grant }, revoke: { _ in })
    let another = pool.request(
      .init(target: "other", mode: "control"), create: { grant }, revoke: { _ in })
    _ = try await view.result.value
    _ = try await another.result.value
    XCTAssertFalse(events.contains("retry"))
    view.finish()
    another.finish()
    gate.finish()
    _ = try await initial.result.value
    XCTAssertFalse(events.contains("retry"))
    allowDelete.finish()
    _ = try await retry.result.value
    XCTAssertEqual(events, ["started", "granted", "delete first", "deleted", "retry"])
    retry.finish()
  }

  @MainActor func testFailedGrantDoesNotRevokeOrBlockNextAttempt() async throws {
    let pool = SessionGrants()
    let key = SessionGrants.Key(target: "desk", mode: "terminal")
    var deletes = 0
    let failed = pool.request(
      key, create: { throw URLError(.notConnectedToInternet) }, revoke: { _ in deletes += 1 })
    failed.finish()
    let next = pool.request(
      key, create: { Grant(id: "retry", target: "desk", controller: "mobile", secret: "fixture") },
      revoke: { _ in })
    let grant = try await next.result.value
    XCTAssertEqual(grant.id, "retry")
    XCTAssertEqual(deletes, 0)
    next.finish()
  }
}

extension ClientTests {
  func testAndroidBitrateInputPrecisionAndUsage() {
    for (input, expected): (String, Int32) in [
      (".5", 500), ("0,501", 501), ("150.001", 150001), ("500", 500000), (" 12.010 ", 12010),
    ] {
      XCTAssertEqual(VideoRate.parse(input), expected)
      XCTAssertEqual(VideoRate.parse(VideoRate.input(expected)), expected)
    }
    for value in [
      "", ".", "0", "-1", "0.499", "500.001", "1e2", "0.5001", "1.", "12,3.4", "NaN", "1 0", "1000",
    ] {
      XCTAssertNil(VideoRate.parse(value), value)
    }
    XCTAssertEqual(VideoRate.format(8000), "8 Mbps")
    XCTAssertEqual(VideoRate.format(150001), "150001 kbps")
    XCTAssertEqual(VideoRate.usage(14000), "约 6.30 GB/小时")
    XCTAssertEqual(VideoRate.measured(0), "0 kbps")
    XCTAssertEqual(VideoRate.measured(0.004), "<1 kbps")
    XCTAssertEqual(VideoRate.measured(42), "42 kbps")
    XCTAssertEqual(VideoRate.measured(1000), "1.0 Mbps")
    XCTAssertEqual(VideoRate.measured(35500), "35.5 Mbps")
  }
  func testAndroidStreamBudgetAndSize() {
    var screen = Hbb_DisplayInfo()
    func plan(_ id: Int, lan: Bool = true, custom: Int32 = 0) -> VideoPlan {
      VideoPlan(preset: Preset.get(id), screen: screen, lan: lan, custom: custom)
    }
    XCTAssertEqual(plan(60).target, 14000)
    screen.width = 2560
    screen.height = 1440
    for (id, kbps) in [(10, 500), (15, 500), (20, 1000), (30, 16000), (60, 35000), (120, 49000)] {
      XCTAssertEqual(plan(id).target, Int32(kbps))
    }
    XCTAssertEqual(plan(10).width, 1920)
    XCTAssertEqual(plan(15).width, 640)
    XCTAssertEqual(plan(20).height, 540)
    XCTAssertEqual(plan(20, lan: false).target, 1000)
    XCTAssertEqual(plan(30, lan: false).target, 8000)
    XCTAssertEqual(plan(120, lan: false).target, 14000)
    XCTAssertEqual(plan(120, custom: 12345).target, 12345)
    screen.width = 7680
    screen.height = 4320
    XCTAssertEqual(plan(240).target, 150000)
    XCTAssertEqual(plan(240).width, 3840)
    XCTAssertEqual(plan(240).height, 2160)
    screen.height = 1600
    XCTAssertEqual(plan(60).width, 4096)
    XCTAssertEqual(plan(60).height % 2, 0)
  }
  func testAndroidPhysicalFrameRateLimitsAndLabels() {
    let follow = Preset.get(0)
    for (refresh, expected): (UInt32, Int32) in [
      (165, 165), (90, 90), (360, 240), (0, 60), (4, 60),
    ] {
      XCTAssertEqual(follow.frames(refresh: refresh, limit: 0), expected)
    }
    XCTAssertEqual(follow.frames(refresh: 60, limit: 120), 120)
    XCTAssertEqual(Preset.get(180).frames(refresh: 90, limit: 0), 180)
    let screen = Hbb_DisplayInfo.with {
      $0.width = 1920
      $0.height = 1080
      $0.meetdeskPhysicalFpsLimit = 120
    }
    let preset = Preset.get(240)
    let plan = VideoPlan(preset: preset, screen: screen, lan: false, custom: 0)
    XCTAssertEqual(plan.fps, 120)
    XCTAssertTrue(plan.choice(preset, screen: screen, streaming: true).contains("主机限 120 FPS"))
    XCTAssertTrue(plan.choice(preset, screen: screen, streaming: false).contains("生效 120 FPS"))
  }
}

extension ClientTests {
  func testStreamSequenceIgnoresLateAndDuplicateFrames() {
    var sequence = StreamSequence()
    for number: Int32 in [-4, -3, 0, -1, 0, 1] { sequence.record(number, host: 0, assembly: -1) }
    XCTAssertEqual(
      sequence.summary, "本次串流 · 收到 4 帧 · 解码前帧号缺口 2 帧\n最近 4 帧均值 · 主机处理 暂无数据 · 手机组帧 暂无数据")
    var wrap = StreamSequence()
    wrap.record(.max, host: 0, assembly: 0)
    wrap.record(.min, host: 0, assembly: 0)
    wrap.record(.max, host: 0, assembly: 0)
    XCTAssertEqual(wrap.received, 2)
    XCTAssertEqual(wrap.missing, 0)
  }
  func testStreamSequenceRecentTiming() {
    var sequence = StreamSequence()
    sequence.record(1, host: 900, assembly: 90000)
    for number in 2...59 { sequence.record(Int32(number), host: 0, assembly: -1) }
    sequence.record(60, host: 12, assembly: 0)
    sequence.record(60, host: 900, assembly: 90000)
    sequence.record(61, host: 24, assembly: 3000)
    XCTAssertEqual(
      sequence.summary, "本次串流 · 收到 61 帧 · 解码前帧号缺口 0 帧\n最近 60 帧均值 · 主机处理 1.8 ms · 手机组帧 1.5 ms")
  }
  func testStreamRequestsFirstPictureBeforeWarmResumeExpires() {
    var watch = StreamWatchdog()
    XCTAssertEqual(watch.check(decoded: 0, now: 0), .wait)
    XCTAssertEqual(watch.check(decoded: 0, now: 1.99), .wait)
    XCTAssertEqual(watch.check(decoded: 0, now: 2), .keyFrame)
    XCTAssertEqual(watch.check(decoded: 0, now: 7.99), .wait)
    XCTAssertEqual(watch.check(decoded: 0, now: 8), .fallback)
  }
  func testRecoveryReadoutCountsInterruptionsOnceAndExcludesStartup() {
    var watch = StreamWatchdog()
    XCTAssertEqual(watch.check(decoded: 0, now: 0), .wait)
    XCTAssertEqual(watch.check(decoded: 0, now: 2), .keyFrame)
    XCTAssertEqual(watch.summary(decoded: 1), "")
    XCTAssertEqual(watch.check(decoded: 1, now: 3), .wait)
    XCTAssertEqual(watch.summary(decoded: 1), "")
    XCTAssertEqual(watch.check(decoded: 1, now: 5), .keyFrame)
    XCTAssertEqual(watch.summary(decoded: 1), "画面中断 · 已请求关键帧")
    XCTAssertEqual(watch.check(decoded: 1, now: 9), .keyFrame)
    XCTAssertEqual(watch.summary(decoded: 1), "画面中断 · 已再次请求关键帧")
    XCTAssertEqual(watch.summary(decoded: 2), "画面已恢复 · 本次串流共恢复 1 次")
    XCTAssertEqual(watch.check(decoded: 3, now: 10), .wait)
    XCTAssertEqual(watch.summary(decoded: 3), "画面已恢复 · 本次串流共恢复 1 次")
    XCTAssertEqual(watch.check(decoded: 3, now: 12), .keyFrame)
    XCTAssertEqual(watch.summary(decoded: 4), "画面已恢复 · 本次串流共恢复 2 次")
  }
  func testStreamRecoveryRestartsDeadlineOnlyOnProgress() {
    var watch = StreamWatchdog()
    XCTAssertEqual(watch.check(decoded: 0, now: 0), .wait)
    XCTAssertEqual(watch.check(decoded: 0, now: 1.99), .wait)
    XCTAssertEqual(watch.check(decoded: 0, now: 2), .keyFrame)
    XCTAssertEqual(watch.check(decoded: 0, now: 7), .wait)
    XCTAssertEqual(watch.check(decoded: 2, now: 8), .wait)
    XCTAssertEqual(watch.check(decoded: 2, now: 9.99), .wait)
    XCTAssertEqual(watch.check(decoded: 2, now: 10), .keyFrame)
    XCTAssertEqual(watch.check(decoded: 2, now: 13.99), .wait)
    XCTAssertEqual(watch.check(decoded: 2, now: 14), .keyFrame)
    XCTAssertEqual(watch.check(decoded: 2, now: 19.99), .wait)
    XCTAssertEqual(watch.check(decoded: 2, now: 20), .fallback)
    XCTAssertTrue(StreamWatchdog.reason(-101).contains("完整视频帧"))
    XCTAssertTrue(StreamWatchdog.reason(-104).contains("转换失败"))
    XCTAssertTrue(StreamWatchdog.reason(-999).contains("-999"))
  }
}

extension ClientTests {
  func testDirectoryOrderingAndDownloadOrder() {
    func file(_ name: String, _ size: UInt64, _ time: UInt64) -> Hbb_FileEntry {
      .with {
        $0.name = name
        $0.entryType = .file
        $0.size = size
        $0.modifiedTime = time
      }
    }
    let entries: [Hbb_FileEntry] = [
      file("b2", 4, 1), file("b10", 4, 2), file("A", 1, 1),
      .with {
        $0.name = "Z"; $0.entryType = .dir
      },
    ]
    XCTAssertEqual(FileOrder.ascending.sorted(entries).map(\.name), ["Z", "A", "b10", "b2"])
    XCTAssertEqual(FileOrder.descending.sorted(entries).map(\.name), ["Z", "b2", "b10", "A"])
    XCTAssertEqual(FileOrder.recent.sorted(entries).map(\.name), ["Z", "b10", "A", "b2"])
    let sorted = FileOrder.largest.sorted(entries)
    XCTAssertEqual(sorted.map(\.name), ["Z", "b10", "b2", "A"])
    let list = DownloadSelection(
      entries: sorted, selected: ["Z", "b2", "A", "b10"], query: " b ", selectedOnly: false)
    XCTAssertEqual(list.visible.map(\.name), ["b10", "b2"])
    XCTAssertEqual(list.checked.map(\.name), ["b10", "b2", "A"])
    XCTAssertEqual(list.bytes, 9)
  }

  func testDriveOnlyOpensAtRoot() {
    var drive = Hbb_FileEntry()
    drive.entryType = .dirDrive
    drive.name = "D:"
    XCTAssertTrue(drive.isDirectory)
    XCTAssertFalse(drive.canManage)
    XCTAssertFalse(DownloadSelection.eligible(drive))
    XCTAssertEqual(drive.browsePath(in: "/", separator: "\\"), "D:\\")
    drive.name = "D:\\"
    XCTAssertEqual(drive.browsePath(in: "/", separator: "\\"), "D:\\")
    drive.entryType = .dir
    drive.name = "Projects"
    XCTAssertTrue(drive.canManage)
    XCTAssertEqual(drive.browsePath(in: "D:\\", separator: "\\"), "D:\\Projects")
    XCTAssertEqual(drive.browsePath(in: "/home", separator: "/"), "/home/Projects")
  }

  @MainActor func testRefreshDropsMissingSelection() throws {
    let files = Files()
    files.directory.path = "/tmp"
    files.selected = ["a", "b", "c"]
    try files.receiveDirectory(
      .with {
        $0.path = "/tmp"
        $0.entries = [
          .with {
            $0.name = "a"; $0.entryType = .file
          },
          .with {
            $0.name = "b"; $0.entryType = .dir
          },
        ]
      })
    XCTAssertEqual(files.selected, ["a"])
  }
}

extension ClientTests {
  func testFileMetadataOmitsInvalidDatesAndDirectorySizes() {
    var e = Hbb_FileEntry()
    e.entryType = .dirLink
    e.size = 42
    e.isHidden = true
    XCTAssertEqual(e.metadata(path: "/a"), "电脑路径 · /a\n类型 · 文件夹链接\n属性 · 隐藏")
    e.entryType = .fileLink
    e.modifiedTime = .max
    XCTAssertEqual(e.metadata(path: "/a"), "电脑路径 · /a\n类型 · 文件链接\n属性 · 隐藏\n大小 · 42 字节")
    e.modifiedTime = 1_700_000_000
    XCTAssertTrue(e.metadata(path: "/a").contains("修改时间 · "))
  }
}

extension XCTestCase {
  // Block only this transfer's UUID directory, leaving the user's Downloads intact.
  @MainActor func blockDownloadFolder(_ files: Files) throws -> URL {
    let temp = try XCTUnwrap(files.temp)
    let root = URL.documentsDirectory.appending(path: "Downloads")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let blocker = root.appending(component: temp.deletingLastPathComponent().lastPathComponent)
    try Data("existing".utf8).write(to: blocker, options: .withoutOverwriting)
    return blocker
  }
}

extension ClientTests {
  @MainActor func testCompletedDownloadCanBeSavedOfflineWithoutRetransmission() async throws {
    let f = Files()
    f.directory.path = "/original"
    let bytes = Data([3, 0, 255])
    f.download(.with { $0.name = "report.txt"; $0.size = 3; $0.entryType = .file })
    let id = f.job
    let temp = try XCTUnwrap(f.temp)
    let blocker = try blockDownloadFolder(f)
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer {
      f.cancel()
      try? FileManager.default.removeItem(at: blocker)
      try? FileManager.default.removeItem(at: folder)
    }
    try f.handle(.with { $0.fileResponse.block.id = id; $0.fileResponse.block.data = bytes })
    try f.handle(.with { $0.fileResponse.done.id = id })
    XCTAssertTrue(f.needsSaveLocation)
    XCTAssertEqual(f.directoryTransferTitle, "等待保存 · 查看传输")
    XCTAssertEqual(f.queueTitle, "等待保存")
    XCTAssertEqual(f.receivedCount, 0)
    XCTAssertTrue(f.history.isEmpty)
    f.pauseQueue()
    XCTAssertFalse(f.paused)
    try f.handle(.with { $0.fileResponse.done.id = id })
    try f.handle(.with { $0.fileResponse.error.id = id; $0.fileResponse.error.error = "late" })
    try f.handle(.with { $0.fileResponse.block.id = id; $0.fileResponse.block.data = bytes })
    f.interrupt()
    XCTAssertTrue(f.recoveryGroups.isEmpty)
    f.directory.path = "/elsewhere"
    let before = f.notice
    f.finishSavePicker(.failure(CocoaError(.userCancelled)), job: id)
    f.finishSavePicker(.failure(Failure("late")), job: id - 1)
    XCTAssertEqual(f.notice, before)
    f.finishSavePicker(.failure(CocoaError(.fileReadNoPermission)), job: id)
    XCTAssertEqual(f.notice, "目录访问权限已失效")
    XCTAssertTrue(f.needsSaveLocation)
    XCTAssertEqual(try Data(contentsOf: temp), bytes)
    f.finishSavePicker(.success(blocker), job: id)
    XCTAssertEqual(f.queueTitle, "正在保存")
    for _ in 0..<200 where f.saving { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertFalse(f.saving)
    XCTAssertTrue(f.needsSaveLocation)
    XCTAssertTrue(f.notice.contains("保存失败"))
    XCTAssertEqual(try Data(contentsOf: temp), bytes)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let existing = folder.appending(path: "report.txt")
    try Data([42]).write(to: existing)
    f.savePending(in: folder, job: id)
    f.savePending(in: folder, job: id)
    for _ in 0..<200 where f.saving { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertFalse(f.needsSaveLocation)
    XCTAssertFalse(f.busy)
    XCTAssertEqual(f.job, id)
    XCTAssertEqual(f.receivedCount, 1)
    XCTAssertTrue(f.failures.isEmpty)
    XCTAssertEqual(f.history.count, 1)
    XCTAssertEqual(f.history.first?.path, "/original")
    XCTAssertEqual(f.history.first?.name, "report (1).txt")
    XCTAssertEqual(try Data(contentsOf: existing), Data([42]))
    XCTAssertEqual(try Data(contentsOf: folder.appending(path: "report (1).txt")), bytes)
    XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
  }

  @MainActor func testDiscardPendingSaveIgnoresOldPickerAndClearsFile() throws {
    let f = Files()
    let entry = Hbb_FileEntry.with { $0.name = "empty"; $0.entryType = .file }
    for _ in 0..<2 {
      f.download(entry)
      let temp = try XCTUnwrap(f.temp)
      let blocker = try blockDownloadFolder(f)
      defer { try? FileManager.default.removeItem(at: blocker) }
      try f.handle(.with { $0.fileResponse.done.id = f.job })
      f.discardPending(job: f.job - 1)
      f.savePending(in: blocker, job: f.job - 1)
      XCTAssertFalse(f.saving)
      XCTAssertTrue(f.needsSaveLocation)
      f.discardPending(job: f.job)
      XCTAssertFalse(f.needsSaveLocation)
      XCTAssertEqual(f.pendingCount, 0)
      XCTAssertTrue(f.history.isEmpty)
      XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
      XCTAssertEqual(try Data(contentsOf: blocker), Data("existing".utf8))
    }
  }

  @MainActor func testSaveAsKeepsRenamedLocalCopyThroughPauseRetryAndDisconnect() async throws {
    let owner = try padSession(.files)
    owner.ready = true
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    owner.writer = gate
    let f = owner.files
    f.owner = owner
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer {
      gate.cancel()
      f.cancel()
      owner.finish()
      try? FileManager.default.removeItem(at: folder)
    }
    let blocker = folder.appending(path: "not-a-directory")
    try Data([42]).write(to: blocker)
    let entry = Hbb_FileEntry.with { $0.name = "source.txt"; $0.entryType = .file; $0.size = 3 }
    f.directory.path = "/source"
    f.enqueueDownloads([entry], to: DownloadTarget(folder: blocker, rename: "local.txt"))
    f.pauseQueue()
    f.pauseQueue()
    try f.handle(.with { $0.fileResponse.error.id = f.job; $0.fileResponse.error.error = "retry" })
    f.directory.path = "/other"
    f.retryFailed(try XCTUnwrap(f.failures.first))
    let id = f.job
    let temp = try XCTUnwrap(f.temp)
    let bytes = Data([1, 2, 3])
    try f.handle(.with { $0.fileResponse.block.id = id; $0.fileResponse.block.data = bytes })
    try f.handle(.with { $0.fileResponse.done.id = id })
    XCTAssertTrue(f.saving)
    owner.finish("连接中断")
    for _ in 0..<200 where f.saving { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(f.needsSaveLocation)
    XCTAssertEqual(f.saveName, "local.txt")
    XCTAssertTrue(f.recoveryGroups.isEmpty)
    XCTAssertEqual(try Data(contentsOf: temp), bytes)
    f.finishSavePicker(.failure(CocoaError(.userCancelled)), job: id)
    f.finishSavePicker(.success(folder), job: id - 1)
    XCTAssertFalse(f.saving)
    f.finishSavePicker(.success(folder), job: id)
    for _ in 0..<200 where f.saving { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertFalse(f.needsSaveLocation)
    XCTAssertFalse(FileManager.default.fileExists(atPath: temp.path))
    XCTAssertEqual(try Data(contentsOf: folder.appending(path: "local.txt")), bytes)
    XCTAssertEqual(f.history.first?.path, "/source")
    XCTAssertEqual(f.history.first?.name, "local.txt")
    XCTAssertEqual(f.batchSaved, 1)
    XCTAssertEqual(f.receivedCount, 1)
    XCTAssertEqual(f.job, id)
  }

  @MainActor func testBatchSaveErrorDoesNotBlockFollowingDownload() async throws {
    let owner = try padSession(.files)
    owner.ready = true
    let gate = Task<Void, Never> { try? await Task.sleep(for: .seconds(10)) }
    owner.writer = gate
    let f = owner.files
    f.owner = owner
    defer { gate.cancel(); f.cancel(); owner.finish() }
    f.enqueueDownloads(["one", "two"].map { name in
      .with { $0.name = name; $0.entryType = .file }
    })
    let blocker = try blockDownloadFolder(f)
    defer { try? FileManager.default.removeItem(at: blocker) }
    try f.handle(.with { $0.fileResponse.done.id = f.job })
    for _ in 0..<50 where !f.busy { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertFalse(f.needsSaveLocation)
    XCTAssertEqual(f.failures.first?.source.name, "one")
    XCTAssertEqual(f.activeDownload?.name, "two")
    try f.handle(.with { $0.fileResponse.done.id = f.job })
    let saved = try XCTUnwrap(f.saved)
    try FileManager.default.removeItem(at: saved.deletingLastPathComponent())
    XCTAssertEqual(f.batchSaved, 1)
    XCTAssertEqual(f.pendingCount, 0)
  }
}
