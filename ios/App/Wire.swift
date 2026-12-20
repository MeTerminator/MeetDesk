import CryptoKit
import Darwin
import Foundation
import Network
import SwiftProtobuf

struct LANSubnet {
  let address: any IPAddress
  let mask: any IPAddress

  func contains(_ peer: any IPAddress) -> Bool {
    let bits = mask.rawValue
    guard bits.count == address.rawValue.count, bits.count == peer.rawValue.count,
      bits.contains(where: { $0 != 0 })
    else { return false }
    let local = address.rawValue
    let remote = peer.rawValue
    return bits.indices.allSatisfy { (local[$0] ^ remote[$0]) & bits[$0] == 0 }
  }

  static func active() -> [LANSubnet] {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0, let first = head else { return [] }
    defer { freeifaddrs(first) }
    func ip(_ pointer: UnsafeMutablePointer<sockaddr>?) -> (any IPAddress)? {
      guard let pointer else { return nil }
      if pointer.pointee.sa_family == AF_INET6 {
        return pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
          withUnsafeBytes(of: $0.pointee.sin6_addr) { IPv6Address(Data($0)) }
        }
      }
      guard pointer.pointee.sa_family == AF_INET else { return nil }
      return pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
        withUnsafeBytes(of: $0.pointee.sin_addr) { IPv4Address(Data($0)) }
      }
    }
    var result = [LANSubnet]()
    for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
      let entry = item.pointee
      guard entry.ifa_flags & UInt32(IFF_UP | IFF_LOOPBACK) == UInt32(IFF_UP),
        let address = ip(entry.ifa_addr), let mask = ip(entry.ifa_netmask)
      else { continue }
      result.append(LANSubnet(address: address, mask: mask))
    }
    return result
  }
}

@MainActor final class Wire {
  private var tcp: NWConnection?
  private var ws: URLSessionWebSocketTask?
  private var tx = [UInt8](), rx = [UInt8]()
  // The verified, long-lived host signing key, never the per-session box key.
  private(set) var hostSigningKey: Data?
  var encrypted: Bool { stopReason == nil && tx.count == 32 && rx.count == 32 }
  private var sent: UInt64 = 0, received: UInt64 = 0
  private var stopReason: Error?
  private var rendezvous: Wire?
  private var attempts = [Wire]()
  private var dialTimeout: Task<Void, Never>?
  private var timeout: Task<Void, Never>?
  func close() { stop(CancellationError()) }

  private func stop(_ reason: Error) {
    // Cancelling a pending TCP or WebSocket operation can produce a different
    // system error. Keep the reason that caused the cancellation.
    guard stopReason == nil else { return }
    stopReason = reason
    buffered = Data()
    attempts.forEach { $0.close() }
    rendezvous?.close()
    rendezvous = nil
    dialTimeout?.cancel()
    timeout?.cancel()
    tcp?.cancel()
    ws?.cancel(with: .goingAway, reason: nil)
  }
  private func checkOpen() throws {
    if let stopReason { throw stopReason }
  }

  private func transportError(_ error: Error) -> Error {
    if let stopReason { return stopReason }
    if let network = error as? NWError, case .posix(let code) = network {
      if code == .ETIMEDOUT { return Failure("连接超时") }
      return Failure("与主机的网络连接已中断")
    }
    if let url = error as? URLError {
      if url.code == .timedOut { return Failure("连接超时") }
      if url.code == .networkConnectionLost { return Failure("与主机的网络连接已中断") }
    }
    return error
  }

  func connected() {
    dialTimeout?.cancel()
    timeout?.cancel()
  }
  static func local(_ ip: IPv4Address) -> Bool {
    let b = [UInt8](ip.rawValue)
    return b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
  }
  private static func lanEndpoint(_ endpoint: String, networks: [LANSubnet])
    -> (host: NWEndpoint.Host, port: NWEndpoint.Port, nearby: Bool)?
  {
    guard let colon = endpoint.lastIndex(of: ":"),
      let number = UInt16(endpoint[endpoint.index(after: colon)...]), number > 0,
      let port = NWEndpoint.Port(rawValue: number)
    else { return nil }
    let literal = endpoint[..<colon]
    if literal.first == "[", literal.last == "]" {
      let raw = literal.dropFirst().dropLast()
      guard !raw.contains("%"), let ip = IPv6Address(String(raw)) else { return nil }
      let nearby = networks.contains { $0.contains(ip) }
      let first = ip.rawValue[0]
      // Accept unique-local addresses and on-link global unicast peers only.
      guard first & 0xfe == 0xfc || (nearby && first & 0xe0 == 0x20) else { return nil }
      return (.ipv6(ip), port, nearby)
    }
    guard let ip = IPv4Address(String(literal)), local(ip) else { return nil }
    return (.ipv4(ip), port, networks.contains { $0.contains(ip) })
  }

  static func lanCandidates(_ endpoints: [String], networks: [LANSubnet] = LANSubnet.active())
    -> [String]
  {
    var seen = Set<NWEndpoint>()
    var nearby = [String]()
    var other = [String]()
    for endpoint in endpoints {
      guard let candidate = lanEndpoint(endpoint, networks: networks),
        seen.insert(.hostPort(host: candidate.host, port: candidate.port)).inserted
      else { continue }
      if candidate.nearby {
        nearby.append(endpoint)
      } else {
        other.append(endpoint)
      }
      if nearby.count == 4 { break }
    }
    return Array((nearby + other).prefix(4))
  }

  func connect(
    _ addr: String, _ port: UInt16, _ http: URLSession, seconds: Double = 8, lan: Bool = false
  ) throws {
    try checkOpen()
    timeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(seconds))
      if !Task.isCancelled { self?.stop(Failure("连接超时")) }
    }
    if !lan, addr.hasPrefix("wss://"), let url = URL(string: addr) {
      let socket = http.webSocketTask(with: url)
      socket.maximumMessageSize = 1 << 24
      ws = socket
      socket.resume()
      return
    }
    let options = NWProtocolTCP.Options()
    options.noDelay = true
    let config = NWParameters(tls: nil, tcp: options)
    let c: NWConnection
    if lan {
      guard let endpoint = Self.lanEndpoint(addr, networks: LANSubnet.active()) else {
        throw Failure("不支持的局域网地址")
      }
      config.prohibitedInterfaceTypes = [.cellular]
      c = NWConnection(host: endpoint.host, port: endpoint.port, using: config)
    } else {
      guard let url = URL(string: "tcp://" + addr), let host = url.host,
        let n = UInt16(exactly: url.port ?? Int(port)), n > 0, let p = NWEndpoint.Port(rawValue: n)
      else { throw Failure("传输地址无效") }
      c = NWConnection(
        host: NWEndpoint.Host(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))),
        port: p,
        using: config)
    }
    let dialLimit: Duration = lan ? .milliseconds(750) : .seconds(4)
    // Bound the TCP dial separately from host authentication.
    let deadline = Task { [weak self] in
      try? await Task.sleep(for: dialLimit)
      if !Task.isCancelled { self?.stop(Failure("连接超时")) }
    }
    dialTimeout = deadline
    c.stateUpdateHandler = { state in
      if case .ready = state { deadline.cancel() }
    }
    tcp = c
    c.start(queue: .global(qos: .userInitiated))
  }
  static func frame(_ data: Data) -> Data {
    let n = data.count
    let extra = n < 64 ? 0 : n < 16384 ? 1 : n < 4_194_304 ? 2 : 3
    var word = UInt32((n << 2) | extra).littleEndian
    return withUnsafeBytes(of: &word) { Data($0.prefix(extra + 1)) } + data
  }
  func send<M: SwiftProtobuf.Message>(_ m: M) async throws {
    try checkOpen()
    var data = try m.serializedData()
    if !tx.isEmpty {
      sent += 1
      var dst = [UInt8](repeating: 0, count: data.count + 16)
      guard cryptFrame(1, tx, sent, [UInt8](data), data.count, &dst) == 0 else {
        throw Failure("加密失败")
      }
      data = Data(dst)
    }
    do {
      if let ws {
        try await ws.send(.data(data))
      } else {
        guard let tcp else { throw Failure("连接未就绪") }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
          tcp.send(
            content: Self.frame(data),
            completion: .contentProcessed { error in
              if let error { c.resume(throwing: error) } else { c.resume() }
            })
        }
      }
    } catch { throw transportError(error) }
    try checkOpen()
  }
  // TCP often delivers a batch of relay fragments. Read ahead without waiting
  // for the batch to fill, and leave the next frame encrypted until read().
  private var buffered = Data()
  private var batchFrames = 0
  private func fill(_ length: Int) async throws {
    guard let tcp else { throw Failure("连接已结束") }
    while buffered.count < length {
      try checkOpen()
      let needed = length - buffered.count
      let part: Data = try await withCheckedThrowingContinuation { c in
        tcp.receive(minimumIncompleteLength: needed, maximumLength: max(needed, 65536)) {
          data, _, _, error in
          if let data, !data.isEmpty {
            c.resume(returning: data)
          } else {
            c.resume(throwing: error as Error? ?? Failure("远端已关闭连接"))
          }
        }
      }
      try checkOpen()
      batchFrames = 0
      if buffered.isEmpty { buffered = part } else { buffered.append(part) }
    }
  }
  private func tcpFrame() async throws -> Data {
    // A run of tiny frames should not monopolize the main actor.
    if batchFrames >= 32 {
      batchFrames = 0
      await Task.yield()
      try Task.checkCancellation()
      try checkOpen()
    }
    if buffered.isEmpty { try await fill(1) }
    let header = Int(buffered[buffered.startIndex] & 3) + 1
    if buffered.count < header { try await fill(header) }
    let count = buffered.prefix(header).reversed().reduce(0) { ($0 << 8) | Int($1) } >> 2
    guard count <= 1 << 24 else { throw Failure("数据帧过大") }
    buffered.removeFirst(header)
    if buffered.count < count { try await fill(count) }
    batchFrames += 1
    let frame = Data(buffered.prefix(count))
    if buffered.count == count { buffered = Data() } else { buffered.removeFirst(count) }
    return frame
  }
  func read() async throws -> Data {
    try checkOpen()
    while true {
      let data: Data
      do {
        if let ws {
          let message = try await ws.receive()
          try checkOpen()
          guard case .data(let bytes) = message else { throw Failure("无效的中继帧") }
          data = bytes
        } else {
          data = try await tcpFrame()
        }
      } catch { throw transportError(error) }
      if data.isEmpty { continue }
      if rx.isEmpty { return data }
      received += 1
      guard data.count >= 16 else { throw Failure("数据帧不完整") }
      var dst = [UInt8](repeating: 0, count: data.count)
      guard cryptFrame(0, rx, received, [UInt8](data), data.count, &dst) == 0 else {
        throw Failure("会话数据校验失败")
      }
      return Data(dst.prefix(data.count - 16))
    }
  }
  func message() async throws -> Hbb_Message { try Hbb_Message(serializedBytes: await read()) }
  static func identity(_ target: String, _ key: Data, _ signed: Data) throws -> Hbb_IdPk {
    let sign = try Curve25519.Signing.PublicKey(rawRepresentation: key)
    let payload = Data(signed.dropFirst(64))
    guard signed.count > 64, sign.isValidSignature(signed.prefix(64), for: payload) else {
      throw Failure("设备签名不匹配")
    }
    let peer = try Hbb_IdPk(serializedBytes: payload)
    guard peer.id == target, peer.pk.count == 32 else { throw Failure("设备身份不匹配") }
    return peer
  }
  private enum DialEvent {
    case expired
    case advance(Int)
    case identity(Wire, Hbb_IdPk?)
  }

  // Give the preferred address a head start. A failed attempt advances immediately,
  // while a silent socket cannot hold up identity checks on other interfaces.
  func direct(
    _ endpoints: [String], target: String, key: Data,
    connect: @escaping @MainActor (Wire, String) throws -> Void
  ) async -> Wire? {
    guard stopReason == nil, !endpoints.isEmpty, attempts.isEmpty else { return nil }
    return await withTaskCancellationHandler {
      await withTaskGroup(of: DialEvent.self, returning: Wire?.self) { group in
        var winner: Wire?
        defer {
          group.cancelAll()
          for wire in attempts where wire !== winner { wire.close() }
          attempts.removeAll()
        }
        var next = 0
        var pending = 0
        var advance = true
        // All candidates share the identity deadline. Keep the login timeout on the winner.
        group.addTask {
          try? await Task.sleep(for: .seconds(5))
          return .expired
        }
        while !Task.isCancelled && stopReason == nil {
          if advance && next < min(endpoints.count, 4) {
            let wire = Wire()
            attempts.append(wire)
            let address = endpoints[next]
            next += 1
            pending += 1
            group.addTask { @MainActor in
              do {
                try Task.checkCancellation()
                try connect(wire, address)
                let peer = try Self.identity(target, key, await wire.message().signedID.id)
                return .identity(wire, peer)
              } catch { return .identity(wire, nil) }
            }
            if next < min(endpoints.count, 4) {
              group.addTask { [next] in
                try? await Task.sleep(for: .milliseconds(120))
                return .advance(next)
              }
            }
          }
          guard pending > 0, let event = await group.next(), !Task.isCancelled,
            stopReason == nil else { break }
          switch event {
          case .expired: return nil
          case .advance(let index):
            advance = index == next
          case .identity(let wire, let peer):
            pending -= 1
            // Serialize key exchange. Losing candidates receive no client data.
            if let peer, (try? await wire.exchange(peer, signingKey: key)) != nil,
              !Task.isCancelled, stopReason == nil {
              winner = wire
              return wire
            }
            wire.close()
            advance = true
          }
        }
        return nil
      }
    } onCancel: {
      Task { @MainActor in self.close() }
    }
  }

  func handshake(_ target: String, _ key: Data) async throws {
    let peer = try Self.identity(target, key, await message().signedID.id)
    try await exchange(peer, signingKey: key)
  }

  private func exchange(_ peer: Hbb_IdPk, signingKey: Data) async throws {
    var pk = [UInt8](repeating: 0, count: 32)
    var box = [UInt8](repeating: 0, count: 48)
    var up = pk
    var down = pk
    guard peer.kxVersion >= 1,
      establish([UInt8](peer.pk), peer.kxVersion, &pk, &box, &up, &down) == 0
    else { throw Failure("握手失败，请检查主机版本") }
    try await send(
      Hbb_Message.with {
        $0.publicKey = .with {
          $0.asymmetricValue = Data(pk)
          $0.symmetricValue = Data(box)
          $0.kxVersion = 1
        }
      })
    tx = up
    rx = down
    hostSigningKey = signingKey
  }
  func relay(_ peer: String, _ network: NetworkConfig, _ type: Hbb_ConnType, _ http: URLSession)
    async throws
  {
    try checkOpen()
    let signal = Wire()
    rendezvous = signal
    defer {
      signal.close()
      rendezvous = nil
    }
    try signal.connect(network.rendezvous, 21116, http)
    try await signal.send(
      Hbb_RendezvousMessage.with {
        $0.punchHoleRequest = .with {
          $0.id = peer
          $0.licenceKey = network.key
          $0.connType = type
          $0.version = "1.4.7"
          $0.forceRelay = true
          $0.natType = .symmetric
          $0.meetdeskPath = 2
        }
      })
    for _ in 0..<4 {
      let response = try Hbb_RendezvousMessage(serializedBytes: await signal.read())
      if case .keyExchange = response.union { continue }
      let reply = response.relayResponse
      guard !reply.uuid.isEmpty, let key = Data(base64Encoded: network.key) else { break }
      let host = try Self.identity(peer, key, reply.pk)
      try connect(network.relay, 21117, http)
      try await send(
        Hbb_RendezvousMessage.with {
          $0.requestRelay = .with {
            $0.id = peer
            $0.uuid = reply.uuid
            $0.licenceKey = network.key
            $0.connType = type
          }
        })
      try await handshake(peer, host.pk)
      return
    }
    throw Failure("中继未能连接设备")
  }
}
