import Foundation

@main struct Probe {
  static func main() async throws {
    let host = CommandLine.arguments[1]
    let certificate = try Data(contentsOf: URL(fileURLWithPath: "root.pem"))
    let saved = Login(server: host, user: "fixture", password: "dummy", ca: certificate)
    let form = saved.withoutPassword
    let encoded = try JSONEncoder().encode(saved)
    let actual = try form.savedAttempt(encoded)
    let client = try Account(actual.server, ca: actual.ca)
    let payload = ["username": actual.user, "password": actual.password]
    do {
      try await client.call("POST", "login", payload)
      fatalError("expected connection lost")
    } catch {
      precondition((error as NSError).domain == NSURLErrorDomain)
      print("connection lost OK")
    }
    do {
      try await client.call("POST", "login", payload)
      fatalError("expected unavailable")
    } catch {
      precondition(!(error is LoginFailure) && error.localizedDescription.contains("503"))
      print("unavailable retry OK")
    }
    do {
      try await client.call("POST", "login", payload)
      fatalError("expected rejected")
    } catch LoginFailure.invalidCredentials {
      print("invalid saved credentials OK")
    }
    let response = try await client.call("POST", "login", payload)
    let welcome = try JSONDecoder().decode(Welcome.self, from: response)
    precondition(welcome.deviceId == "sample")
    print("valid credentials OK")
    do {
      try await client.pulse()
      fatalError("expected expired")
    } catch {
      precondition(!(error is LoginFailure) && error.localizedDescription.contains("登录已失效"))
      print("expired session OK")
    }
    do {
      try await client.call("POST", "login", payload)
      fatalError("expected redirect refused")
    } catch {
      precondition(error.localizedDescription.contains("302"))
      print("redirect declined OK")
    }
    let untrusted = try Account(host, ca: nil)
    do {
      try await untrusted.call("POST", "login", payload)
      fatalError("expected certificate error")
    } catch {
      precondition((error as NSError).domain == NSURLErrorDomain)
      print("unknown CA refused OK")
    }
  }
}
