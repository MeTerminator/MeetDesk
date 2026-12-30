import CryptoKit
import SwiftProtobuf
import SwiftUI

final class CursorBitmap {
  let image: CGImage
  let hotspot: CGPoint

  init?(_ data: Hbb_CursorData) {
    let w = Int(data.width), h = Int(data.height)
    guard (1...256).contains(w), (1...256).contains(h),
      let colors = try? unpack(data.colors, true), colors.count == w * h * 4,
      let provider = CGDataProvider(data: colors as CFData),
      let image = CGImage(
        width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
        decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { return nil }
    self.image = image
    hotspot = CGPoint(x: Int(data.hotx), y: Int(data.hoty))
  }

  func frame(at point: CGPoint, scale: CGSize) -> CGRect {
    CGRect(x: point.x - hotspot.x * scale.width, y: point.y - hotspot.y * scale.height,
      width: CGFloat(image.width) * scale.width, height: CGFloat(image.height) * scale.height)
  }
}

enum Mode: String, CaseIterable, Identifiable {
  case control, view, files, tunnel, terminal
  var id: String { rawValue }
  var title: String {
    switch self {
    case .control: "进入桌面"
    case .view: "观看模式"
    case .files: "文件传输"
    case .tunnel: "端口映射"
    case .terminal: "终端"
    }
  }
  var symbol: String {
    switch self {
    case .control: "cursorarrow.click.2"
    case .view: "eye"
    case .files: "folder"
    case .tunnel: "arrow.left.arrow.right"
    case .terminal: "terminal"
    }
  }
  var type: Hbb_ConnType {
    switch self {
    case .files: .fileTransfer
    case .tunnel: .portForward
    case .terminal: .terminal
    default: .defaultConn
    }
  }
  var desktop: Bool { self == .view || self == .control }
}
// Windows rich text controls require Shift+Return for a line break and one
// Unicode scalar per event. Keep iteration lazy so large pastes can be stopped.
struct WindowsText: Sequence, IteratorProtocol {
  private var scalars: String.UnicodeScalarView.Iterator
  private var previousCR = false
  init(_ text: String) { scalars = text.unicodeScalars.makeIterator() }

  mutating func next() -> Hbb_KeyEvent? {
    while let scalar = scalars.next() {
      let skip = previousCR && scalar.value == 10
      previousCR = scalar.value == 13
      if skip { continue }
      var event = Hbb_KeyEvent()
      event.press = true
      if previousCR || scalar.value == 10 {
        event.controlKey = .return
        event.modifiers = [.shift]
      } else {
        event.unicode = scalar.value
      }
      return event
    }
    return nil
  }
}

// The writer can be waiting on network backpressure when the user leaves control.
// Remember only downs that actually reached the writer, never queued intent.
private struct DesktopInputWrites {
  private(set) var generation: UInt64 = 0
  private var keys = Set<Hbb_KeyEvent>()
  private var buttons: Int32 = 0
  private var touching = false
  // The writer may not have reached the button-down yet. Preserve every
  // sample in a drag, even when the entire gesture is queued behind a send.
  private var queuedButtons: Int32 = 0
  final class Motion {
    var message: Hbb_Message
    init(_ message: Hbb_Message) { self.message = message }
  }
  var tail: Motion?

  mutating func canReplacePosition(_ message: Hbb_Message) -> Bool {
    guard case .mouseEvent(let mouse) = message.union else { return false }
    switch mouse.mask & 7 {
    case 1: queuedButtons |= mouse.mask >> 3
    case 2: queuedButtons &= ~(mouse.mask >> 3)
    default: break
    }
    return mouse.mask == 0 && queuedButtons == 0 && mouse.modifiers.isEmpty
  }

  mutating func invalidate(revoked: Bool) {
    generation &+= 1
    tail = nil
    queuedButtons = 0
    if revoked {
      touching = false
      keys.removeAll()
      buttons = 0
    }
  }

  mutating func shouldWrite(_ message: Hbb_Message, queued: UInt64) -> Bool {
    let current = generation == queued
    switch message.union {
    case .keyEvent(var key):
      if key.press { return current }
      let down = key.down
      key.down = false
      key.modifiers = []
      if down {
        if current { keys.insert(key) }
        return current
      }
      // Picture-in-picture must still release keys held on the remote desktop.
      let held = keys.remove(key) != nil
      return current || held
    case .pointerDeviceEvent(let pointer):
      switch pointer.meetdeskTouch.phase {
      case .down: touching = current
      case .up, .cancel:
        defer { touching = false }
        return touching
      case .move: return current && touching
      default: break
      }
    case .mouseEvent(let mouse):
      let button = mouse.mask >> 3
      switch mouse.mask & 7 {
      case 1:
        if current { buttons |= button }
      case 2:
        let held = buttons & button != 0
        buttons &= ~button
        return current || held
      default: break
      }
    default: break
    }
    return current
  }
}

@Observable @MainActor final class Session: Identifiable {
  let account: Account, device: Device, mode: Mode
  let wireless: WirelessDisplay?
  @ObservationIgnored var cancelWirelessTouch: (() -> Void)?
  var wire = Wire()
  var status = "正在申请会话授权"
  var route = ""
  var failure: String?
  var ready = false
  var stalledFrames = 0
  private(set) var decoderNotice = ""
  @ObservationIgnored private var inputWrites = DesktopInputWrites()
  var inputAllowed = true {
    didSet {
      if oldValue && !inputAllowed {
        cancelPasswordRequest()
        interruptQueuedLaunch()
        inputWrites.invalidate(revoked: true)
        cancelText()
      }
      if clipboard && oldValue != inputAllowed { clipSync.reset(active: canSyncClipboard) }
    }
  }
  // Tablet input is temporary. A new desktop starts with the saved two-way preference.
  enum PointerMode { case screen, trackpad, tablet }
  var pointerMode: PointerMode?
  var supportsScreenTouch: Bool { supportsNativeTouch || peer.meetdeskTouchSupported }
  var supportsNativeTouch: Bool {
    streaming && moon?.offer.touchscreen == true && mdTouchSupported() != 0
  }
  var viewport = Viewport()
  private struct ViewingPosition {
    let index: Int
    let name: String
    let viewport: Viewport
  }
  @ObservationIgnored private var retryPosition: ViewingPosition?

  private var viewingPosition: ViewingPosition? {
    // A retry that never received a frame must not replace the last viewed display.
    if let retryPosition { return retryPosition }
    guard image != nil, viewport.zoom > 1, peer.displays.indices.contains(index) else { return nil }
    return ViewingPosition(index: index, name: peer.displays[index].name, viewport: viewport)
  }

  func restoreViewingPosition() {
    guard let position = retryPosition else { return }
    retryPosition = nil
    guard position.index == index, peer.displays.indices.contains(index),
      position.name == peer.displays[index].name
    else { return }
    viewport = position.viewport
  }
  private var pendingText = 0
  private var textGeneration = 0
  var sendingText: Bool { pendingText > 0 }

  func cancelText() {
    guard sendingText else { return }
    textGeneration &+= 1
    pendingText = 0
  }

  func sendText(_ text: String) {
    guard wireless == nil, acceptsInput, ready, !text.isEmpty else { return }
    guard peer.platform.lowercased() == "windows", text.utf8.contains(10) || text.utf8.contains(13)
    else {
      post(
        .with {
          $0.keyEvent.seq = text
          $0.keyEvent.press = true
        })
      return
    }
    let generation = textGeneration
    let previous = writer
    inputWrites.tail = nil
    pendingText += 1
    writer = Task {
      defer { if generation == textGeneration { pendingText -= 1 } }
      await previous?.value
      do {
        var first = true
        for key in WindowsText(text) {
          guard acceptsInput, generation == textGeneration else { return }
          if !first { try await Task.sleep(for: .milliseconds(12)) }
          first = false
          guard acceptsInput, generation == textGeneration, !Task.isCancelled else { return }
          try await wire.send(Hbb_Message.with { $0.keyEvent = key })
        }
      } catch {
        if !Task.isCancelled { finish(error.localizedDescription) }
      }
    }
  }
  var watchdog: Task<Void, Never>?
  var closed = false
  var peer = Hbb_PeerInfo()
  private enum DisplayState { case available, missing, awaitingPicture }
  private var displayState = DisplayState.available
  var displayMissing: Bool { displayState == .missing }
  @ObservationIgnored private var displayRequest: UUID?
  private var displayRecovery: Task<Void, Never>?
  var pendingDisplay: Int?
  var displayNotice = ""
  private var switchTimeout: Task<Void, Never>?
  func clearDisplayRequest() {
    switchTimeout?.cancel()
    switchTimeout = nil
    pendingDisplay = nil
    displayRequest = nil
    displayNotice = ""
  }
  func displayTitle(_ i: Int) -> String {
    guard peer.displays.indices.contains(i) else { return "暂无可用显示屏" }
    let info = peer.displays[i]
    // A switch acknowledgement can precede the refreshed display list.
    let size = i == index && screen.width > 0 && screen.height > 0 ? screen : info
    var title = "显示屏 \(i+1) · \(size.width) × \(size.height)"
    if info.meetdeskRefreshRate > 0 { title += " · \(info.meetdeskRefreshRate) Hz" }
    if i == index { title += " · 当前" }
    if !info.friendlyName.isEmpty { title += "\n" + info.friendlyName }
    return title
  }
  func selectDisplay(_ target: Int, matching expected: Hbb_DisplayInfo) -> Bool {
    guard peer.displays.indices.contains(target), peer.displays[target] == expected else {
      return false
    }
    selectDisplay(target)
    return true
  }
  func selectDisplay(_ target: Int) {
    guard ready, !closed, mode.desktop, peer.displays.indices.contains(target) else { return }
    if let wireless, wireless.panel.confirmed || wireless.panel.target != target { return }
    if let pendingDisplay {
      if target != pendingDisplay { displayNotice = "正在切换到显示屏 \(pendingDisplay+1)" }
      return
    }
    guard target != index else { return }
    displayNotice = ""
    pendingDisplay = target
    displayRequest = UUID()
    post(.with { $0.misc.switchDisplay.display = Int32(target) })
    switchTimeout = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(5)) } catch { return }
      guard let self, self.pendingDisplay == target else { return }
      if self.wireless != nil { self.finish("切换到扩展屏超时"); return }
      self.clearDisplayRequest()
      self.displayNotice = "尚未收到切屏确认，可重新选择显示屏"
    }
  }
  var index = 0
  var screen = Hbb_DisplayInfo()
  var image: CGImage?
  var cursor: CGPoint?
  var mouseCaptured = false
  // Managed Sunshine leaves cursor composition to the control channel.
  var visibleCursor: CGPoint? {
    guard !mouseCaptured, streaming || !screen.cursorEmbedded, let cursor,
      (0...1).contains(cursor.x), (0...1).contains(cursor.y)
    else { return nil }
    return cursor
  }
  var cursorShape: CursorBitmap?
  private let cursorCache: NSCache<NSNumber, CursorBitmap> = {
    let cache = NSCache<NSNumber, CursorBitmap>()
    cache.totalCostLimit = 1024 * 1024
    cache.countLimit = 256
    return cache
  }()
  @ObservationIgnored private var desktopDecoder: Video?
  var video: Video {
    if let desktopDecoder { return desktopDecoder }
    let decoder = Video()
    desktopDecoder = decoder
    return decoder
  }
  @ObservationIgnored private(set) var pendingFrame: Task<Void, Never>?
  @ObservationIgnored private var frameWaiter: CheckedContinuation<Void, Never>?
  @ObservationIgnored private var frameDeadline: Task<Void, Never>?
  @ObservationIgnored private var skippedFrames = false
  let audio = AudioPlayer()
  var muted = false {
    didSet {
      guard muted != oldValue else { return }
      if muted { audio.stop() }
      guard mode.desktop, !commandOnly else { return }
      post(.with { $0.misc.option.disableAudio = muted ? .yes : .no })
    }
  }
  var clipboard = false
  var autoLock = false
  var blocked = false
  @ObservationIgnored var clipSync = ClipboardSync()
  private(set) var foreground = true
  func setForeground(_ active: Bool) {
    guard !closed, foreground != active else { return }
    if !active { suspendDesktopInput() }
    foreground = active
    resumeDesktopInputIfAvailable()
  }
  private func peerAtLeast(_ minimum: [Int]) -> Bool {
    let parts = peer.version.split(whereSeparator: { $0 == "." || $0 == "-" }).prefix(3).compactMap
    { Int($0) }
    return parts.count == 3 && !parts.lexicographicallyPrecedes(minimum)
  }
  var supportsUploadResume: Bool {
    ["windows", "linux", "macos"].contains(peer.platform.lowercased()) && peerAtLeast([1, 4, 2])
  }
  var supportsDownloadResume: Bool {
    if supportsUploadResume { return true }
    guard let flags = try? JSONSerialization.jsonObject(with: Data(peer.platformAdditions.utf8))
      as? [String: Any], let value = flags["meetdesk_download_offsets"] else { return false }
    return (value as? Bool) == true || (value as? String)?.lowercased() == "true"
  }
  var canUnlock: Bool {
    wireless == nil && mode == .control && !commandOnly && peerAtLeast([1, 5, 1])
      && HostPassword.system(peer.platform) != nil
      && HostPassword.system(peer.platform) == HostPassword.system(device.platform)
  }
  var canCaptureMouse: Bool {
    ready && acceptsInput && ["windows", "mac os", "macos"].contains(peer.platform.lowercased())
      && peerAtLeast([1, 4, 5])
  }
  var terminalVerification = TerminalVerification()
  @ObservationIgnored var passwordTask: Task<Void, Never>?
  var verifyingPassword = false
  var passwordNotice = ""
  private(set) var hostPassword: HostPassword?
  var hostControls = HostControls()
  func toggleHostMute() {
    guard ready, !closed, mode == .control, let muted = hostControls.muted else { return }
    post(.with { $0.misc.meetdeskHostMute = !muted })
  }
  var preset = Preset.get(60)
  var customKbps: Int32 = 0
  var fps: Int32 {
    get {
      preset.frames(refresh: screen.meetdeskRefreshRate, limit: screen.meetdeskPhysicalFpsLimit)
    }
    set { Preset.get(Int(newValue)).apply(self) }
  }
  var displayFPS: Int32 {
    if covered { return 5 }
    return streaming ? fps : min(144, fps)
  }
  var followDisplay: Bool { preset.id == 0 }
  var budget: Int32 {
    get { customKbps > 0 ? customKbps : preset.fixedKbps }
    set { customKbps = newValue }
  }
  var resizeCheck: Task<Void, Never>?
  var liveStreamSize: (width: Int32, height: Int32)?
  private(set) var covered = false
  var minLiveRate: Int32 = 1000
  func coverVideo(_ value: Bool) {
    guard mode.desktop, !closed, covered != value else { return }
    if value {
      surface?.refresh.stop()
      suspendDesktopInput()
    }
    if value { cancelPasswordRequest() }
    covered = value
    resumeDesktopInputIfAvailable()
    if ready {
      configureVideo()
      profile()
    }
  }
  @ObservationIgnored var pictureTiming = PictureTiming()
  @ObservationIgnored var metrics = VideoMetrics()
  let mapping = PadMapping()
  var streamPreparation: Task<Void, Never>?
  var resolutionTimeout: Task<Void, Never>?
  var streamIssue = ""
  var streamFailed = false { didSet { if streamFailed { pictureTiming.cancel() } } }
  var portRetries = 0
  // Effective preference at negotiation time, before the local codec probe.
  var streamHDRPreference = false
  var requestedHDR = false
  var activeColor = StreamColor.standard
  var streamColor = ""
  var streamOutput = ""
  var negotiationNote = ""
  var hostHDR = false
  var hdr = false
  var chroma444 = false
  var preferSoftware = false
  private var softwareFallback = false
  var software: Bool { preferSoftware || softwareFallback }
  var preferStream = true
  var streaming = false {
    didSet { if streaming { retireDesktopDecoder() } }
  }
  var secure = false
  var round: UInt32 = 0
  var moon: Moonlight?
  // The host keeps its process alive while RustDesk supplies the picture.
  // This offer is scoped to this authenticated session and this display.
  @ObservationIgnored var fallbackRefresh: Task<Void, Never>?
  @ObservationIgnored private var pauseExpiry: Task<Void, Never>?
  var pausedStream: PausedStream? {
    didSet {
      pauseExpiry?.cancel()
      pauseExpiry = nil
      guard let start = pausedStream?.pausedAt else { return }
      pauseExpiry = Task { [weak self] in
        do { try await Task.sleep(until: start + PausedStream.lifetime, clock: .continuous) }
        catch { return }
        guard !Task.isCancelled, self?.pausedStream?.pausedAt == start else { return }
        self?.pausedStream = nil
      }
    }
  }
  @ObservationIgnored var streamDeadline: (resume: Bool, timer: Task<Void, Never>)?
  var streamChannel = 0
  var controllerConnected = false
  var requestedGamepad = false
  @ObservationIgnored weak var surface: RemoteInput.Surface?
  private(set) var inPip = false
  private var mayControl: Bool {
    !displayMissing && mode == .control && !commandOnly && inputAllowed && !inPip && !closed
      && (wireless == nil || (wireless?.connected == true && wireless?.panel.accepts(index) == true && image != nil))
  }
  // Negotiate native gamepad support before playback, but never send input
  // to a replacement monitor until a picture has actually arrived.
  var needsGamepad: Bool { controllerConnected && mayControl && foreground && !covered && !mapping.enabled }
  var controlEnabled: Bool { mayControl && displayState == .available }
  var acceptsInput: Bool { controlEnabled && foreground && !covered }
  func canSendDesktopPower(shutdown: Bool) -> Bool {
    wireless == nil && ready && !closed && acceptsInput && !peer.platform.isEmpty
      && peer.platform.lowercased() != "android" && (!shutdown || peer.meetdeskShutdownSupported)
  }
  var allowsDesktopShortcuts: Bool {
    wireless == nil && ready && mode.desktop && !commandOnly && foreground && !covered && !inPip && !closed
  }
  var canConfigureClipboard: Bool {
    wireless == nil && ready && mode == .control && !commandOnly && !inPip && !closed && foreground && !covered
  }

  private func suspendDesktopInput() {
    // Local capture and watch gestures also need cleanup in a view-only session.
    guard mode.desktop else { return }
    cancelWirelessTouch?()
    cancelText()
    surface?.releaseAll()
    mapping.release()
    moon?.detachControllers()
    interruptQueuedLaunch()
    inputWrites.invalidate(revoked: false)
  }

  private func resumeDesktopInputIfAvailable() {
    if clipboard { clipSync.reset(active: canSyncClipboard) }
    if wireless == nil && ready && acceptsInput { refreshControllers() }
  }

  func setPictureMode(_ active: Bool) {
    guard active != inPip else { return }
    if active {
      surface?.refresh.stop()
      suspendDesktopInput()
    }
    if active { cancelPasswordRequest() }
    inPip = active
    resumeDesktopInputIfAvailable()
  }
  enum DeviceCommand { case power, catalog }
  var deviceCommand: DeviceCommand?
  var commandOnly: Bool { deviceCommand != nil }
  var launchID: String?
  var voiceID: Int64 = 0
  var mic: (any VoiceInput)?
  var voiceStatus = "麦克风已关闭"
  var permissionID: UUID?
  var lastVoiceRequest: Int64 = 0
  var queuedVoiceFrames = 0
  @ObservationIgnored var makeVoiceInput: () -> any VoiceInput = { Microphone() }
  var selectedDisplayKey: Int32? {
    hostControls.selectedKey(peer.displays, index: index)
  }
  var menu = StartMenu()
  @ObservationIgnored var queuedAppRequest: UUID?
  var quickLaunchPending = false
  var appTimeout: Task<Void, Never>?
  var delay: UInt32 = 0
  var files = Files()
  var terminal = Terminal()
  var tunnel = Tunnel()
  var mappingGrant: Grant?
  weak var mappingParent: Session?
  var mappingError = ""
  var mappings = [Session]()
  func removeMapping(_ child: Session) {
    child.finish()
    mappings.removeAll { $0 === child }
  }
  func addMapping() -> Session? {
    guard mode == .tunnel, ready, !closed, mappings.count < 16, tunnel.valid, let mappingGrant
    else { return nil }
    let child = Session(account, device, .tunnel, forceRelay)
    mappingError = ""
    child.mappingParent = self
    child.tunnel.host = tunnel.host.trimmingCharacters(in: .whitespacesAndNewlines)
    child.tunnel.remote = tunnel.remote
    child.tunnel.local = tunnel.local
    mappings.append(child)
    Task { await child.run(shared: mappingGrant) }
    return child
  }
  var lease: Task<Void, Never>?
  var writer: Task<Void, Never>?
  @ObservationIgnored private var queuedVideoUpdate: UUID?
  @ObservationIgnored private var loginOptions: Hbb_OptionMessage?
  @ObservationIgnored var queuedStreamUpdate: UUID?
  private(set) var path: String?
  private var ticket: SessionGrants.Ticket?
  private var started = false
  let forceRelay: Bool
  init(_ account: Account, _ device: Device, _ mode: Mode, _ forceRelay: Bool,
    wireless: WirelessDisplay? = nil) {
    self.account = account
    self.device = device
    self.mode = mode
    self.forceRelay = forceRelay
    self.wireless = wireless
    if wireless != nil {
      index = -1
      muted = true
      preferStream = false
      pointerMode = .screen
    }
  }
  // Copy presentation settings only. A reconnect must never repeat a launch command.
  func replacement(mode newMode: Mode? = nil, toggleRelay: Bool = false) -> Session {
    let next = Session(account, device, newMode ?? mode, toggleRelay ? !forceRelay : forceRelay)
    guard wireless == nil else {
      next.finish("请在电脑上重新发出副屏邀请")
      return next
    }
    next.menu.pinned = menu.pinned
    if mode.desktop && next.mode.desktop { next.retryPosition = viewingPosition }
    next.hdr = hdr
    next.preferSoftware = preferSoftware
    next.chroma444 = chroma444
    next.preset = preset
    next.preferStream = preferStream
    next.muted = muted
    next.customKbps = customKbps
    next.tunnel.host = tunnel.host
    next.tunnel.remote = tunnel.remote
    next.tunnel.local = tunnel.local
    return next
  }
  func finish(_ reason: String? = nil) {
    guard !closed else { return }
    account.unregister(self)
    cancelAppRequest()
    clipboard = false
    clipSync.reset(active: false)
    clearDisplayRequest()
    displayRecovery?.cancel()
    displayRecovery = nil
    surface?.stopCapture()
    surface?.refresh.stop()
    mapping.release()
    cancelText()
    closed = true
    if wireless != nil { image = nil; cursor = nil; cursorShape = nil }
    cancelPasswordRequest()
    terminalVerification = TerminalVerification()
    ready = false
    failure = reason
    if let parent = mappingParent, !parent.closed {
      if let reason { parent.mappingError = tunnel.host + ":" + tunnel.remote + " · " + reason }
      parent.mappings.removeAll { $0 === self }
    }
    if mode == .terminal { terminal.freeze() }
    watchdog?.cancel()
    lease?.cancel()
    writer?.cancel()
    retireDesktopDecoder()
    stopStream()
    wire.close()
    stopVoice(notify: false)
    audio.stop()
    mappingGrant = nil
    for child in mappings { child.finish() }
    mappings = []
    tunnel.stop()
    if mode == .files, reason != nil { files.interrupt() } else { files.stop() }
    releaseGrant()
  }
  private func releaseGrant() {
    ticket?.finish()
    ticket = nil
    path = nil
  }
  static func validate(_ grant: Grant, target: String, controller: String) throws {
    guard grant.target == "m" + target.prefix(23),
      grant.controller == "m" + controller.prefix(23), !grant.id.isEmpty,
      grant.id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
    else { throw Failure("会话授权无效") }
  }
  func check() throws { if closed || Task.isCancelled { throw CancellationError() } }
  func run(group: Bool = false, shared: Grant? = nil) async {
    guard !started, !closed else { return }
    started = true
    defer { wireless?.release(account) }
    account.register(self, wireless: wireless != nil) { [weak self] in
      guard let self else { return }
      self.finish(self.account.blocked ? "客户端已锁定" : "请先关闭当前连接")
    }
    guard !closed else { return }
    if mode.desktop { pictureTiming.begin(at: ProcessInfo.processInfo.systemUptime) }
    // The device sheet has one deadline, including authorization and login.
    if deviceCommand == .catalog { startAppTimeout() }
    guard let welcome = account.welcome else { return finish("请重新登录") }
    do {
      try await account.pulse(starting: true)
      try check()
      let grant: Grant
      defer { releaseGrant() }
      if let wireless {
        guard shared == nil, !group else { throw Failure("无线副屏授权无效") }
        status = "正在接受副屏邀请"
        grant = try await wireless.accept(self)
      } else if let shared, mode == .tunnel {
        try Self.validate(shared, target: device.id, controller: welcome.deviceId)
        grant = shared
      } else {
        let key = SessionGrants.Key(target: device.id, mode: mode.rawValue)
        let request = account.grants.request(
          key,
          create: { [weak self, account] in
            guard self?.closed == false else { throw CancellationError() }
            let raw = try await account.call(
              "POST", "sessions", ["target": key.target, "mode": key.mode])
            let value = try JSONDecoder().decode(Grant.self, from: raw)
            try Self.validate(value, target: key.target, controller: welcome.deviceId)
            return value
          },
          revoke: { [account] value in
            _ = try? await account.call("DELETE", "sessions/" + value.id)
          })
        ticket = request
        grant = try await request.result.value
      }
      try check()
      guard (grant.wirelessDisplay == true) == (wireless != nil) else { throw Failure("会话授权类型无效") }
      let active = "sessions/" + grant.id
      if shared == nil {
        path = active
        lease = Task {
          do {
            while !Task.isCancelled {
              try await Task.sleep(for: .seconds(3))
              try await account.pulse()
              try await account.call("GET", active)
            }
          } catch {
            guard !Task.isCancelled else { return }
            finish(error is Account.ServiceError ? error.localizedDescription : "与授权服务的连接已中断")
          }
        }
      }
      if group && mode == .tunnel {
        mappingGrant = grant
        ready = true
        while !closed { try await Task.sleep(for: .milliseconds(250)) }
        return
      }
      let network = welcome.transport
      if !forceRelay, network.forceRelay != true {
        status = "正在尝试局域网直连"
        if let raw = try? await account.call("GET", active + "/direct"),
          let offer = try? JSONDecoder().decode(Offer.self, from: raw),
          let key = Data(base64Encoded: offer.key)
        {
          try check()
          let direct = await wire.direct(Wire.lanCandidates(offer.lan), target: grant.target, key: key) {
            [http = account.http] candidate, address in
            try candidate.connect(address, 0, http, seconds: 12, lan: true)
          }
          if let direct {
            if closed || Task.isCancelled { direct.close(); throw CancellationError() }
            wire = direct
            route = "局域网直连"
          }
        }
      }
      try check()
      if route.isEmpty {
        status = "正在连接加密中继"
        wire = Wire()
        try await wire.relay(grant.target, network, mode.type, account.http)
        route = "加密中继"
      }
      try check()
      status = "正在验证主机"
      guard case .hash(let hash) = try await wire.message().union else { throw Failure("登录质询无效") }
      try check()
      if (mode == .control || mode == .terminal) && !commandOnly, wireless == nil, wire.encrypted,
        let signingKey = wire.hostSigningKey, let transportKey = Data(base64Encoded: network.key) {
        hostPassword = HostPassword(server: account.base, ca: account.caFingerprint,
          controller: welcome.deviceId, target: device.id, platform: device.platform,
          transportKey: transportKey, hostSigningKey: signingKey)
      }
      let first = SHA256.hash(data: Data((grant.secret + hash.salt).utf8))
      let password = Data(SHA256.hash(data: Data(first) + Data(hash.challenge.utf8)))
      var login = Hbb_LoginRequest()
      login.username = grant.target
      login.myID = grant.controller
      login.myName = UIDevice.current.model
      login.myPlatform = "iOS"
      login.version = "1.4.7"
      login.password = password
      login.option = options()
      if mode.desktop && !commandOnly { loginOptions = login.option }
      switch mode {
      case .files:
        login.fileTransfer = .with {
          $0.dir = files.initial
          $0.showHidden = files.hidden
        }
      case .terminal:
        login.terminal = .with {
          $0.meetdeskResume = true
          $0.meetdeskVerify = hostPassword != nil && terminalVerification.offer(platform: device.platform)
        }
      case .tunnel: login.portForward = tunnel.destination
      default: break
      }
      try await wire.send(Hbb_Message.with { $0.loginRequest = login })
      try check()
      wire.connected()
      status = "等待主机响应"
      watchdog = Task {
        try? await Task.sleep(for: .seconds(mode.desktop ? 120 : 20))
        if !Task.isCancelled && !ready { finish("等待主机响应超时") }
      }
      while !closed {
        let msg = try await wire.message()
        try check()
        try await receive(msg)
      }
    } catch is CancellationError { finish() } catch { finish(error.localizedDescription) }
  }
  private var desktopCodec: Hbb_SupportedDecoding.PreferCodec {
    if software { return .vp9 }
    // The Linux Wayland host enables its software AVC encoder only on an explicit
    // H.264 request. Prefer HEVC there once the host advertises an encoder.
    let platform = peer.platform.isEmpty ? device.platform : peer.platform
    if platform.lowercased() == "linux" && !peer.encoding.h265 { return .h264 }
    return .h265
  }

  // Sending supportedDecoding makes the host reconsider the shared encoder.
  // Rate changes leave decoder capabilities and service subscriptions intact.
  func videoOptions() -> Hbb_OptionMessage {
    .with {
      $0.customFps = covered ? 5 : min(144, fps)
      let pixels = max(400000, Double(screen.width) * Double(screen.height))
      let kbps = covered ? 500 : budget
      let q =
        kbps > 0 && screen.width > 0
        ? Int32(max(10, min(2000, (Double(kbps) * 50000 / pixels).rounded()))) : preset.quality
      $0.customImageQuality = q << 8
      if q == 0 { $0.imageQuality = .balanced }
    }
  }

  func configureVideo() {
    guard mode.desktop, !commandOnly else { return }
    let option = videoOptions()
    // Each update carries both FPS and quality. A newer pair supersedes one
    // waiting behind a network write, independently of Sunshine activation.
    let token = UUID()
    queuedVideoUpdate = token
    post(.with { $0.misc.option = option }, videoUpdate: token)
  }

  private func reconcileLoginOptions(_ sent: Hbb_OptionMessage) {
    let current = options()
    guard current != sent else { return }
    // The target display and its limits are first known after login.
    var delta = Hbb_OptionMessage()
    if current.customFps != sent.customFps || current.customImageQuality != sent.customImageQuality
      || current.imageQuality != sent.imageQuality
    {
      delta = videoOptions()
    }
    if current.supportedDecoding != sent.supportedDecoding {
      delta.supportedDecoding = current.supportedDecoding
    }
    if current.disableAudio != sent.disableAudio { delta.disableAudio = current.disableAudio }
    if current.disableClipboard != sent.disableClipboard { delta.disableClipboard = current.disableClipboard }
    post(.with { $0.misc.option = delta })
  }

  func options() -> Hbb_OptionMessage {
    .with {
      if commandOnly {
        $0.disableClipboard = .yes
        $0.disableAudio = .yes
        $0.showRemoteCursor = .no
        return
      }
      $0 = videoOptions()
      $0.disableClipboard = wireless == nil && mode == .control && clipboard && inputAllowed ? .no : .yes
      $0.disableAudio = wireless != nil || muted || !mode.desktop ? .yes : .no
      $0.showRemoteCursor = .yes
      $0.supportedDecoding = .with {
        $0.abilityVp8 = 1
        $0.abilityVp9 = 1
        $0.abilityH264 = software ? 0 : 1
        $0.abilityH265 = software ? 0 : 1
        $0.prefer = desktopCodec
      }
    }
  }
  // Frames on a different display can have the same dimensions and codec but
  // reference a different picture. Never carry decoder state between them.
  func resetDesktopDecoder() {
    retireDesktopDecoder()
    stalledFrames = 0
    decoderNotice = ""
    metrics = VideoMetrics()
  }

  private func lostDisplay() {
    if !displayMissing {
      leaveDisplay()
      interruptQueuedLaunch()
      displayState = .missing
      cursor = nil
      let active = streaming
      stopStream()
      if !active { resetDesktopDecoder() }
    }
    guard displayRecovery == nil, pendingDisplay == nil, !peer.displays.isEmpty else { return }
    // A host-initiated switch may follow the topology on the video channel.
    displayRecovery = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
      self?.recoverDisplay()
    }
  }

  func recoverDisplay() {
    displayRecovery?.cancel()
    displayRecovery = nil
    guard displayMissing, pendingDisplay == nil, !peer.displays.isEmpty else { return }
    let same = peer.displays.firstIndex { !screen.name.isEmpty && $0.name == screen.name }
    let primary = peer.displays.firstIndex { $0.x == 0 && $0.y == 0 }
    selectDisplay(same ?? primary ?? 0)
  }

  private func displayReturned() {
    displayRecovery?.cancel()
    displayRecovery = nil
    clearDisplayRequest()
    displayState = .awaitingPicture
  }

  func displayPictureReceived() {
    guard displayState == .awaitingPicture, !closed else { return }
    displayState = .available
    resumeDesktopInputIfAvailable()
  }

  private func leaveDisplay() {
    pictureTiming.cancel()
    // Preserve releases for buttons already sent, but discard gestures and
    // queued input whose coordinates or focus belonged to the previous screen.
    cancelText()
    surface?.releaseAll()
    mapping.clearMapped()
    inputWrites.invalidate(revoked: false)
    surface?.last = CGPoint(x: 0.5, y: 0.5)
    viewport = Viewport()
    image = nil
    peer.clearResolutions()
  }

  // Either a topology update or SwitchDisplay can report the new mode first.
  // A second notification for the same dimensions must keep this negotiation.
  private func desktopDisplayChanged() {
    // A resolution change also restarts capture without leaving the display.
    pictureTiming.cancel()
    cursor = nil
    // The host refreshes RustDesk on the active-to-zero transition.
    if !streaming {
      resetDesktopDecoder()
      post(.with { $0.misc.refreshVideo = true })
    }
    requestStream()
    if displayFPS <= 60 { surface?.refresh.stop() }
  }

  private func fallBackToSoftware() {
    softwareFallback = true
    status = "已切换软件解码"
    if streamStarting { stopStream() }
    resetDesktopDecoder()
    configure()
    post(.with { $0.misc.refreshVideo = true })
  }

  private func validateDesktopSize(_ width: Int32, _ height: Int32) throws {
    guard (1...16384).contains(width), (1...16384).contains(height) else {
      throw Failure("不支持的屏幕尺寸")
    }
  }

  // Persist only an explicit selection. Automatic fallback is local to this session.
  func selectDecoder(software enabled: Bool, defaults: UserDefaults = .standard) {
    guard mode.desktop, ready, !closed, !commandOnly else { return }
    defaults.set(enabled, forKey: "software")
    // Confirming the active fallback changes future sessions, not this decoder.
    let changed = software != enabled
    preferSoftware = enabled
    softwareFallback = false
    guard changed else { return }
    if !streaming { resetDesktopDecoder() }
    if status == "已切换软件解码" { status = "已连接" }
    requestStream()
    configure()
    post(.with { $0.misc.refreshVideo = true })
  }

  func configure() {
    let option = options()
    post(.with { $0.misc.option = option })
  }
  func post(
    _ msg: Hbb_Message, voiceRequest: Int64? = nil, relayID: UUID? = nil, videoUpdate: UUID? = nil
  ) {
    guard ready, !closed else { return }
    if let wireless, !wireless.allows(msg, session: self) { return }
    // Host passwords have a dedicated, foreground-only route. They must never
    // wait behind unrelated messages in the general desktop write queue.
    if case .osLogin = msg.union { return }
    if case .meetdeskTerminalPassword = msg.misc.union { return }
    if let deviceCommand {
      guard case .misc(let misc) = msg.union else { return }
      switch (deviceCommand, misc.union) {
      case (.catalog, .meetdeskStartMenuRequest("list")), (.power, .meetdeskShutdown(true)),
        (.power, .restartRemoteDevice(true)): break
      default: return
      }
    }
    if sendingText {
      switch msg.union {
      case .mouseEvent(let event) where event.mask & 7 == 1: cancelText()
      // Hardware key pairs are routed at key-down by the input surface.
      // Only a plain, one-shot Esc from the on-screen keyboard cancels here.
      case .keyEvent(let key) where key.press && key.controlKey == .escape
        && key.modifiers.allSatisfy({ $0 == .capsLock || $0 == .numLock }):
        cancelText()
        return
      default: break
      }
    }
    let inputGeneration: UInt64?
    var desktopPower: Bool?
    switch msg.union {
    case .misc(let misc) where deviceCommand == nil && (misc.restartRemoteDevice || misc.meetdeskShutdown):
      guard canSendDesktopPower(shutdown: misc.meetdeskShutdown) else { return }
      desktopPower = misc.meetdeskShutdown
      inputGeneration = inputWrites.generation
    case .keyEvent, .mouseEvent, .pointerDeviceEvent:
      guard acceptsInput else { return }
      inputGeneration = inputWrites.generation
    default: inputGeneration = nil
    }
    if mode == .view {
      switch msg.union {
      case .misc(let misc):
        switch misc.union {
        case .option, .refreshVideo, .switchDisplay, .captureDisplays, .meetdeskEmbeddedRequest,
          .meetdeskEmbeddedActive, .meetdeskMoonlightRelay, .meetdeskStreamProfile:
          break
        default: return
        }
      default: return
      }
    }
    let clipGeneration: UInt64?
    switch msg.union {
    case .clipboard, .multiClipboards:
      guard canSyncClipboard else { return }
      clipGeneration = clipSync.generation
    default: clipGeneration = nil
    }
    // Commands may sit behind a large packet. A canceled or expired request must
    // never start an app after the user has returned to another screen.
    let request: UUID?
    if case .meetdeskStartMenuRequest(let value) = msg.misc.union {
      guard menu.state.pending, value == "list" || acceptsInput else { return }
      request = UUID()
      queuedAppRequest = request
    } else {
      request = nil
    }
    // Offers precede playback. Once live, each profile is a complete replacement.
    // Active/zero transitions must stay ordered so the host refreshes RustDesk.
    let streamUpdate: UUID?
    switch msg.misc.union {
    case .meetdeskEmbeddedRequest, .meetdeskStreamProfile:
      streamUpdate = UUID()
      queuedStreamUpdate = streamUpdate
    default: streamUpdate = nil
    }
    let switchRequest: UUID?
    if case .switchDisplay = msg.misc.union {
      guard let displayRequest else { return }
      switchRequest = displayRequest
    } else { switchRequest = nil }
    // Only replace an adjacent absolute move that has not started writing.
    // All other packets, including clicks and stream switches, are barriers.
    let motion: DesktopInputWrites.Motion?
    if inputWrites.canReplacePosition(msg) {
      if let tail = inputWrites.tail {
        tail.message = msg
        return
      }
      motion = DesktopInputWrites.Motion(msg)
    } else { motion = nil }
    inputWrites.tail = motion
    let previous = writer
    writer = Task {
      await previous?.value
      if let motion, inputWrites.tail === motion { inputWrites.tail = nil }
      let msg = motion?.message ?? msg
      guard !closed else { return }
      if let switchRequest, displayRequest != switchRequest { return }
      if mode == .files {
        guard await files.prepareWrite(msg), !closed else { return }
      }
      if case .terminalAction(let action) = msg.union, !terminal.canSend(action) { return }
      // A resumed stream can share the old offer ID, but never the same relay.
      if let relayID {
        guard let moon, !moon.stopped, moon.relayID == relayID else { return }
      }
      if let videoUpdate {
        guard queuedVideoUpdate == videoUpdate else { return }
        queuedVideoUpdate = nil
      }
      if let streamUpdate {
        guard queuedStreamUpdate == streamUpdate else { return }
        queuedStreamUpdate = nil
      }
      if let request {
        guard queuedAppRequest == request else { return }
        queuedAppRequest = nil
      }
      if let desktopPower, !canSendDesktopPower(shutdown: desktopPower) { return }
      if let inputGeneration {
        guard inputAllowed, inputWrites.shouldWrite(msg, queued: inputGeneration) else { return }
      }
      if let clipGeneration, !canSyncClipboard || clipSync.generation != clipGeneration { return }
      if let voiceRequest, voiceRequest != voiceID { return }
      do {
        var outgoing = msg
        if case .misc(let misc) = msg.union, case .option(let option) = misc.union,
          option.disableClipboard == .no, !clipboard || !inputAllowed
        {
          outgoing.misc.option.disableClipboard = .yes
        }
        try await wire.send(outgoing)
        // Commit the subscription together with the switch. An immediate
        // acknowledgement may already have cleared the request during send.
        if switchRequest != nil, !closed {
          try await wire.send(Hbb_Message.with {
            $0.misc.captureDisplays.set = [msg.misc.switchDisplay.display]
          })
        }
        if let voiceRequest, case .audioFrame = msg.union { voiceFrameSent(voiceRequest) }
      } catch {
        if voiceRequest != nil { stopVoice(notify: false, reason: "麦克风通道已断开") }
        finish(error.localizedDescription)
      }
    }
  }
  private func releaseFrameWaiter() {
    frameDeadline?.cancel()
    frameDeadline = nil
    frameWaiter?.resume()
    frameWaiter = nil
  }

  // A successful handoff no longer needs the RustDesk reference frames or pixel
  // pool. Keep the last displayed image and the incoming stream's metrics intact.
  private func retireDesktopDecoder() {
    pendingFrame?.cancel()
    pendingFrame = nil
    desktopDecoder = nil
    skippedFrames = false
    releaseFrameWaiter()
  }

  // The single wire reader can already be waiting when the user selects Moonlight.
  func limitFrameWaitForStream() {
    guard frameWaiter != nil, frameDeadline == nil, streamStarting else { return }
    frameDeadline = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
      guard let self, !Task.isCancelled else { return }
      self.frameDeadline = nil
      guard self.streamStarting else { return }
      // Keep just one decode in flight even if the underlying codec is stuck.
      self.skippedFrames = true
      self.releaseFrameWaiter()
    }
  }

  private func desktopFrameFinished() {
    pendingFrame = nil
    releaseFrameWaiter()
    if skippedFrames {
      // Skipped deltas break the reference chain. Refresh once the codec drains.
      resetDesktopDecoder()
      post(.with { $0.misc.refreshVideo = true })
    }
  }

  // Normally wait at the next video group to keep references ordered and memory bounded.
  func receive(_ msg: Hbb_Message) async throws {
    guard ready, mode.desktop, !commandOnly, case .videoFrame(let frame) = msg.union else {
      try await handle(msg)
      return
    }
    guard !displayMissing, !streaming, !skippedFrames, frame.display == index else { return }
    let decoder = video
    if pendingFrame != nil {
      await withCheckedContinuation {
        frameWaiter = $0
        limitFrameWaitForStream()
      }
    }
    try check()
    guard !streaming, !skippedFrames, decoder === desktopDecoder else { return }
    pendingFrame = Task {
      defer { if !Task.isCancelled { desktopFrameFinished() } }
      guard !Task.isCancelled, !closed, !streaming, decoder === desktopDecoder else { return }
      do {
        try await handle(msg)
      } catch {
        if !Task.isCancelled && !closed && !streaming && decoder === desktopDecoder {
          finish(error.localizedDescription)
        }
      }
    }
  }

  func handle(_ msg: Hbb_Message) async throws {
    if case .testDelay(let t) = msg.union, !t.fromClient {
      delay = t.lastDelay
      try await wire.send(msg)
      return
    }
    if case .closeReason(let reason) = msg.misc.union {
      throw Failure(reason.isEmpty ? "远端已断开" : reason)
    }
    if case .meetdeskTerminalChallenge(let platform) = msg.misc.union {
      try beginTerminalVerification(platform)
      return
    }
    if !ready {
      guard case .loginResponse(let reply) = msg.union else { return }
      guard !terminalVerification.waiting else { throw Failure("终端验证尚未完成") }
      guard case .peerInfo(let info) = reply.union else {
        throw Failure(reply.error.isEmpty ? "主机拒绝连接" : reply.error)
      }
      watchdog?.cancel()
      let sent = loginOptions ?? options()
      loginOptions = nil
      if mode == .terminal {
        try completeTerminalVerification(platform: info.platform)
      }
      peer = info
      hostControls = HostControls(info.platformAdditions)
      index = wireless == nil ? Int(info.currentDisplay) : -1
      ready = true
      status = "已连接"
      if let wireless {
        guard mode == .control, !commandOnly else { throw Failure("无线副屏会话无效") }
        try wireless.panel.begin(info, platform: device.platform, controls: hostControls)
        status = "正在创建扩展屏"
        post(.with { $0.misc.toggleVirtualDisplay = .with { $0.display = 0; $0.on = true } })
        return
      }
      if commandOnly {
        if deviceCommand == .catalog { requestApps() }
        return
      }
      switch mode {
      case .view, .control:
        guard peer.displays.indices.contains(index) else { throw Failure("主机没有可用显示器") }
        screen = peer.displays[index]
        try validateDesktopSize(screen.width, screen.height)
        if mode == .control {
          mapping.start(self)
          if let id = launchID, info.platform.lowercased() == "windows" {
            launchID = nil
            if id == "#task" {
              post(
                .with {
                  $0.keyEvent.controlKey = .escape
                  $0.keyEvent.modifiers = [.control, .shift]
                  $0.keyEvent.press = true
                })
            } else if id == "#e" || id == "#i" {
              post(
                .with {
                  $0.keyEvent.chr = id == "#e" ? 101 : 105
                  $0.keyEvent.modifiers = [.meta]
                  $0.keyEvent.press = true
                })
            } else if let app = menu.pinned.first(where: { $0.id == id }) {
              requestApps(app, quickLaunch: true)
            }
          }
        }
        reconcileLoginOptions(sent)
        requestStream()
      case .files: files.start(self)
      case .terminal: terminal.start(self)
      case .tunnel: try tunnel.start(self)
      }
      return
    }
    if let wireless, try handleWireless(msg, wireless) { return }
    if case .misc(let misc) = msg.union, case .meetdeskStartMenuReply(let json) = misc.union {
      guard menu.state.pending else { return }
      menu.receive(json)
      completeAppRequest()
      return
    }
    // Windows can enter the sign-in screen after advertising Start Menu support.
    // Handle this for catalog-only connections too, before discarding desktop events.
    if case .meetdeskSecureDesktop(let active) = msg.misc.union, mode.desktop {
      guard active != secure else { return }
      secure = active
      if active { pictureTiming.cancel(); interruptSecureDesktopRequest() }
      if !commandOnly { requestStream() }
      return
    }
    guard !commandOnly else { return }
    switch mode {
    case .files: try files.handle(msg)
    case .terminal: try terminal.handle(msg.terminalResponse)
    case .tunnel: tunnel.handle(msg.portForwardChannel)
    default:
      switch msg.union {
      case .videoFrame(let frame) where !displayMissing && frame.display == index && !streaming:
        let codec: String
        let requiresVideoToolbox: Bool
        let group: Hbb_EncodedVideoFrames
        switch frame.union {
        case .vp8S(let frames): (codec, requiresVideoToolbox, group) = ("VP8", false, frames)
        case .vp9S(let frames): (codec, requiresVideoToolbox, group) = ("VP9", false, frames)
        case .h264S(let frames): (codec, requiresVideoToolbox, group) = ("H.264", true, frames)
        case .h265S(let frames): (codec, requiresVideoToolbox, group) = ("HEVC", true, frames)
        default: throw Failure("主机未提供支持的视频格式")
        }
        // H.26x frames already in flight can arrive after requesting libvpx.
        // They must not restart VideoToolbox or exhaust the VPx stall counter.
        if software && requiresVideoToolbox {
          if decoderNotice.isEmpty {
            decoderNotice = "软件解码不支持当前 \(codec) 码流，等待 VP8 或 VP9，可切换自动解码"
          }
          return
        }
        let start = ProcessInfo.processInfo.systemUptime
        let decoded: CGImage?
        let decoder = video
        do { decoded = try await decoder.decode(frame) } catch AnnexDecoder.DecodeError.sessionLost {
          guard decoder === desktopDecoder, !streaming, !closed else { return }
          if stalledFrames == 0 { post(.with { $0.misc.refreshVideo = true }) }
          decoded = nil
        } catch {
          guard decoder === desktopDecoder, !streaming, !closed else { return }
          guard !software else { throw error }
          fallBackToSoftware()
          return
        }
        guard decoder === desktopDecoder, !streaming, !closed else { return }
        // The decoder consumes each encoded frame but submits only the last image.
        var bytes = 0, inputs = 0
        for packet in group.frames where !packet.data.isEmpty {
          bytes += packet.data.count
          inputs += 1
        }
        metrics.record(
          codec, stream: false, bytes: bytes, inputs: inputs, start: start,
          now: ProcessInfo.processInfo.systemUptime, delivered: decoded != nil)
        if let next = decoded {
          if let wireless {
            try await wireless.firstPicture(self, width: next.width, height: next.height)
            guard !closed, decoder === desktopDecoder else { return }
            status = "无线副屏已连接"
          }
          stalledFrames = 0
          if !decoderNotice.isEmpty { decoderNotice = "" }
          display(next)
        }
        if decoded == nil {
          stalledFrames += 1
          if stalledFrames == 10 { post(.with { $0.misc.refreshVideo = true }) }
          if stalledFrames >= 60 {
            guard !software else { throw Failure("无法解码主机画面") }
            fallBackToSoftware()
          }
        }
      case .audioFrame(let f) where !closed && !muted: audio.play(f.data)
      case .voiceCallResponse(let response): accepted(response)
      case .voiceCallRequest(let request) where !request.isConnect && voiceID != 0:
        stopVoice(notify: false, reason: "被控端已关闭麦克风映射")
      case .messageBox(let box):
        if !hostControls.receive(box.msgtype, title: box.title, text: box.text) {
          status = box.text
        }
      case .cursorData(let data):
        if let shape = CursorBitmap(data) {
          cursorCache.setObject(shape, forKey: NSNumber(value: data.id),
            cost: shape.image.bytesPerRow * shape.image.height)
          cursorShape = shape
        }
      case .cursorID(let id):
        cursorShape = cursorCache.object(forKey: NSNumber(value: id))
      case .cursorPosition(let pos):
        guard screen.width > 1, screen.height > 1 else { break }
        cursor = CGPoint(
          x: (Double(pos.x) - Double(screen.x)) / Double(screen.width - 1),
          y: (Double(pos.y) - Double(screen.y)) / Double(screen.height - 1))
      case .misc(let m):
        switch m.union {
        case .meetdeskLogonScreen(let locked): updateLogonScreen(locked)
        case .meetdeskStreamOffer(let offer): launch(offer)
        case .meetdeskMoonlightRelay(let payload): moon?.receive(payload)
        case .permissionInfo(let info)
        where info.permission == .keyboard && peer.platform.lowercased() == "android":
          guard mode == .control, info.enabled != inputAllowed else { return }
          if !info.enabled {
            surface?.releaseAll()
            mapping.release()
            moon?.detachControllers()
          }
          inputAllowed = info.enabled
          if clipboard {
            post(.with { $0.misc.option.disableClipboard = info.enabled ? .no : .yes })
          }
          if acceptsInput {
            refreshControllers()
          }
          status = info.enabled ? "远端已允许输入" : "远端已关闭输入"
        case .backNotification(let note):
          switch note.blockInputState {
          case .blkOnSucceeded: blocked = true
          case .blkOffSucceeded: blocked = false
          case .blkOnFailed, .blkOffFailed:
            hostControls.error = "被控端未能更改本地输入状态"
          default: break
          }
        case .supportedEncoding(let encoding):
          let previous = desktopCodec
          peer.encoding = encoding
          if desktopCodec != previous {
            let decoding = options().supportedDecoding
            post(.with { $0.misc.option.supportedDecoding = decoding })
          }
        case .audioFormat(let f): audio.configure(f)
        case .switchDisplay(let d):
          guard d.display >= 0 else { throw Failure("显示屏编号无效") }
          try validateDesktopSize(d.width, d.height)
          let previous = videoOptions()
          let switched = index != Int(d.display)
          let recovering = displayMissing
          if switched && !recovering { leaveDisplay() }
          let changed = recovering || switched || screen.width != d.width || screen.height != d.height
          index = Int(d.display)
          if pendingDisplay == index { clearDisplayRequest() }
          if d.hasResolutions { peer.resolutions = d.resolutions }
          if peer.displays.indices.contains(index) {
            screen = peer.displays[index]
          } else if switched {
            screen = Hbb_DisplayInfo()
          }
          screen.x = d.x
          screen.y = d.y
          screen.width = d.width
          screen.height = d.height
          screen.cursorEmbedded = d.cursorEmbedded
          if recovering { displayReturned() }
          if changed { desktopDisplayChanged() }
          if previous != videoOptions() { configureVideo() }
        default: break
        }
      case .peerInfo(let info):
        if let pendingDisplay, !info.displays.indices.contains(pendingDisplay)
          || !peer.displays.indices.contains(pendingDisplay)
          || peer.displays[pendingDisplay].name != info.displays[pendingDisplay].name
        { clearDisplayRequest() }
        peer.displays = info.displays
        if info.displays.indices.contains(index) {
          let previous = videoPlan
          let rates = videoOptions()
          let next = info.displays[index]
          try validateDesktopSize(next.width, next.height)
          // Unplugging a screen can move another monitor into the same slot.
          // An unnamed display may simply be waiting for its first topology.
          let replaced = !screen.name.isEmpty && !next.name.isEmpty && screen.name != next.name
          let resized = screen.width != next.width || screen.height != next.height
          let recovering = displayMissing
          if replaced && !recovering { leaveDisplay() }
          screen = next
          if recovering { displayReturned() }
          if recovering || replaced || resized {
            desktopDisplayChanged()
            if rates != videoOptions() { configureVideo() }
          } else if videoPlan != previous {
            updateVideo(previous)
          }
        } else {
          lostDisplay()
        }
      case .clipboard(let c) where canSyncClipboard: clipSync.receive(c)
      case .multiClipboards(let clips) where canSyncClipboard:
        if let c = clips.clipboards.first(where: { $0.format == .text }) { clipSync.receive(c) }
      default: break
      }
    }
  }

  // During setup, neither the initially selected desktop nor a transient
  // primary-screen switch is eligible for decoding, rendering or input.
  private func handleWireless(_ message: Hbb_Message, _ receiver: WirelessDisplay) throws -> Bool {
    switch message.union {
    case .messageBox(let box):
      switch box.msgtype {
      case "meetdesk-display-updated":
        _ = hostControls.receive(box.msgtype, title: box.title, text: box.text)
        try receiver.panel.acknowledge(hostControls.owned)
      case "meetdesk-virtual-display-error", "meetdesk-displays-removed":
        throw Failure(box.text.isEmpty ? "无法创建或保持扩展屏" : box.text)
      default: return true
      }
    case .peerInfo(let info):
      guard !info.meetdeskLogonScreen else { throw Failure("电脑已锁屏") }
      peer.displays = info.displays
    case .misc(let misc):
      switch misc.union {
      case .switchDisplay(let ack):
        guard try receiver.panel.confirm(ack), let panel = receiver.panel.screen else {
          updateWirelessOrigin(receiver)
          return true
        }
        guard pendingDisplay == Int(ack.display) else { throw Failure("扩展屏切换请求已失效") }
        clearDisplayRequest()
        index = Int(ack.display)
        screen = panel
        peer.displays[index] = panel
        screen.cursorEmbedded = ack.cursorEmbedded
        displayState = .awaitingPicture
        status = "正在等待扩展屏画面"
        resetDesktopDecoder()
        configureVideo()
        post(.with { $0.misc.refreshVideo = true })
      case .meetdeskSecureDesktop(true): throw Failure("电脑已进入安全桌面")
      case .permissionInfo(let permission) where permission.permission == .keyboard && !permission.enabled:
        throw Failure("电脑已关闭触控输入")
      case .supportedEncoding: return false
      default: break
      }
      return true
    case .videoFrame(let frame): return !receiver.panel.accepts(Int(frame.display))
    case .cursorData, .cursorID, .cursorPosition: return !receiver.connected
    default: return true
    }
    if let target = try receiver.panel.update(peer.displays) {
      status = "正在切换到扩展屏"
      selectDisplay(target)
    } else { updateWirelessOrigin(receiver) }
    return true
  }

  private func updateWirelessOrigin(_ receiver: WirelessDisplay) {
    guard receiver.panel.accepts(index), let updated = receiver.panel.screen,
      updated.x != screen.x || updated.y != screen.y else { return }
    screen.x = updated.x
    screen.y = updated.y
    peer.displays[index] = updated
    cursor = nil
    inputWrites.invalidate(revoked: false)
    cancelWirelessTouch?()
  }
}
