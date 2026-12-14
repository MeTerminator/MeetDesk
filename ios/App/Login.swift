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
    return copy
  }

  func savedAttempt(_ data: Data?) throws -> Self {
    guard password.isEmpty, let data, let saved = try? JSONDecoder().decode(Login.self, from: data),
      !saved.password.isEmpty, saved.withoutPassword.normalized == normalized
    else { throw LoginFailure.missingSavedPassword }
    return saved.normalized
  }

  // A failed write must not silently leave an older account set to auto-login.
  func persist(remember: Bool, write: (Data?) throws -> Void) throws {
    do {
      try write(JSONEncoder().encode(remember ? self : withoutPassword))
    } catch {
      try write(nil)
      throw error
    }
  }
}
