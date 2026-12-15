import CryptoKit
import Foundation
import GameController
import Network
import os

private final class SunshineTrust: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  let peer: SecCertificate
  init(_ peer: SecCertificate) { self.peer = peer }
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }
  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    // The authenticated session pins Sunshine's leaf. The loopback relay has no DNS identity.
    guard challenge.protectionSpace.host == "127.0.0.1",
      let trust = challenge.protectionSpace.serverTrust,
      let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
      CFEqual(leaf, peer)
    else { return completionHandler(.cancelAuthenticationChallenge, nil) }
    completionHandler(.useCredential, URLCredential(trust: trust))
  }
}
final class SunshineResponse: NSObject, XMLParserDelegate {
  private var depth = 0
  private var success = false
  private var current = "", text = ""
  private var app: [String: String]?
  private(set) var fields = [String: String]()
  private(set) var desktopID: Int32?

  static func parse(_ data: Data) throws -> SunshineResponse {
    let response = SunshineResponse()
    let parser = XMLParser(data: data)
    parser.delegate = response
    parser.shouldResolveExternalEntities = false
    guard parser.parse(), response.success else { throw Failure("串流主机拒绝请求") }
    return response
  }

  func parser(
    _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
    qualifiedName: String?, attributes attributeDict: [String: String]
  ) {
    depth += 1
    if depth == 1 { success = elementName == "root" && attributeDict["status_code"] == "200" }
    if depth == 2 && elementName == "App" { app = [:] }
    current = elementName
    text = ""
  }
  func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
  func parser(_ parser: XMLParser, foundCDATA data: Data) { text += String(decoding: data, as: UTF8.self) }
  func parser(
    _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
    qualifiedName: String?
  ) {
    // A title and ID must come from the same App, regardless of field or list order.
    if depth == 2 && elementName == "App" {
      if desktopID == nil, app?["AppTitle"] == "Desktop", let id = Int32(app?["ID"] ?? ""), id > 0 {
        desktopID = id
      }
      app = nil
    } else if current == elementName {
      if depth == 2 { fields[elementName] = text }
      if depth == 3 { app?[elementName] = text }
    }
    current = ""
    depth -= 1
  }
}

// The TLS session belongs to one authenticated offer, never to a port or a host name.
@MainActor final class SunshineHandshake {
  weak var owner: Session?
  let offer: Hbb_MeetdeskStreamOffer
  fileprivate let http: URLSession
  init(_ s: Session, _ offer: Hbb_MeetdeskStreamOffer) throws {
    owner = s
    guard (35000..<55000).contains(offer.port), offer.token.count == 64,
      offer.token.allSatisfy({ $0.isHexDigit }), offer.certificate.utf8.count <= 4096,
      let cert = try Trust(Data(offer.certificate.utf8)).root
    else { throw Failure("串流授权无效") }
    self.offer = offer
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.urlCache = nil
    config.connectionProxyDictionary = [:]
    http = URLSession(configuration: config, delegate: SunshineTrust(cert), delegateQueue: nil)
  }
  deinit { http.invalidateAndCancel() }
}

@MainActor final class Moonlight {
  static let worker = DispatchQueue(label: "com.meetdesk.moonlight")
  let relayID = UUID()
  let offer: Hbb_MeetdeskStreamOffer
  private(set) var handshake: SunshineHandshake?
  weak var owner: Session?
  var listeners = [NWListener](), sockets = [Int: NWConnection]()
  // A TCP FIN only closes one direction. The peer can still send its entire reply.
  private struct TCPState {
    var readFinished = false
    var writeClosing = false
    var writeFinished = false
  }
  private var tcpState = [Int: TCPState]()
  var stopped = false, native = false
  private let termination = OSAllocatedUnfairLock<Int32?>(initialState: nil)
  var ended: Bool { stopped || termination.withLock { $0 != nil } }

  nonisolated func terminated(_ code: Int32) {
    termination.withLock { $0 = code }
    stopSignal.signal()
  }

  func nativeEnded(_ code: Int32) {
    native = false
    let reason = termination.withLock { $0 }.map(StreamWatchdog.reason)
    fail(reason ?? "Sunshine 启动失败（\(code)）")
  }

  var task: Task<Void, Never>?, receiver: Task<Void, Never>?
  let stopSignal = DispatchSemaphore(value: 0)
  private let sequence = OSAllocatedUnfairLock(initialState: StreamSequence())
  var frameSummary: String { sequence.withLock { $0 }.summary }
  private var monitor: Task<Void, Never>?
  private var pictures: UInt64 = 0
  let video = Video()
  var slots = ControllerSlots<ObjectIdentifier>()
  var pads = [Int: GCExtendedGamepad]()
  var feedback = [Int: PadFeedback]()
  init(_ s: Session, _ offer: Hbb_MeetdeskStreamOffer, reusing previous: SunshineHandshake? = nil) throws {
    owner = s
    self.offer = offer
    if let previous, previous.owner === s, previous.offer == offer {
      handshake = previous
    } else {
      handshake = try SunshineHandshake(s, offer)
    }
  }

  // Transfer only after launch completed. The old relay cannot issue more requests.
  func takeHandshake() -> SunshineHandshake? {
    defer { handshake = nil }
    return handshake
  }
  func stop() {
    guard !stopped else { return }
    stopped = true
    if owner?.mapping.enabled != true { detachControllers() }
    task?.cancel()
    receiver?.cancel()
    monitor?.cancel()
    handshake = nil
    for server in listeners { server.cancel() }
    // The host relay survives a warm switch. Release its TCP slots as well.
    for (id, socket) in sockets {
      if id > 0 { send(3, id, 0) }
      socket.cancel()
    }
    sockets.removeAll()
    tcpState.removeAll()
    listeners.removeAll()
    if native {
      mdInterrupt()
      stopSignal.signal()
    }
  }
  func fail(_ reason: String) {
    guard !stopped, let owner, owner.moon === self else { return }
    owner.streamEnded(reason)
  }
  private func monitorFrames() {
    guard !ended, owner?.moon === self else { return }
    monitor = Task { [weak self] in
      var watchdog = StreamWatchdog()
      while !Task.isCancelled {
        guard let self, !self.ended, self.owner?.moon === self else { return }
        // Packets can keep arriving while the decoder stops producing images.
        switch watchdog.check(decoded: self.pictures, now: ProcessInfo.processInfo.systemUptime) {
        case .wait: break
        case .keyFrame: mdRequestIDR()
        case .fallback:
          self.fail("Sunshine 视频中断，请求关键帧后仍未恢复")
          return
        }
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
      }
    }
  }
  func start() {
    task = Task {
      do {
        do { try await prepareListeners() } catch NWError.posix(.EADDRINUSE) {
          guard !stopped, let owner, owner.moon === self else { return }
          owner.retryStreamPort()
          return
        }
        try Task.checkCancellation()
        try await launch()
      } catch { fail(error.localizedDescription) }
    }
  }
  func prepareListeners() async throws {
    do {
      for offset in [-5, 21, 9, 10, 11] {
        // NWListener.cancel() releases its socket asynchronously. Give just
        // the occupied port a chance to drain before asking for a new host.
        do { try await listen(offset) } catch NWError.posix(.EADDRINUSE) {
          try await Task.sleep(for: .milliseconds(30))
          try await listen(offset)
        }
      }
    } catch {
      for server in listeners { server.cancel() }
      listeners.removeAll()
      throw error
    }
  }
  func listen(_ offset: Int) async throws {
    try Task.checkCancellation()
    guard !stopped else { throw CancellationError() }
    let parameters: NWParameters
    if offset == -5 || offset == 21 {
      let tcp = NWProtocolTCP.Options()
      tcp.noDelay = true
      parameters = NWParameters(tls: nil, tcp: tcp)
    } else {
      parameters = .udp
    }
    parameters.requiredLocalEndpoint = .hostPort(
      host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(Int(offer.port) + offset))!)
    let server = try NWListener(using: parameters)
    listeners.append(server)
    server.newConnectionHandler = { [weak self] c in
      Task { @MainActor in
        guard let self, !self.ended, self.sockets.count < 20 else {
          c.cancel()
          return
        }
        let udp = (9...11).contains(offset)
        guard let owner = self.owner, owner.moon === self else { c.cancel(); return }
        // Reconnecting to the same relay must not reuse a closing TCP channel.
        owner.streamChannel = owner.streamChannel == Int(Int32.max) ? 1 : owner.streamChannel + 1
        let id = udp ? -offset : owner.streamChannel
        self.sockets[id]?.cancel()
        self.sockets[id] = c
        c.start(queue: .global(qos: .userInitiated))
        if !udp { self.send(0, id, offset) }
        self.read(id)
      }
    }
    var ready = false
    defer {
      if !ready {
        server.cancel()
        listeners.removeAll { $0 === server }
      }
    }
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      let waiting = OSAllocatedUnfairLock(initialState: true)
      server.stateUpdateHandler = { state in
        guard waiting.withLock({ $0 }) else { return }
        switch state {
        case .ready:
          waiting.withLock { $0 = false }
          cont.resume()
        case .waiting(.posix(.EADDRINUSE)):
          waiting.withLock { $0 = false }
          cont.resume(throwing: NWError.posix(.EADDRINUSE))
        case .failed(let e):
          waiting.withLock { $0 = false }
          cont.resume(throwing: e)
        case .cancelled:
          waiting.withLock { $0 = false }
          cont.resume(throwing: CancellationError())
        default: break
        }
      }
      server.start(queue: DispatchQueue(label: "stream.listener.\(offset)"))
    }
    ready = true
  }
  private func closeChannel(_ id: Int) {
    tcpState.removeValue(forKey: id)
    sockets.removeValue(forKey: id)?.cancel()
  }
  private func finishWriting(_ id: Int, _ c: NWConnection) {
    tcpState[id, default: TCPState()].writeClosing = true
    c.send(content: nil, contentContext: .finalMessage, completion: .contentProcessed {
      [weak self, weak c] error in
      Task { @MainActor in
        guard let self, let c, self.sockets[id] === c else { return }
        if error != nil { self.send(3, id, 0) }
        if error != nil || self.tcpState[id]?.readFinished == true {
          self.closeChannel(id)
        } else {
          self.tcpState[id, default: TCPState()].writeFinished = true
        }
      }
    })
  }
  func read(_ id: Int) {
    guard let c = sockets[id] else { return }
    c.receive(minimumIncompleteLength: 1, maximumLength: 16384) {
      [weak self, weak c] data, _, done, error in
      Task { @MainActor in
        guard let self, let c, self.sockets[id] === c else { return }
        if let data, !data.isEmpty { self.send(id < 0 ? 4 : 1, max(0, id), max(0, -id), data) }
        if error != nil {
          if id > 0 { self.send(3, id, 0) }
          self.closeChannel(id)
        } else if done && id > 0 {
          self.send(2, id, 0)
          self.tcpState[id, default: TCPState()].readFinished = true
          if self.tcpState[id]?.writeFinished == true { self.closeChannel(id) }
        } else {
          self.read(id)
        }
      }
    }
  }
  func send(_ kind: UInt8, _ id: Int, _ offset: Int, _ data: Data = Data()) {
    var packet = Data()
    func append<T: FixedWidthInteger>(_ n: T) {
      var b = n.bigEndian
      withUnsafeBytes(of: &b) { packet.append(contentsOf: $0) }
    }
    append(offer.id)
    append(kind)
    append(Int32(id))
    append(Int16(offset))
    packet.append(data)
    // FIN and RESET refer to unique TCP channel IDs and must survive teardown.
    let closing = kind == 2 || kind == 3
    owner?.post(.with { $0.misc.meetdeskMoonlightRelay = packet }, relayID: closing ? nil : relayID)
  }
  func receive(_ data: Data) {
    guard !stopped, data.count >= 11 else { return }
    let start = data.startIndex
    let (round, kind, id, offset) = data.withUnsafeBytes { bytes in
      (bytes.loadUnaligned(as: UInt32.self).bigEndian, bytes[4],
       Int(bytes.loadUnaligned(fromByteOffset: 5, as: UInt32.self).bigEndian),
       Int(bytes.loadUnaligned(fromByteOffset: 9, as: UInt16.self).bigEndian))
    }
    guard round == offer.id else { return }
    if kind == 4 || kind == 5 {
      guard id == 0, (9...11).contains(offset), let c = sockets[-offset] else { return }
      if kind == 4 {
        guard data.count > 11, data.count <= 16395 else { return }
        c.send(content: data.dropFirst(11), completion: .idempotent)
        return
      }
      guard offset == 9, data.count > 11, data.count <= 11 + 8 * 16386 else { return }
      // Validate the whole video batch before forwarding any part. Slices keep
      // the source alive and NWConnection.batch preserves UDP message boundaries.
      withUnsafeTemporaryAllocation(of: Int.self, capacity: 8) { ends in
        var count = 0, pos = 11
        data.withUnsafeBytes { bytes in
          while pos + 2 <= bytes.count, count < ends.count {
            let length = Int(bytes.loadUnaligned(fromByteOffset: pos, as: UInt16.self).bigEndian)
            guard length <= 16384, pos + 2 + length <= bytes.count else { return }
            pos += 2 + length
            ends[count] = pos
            count += 1
          }
        }
        guard pos == data.count else { return }
        c.batch {
          var previous = 11
          for i in 0..<count {
            let end = ends[i]
            c.send(content: data[(start + previous + 2)..<(start + end)], completion: .idempotent)
            previous = end
          }
        }
      }
    } else if offset == 0, id > 0, let c = sockets[id], data.count <= 16395 {
      if kind == 3 { closeChannel(id); return }
      guard tcpState[id]?.writeClosing != true else { return }
      if kind == 1 { c.send(content: Data(data.dropFirst(11)), completion: .idempotent) }
      if kind == 2 { finishWriting(id, c) }
    }
  }
  func request(_ path: String) async throws -> SunshineResponse {
    guard !stopped, let http = handshake?.http else { throw CancellationError() }
    let query = path.contains("?") ? "&" : "?"
    let address =
      "https://127.0.0.1:\(offer.port-5)/" + path + query + "uniqueid=0123456789ABCDEF&uuid="
      + UUID().uuidString
    guard let url = URL(string: address) else { throw Failure("串流地址无效") }
    var req = URLRequest(url: url, timeoutInterval: path.contains("?") ? 18 : 12)
    req.setValue(offer.token, forHTTPHeaderField: "X-MeetDesk-Session")
    // Reuse the pinned session only through discovery. Release it after launch/resume.
    let discovery = path == "serverinfo" || path == "applist"
    req.setValue(discovery ? "keep-alive" : "close", forHTTPHeaderField: "Connection")
    let (raw, response) = try await http.data(for: req)
    guard raw.count < 262144, (response as? HTTPURLResponse)?.statusCode == 200 else {
      throw Failure("串流请求失败")
    }
    return try SunshineResponse.parse(raw)
  }
  func launch() async throws {
    let info = try await request("serverinfo").fields
    guard let version = info["appversion"], let s = owner else { throw Failure("无串流版本") }
    s.minLiveRate = info["meetdeskMinLiveKbps"] == "500" ? 500 : 1000
    var app = Int32(info["meetdeskDesktopAppId"] ?? "") ?? 0
    if app <= 0 {
      let apps = try await request("applist")
      guard let parsed = apps.desktopID else {
        throw Failure("缺少桌面入口")
      }
      app = parsed
    }
    // Legacy hosts can omit these fields. Malformed values do not imply an idle host.
    guard let running = Int32(info["currentgame"] ?? "0") else {
      throw Failure("串流主机返回的应用状态无效")
    }
    guard running == 0 || running == app else { throw Failure("主机串流忙") }
    guard let modes = Int32(info["ServerCodecModeSupport"] ?? "1") else {
      throw Failure("串流主机返回的编码能力无效")
    }
    let (w, h) = s.streamSize
    let fps = s.fps
    let rate = s.streamRate
    let key = SymmetricKey(size: .bits128).withUnsafeBytes { Array($0) }
    let kid = Int32.random(in: Int32.min...Int32.max)
    var be = kid.bigEndian
    let iv = withUnsafeBytes(of: &be) { Array($0) } + [UInt8](repeating: 0, count: 12)
    let hex = key.map { String(format: "%02x", $0) }.joined()
    let action = running == 0 ? "launch" : "resume"
    let negotiated = await video.choose(hdr: s.requestedHDR, chroma: s.chroma444, modes: modes)
    try Task.checkCancellation()
    if !negotiated.note.isEmpty {
      s.streamNote = [s.streamNote, negotiated.note].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    let profile = negotiated.color.rawValue
    let args =
      "?appid=\(app)&mode=\(w)x\(h)x\(fps)&additionalStates=1&sops=0&rikey=\(hex)&rikeyid=\(kid)&localAudioPlayMode=1&surroundAudioInfo=196610&remoteControllersBitmap=0&gcmap=0&gcpersist=0&corever=1"
    let result = try await request(action + args + (profile == 1 ? "&hdrMode=1" : "")).fields
    guard let url = URL(string: result["sessionUrl0"] ?? ""), let scheme = url.scheme,
      ["rtsp", "rtspenc"].contains(scheme), url.port == Int(offer.port) + 21
    else { throw Failure("串流协商地址无效") }
    try Task.checkCancellation()
    let endpoint = scheme + "://127.0.0.1:\(offer.port+21)"
    let signal = stopSignal
    let backlog = OSAllocatedUnfairLock(initialState: StreamBacklog())
    let (frames, producer) = AsyncStream<(Data, Bool, StreamColor, Bool)>.makeStream(
      bufferingPolicy: .bufferingOldest(8))
    receiver = Task { [weak self] in
      var misses = 0
      var startup = VideoMetrics()
      for await (data, hevc, color, hdr) in frames {
        guard let self, !self.ended else { return }
        do {
          let start = ProcessInfo.processInfo.systemUptime
          let starting = !s.streaming || misses > 0
          let present = backlog.withLock { $0.shouldPresent(starting: starting) }
          let decoded: Video.StreamOutput?
          do {
            decoded = try await self.video.decodeStream(data, hevc: hevc, color: color, present: present)
          } catch AnnexDecoder.DecodeError.sessionLost {
            guard !self.ended else { return }
            if misses == 0 { mdRequestIDR() }
            decoded = nil
          }
          guard !self.ended else { return }
          let detail = color.description(hevc: hevc, hostHDR: hdr)
          s.metrics.recordSunshine(
            detail, bytes: data.count, start: start, now: ProcessInfo.processInfo.systemUptime,
            delivered: present && decoded != nil, startup: &startup)
          switch decoded {
          case .reference:
            misses = 0
          case .picture(let image, let pq):
            let firstFrame = !s.streaming
            if firstFrame {
              s.clearStreamDeadline()
              s.streaming = true
              s.status = "Sunshine"
              s.streamIssue = ""
              s.post(.with { $0.misc.meetdeskEmbeddedActive = self.offer.id })
              self.attachController()
            }
            misses = 0
            let output = color.outputDescription(requested: negotiated.color, pq: pq)
            if s.streamOutput != output { s.streamOutput = output }
            if s.streamColor != detail { s.streamColor = detail }
            if s.activeColor != color { s.activeColor = color }
            if s.hostHDR != (color == .main10 && hdr) { s.hostHDR = color == .main10 && hdr }
            if firstFrame { s.reconcileStreamRates(launchFPS: fps, launchRate: rate) }
            self.pictures += 1
            s.display(image)
          case nil:
            misses += 1
            if misses == 5 { mdRequestIDR() }
            if misses >= 30 { throw Failure("连续多帧无法解码") }
          }
        } catch {
          self.fail(error.localizedDescription)
          return
        }
      }
    }
    let sequence = self.sequence
    native = true
    Self.worker.async { [weak self] in
      if signal.wait(timeout: .now()) == .success { return }
      let code = mdStart(
        version, info["GfeVersion"] ?? "", endpoint,
        modes, w, h, fps, rate, profile, key, iv,
        { ptr, n, hevc, ten, full, hdr, number, host, assembly in
          guard let ptr else { return 0 }
          sequence.withLock { $0.record(number, host: host, assembly: assembly) }
          let color: StreamColor = ten != 0 ? .main10 : full != 0 ? .high444 : .standard
          let data = Data(bytesNoCopy: ptr, count: Int(n), deallocator: .free)
          // The consumer may resume immediately, so publish and count atomically.
          return backlog.withLock { queue in
            guard case .enqueued = producer.yield((data, hevc != 0, color, hdr != 0)) else {
              return 0
            }
            queue.enqueued()
            return 1
          }
        },
        { [weak self] player, low, high in
          Task { @MainActor in self?.rumble(Int(player), low, high) }
        },
        { [weak self] reason in
          guard let self else { signal.signal(); return }
          self.terminated(reason)
        })
      if code == 0 {
        Task { @MainActor in self?.monitorFrames() }
        signal.wait()
      }
      // Only the serial worker waits here, never the native callback. Detach
      // input and resume RustDesk before draining the old control connection.
      DispatchQueue.main.sync { self?.nativeEnded(code) }
      mdStop(code == 0 ? 1 : 0, 1)
      producer.finish()
    }
  }
}
