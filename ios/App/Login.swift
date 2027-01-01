import Foundation

enum LoginFailure: LocalizedError {
  case invalidCredentials, missingSavedPassword
  var errorDescription: String? {
    switch self {
    case .invalidCredentials: return "账号或密码无效，请重新登录"
    case .missingSavedPassword: return "请重新输入密码"
    }
  }
}

struct Login: Codable, Equatable {
  var server = "", user = "", password = ""
  var ca: Data?
  var deviceId: String?
  var refreshToken: String?

  // Access and coordinate on a worker so a remote provider never stalls the login form.
  static func importCertificate(_ url: URL) async throws -> Data {
    let worker = Task.detached(priority: .userInitiated) {
      try Task.checkCancellation()
      let scoped = url.startAccessingSecurityScopedResource()
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      var coordination: NSError?
      var result: Result<Data, Error>?
      NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordination) { source in
        result = Result {
          try Task.checkCancellation()
          return try readCertificate(source)
        }
      }
      if let result { return try result.get() }
      if let coordination { throw coordination }
      throw Failure("无法读取 CA 证书")
    }
    let data = try await withTaskCancellationHandler {
      try await worker.value
    } onCancel: { worker.cancel() }
    try Task.checkCancellation()
    return data
  }

  // File providers may omit the size or change it between inspection and reading.
  static func readCertificate(_ url: URL) throws -> Data {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var data = Data()
    let limit = 65536
    while let chunk = try file.read(upToCount: limit - data.count), !chunk.isEmpty {
      data.append(chunk)
      guard data.count < limit else { throw Failure("证书文件过大") }
    }
    _ = try Trust(data)
    return data
  }

  var normalized: Self {
    var copy = self
    copy.server = server.trimmingCharacters(in: .whitespacesAndNewlines)
    while copy.server.hasSuffix("/") && !copy.server.hasSuffix("://") { copy.server.removeLast() }
    copy.user = user.trimmingCharacters(in: .whitespacesAndNewlines)
    return copy
  }

  var withoutPassword: Self {
    var copy = self
    copy.password = ""
    copy.deviceId = nil
    copy.refreshToken = nil
    return copy
  }

  func savedAttempt(_ data: Data?) throws -> Self {
    guard password.isEmpty, let data, let saved = try? JSONDecoder().decode(Login.self, from: data),
      saved.password.isEmpty, saved.refreshToken?.isEmpty == false, saved.deviceId?.isEmpty == false
    else { throw LoginFailure.missingSavedPassword }
    // The broker keys accounts by their exact UTF-8 spelling. Swift String equality
    // also accepts canonically equivalent spellings, including distinct URL paths.
    let stored = saved.normalized
    let form = normalized
    guard stored.user.utf8.elementsEqual(form.user.utf8),
      stored.server.utf8.elementsEqual(form.server.utf8), stored.ca == form.ca
    else { throw LoginFailure.missingSavedPassword }
    return stored
  }

  // A failed write must not silently leave an older account set to auto-login.
  func persist(remember: Bool, write: (Data?) throws -> Void) throws {
    do {
      var session = remember ? self : withoutPassword
      session.password = ""
      try write(JSONEncoder().encode(session))
    } catch {
      try write(nil)
      throw error
    }
  }
}
