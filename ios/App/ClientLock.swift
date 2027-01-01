import Foundation
import Observation
import UIKit

// The lock applies to this installation. Only the broker may release it.
// Keep enough identity to authenticate the same account after a restart, but
// never persist the bearer, either password, or a client-side password verifier.
struct LockedClient: Codable {
  let server, user, deviceID: String
  let ca: Data?

  init(_ login: Login, deviceID: String) {
    let form = login.normalized
    server = form.server
    user = form.user
    ca = form.ca
    self.deviceID = deviceID
  }

  var login: Login { Login(server: server, user: user, ca: ca) }
  var masked: String {
    guard user.count > 2 else { return "••••" }
    return user.prefix(1) + "••••" + user.suffix(1)
  }
}

extension ClientLockState {
  static func valid(_ password: String) -> Bool {
    let scalars = password.unicodeScalars
    return (8...128).contains(scalars.count)
      && !scalars.contains { $0.properties.generalCategory == .control }
      && scalars.contains { !$0.properties.isWhitespace }
  }

  func change(lock: Bool, current: String, password: String, confirmation: String) throws
    -> [String: String]
  {
    guard !locked else { throw Failure("客户端已锁定") }
    if lock && configured { return ["action": "lock"] }
    guard Self.valid(password) else { throw Failure("请输入 8–128 个字符，不能全为空白或包含控制字符") }
    guard password.utf8.elementsEqual(confirmation.utf8) else { throw Failure("两次输入的新密码不一致") }
    var body = ["action": lock ? "lock" : "setPassword", "password": password]
    if configured {
      guard !current.isEmpty else { throw Failure("请输入当前锁定密码") }
      body["currentPassword"] = current
    }
    return body
  }
}

extension Account {
  @MainActor func lockRequest(_ change: [String: String]? = nil) async throws -> ClientLockState {
    let data = try await call(change == nil ? "GET" : "POST", "client-lock", change)
    let value = try JSONDecoder().decode(ClientLockState.self, from: data)
    updateLock(value)
    return value
  }
}

@MainActor @Observable final class ClientLockController {
  private(set) var ready = false
  private(set) var locked = false
  private(set) var state: ClientLockState?
  private(set) var account: Account?
  private(set) var identity: LockedClient?
  private(set) var busy = false
  private(set) var requiresLogin = false
  private(set) var message = ""
  private(set) var revision = UUID()
  var wirelessInbox = WirelessInbox()
  var signingIn = false
  private let key: String
  private let loginKey: String
  private var active = true
  private var needsPersistence = false

  init(key: String = "client-lock.v1", loginKey: String = "login") {
    self.key = key
    self.loginKey = loginKey
  }

  func restore() {
    guard !ready else { return }
    do {
      if let data = try Vault.get(key) {
        let saved = try JSONDecoder().decode(LockedClient.self, from: data)
        guard !saved.user.isEmpty, !saved.deviceID.isEmpty else { throw Failure("锁定信息无效") }
        identity = saved
        locked = true
      }
      message = ""
      ready = true
    } catch {
      // An inaccessible or damaged Keychain item is not an unlocked device.
      message = "无法确认本机锁定状态，请解锁设备后重试"
    }
  }

  func setActive(_ value: Bool) {
    active = value
    if value && !ready { restore() }
    if value && locked && needsPersistence { receiveLock() }
  }

  func attach(_ next: Account, login: Login) {
    guard ready, !locked, let welcome = next.welcome else { next.seal(); return }
    account?.seal()
    wirelessInbox = WirelessInbox()
    identity = LockedClient(login, deviceID: welcome.deviceId)
    account = next
    state = next.clientLock
    next.lockChanged = { [weak self, weak next] value in
      guard let self, let next, self.account === next, !self.locked else { return }
      self.state = value
      if value.locked { self.receiveLock() }
    }
    revision = UUID()
    if next.blocked || state?.locked == true { receiveLock() }
  }

  private func persist() throws {
    guard let identity else { throw Failure("请重新登录账号") }
    try Vault.save(key, JSONEncoder().encode(identity))
  }

  private func receiveLock() {
    locked = true
    account?.seal()
    do {
      try persist()
      needsPersistence = false
      message = ""
    } catch {
      needsPersistence = true
      message = "无法保存锁定状态，请解锁本机后重试"
    }
  }

  func signOut(_ current: Account) {
    guard !locked, account === current else { return }
    current.seal()
    wirelessInbox = WirelessInbox()
    account = nil
    state = nil
    identity = nil
    message = ""
    revision = UUID()
  }

  func change(lock: Bool, current: String, password: String, confirmation: String) async throws {
    guard !locked, !busy, active, let account, let state else { throw Failure("客户端锁定暂不可用") }
    let body = try state.change(lock: lock, current: current, password: password, confirmation: confirmation)
    busy = true
    defer { busy = false }
    if lock {
      // Close every scene and persist BEFORE the request. If the reply is lost,
      // the next explicit unlock checks the authoritative state over HTTPS.
      try persist()
      locked = true
      account.seal()
    }
    do {
      let result = try await account.lockRequest(body)
      guard result.locked == lock, result.configured else { throw Failure("请重新确认锁定状态") }
      self.state = result
      message = ""
    } catch {
      if !lock { throw error }
      if let service = error as? Account.ServiceError {
        if service.status == 401 { self.account = nil }
        message = service.status == 401 ? "请先验证原账号密码" : service.localizedDescription
      } else {
        message = "暂时无法确认锁定结果，请联网后点「立即解锁」重试"
      }
    }
  }

  private func savedSession() -> Login? {
    guard let identity else { return nil }
    return try? identity.login.savedAttempt(Vault.get(loginKey))
  }

  func beginUnlock() {
    guard locked, !busy else { return }
    requiresLogin = account == nil && savedSession() == nil
    message = ""
  }

  func cancelUnlock() {
    requiresLogin = false
    message = ""
  }

  func unlock(password: String, accountPassword: String) async {
    guard locked, !busy, active, let identity, !password.isEmpty else { return }
    busy = true
    message = ""
    defer { busy = false }
    do {
      if account == nil {
        let candidate = try Account(identity.server, ca: identity.ca)
        if !requiresLogin, let saved = savedSession(), let id = saved.deviceId, let secret = saved.refreshToken {
          try await candidate.resume(id, secret)
        } else {
          guard !accountPassword.isEmpty else {
            requiresLogin = true
            throw Failure("请先验证原账号密码")
          }
          try await candidate.login(identity.user, accountPassword, UIDevice.current.model)
        }
        try Task.checkCancellation()
        guard let welcome = candidate.welcome, welcome.deviceId == identity.deviceID,
          welcome.clientLock != nil else { throw Failure("无法验证原设备的锁定状态，请检查账号服务") }
        var saved = identity.login
        saved.deviceId = welcome.deviceId
        saved.refreshToken = welcome.refreshToken
        try saved.persist(remember: true) { try Vault.save(loginKey, $0) }
        candidate.seal()
        account = candidate
        requiresLogin = false
      }
      guard let account, active else { return }
      var result = try await account.lockRequest()
      try Task.checkCancellation()
      guard active else { return }
      if result.locked {
        result = try await account.lockRequest(["action": "unlock", "password": password])
      }
      try Task.checkCancellation()
      guard active, !result.locked, self.account === account else { return }
      let fresh = try account.reopened(identity.login, state: result)
      try Vault.save(key, nil)
      locked = false
      needsPersistence = false
      requiresLogin = false
      attach(fresh, login: identity.login)
    } catch {
      guard !Task.isCancelled, active else { return }
      if error is LoginFailure || (error as? Account.ServiceError)?.status == 401 {
        account = nil
        requiresLogin = true
        message = "请重新验证原账号密码"
      } else if error is Account.ServiceError || error is Failure {
        message = error.localizedDescription
      } else {
        message = "无法连接账号服务，请检查网络后重试"
      }
    }
  }
}
