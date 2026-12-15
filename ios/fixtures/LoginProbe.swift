import Foundation

@main struct Probe {
  static func main() async throws {
    let host = CommandLine.arguments[1]
    let file = URL(fileURLWithPath: "root.pem")
    // Simulate a document provider holding the file while it prepares the certificate.
    let (ready, started) = AsyncStream<Void>.makeStream()
    let release = DispatchSemaphore(value: 0)
    let writer = Task.detached {
      var error: NSError?
      NSFileCoordinator().coordinate(writingItemAt: file, options: [], error: &error) { _ in
        started.yield(())
        precondition(release.wait(timeout: .now() + 5) == .success)
      }
      started.finish()
      if let error { throw error }
    }
    for await _ in ready { break }
    let pending = Task { @MainActor in try await Login.importCertificate(file) }
    try await Task.sleep(for: .milliseconds(100))
    pending.cancel()
    release.signal()
    try await writer.value
    do {
      _ = try await pending.value
      fatalError("cancelled provider read returned a certificate")
    } catch is CancellationError {
      print("cancelled CA read OK")
    }
    let certificate = try await Login.importCertificate(file)
    let original = try Data(contentsOf: file)
    precondition(certificate == original)
    print("coordinated CA retry OK")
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
