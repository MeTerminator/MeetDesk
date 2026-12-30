import CryptoKit
import Foundation
import LocalAuthentication
import Security
import UIKit

/// Local to an authenticated controller and one machine. The broker derives the
/// controller ID from the exact account name and this installation's key.
struct HostPassword: Equatable, Sendable {
  let key: String

  static func system(_ platform: String) -> String? {
    switch platform.lowercased() {
    case "macos", "mac os", "darwin": return "macOS"
    case "windows": return "Windows"
    default: return nil
    }
  }

  init?(server: URL, ca: Data?, controller: String, target: String, platform: String,
    transportKey: Data, hostSigningKey: Data) {
    guard !controller.isEmpty, !target.isEmpty, let os = Self.system(platform),
      transportKey.count == 32, hostSigningKey.count == 32 else { return nil }
    // Length prefixes keep identities distinct even with delimiter characters.
    var hash = SHA256()
    for field in [Data(server.absoluteString.utf8), Data(controller.utf8), Data(target.utf8),
                  Data(os.utf8), ca ?? Data(), transportKey, hostSigningKey] {
      var count = UInt64(field.count).bigEndian
      withUnsafeBytes(of: &count) { hash.update(bufferPointer: $0) }
      hash.update(data: field)
    }
    key = Data(hash.finalize()).base64EncodedString()
  }

  static func valid(_ text: String) -> Bool {
    (1...1024).contains(text.utf8.count)
      && !text.unicodeScalars.contains {
        $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0)
      }
  }

  // The old Windows entries permitted reads without user verification.
  // Enumerate metadata only, including entries for no-longer-connected hosts.
  static func removeLegacyPasswords(service: String = Vault.service) throws -> Int {
    let context = LAContext()
    context.interactionNotAllowed = true
    let base: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrSynchronizable as String: false, kSecUseAuthenticationContext as String: context,
    ]
    var query = base
    query[kSecReturnAttributes as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitAll
    var result: CFTypeRef?
    guard try Vault.found(SecItemCopyMatching(query as CFDictionary, &result)) else { return 0 }
    guard let entries = result as? [[String: Any]] else { throw Failure("无法检查旧版解锁设置") }
    var removed = 0
    for entry in entries {
      guard let account = entry[kSecAttrAccount as String] as? String,
        account.hasPrefix("windows."), account.utf8.count == 72,
        account.utf8.dropFirst(8).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
      else { continue }
      var deletion = base
      deletion[kSecAttrAccount as String] = account
      if try Vault.found(SecItemDelete(deletion as CFDictionary)) { removed += 1 }
    }
    return removed
  }

  private var identityQuery: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "com.meetdesk.mobile.host-password.v1",
      kSecAttrAccount as String: key,
      kSecAttrSynchronizable as String: false,
    ]
  }

  private func query(_ context: LAContext) -> [String: Any] {
    var request = identityQuery
    request[kSecUseAuthenticationContext as String] = context
    return request
  }

  private func noninteractive() -> [String: Any] {
    let context = LAContext()
    context.interactionNotAllowed = true
    return query(context)
  }

  enum Availability {
    case missing, saved, requiresAuthentication

    init(status: OSStatus) throws {
      switch status {
      case errSecSuccess: self = .saved
      case errSecItemNotFound: self = .missing
      case errSecInteractionNotAllowed: self = .requiresAuthentication
      default: throw Failure("无法检查已保存的电脑密码（钥匙串错误 \(status)）")
      }
    }
  }

  // Some devices require user presence even for metadata. Never prompt on appearance.
  func availability() throws -> Availability {
    var request = noninteractive()
    request[kSecReturnAttributes as String] = true
    request[kSecMatchLimit as String] = kSecMatchLimitOne
    var attributes: CFTypeRef?
    return try Availability(status: SecItemCopyMatching(request as CFDictionary, &attributes))
  }

  func contains() throws -> Bool {
    try availability() != .missing
  }

  func remove() throws {
    let status = SecItemDelete(noninteractive() as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw Failure("无法删除这台电脑的系统密码，请解锁本机后重试")
    }
  }

  func save(_ value: String, context: LAContext? = nil) throws {
    guard Self.valid(value) else { throw Failure("系统密码长度或格式无效") }
    guard context != nil || LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
      throw Failure("请先为本机设置锁屏密码，再保存电脑的系统密码")
    }
    guard let access = SecAccessControlCreateWithFlags(
      nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, nil)
    else { throw Failure("本机无法保护系统密码") }

    var item = context.map(query) ?? identityQuery
    item[kSecAttrAccessControl as String] = access
    let data = Data(value.utf8)
    item[kSecValueData as String] = data
    let status = SecItemAdd(item as CFDictionary, nil)
    if status == errSecDuplicateItem {
      // This service only stores items created with the user-presence ACL.
      // Update the data in place so a failed write does not erase the old password.
      let change = [kSecValueData as String: data] as CFDictionary
      let request = context.map(query) ?? noninteractive()
      let updated = SecItemUpdate(request as CFDictionary, change)
      guard updated == errSecSuccess else {
        throw Failure("无法更新已保存的电脑密码（钥匙串错误 \(updated)）")
      }
    } else if status != errSecSuccess {
      throw Failure("无法保存电脑密码（钥匙串错误 \(status)）")
    }
  }

  @MainActor func saveAfterAuthentication(
    _ value: String, reason: String, validateSession: () throws -> Void
  ) async throws {
    try Task.checkCancellation()
    let context = LAContext()
    context.localizedReason = reason
    context.localizedCancelTitle = "取消"
    context.touchIDAuthenticationAllowableReuseDuration = 0
    defer { context.invalidate() }
    guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
      throw Failure("请先为本机设置锁屏密码，再保存电脑的系统密码")
    }
    try await withTaskCancellationHandler {
      do {
        guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else {
          throw Failure("本机验证未通过，电脑密码未保存")
        }
      } catch let error as LAError {
        switch error.code {
        case .appCancel, .userCancel, .systemCancel: throw CancellationError()
        default: throw Failure("本机验证未通过，电脑密码未保存")
        }
      }
      try validateSession()
      try Task.checkCancellation()
      try await Task.detached(priority: .userInitiated) {
        try save(value, context: context)
      }.value
      try Task.checkCancellation()
    } onCancel: {
      context.invalidate()
    }
  }

  @MainActor static func afterAuthentication(
    verify: () async throws -> Bool, load: () async throws -> Data
  ) async throws -> Data {
    try Task.checkCancellation()
    let failure = Failure("验证未通过，请重试或手动输入系统密码")
    do {
      guard try await verify() else { throw failure }
    } catch let error as LAError {
      switch error.code {
      case .appCancel, .userCancel, .systemCancel: throw CancellationError()
      default: throw failure
      }
    }
    try Task.checkCancellation()
    return try await load()
  }

  // Authenticate with a fresh context before even requesting secret data.
  // Keychain independently checks that same context against .userPresence.
  @MainActor func read(reason: String, validateSession: () async throws -> Void) async throws -> Data {
    try Task.checkCancellation()
    let context = LAContext()
    context.localizedReason = reason
    context.localizedCancelTitle = "取消"
    context.touchIDAuthenticationAllowableReuseDuration = 0
    defer { context.invalidate() }
    return try await withTaskCancellationHandler {
      try await Self.afterAuthentication {
        try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
      } load: {
        try await validateSession()
        try Task.checkCancellation()
        let data = try await Task.detached(priority: .userInitiated) {
          var request = query(context)
          request[kSecMatchLimit as String] = kSecMatchLimitOne
          request[kSecReturnData as String] = true
          var item: CFTypeRef?
          let status = SecItemCopyMatching(request as CFDictionary, &item)
          switch status {
          case errSecUserCanceled: throw CancellationError()
          case errSecItemNotFound: throw Failure("系统密码未保存或已失效，请重新保存")
          case errSecSuccess:
            guard let bytes = item as? Data, let text = String(data: bytes, encoding: .utf8),
              Self.valid(text) else { throw Failure("请重新保存系统密码") }
            return bytes
          default: throw Failure("验证未通过，请重试或手动输入系统密码")
          }
        }.value
        try Task.checkCancellation()
        return data
      }
    } onCancel: {
      context.invalidate()
    }
  }
}

/// One challenge, before the login response, on this terminal connection only.
/// A manually typed password is persisted only after the peer confirms login.
struct TerminalVerification {
  private enum State {
    case idle, offered(String), waiting(String), submitted(String), cancelled
  }
  private var state = State.idle
  private var toSave: Data?
  var waiting: Bool {
    if case .waiting = state { return true }
    return false
  }

  mutating func offer(platform: String) -> Bool {
    guard case .idle = state, let os = HostPassword.system(platform) else { return false }
    state = .offered(os)
    return true
  }

  mutating func challenge(_ platform: String) throws {
    guard case .offered(let os) = state, os == platform else {
      throw Failure("终端验证请求与目标不符或已过期")
    }
    state = .waiting(os)
  }

  mutating func reply(_ data: Data, save: Bool) throws -> Hbb_Message {
    guard case .waiting(let os) = state else { throw Failure("终端验证已结束") }
    if !data.isEmpty {
      guard let password = String(data: data, encoding: .utf8), HostPassword.valid(password)
      else { throw Failure("系统密码长度或格式无效") }
    }
    state = data.isEmpty ? .cancelled : .submitted(os)
    if save && !data.isEmpty { toSave = data }
    return .with { $0.misc.meetdeskTerminalPassword = data }
  }

  mutating func complete(platform: String) throws -> Data? {
    defer { self = TerminalVerification() }
    switch state {
    case .idle, .offered: return nil
    case .submitted(let os) where os == HostPassword.system(platform): return toSave
    default: throw Failure("终端验证响应无效")
    }
  }
}

extension Session {
  private var passwordForeground: Bool {
    foreground && UIApplication.shared.applicationState == .active
  }

  var canUseHostPassword: Bool {
    guard !closed, !commandOnly, passwordForeground, path != nil, wire.encrypted, hostPassword != nil
    else { return false }
    switch mode {
    case .control: return ready && canUnlock && acceptsInput
    case .terminal: return !ready && terminalVerification.waiting
    default: return false
    }
  }

  var canSaveDesktopHostPassword: Bool {
    // Face ID can keep the scene inactive while its result is delivered.
    // A local write does not need the remote keyboard to be available.
    ready && !closed && canUnlock && !covered && !inPip
      && path != nil && wire.encrypted && hostPassword != nil
      && UIApplication.shared.applicationState != .background
  }

  var showsDesktopUnlock: Bool {
    mode == .control && peer.meetdeskLogonScreen && canUseHostPassword
  }

  func updateLogonScreen(_ locked: Bool) {
    guard ready, !closed, canUnlock else { return }
    peer.meetdeskLogonScreen = locked
    if !locked { cancelPasswordRequest() }
  }

  func cancelPasswordRequest() {
    passwordTask?.cancel()
    passwordTask = nil
    verifyingPassword = false
  }

  func useSavedPassword() {
    guard canUseHostPassword, !verifyingPassword, let credential = hostPassword else { return }
    let connection = wire
    let reason = mode == .terminal
      ? "使用已保存的系统密码验证「\(device.name)」的终端访问权限"
      : "使用已保存的系统密码解锁「\(device.name)」"
    verifyingPassword = true
    passwordNotice = ""
    passwordTask = Task { [weak self] in
      guard let self else { return }
      defer {
        if !Task.isCancelled {
          self.verifyingPassword = false
          self.passwordTask = nil
        }
      }
      guard !Task.isCancelled, self.canUseHostPassword,
        self.wire === connection, self.hostPassword == credential else { return }
      do {
        var bytes = try await credential.read(reason: reason) {
          // Authentication can finish just before iOS activates the scene.
          for _ in 0..<100 where !self.passwordForeground && !self.closed {
            try await Task.sleep(for: .milliseconds(50))
          }
          guard self.canUseHostPassword, self.wire === connection,
            self.hostPassword == credential else { throw CancellationError() }
        }
        defer { bytes.resetBytes(in: bytes.indices) }
        try Task.checkCancellation()
        guard self.canUseHostPassword, self.wire === connection,
          self.hostPassword == credential else { throw CancellationError() }
        if self.mode == .terminal {
          self.replyTerminalPassword(bytes, save: false)
        } else {
          guard let password = String(data: bytes, encoding: .utf8) else {
            throw Failure("保存的系统密码无效，请重新保存")
          }
          try await connection.send(Hbb_Message.with { $0.osLogin.password = password })
          self.hostControls.notice = "已请求「\(self.device.name)」在锁屏时解锁"
        }
      } catch {
        guard !Task.isCancelled, !self.closed else { return }
        let notice = error is CancellationError ? "已取消验证" : error.localizedDescription
        if self.mode == .terminal { self.passwordNotice = notice }
        else { self.hostControls.notice = notice }
      }
    }
  }

  func beginTerminalVerification(_ platform: String) throws {
    guard mode == .terminal, !ready, !closed, path != nil, wire.encrypted,
      hostPassword != nil else { throw Failure("无法在此连接上验证终端访问") }
    try terminalVerification.challenge(platform)
    status = "等待系统密码验证"
    watchdog?.cancel()
    watchdog = Task {
      do { try await Task.sleep(for: .seconds(60)) } catch { return }
      if !ready { finish("终端验证超时，请重新连接") }
    }
  }

  func replyTerminalPassword(_ bytes: Data, save: Bool) {
    guard mode == .terminal, canUseHostPassword else { return }
    do {
      let message = try terminalVerification.reply(bytes, save: save)
      status = "正在验证终端访问"
      let connection = wire
      Task {
        guard !closed, !ready, path != nil, wire === connection, connection.encrypted,
          passwordForeground else {
          if !closed && !ready { finish("已取消终端验证") }
          return
        }
        do {
          try await connection.send(message)
          if bytes.isEmpty { finish("已取消终端验证") }
        } catch { finish("无法完成终端验证") }
      }
    } catch { finish(error.localizedDescription) }
  }

  func completeTerminalVerification(platform: String) throws {
    guard var bytes = try terminalVerification.complete(platform: platform) else { return }
    defer { bytes.resetBytes(in: bytes.indices) }
    do {
      guard passwordForeground, let value = String(data: bytes, encoding: .utf8),
        let credential = hostPassword else { throw Failure("未保存密码") }
      try credential.save(value)
    } catch { terminal.notice = "已连接，系统密码未保存。请检查本机的锁屏密码设置。" }
  }
}
