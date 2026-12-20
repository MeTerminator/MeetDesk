import Foundation
import Observation

// One invitation can be shown in only one scene. A repeated heartbeat does
// not restart its deadline or reopen an already handled request.
struct WirelessInbox {
  private(set) var pending: WirelessInvitation?
  private var scene: UUID?
  private var handled: String?
  private var deadline: ContinuousClock.Instant?

  func offer(in window: UUID) -> WirelessInvitation? {
    window == scene ? pending : nil
  }

  mutating func refresh(_ offer: WirelessInvitation?, in window: UUID,
    now: ContinuousClock.Instant = .now) {
    guard scene == nil || scene == window else { return }
    guard let offer else {
      pending = nil
      scene = nil
      return
    }
    guard offer.id != handled else { return }
    if let pending, pending.id == offer.id {
      if pending != offer || deadline.map({ now >= $0 }) == true { dismiss(pending, in: window) }
      return
    }
    pending = offer
    scene = window
    deadline = now + .seconds(45)
  }

  @discardableResult mutating func dismiss(_ offer: WirelessInvitation, in window: UUID,
    now: ContinuousClock.Instant = .now) -> Bool {
    guard scene == window, pending == offer, let deadline else { return false }
    handled = offer.id
    scene = nil
    pending = nil
    return now < deadline
  }
}

// Layout broadcasts and the grant's ownership acknowledgement arrive in
// opposite orders on macOS and Windows. Never infer ownership from an index.
struct WirelessPanel {
  private var original = Set<Data>()
  private var owned: (name: String, key: Int32)?
  private(set) var target: Int?
  private(set) var screen: Hbb_DisplayInfo?
  private(set) var confirmed = false
  private(set) var requested = false

  mutating func begin(_ info: Hbb_PeerInfo, platform: String, controls: HostControls) throws {
    let peer = info.platform.lowercased()
    guard !requested, (peer == platform || (platform == "macos" && ["mac os", "darwin"].contains(peer))),
      controls.virtual, !controls.extended, controls.owned.isEmpty, !controls.privacy,
      !info.meetdeskLogonScreen else {
      throw Failure("电脑暂时无法创建扩展屏，请确认已解锁且支持虚拟显示器")
    }
    original = Set(info.displays.map { Data($0.name.utf8) })
    requested = true
  }

  mutating func acknowledge(_ displays: [String: Int32]) throws {
    guard requested, displays.count == 1, let (name, key) = displays.first, !name.isEmpty,
      key > 0, key <= Int32.max - 2, !original.contains(Data(name.utf8)),
      owned.map({ $0.name.utf8.elementsEqual(name.utf8) && $0.key == key }) != false else {
      throw Failure("无法确认新扩展屏的归属")
    }
    owned = (name, key)
  }

  mutating func update(_ displays: [Hbb_DisplayInfo]) throws -> Int? {
    guard let owned else { return nil }
    let matches = displays.indices.filter { displays[$0].name.utf8.elementsEqual(owned.name.utf8) }
    if target == nil && matches.isEmpty { return nil }
    guard matches.count == 1, let slot = matches.first else { throw Failure("扩展屏已移除或标识重复") }
    let panel = displays[slot]
    guard (1...16384).contains(panel.width), (1...16384).contains(panel.height) else {
      throw Failure("扩展屏尺寸无效")
    }
    if let target, let screen {
      guard slot == target, panel.width == screen.width, panel.height == screen.height else {
        throw Failure("扩展屏布局已变化，请重新连接")
      }
      self.screen = panel
      return nil
    }
    target = slot
    screen = panel
    return slot
  }

  mutating func confirm(_ ack: Hbb_SwitchDisplay) throws -> Bool {
    guard let target, let screen, Int(ack.display) == target else {
      if confirmed { throw Failure("电脑已切换到其他显示屏") }
      // macOS can reaffirm the old primary screen just before creation completes.
      return false
    }
    guard ack.width == screen.width, ack.height == screen.height else {
      throw Failure("扩展屏切换确认不匹配")
    }
    self.screen?.x = ack.x
    self.screen?.y = ack.y
    guard !confirmed else { return false }
    confirmed = true
    return true
  }

  func accepts(_ index: Int) -> Bool { confirmed && target == index }

  func contains(x: Int32, y: Int32) -> Bool {
    guard confirmed, let screen else { return false }
    return x >= screen.x && y >= screen.y && Int(x) < Int(screen.x) + Int(screen.width)
      && Int(y) < Int(screen.y) + Int(screen.height)
  }
}

@MainActor @Observable final class WirelessDisplay {
  let invitation: WirelessInvitation
  var panel = WirelessPanel()
  private(set) var connected = false
  private var grantID: String?
  private var setupSent = false
  private var deadline: Task<Void, Never>?

  init(_ invitation: WirelessInvitation) { self.invitation = invitation }

  func accept(_ session: Session) async throws -> Grant {
    let account = session.account
    guard session.mode == .control, !session.commandOnly,
      session.device.id == invitation.device, invitation.valid(controller: account.welcome?.deviceId)
    else { throw Failure("无线副屏邀请无效") }
    deadline = Task { [weak session] in
      do { try await Task.sleep(for: .seconds(40)) } catch { return }
      session?.finish("建立副屏连接超时，请重新邀请")
    }
    // A cancelled presentation must still collect and revoke a late grant.
    let request = Task {
      let data = try await account.call("POST", "wireless-display",
        ["action": "accept", "id": invitation.id])
      return try JSONDecoder().decode(Grant.self, from: data)
    }
    let grant = try await request.value
    guard let controller = account.welcome?.deviceId else { throw Failure("登录已失效") }
    try Session.validate(grant, target: invitation.device, controller: controller)
    guard grant.wirelessDisplay == true, grant.mode == "control", !grant.secret.isEmpty else {
      throw Failure("副屏授权类型无效")
    }
    grantID = grant.id
    return grant
  }

  func firstPicture(_ session: Session, width: Int, height: Int) async throws {
    guard panel.accepts(session.index), let screen = panel.screen,
      width == Int(screen.width), height == Int(screen.height) else {
      throw Failure("扩展屏画面尺寸不匹配")
    }
    guard !connected else { return }
    try await session.account.call("POST", "wireless-display", ["action": "connected", "id": invitation.id])
    guard !session.closed else { throw CancellationError() }
    deadline?.cancel()
    connected = true
  }

  func release(_ account: Account) {
    deadline?.cancel()
    let failed = !connected
    Task { [grantID, id = invitation.id] in
      if failed {
        _ = try? await account.call("POST", "wireless-display", ["action": "failed", "id": id])
      }
      if let grantID { _ = try? await account.call("DELETE", "sessions/" + grantID) }
    }
  }

  // Restrict this control transport to the new display, video and touch.
  func allows(_ message: Hbb_Message, session: Session) -> Bool {
    switch message.union {
    case .misc(let misc):
      switch misc.union {
      case .toggleVirtualDisplay(let toggle):
        guard panel.requested, !setupSent, toggle.on, toggle.display == 0 else { return false }
        setupSent = true
        return true
      case .switchDisplay(let change):
        return !panel.confirmed && panel.target == Int(change.display)
      case .option(let option):
        return option == session.options() || option == session.videoOptions()
          || option == Hbb_OptionMessage.with { $0.supportedDecoding = session.options().supportedDecoding }
      case .refreshVideo: return panel.confirmed
      default: return false
      }
    case .mouseEvent(let event):
      return connected && !session.peer.meetdeskTouchSupported && [0, 9, 10].contains(event.mask)
        && event.modifiers.isEmpty && panel.contains(x: event.x, y: event.y)
    case .pointerDeviceEvent(let pointer):
      guard case .meetdeskTouch(let touch) = pointer.union else { return false }
      return connected && session.peer.meetdeskTouchSupported && pointer.modifiers.isEmpty
        && panel.contains(x: touch.x, y: touch.y)
    default: return false
    }
  }
}
