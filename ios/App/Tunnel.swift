import Foundation
import Network
import Observation

// A mapping belongs to the signed-in device list, not the view presenting it.
// The same group can be opened from device details and from a desktop session.
@MainActor @Observable final class TunnelSessions {
  private var groups = [String: Session]()
  private let start: @MainActor (Session) -> Void

  init(start: @escaping @MainActor (Session) -> Void = { group in
    Task { await group.run(group: true) }
  }) {
    self.start = start
  }

  func existing(for device: String) -> Session? { groups[device] }

  @discardableResult func open(_ candidate: Session) -> Session {
    precondition(candidate.mode == .tunnel && candidate.mappingParent == nil)
    let id = candidate.device.id
    if let current = groups[id] {
      if current.account === candidate.account && !current.closed { return current }
      disconnect(current)
    }
    groups[id] = candidate
    // Hiding the panel must not cancel authorization or its lease.
    start(candidate)
    return candidate
  }

  func disconnect(_ group: Session) {
    if groups[group.device.id] === group { groups[group.device.id] = nil }
    group.finish()
  }

  func finishAll(_ reason: String? = nil) {
    let active = groups
    groups.removeAll()
    for group in active.values { group.finish(reason) }
  }
}

// Keep the same per-frame accounting as Channels.java and port_forward_mux.rs.
struct TunnelWindow {
  static let capacity = 256 * 1024
  private(set) var opened = false
  private(set) var credit = 0
  private(set) var remaining = capacity
  private var drained = 0
  var readLimit: Int { credit < 64 ? 0 : min(32768, credit) }
  mutating func open(_ advertised: UInt32) {
    guard !opened else { return }
    opened = true
    credit = min(Self.capacity, max(65536, Int(advertised)))
  }
  mutating func advance(_ count: Int) {
    precondition(count > 0 && count <= readLimit)
    credit -= max(64, count)
  }
  mutating func grant(_ amount: UInt32) {
    if opened { credit = min(Self.capacity, credit + Int(amount)) }
  }
  mutating func accept(_ count: Int) -> Bool {
    guard opened, (1...65536).contains(count), remaining >= max(64, count) else { return false }
    remaining -= max(64, count)
    return true
  }
  mutating func written(_ count: Int) -> UInt32? {
    drained += max(64, count)
    guard drained >= Self.capacity / 2 else { return nil }
    remaining += drained
    defer { drained = 0 }
    return UInt32(drained)
  }
}

@Observable @MainActor final class Tunnel {
  var host = "localhost"
  var remote = "80"
  var local = "0"
  var bound: UInt16 = 0
  var listener: NWListener?
  weak var owner: Session?
  @MainActor final class Channel {
    let socket: NWConnection
    var window = TunnelWindow()
    var reading = false, closing = false
    var pendingWrites = 0
    init(_ socket: NWConnection) { self.socket = socket }
  }
  var channels: [Int32: Channel] = [:]
  var next: Int32 = 0
  var valid: Bool {
    !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (UInt16(remote) ?? 0) > 0
      && UInt16(local) != nil
  }
  var destination: Hbb_PortForward {
    .with {
      $0.host = host
      $0.port = Int32(remote) ?? 0
      $0.multiplex = true
    }
  }
  func start(_ session: Session) throws {
    guard session.peer.features.portForwardMux else { throw Failure("远端不支持端口映射") }
    owner = session
    guard valid, let number = UInt16(local), let port = NWEndpoint.Port(rawValue: number) else {
      throw Failure("端口无效")
    }
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
    let server = try NWListener(using: params)
    listener = server
    server.stateUpdateHandler = { [weak self, weak server] state in
      Task { @MainActor in
        guard let self, let server, self.listener === server else { return }
        switch state {
        case .ready: self.bound = server.port?.rawValue ?? 0
        case .failed(.posix(.EADDRINUSE)):
          self.owner?.finish("本机端口 \(number) 已被占用，请更换端口或填 0 自动分配")
        case .failed(let e): self.owner?.finish(e.localizedDescription)
        default: break
        }
      }
    }
    server.newConnectionHandler = { [weak self, weak server] socket in
      Task { @MainActor in
        guard let self, let server, self.listener === server, self.channels.count < 32 else {
          socket.cancel()
          return
        }
        repeat {
          self.next = self.next == Int32.max ? 1 : self.next + 1
        } while self.channels[self.next] != nil
        let id = self.next
        self.channels[id] = Channel(socket)
        socket.start(queue: .global())
        self.send(
          .with {
            $0.open = .with {
              $0.channelID = id
              $0.host = self.host
              $0.port = self.destination.port
              $0.window = UInt32(TunnelWindow.capacity)
            }
          })
      }
    }
    server.start(queue: .global())
  }
  func send(_ frame: Hbb_PortForwardChannel) {
    owner?.post(.with { $0.portForwardChannel = frame })
  }
  func stop() {
    listener?.cancel()
    listener = nil
    bound = 0
    for ch in channels.values { ch.socket.cancel() }
    channels.removeAll()
  }
  func end(_ id: Int32, _ notify: Bool) {
    guard let ch = channels.removeValue(forKey: id) else { return }
    ch.socket.cancel()
    if notify { send(.with { $0.close.channelID = id }) }
  }
  func pump(_ id: Int32) {
    guard let ch = channels[id], ch.window.readLimit > 0, !ch.reading, !ch.closing else { return }
    ch.reading = true
    ch.socket.receive(minimumIncompleteLength: 1, maximumLength: ch.window.readLimit) {
      [weak self, weak ch] data, _, done, error in
      Task { @MainActor in
        guard let self, let ch, self.channels[id] === ch, !ch.closing else { return }
        ch.reading = false
        if let data, !data.isEmpty {
          ch.window.advance(data.count)
          self.send(
            .with {
              $0.data.channelID = id
              $0.data.data = data
            })
        }
        if done || error != nil { self.end(id, true) } else { self.pump(id) }
      }
    }
  }
  func handle(_ msg: Hbb_PortForwardChannel) {
    switch msg.union {
    case .opened(let o):
      guard let ch = channels[o.channelID], !ch.window.opened else { return }
      guard o.success else {
        end(o.channelID, false)
        owner?.status = o.message.isEmpty ? "无法连接目标端口" : o.message
        return
      }
      owner?.status = "已连接"
      ch.window.open(o.window)
      pump(o.channelID)
    case .windowUpdate(let w):
      channels[w.channelID]?.window.grant(w.add)
      pump(w.channelID)
    case .close(let c):
      guard let ch = channels[c.channelID] else { return }
      ch.closing = true
      if ch.pendingWrites == 0 { end(c.channelID, false) }
    case .data(let d):
      let id = d.channelID
      let count = d.data.count
      guard let ch = channels[id], !ch.closing else { return }
      guard ch.window.accept(count) else {
        owner?.status = "映射数据超出接收窗口"
        end(id, true)
        return
      }
      // NWConnection preserves send order. Never stall other channels on this socket.
      ch.pendingWrites += 1
      ch.socket.send(
        content: d.data,
        completion: .contentProcessed { [weak self, weak ch] error in
          Task { @MainActor in
            guard let self, let ch, self.channels[id] === ch else { return }
            ch.pendingWrites -= 1
            if error != nil {
              self.end(id, !ch.closing)
              return
            }
            if ch.closing {
              if ch.pendingWrites == 0 { self.end(id, false) }
            } else if let grant = ch.window.written(count) {
              self.send(
                .with {
                  $0.windowUpdate.channelID = id
                  $0.windowUpdate.add = grant
                })
            }
          }
        })
    default: break
    }
  }
}
