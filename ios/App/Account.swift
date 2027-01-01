import CryptoKit
import Foundation
import Security

struct Failure: LocalizedError {
  let errorDescription: String?
  init(_ reason: String) { errorDescription = reason }
}
struct Device: Codable, Identifiable, Hashable {
  let id, name, platform, arch: String
  let online, sharing: Bool
  var wallpaperVersion: String?
}
struct NetworkConfig: Decodable {
  let rendezvous, relay, key: String
  let forceRelay: Bool?
}
struct ClientLockState: Decodable, Equatable {
  let locked, configured: Bool
}
struct WirelessInvitation: Decodable, Identifiable, Equatable {
  let id, device, name, platform: String

  func valid(controller: String?) -> Bool {
    !id.isEmpty && id.utf8.count <= 128
      && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
        || (97...122).contains($0) || $0 == 45 || $0 == 95 }
      && device != controller && device.utf8.count == 64
      && device.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
      && ["windows", "macos", "linux"].contains(platform) && DeviceLayout.validName(name)
  }

  var host: Device {
    Device(id: device, name: name, platform: platform, arch: "", online: true, sharing: true)
  }
}
struct Welcome: Decodable {
  let token, deviceId, refreshToken: String
  let transport: NetworkConfig
  var clientLock: ClientLockState?
}
struct Grant: Decodable {
  let id, target, controller, secret: String
  var mode: String?
  var wirelessDisplay: Bool?
}
struct Offer: Decodable {
  let lan: [String]
  let key: String
}

enum Vault {
  static let service = "com.meetdesk.mobile"
  static func query(_ key: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service, kSecAttrAccount as String: key,
    ]
  }
  static func found(_ status: OSStatus) throws -> Bool {
    switch status {
    case errSecSuccess: return true
    case errSecItemNotFound: return false
    default: throw Failure("无法读取本机钥匙串，请解锁设备后重试")
    }
  }
  static func contains(_ key: String) throws -> Bool {
    try found(SecItemCopyMatching(query(key) as CFDictionary, nil))
  }
  static func get(_ key: String) throws -> Data? {
    var q = query(key)
    var item: CFTypeRef?
    q[kSecReturnData as String] = true
    guard try found(SecItemCopyMatching(q as CFDictionary, &item)) else { return nil }
    guard let data = item as? Data else { throw Failure("本机钥匙串数据无效") }
    return data
  }

  // Concurrent sign-ins must agree on a single installation identity. Only an
  // absent item allows creation, and a racing insert must never be overwritten.
  static func installationKey(_ key: String = "install") throws -> Data {
    if let existing = try get(key) { return existing }
    let value = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    var q = query(key)
    q[kSecValueData as String] = value
    q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let status = SecItemAdd(q as CFDictionary, nil)
    if status == errSecSuccess { return value }
    if status == errSecDuplicateItem, let existing = try get(key) { return existing }
    throw Failure("无法写入钥匙串")
  }
  static func save(_ key: String, _ value: Data?) throws {
    var q = query(key)
    guard let value else {
      let status = SecItemDelete(q as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw Failure("清理本机登录密钥失败")
      }
      return
    }
    let fields =
      [
        kSecValueData as String: value,
        kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
      ] as [String: Any]
    let status = SecItemUpdate(q as CFDictionary, fields as CFDictionary)
    if status == errSecSuccess { return }
    q.merge(fields) { _, b in b }
    guard status == errSecItemNotFound, SecItemAdd(q as CFDictionary, nil) == errSecSuccess else {
      throw Failure("无法写入钥匙串")
    }
  }
}
final class Trust: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  let root: SecCertificate?
  init(_ ca: Data?) throws {
    if let ca {
      let lines = String(decoding: ca, as: UTF8.self).components(separatedBy: .newlines)
      let bytes =
        lines.contains("-----BEGIN CERTIFICATE-----")
        ? Data(base64Encoded: lines.filter { !$0.hasPrefix("---") }.joined()) : ca
      guard let bytes, let cert = SecCertificateCreateWithData(nil, bytes as CFData) else {
        throw Failure("CA 证书格式无效")
      }
      root = cert
    } else {
      root = nil
    }
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }
  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    guard let root, let trust = challenge.protectionSpace.serverTrust else {
      return completionHandler(.performDefaultHandling, nil)
    }
    guard SecTrustSetAnchorCertificates(trust, [root] as CFArray) == errSecSuccess,
      SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
      SecTrustEvaluateWithError(trust, nil)
    else { return completionHandler(.cancelAuthenticationChallenge, nil) }
    completionHandler(.useCredential, URLCredential(trust: trust))
  }
}
// A device refresh already advertises presence. Reuse it only for startup,
// for at most one list interval, measured from the start of the HTTP request.
@MainActor final class SessionPulse {
  private var last: ContinuousClock.Instant?
  private var pending: Task<Void, Error>?

  func send(starting: Bool, now: ContinuousClock.Instant = .now,
    request: @escaping () async throws -> Void
  ) async throws {
    try Task.checkCancellation()
    if let pending {
      try await pending.value
    } else {
      if starting, let last, now >= last, now - last < .seconds(4) { return }
      last = nil
      let task = Task { try await request() }
      pending = task
      defer { pending = nil }
      try await task.value
      last = now
    }
    try Task.checkCancellation()
  }
}

final class Account {
  let wallpapers = WallpaperStore()
  @MainActor lazy var grants = SessionGrants()
  @MainActor private lazy var presence = SessionPulse()
  @MainActor private(set) var blocked = false
  @MainActor private(set) var clientLock: ClientLockState?
  @MainActor var lockChanged: ((ClientLockState) -> Void)?
  @MainActor private var sessions: [ObjectIdentifier: () -> Void] = [:]
  @MainActor private(set) var invitation: WirelessInvitation?
  @MainActor var idle: Bool { !blocked && sessions.isEmpty }
  @MainActor private var wirelessOwner: ObjectIdentifier?

  @MainActor func register(_ owner: AnyObject, wireless: Bool = false, stop: @escaping () -> Void) {
    guard !blocked, wirelessOwner == nil, !wireless || sessions.isEmpty else { stop(); return }
    if wireless { wirelessOwner = ObjectIdentifier(owner) }
    invitation = nil
    sessions[ObjectIdentifier(owner)] = stop
  }

  @MainActor func unregister(_ owner: AnyObject) {
    if wirelessOwner == ObjectIdentifier(owner) { wirelessOwner = nil }
    sessions.removeValue(forKey: ObjectIdentifier(owner))
  }

  // Never reopen this object. Old sessions, delayed grants and cached pulses
  // cannot acquire access when a fresh account is installed after unlocking.
  @MainActor func seal() {
    guard !blocked else { return }
    blocked = true
    invitation = nil
    let stop = sessions.values
    sessions.removeAll()
    for close in stop { close() }
  }

  @MainActor func updateLock(_ state: ClientLockState) {
    guard !blocked else { return }
    clientLock = state
    if state.locked { seal() }
    lockChanged?(state)
  }

  @MainActor func reopened(_ login: Login, state: ClientLockState) throws -> Account {
    guard blocked, var welcome, !state.locked else { throw Failure("尚未解锁") }
    let fresh = try Account(login.server, ca: login.ca)
    guard base == fresh.base, caFingerprint == fresh.caFingerprint else { throw Failure("账号服务不匹配") }
    welcome.clientLock = state
    fresh.welcome = welcome
    fresh.clientLock = state
    return fresh
  }
  let base: URL, http: URLSession
  let caFingerprint: Data?
  private(set) var welcome: Welcome?
  init(_ address: String, ca: Data?) throws {
    guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
      url.scheme?.lowercased() == "https", url.host?.isEmpty == false, url.user == nil,
      url.password == nil,
      url.query == nil, url.fragment == nil
    else { throw Failure("请输入 HTTPS 账号服务地址") }
    base = url.appending(path: "v1")
    caFingerprint = ca.map { Data(SHA256.hash(data: $0)) }
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 6
    config.urlCache = nil
    config.httpShouldSetCookies = false
    http = URLSession(configuration: config, delegate: try Trust(ca), delegateQueue: nil)
  }
  deinit { http.invalidateAndCancel() }
  @discardableResult func call(_ method: String, _ path: String, _ body: [String: Any]? = nil)
    async throws -> Data
  {
    try await request(method, base.appending(path: path), path, body)
  }

  func deviceURL(_ id: String, wallpaper: Bool = false) throws -> URL {
    guard !id.isEmpty, id != ".", id != ".." else { throw Failure("设备 ID 无效") }
    let url = base.appending(path: "devices").appending(component: id)
    return wallpaper ? url.appending(path: "wallpaper") : url
  }

  func wallpaper(_ id: String) async throws -> Data {
    try await request("GET", deviceURL(id, wallpaper: true), "devices/\(id)/wallpaper", nil)
  }

  func editDevice(_ id: String, name: String?) async throws {
    _ = try await request(name == nil ? "DELETE" : "PUT", deviceURL(id), "devices/\(id)",
      name.map { ["name": $0] })
  }

  @MainActor private func request(_ method: String, _ url: URL, _ path: String, _ body: [String: Any]?)
    async throws -> Data
  {
    guard !blocked || path == "client-lock" else { throw Failure("客户端已锁定") }
    var request = URLRequest(url: url)
    request.httpMethod = method
    if let welcome {
      request.setValue("Bearer " + welcome.token, forHTTPHeaderField: "Authorization")
    }
    if let body {
      request.httpBody = try JSONSerialization.data(withJSONObject: body)
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let (data, response) = try await http.data(for: request)
    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
    if code == 423 { updateLock(ClientLockState(locked: true, configured: true)) }
    guard !blocked || path == "client-lock" || code == 423 else { throw Failure("客户端已锁定") }
    return try Self.checkedResponse(data, status: code, method: method, path: path)
  }
  struct ServiceError: LocalizedError {
    let status: Int
    let errorDescription: String?
    init(_ code: Int, method: String, path: String) {
      status = code
      switch (code, method, path) {
      case (423, _, _): errorDescription = "客户端已锁定"
      case (403, _, "client-lock"): errorDescription = "锁定密码不正确，请重试"
      case (429, _, "client-lock"): errorDescription = "尝试次数过多，请稍后再试"
      case (404, _, "client-lock"): errorDescription = "请升级账号服务以使用客户端锁定"
      case (409, _, "client-lock"): errorDescription = "锁定状态已改变，请重新确认"
      case (400, _, "client-lock"): errorDescription = "请检查锁定密码的长度和格式"
      case (404, _, "wireless-display"), (409, _, "wireless-display"):
        errorDescription = "副屏邀请已失效或已取消"
      case (401, _, _): errorDescription = "账号登录已失效，请重新登录（401）"
      case (409, "POST", "login"): errorDescription = "已达到账号设备上限，请移除不用的设备后重试"
      case (404, "POST", "sessions"): errorDescription = "无法访问此设备，请返回设备列表刷新（404）"
      case (409, "POST", "sessions"):
        errorDescription = "请确认两端在线、主机已开启共享，并关闭已有的同类会话后重试（409）"
      case (404, "GET", _) where path.hasPrefix("sessions/")
        && !path.dropFirst("sessions/".count).isEmpty && !path.dropFirst("sessions/".count).contains("/"):
        errorDescription = "会话授权已失效，请重新连接（404）"
      case (409, _, _): errorDescription = "账号服务返回 409，设备或会话状态已改变"
      default: errorDescription = "账号服务返回 \(code)"
      }
    }
  }
  static func checkedResponse(_ data: Data, status code: Int, method: String, path: String) throws -> Data {
    if code == 401 && path == "login" { throw LoginFailure.invalidCredentials }
    guard (200..<300).contains(code) else { throw ServiceError(code, method: method, path: path) }
    guard data.count <= 1_048_576 else { throw Failure("响应过大") }
    return data
  }
  func login(_ user: String, _ password: String, _ model: String) async throws {
    let install = try Vault.installationKey()
    let data = try await call(
      "POST", "login",
      [
        "username": user, "password": password, "platform": "ios", "name": model, "arch": "arm64",
        "installKey": install.map { String(format: "%02x", $0) }.joined(),
      ])
    try await accept(data)
  }
  func resume(_ id: String, _ secret: String) async throws {
    let data = try await call("POST", "refresh", ["deviceId": id, "refreshToken": secret])
    try await accept(data, expected: id)
  }
  @MainActor private func accept(_ data: Data, expected: String? = nil) throws {
    let response = try JSONDecoder().decode(Welcome.self, from: data)
    guard expected == nil || expected == response.deviceId else { throw Failure("设备身份已改变") }
    welcome = response
    presence = SessionPulse()
    if let state = response.clientLock { updateLock(state) }
  }
  @MainActor func pulse(starting: Bool = false, wirelessDisplay: Bool = false) async throws {
    guard !blocked else { throw Failure("客户端已锁定") }
    try await presence.send(starting: starting) { [self] in
      struct Pulse: Decodable { let clientLock: ClientLockState? }
      struct Offers: Decodable { let wirelessDisplay: WirelessInvitation? }
      let advertise = wirelessDisplay && idle && !starting
      var body = ["signaling_online": true]
      if advertise { body["wireless_display"] = true }
      let data = try await call("POST", "pulse", body)
      if !data.isEmpty, let state = try JSONDecoder().decode(Pulse.self, from: data).clientLock {
        updateLock(state)
      }
      if advertise, idle, let offer = try? JSONDecoder().decode(Offers.self, from: data).wirelessDisplay,
        offer.valid(controller: welcome?.deviceId) {
        invitation = offer
      } else {
        invitation = nil
      }
    }
    guard !blocked else { throw Failure("客户端已锁定") }
  }
}
