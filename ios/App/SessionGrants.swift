import Foundation

/// The server permits one live grant per controller, target and mode.
/// Keep cleanup independent of the SwiftUI task that initiated the request.
@MainActor final class SessionGrants {
  struct Key: Hashable {
    let target: String
    let mode: String
  }
  @MainActor final class Ticket {
    let result: Task<Grant, Error>
    private var release: (() -> Void)?
    init(result: Task<Grant, Error>, release: @escaping () -> Void) {
      self.result = result
      self.release = release
    }
    func finish() {
      release?()
      release = nil
    }
  }

  private var cleanups = [Key: (id: UUID, task: Task<Void, Never>)]()

  func request(
    _ key: Key, create: @escaping @MainActor () async throws -> Grant,
    revoke: @escaping @MainActor (Grant) async -> Void
  ) -> Ticket {
    let previous = cleanups[key]?.task
    let result = Task {
      await previous?.value
      return try await create()
    }
    return Ticket(result: result) { [self] in
      let id = UUID()
      let prior = cleanups[key]?.task
      let task = Task {
        await prior?.value
        if let grant = try? await result.value { await revoke(grant) }
        if cleanups[key]?.id == id { cleanups[key] = nil }
      }
      cleanups[key] = (id, task)
    }
  }
}
