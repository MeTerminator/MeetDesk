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
struct Welcome: Decodable {
  let token, deviceId: String
  let transport: NetworkConfig
}
struct Grant: Decodable { let id, target, controller, secret: String }
struct Offer: Decodable {
  let lan: [String]
  let key: String
}

enum Vault {
  static func query(_ key: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "com.meetdesk.mobile", kSecAttrAccount as String: key,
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
  let base: URL, http: URLSession
  private(set) var welcome: Welcome?
  init(_ address: String, ca: Data?) throws {
    guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
      url.scheme?.lowercased() == "https", url.host?.isEmpty == false, url.user == nil,
      url.password == nil,
      url.query == nil, url.fragment == nil
    else { throw Failure("请输入 HTTPS 账号服务地址") }
    base = url.appending(path: "v1")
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

  private func request(_ method: String, _ url: URL, _ path: String, _ body: [String: Any]?)
    async throws -> Data
  {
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
    return try Self.checkedResponse(data, status: code, method: method, path: path)
  }
  struct ServiceError: LocalizedError {
    let errorDescription: String?
    init(_ code: Int, method: String, path: String) {
      switch (code, method, path) {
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
    welcome = try JSONDecoder().decode(Welcome.self, from: data)
    await MainActor.run { presence = SessionPulse() }
  }
  @MainActor func pulse(starting: Bool = false) async throws {
    try await presence.send(starting: starting) { [self] in
      _ = try await call("POST", "pulse", ["signaling_online": true])
    }
  }
}
