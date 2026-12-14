import Foundation
import Network
import Observation

@Observable @MainActor final class Tunnel {
  var host = "localhost"
  var remote = "80"
  var local = "0"
  var bound: UInt16 = 0
  var listener: NWListener?
  weak var owner: Session?
  final class Channel {
    let socket: NWConnection
    var credit = 0, reading = false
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
    owner = session
    guard valid, let port = NWEndpoint.Port(local) else { throw Failure("端口无效") }
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
    let server = try NWListener(using: params)
    listener = server
    server.stateUpdateHandler = { [weak self] state in
      Task { @MainActor in
        switch state {
        case .ready: self?.bound = self?.listener?.port?.rawValue ?? 0
        case .failed(let e): self?.owner?.finish(e.localizedDescription)
        default: break
        }
      }
    }
    server.newConnectionHandler = { [weak self] socket in
      Task { @MainActor in
        guard let self, self.listener != nil, self.channels.count < 32 else {
          socket.cancel()
          return
        }
        self.next += 1
        let id = self.next
        self.channels[id] = Channel(socket)
        socket.start(queue: .global())
        self.send(
          .with {
            $0.open = .with {
              $0.channelID = id
              $0.host = self.host
              $0.port = self.destination.port
              $0.window = 262144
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
    for ch in channels.values { ch.socket.cancel() }
    channels.removeAll()
  }
  func end(_ id: Int32, _ notify: Bool) {
    guard let ch = channels.removeValue(forKey: id) else { return }
    ch.socket.cancel()
    if notify { send(.with { $0.close.channelID = id }) }
  }
  func pump(_ id: Int32) {
    guard let ch = channels[id], ch.credit > 0, !ch.reading else { return }
    ch.reading = true
    ch.socket.receive(minimumIncompleteLength: 1, maximumLength: min(ch.credit, 32768)) {
      [weak self] data, _, done, error in
      Task { @MainActor in
        guard let self, let ch = self.channels[id] else { return }
        ch.reading = false
        if let data, !data.isEmpty {
          ch.credit -= data.count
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
  func handle(_ msg: Hbb_PortForwardChannel) async throws {
    switch msg.union {
    case .opened(let o):
      if !o.success {
        end(o.channelID, false)
        owner?.status = o.message
        return
      }
      channels[o.channelID]?.credit = min(262144, Int(o.window))
      pump(o.channelID)
    case .windowUpdate(let w):
      if let ch = channels[w.channelID] {
        ch.credit = min(262144, ch.credit + Int(w.add))
        pump(w.channelID)
      }
    case .close(let c): end(c.channelID, false)
    case .data(let d):
      guard let ch = channels[d.channelID], d.data.count <= 32768 else {
        return end(d.channelID, true)
      }
      let ok: Bool = await withCheckedContinuation { c in
        ch.socket.send(
          content: d.data,
          completion: .contentProcessed { error in c.resume(returning: error == nil) })
      }
      if ok {
        send(
          .with {
            $0.windowUpdate.channelID = d.channelID
            $0.windowUpdate.add = UInt32(d.data.count)
          })
      } else {
        end(d.channelID, true)
      }
    default: break
    }
  }
}
