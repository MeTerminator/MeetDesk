import GameController
import SwiftUI

struct WindowsApp: Codable, Identifiable, Equatable {
  let id, name: String
  static let shortcuts = [
    Self(id: "#e", name: "文件资源管理器"), Self(id: "#i", name: "设置"), Self(id: "#task", name: "任务管理器"),
  ]
  var valid: Bool {
    !name.isEmpty && id.utf8.count == 64
      && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
  static func unique(_ entries: [Self]) -> [Self] {
    var positions = [String: Int]()
    var result = [Self]()
    for entry in entries where entry.valid {
      if let i = positions[entry.id] {
        result[i] = entry
      } else {
        positions[entry.id] = result.count
        result.append(entry)
      }
    }
    return result
  }
  static func load(scope: String, defaults: UserDefaults = .standard) -> [Self] {
    let key = "apps." + scope
    let items: [Self]
    if let data = defaults.data(forKey: key),
      let value = try? JSONDecoder().decode([Self].self, from: data)
    {
      items = value
    } else {
      let old = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
      items = old.keys.sorted().compactMap { id in old[id].map { Self(id: id, name: $0) } }
    }
    let ids = Set(items.map(\.id))
    return shortcuts.filter { ids.contains($0.id) } + unique(items)
  }
}

struct StartMenu {
  static let secureDesktopNotice = "Windows 处于安全桌面，请返回普通桌面后重试"
  enum State: Equatable {
    case idle, listing, loaded
    case launching(String)
    case launched
    case failed(String)
    var pending: Bool {
      switch self {
      case .listing, .launching: true
      default: false
      }
    }
    var message: String {
      switch self {
      case .listing: "正在读取主机开始菜单…"
      case .launching(let name): "正在启动 " + name + "…"
      case .failed(let reason): reason
      default: ""
      }
    }
  }
  private struct Reply: Decodable {
    let apps: [WindowsApp]?
    let error: String?
    let launched: Bool?
  }
  var state = State.idle
  var pinned = [WindowsApp]()
  private(set) var apps = [WindowsApp]()
  mutating func receive(_ json: String) {
    guard state.pending else { return }
    guard let reply = try? JSONDecoder().decode(Reply.self, from: Data(json.utf8)) else {
      state = .failed("无法读取主机回复")
      return
    }
    if let error = reply.error, !error.isEmpty {
      state = .failed(error)
      return
    }
    switch state {
    case .listing:
      guard let items = reply.apps else {
        if reply.launched != true { state = .failed("无法读取主机应用目录") }
        return
      }
      apps = WindowsApp.unique(items)
      state = .loaded
    case .launching:
      if reply.launched == true {
        state = .launched
      } else if reply.apps == nil {
        state = .failed("主机未确认启动应用")
      }
    default: break
    }
  }
  mutating func timeout() {
    switch state {
    case .listing: state = .failed("主机未返回应用目录，请重试")
    case .launching(let name): state = .failed("主机未确认启动 " + name)
    default: break
    }
  }
  func choices(editing: Bool, query: String = "") -> [WindowsApp] {
    let pins = WindowsApp.unique(pinned)
    let ordered: [WindowsApp]
    if editing {
      let ids = Set(apps.map(\.id))
      ordered = apps + pins.filter { !ids.contains($0.id) }
    } else {
      let byID = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0) })
      let ids = Set(pins.map(\.id))
      ordered = pins.compactMap { byID[$0.id] } + apps.filter { !ids.contains($0.id) }
    }
    let term = RemoteSearch(query)
    return term.lower.isEmpty ? ordered : ordered.filter { term.matches($0.name) }
  }
}
struct PausedStream {
  static let lifetime: Duration = .seconds(60)
  let offer: Hbb_MeetdeskStreamOffer
  let display: Int
  let hdrPreference: Bool
  let requestedHDR: Bool
  let pausedAt: ContinuousClock.Instant
  var handshake: SunshineHandshake? = nil

  func matches(round: UInt32, display: Int, hdr: Bool, now: ContinuousClock.Instant) -> Bool {
    offer.id == round && display == self.display && hdrPreference == hdr
      && now >= pausedAt && now - pausedAt < Self.lifetime
  }
}

extension Session {
  func interruptSecureDesktopRequest() {
    guard menu.state.pending else { return }
    menu.state = .failed(StartMenu.secureDesktopNotice)
    completeAppRequest()
  }
  func interruptQueuedLaunch() {
    guard queuedAppRequest != nil, case .launching(let name) = menu.state else { return }
    menu.state = .failed("远控已暂停，未启动 " + name)
    completeAppRequest()
  }
  func cancelAppRequest() {
    queuedAppRequest = nil
    appTimeout?.cancel()
    appTimeout = nil
    quickLaunchPending = false
    if menu.state.pending { menu.state = .idle }
  }
  func startAppTimeout(after delay: Duration = .seconds(22)) {
    appTimeout?.cancel()
    appTimeout = Task { [weak self] in
      do { try await Task.sleep(for: delay) } catch { return }
      guard let self, !closed else { return }
      if deviceCommand == .catalog && menu.state == .idle {
        menu.state = .listing
      }
      menu.timeout()
      completeAppRequest()
    }
  }
  func completeAppRequest() {
    guard !menu.state.pending else { return }
    if quickLaunchPending, case .failed(let reason) = menu.state {
      hostControls.notice = reason
    }
    cancelAppRequest()
    if deviceCommand == .catalog { finish() }
  }
  func requestApps(_ app: WindowsApp? = nil, quickLaunch: Bool = false) {
    guard mode == .control, ready, !closed, !menu.state.pending else { return }
    guard deviceCommand != .power else { return }
    if let app {
      guard app.valid, acceptsInput else { return }
    }
    quickLaunchPending = quickLaunch && app != nil
    guard !secure else {
      menu.state = .failed(StartMenu.secureDesktopNotice)
      completeAppRequest()
      return
    }
    guard peer.meetdeskStartMenuSupported else {
      menu.state = .failed("此主机版本未提供应用目录")
      completeAppRequest()
      return
    }
    if let app {
      menu.state = .launching(app.name)
    } else {
      menu.state = .listing
    }
    post(.with { $0.misc.meetdeskStartMenuRequest = app?.id ?? "list" })
    if appTimeout == nil { startAppTimeout() }
  }
  func plan(_ choice: Preset) -> VideoPlan {
    let reset = choice.id != preset.id && choice.fixedKbps > 0
    return VideoPlan(
      preset: choice, screen: screen, lan: route == "局域网直连" && preferStream,
      custom: reset ? 0 : customKbps)
  }
  var videoPlan: VideoPlan { plan(preset) }
  var streamSize: (Int32, Int32) {
    let p = videoPlan
    return (p.width, p.height)
  }
  var streamRate: Int32 { videoPlan.target }
  func profileTitle(_ choice: Preset) -> String {
    guard ready, screen.width > 0, screen.height > 0 else { return choice.title }
    return plan(choice).choice(choice, screen: screen, streaming: streaming)
  }
  func selectPreset(_ choice: Preset) {
    guard choice.id != preset.id else { return }
    let previous = videoPlan
    choice.apply(self)
    updateVideo(previous)
  }
  func setVideoRate(_ value: Int32) {
    guard value != customKbps, value == 0 || (500...500000).contains(value) else { return }
    let previous = videoPlan
    customKbps = value
    updateVideo(previous)
  }
  func updateVideo(_ previous: VideoPlan) {
    let next = videoPlan
    if displayFPS <= 60 { surface?.refresh.stop() }
    let resized = next.width != previous.width || next.height != previous.height
    if streaming || moon != nil {
      if !peer.meetdeskLiveDisplay || next.target < minLiveRate
        || (resized && (!streaming || activeColor != .standard))
      {
        requestStream()
      } else if resized {
        liveStreamSize = (next.width, next.height)
        resizeCheck?.cancel()
        let id = round
        resizeCheck = Task { [weak self] in
          do { try await Task.sleep(for: .seconds(5)) } catch { return }
          guard let self, self.streaming, self.round == id, self.ready, !self.closed else { return }
          if self.image?.width != Int(next.width) || self.image?.height != Int(next.height) {
            self.requestStream()
          }
        }
      }
    }
    profile()
    configureVideo()
  }
  func display(_ picture: CGImage) {
    guard !closed, !displayMissing else { return }
    if let wireless, !wireless.connected || !wireless.panel.accepts(index) { return }
    if image == nil { restoreViewingPosition() }
    let output = DesktopOutput.shared
    if output.owner === self {
      output.refresh.submit(in: output.window, fps: Int(displayFPS))
    } else if let surface, !inPip, !closed {
      surface.refresh.submit(in: surface.window, fps: Int(displayFPS))
    }
    if fallbackRefresh != nil { cancelFallbackRefresh() }
    image = picture
    pictureTiming.submit(streaming, at: ProcessInfo.processInfo.systemUptime)
    displayPictureReceived()
    if resizeCheck != nil, picture.width == Int(videoPlan.width),
      picture.height == Int(videoPlan.height)
    {
      resizeCheck?.cancel()
      resizeCheck = nil
    }
  }
  func refreshPicture() {
    if streaming { mdRequestIDR() } else { post(.with { $0.misc.refreshVideo = true }) }
  }
  var streamStartRequirement: String {
    if !ready || !mode.desktop || closed || commandOnly || index < 0 { return "等待桌面会话就绪" }
    if displayMissing { return "等待可用显示屏" }
    if !peer.meetdeskEmbeddedStream { return "主机未提供 Sunshine" }
    if secure { return "安全桌面使用 RustDesk" }
    if software { return "请先将解码方式改为自动选择" }
    return ""
  }
  var canRetryStream: Bool {
    streamFailed && preferStream && streamStartRequirement.isEmpty
  }
  var streamStarting: Bool {
    !streaming && (streamPreparation != nil || moon != nil)
  }
  private func cancelFallbackRefresh() {
    fallbackRefresh?.cancel()
    fallbackRefresh = nil
  }
  func selectKernel(_ enabled: Bool) {
    if enabled {
      guard !streaming, !streamStarting, streamStartRequirement.isEmpty else { return }
    } else if !preferStream {
      return
    }
    pictureTiming.select(enabled, active: streaming, at: ProcessInfo.processInfo.systemUptime)
    preferStream = enabled
    cancelFallbackRefresh()
    if !enabled {
      let switching = streaming
      let paused = streaming && moon?.ended == false ? moon.map {
        PausedStream(offer: $0.offer, display: index, hdrPreference: streamHDRPreference,
          requestedHDR: requestedHDR, pausedAt: .now, handshake: $0.takeHandshake())
      } : nil
      stopStream()
      pausedStream = paused
      if switching && !closed {
        // A still desktop may never send another picture if the first keyframe
        // requested by deactivation is missing. Retry once after a quiet second.
        fallbackRefresh = Task { [weak self] in
          do { try await Task.sleep(for: .seconds(1)) } catch { return }
          guard !Task.isCancelled, let self, !self.closed, !self.preferStream else { return }
          self.fallbackRefresh = nil
          self.post(.with { $0.misc.refreshVideo = true })
        }
      }
    } else if let paused = pausedStream, !needsGamepad || requestedGamepad,
      paused.matches(round: round, display: index, hdr: hdr && supportsDisplayHDR, now: .now)
    {
      pausedStream = nil
      streamHDRPreference = paused.hdrPreference
      requestedHDR = paused.requestedHDR
      portRetries = 0
      streamIssue = "正在恢复 Sunshine"
      startMoonlight(paused.offer, resume: true, reusing: paused.handshake)
    } else {
      requestStream()
    }
  }
  // Bound the entire post-offer attempt, including a silent HTTPS launch
  // or RTSP negotiation. A warm failure gets one fresh offer via streamEnded.
  func armStreamDeadline(resume: Bool, timeout: Duration? = nil) {
    clearStreamDeadline()
    let delay = timeout ?? .seconds(resume ? 5 : 18)
    streamDeadline = (resume, Task { [weak self] in
      do { try await Task.sleep(for: delay) } catch { return }
      guard !Task.isCancelled, let self, !self.closed, !self.streaming else { return }
      self.streamEnded("Sunshine 连接超时，未收到首帧")
    })
  }
  func clearStreamDeadline() {
    streamDeadline?.timer.cancel()
    streamDeadline = nil
  }
  var supportsDisplayHDR: Bool {
    let output = DesktopOutput.shared
    let screen =
      (output.owner === self ? output.window?.screen : surface?.window?.screen)
      ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first(where: {
        $0.session.role == .windowApplication && $0.activationState == .foregroundActive
      })?.screen
    return (screen?.potentialEDRHeadroom ?? 1) > 1
  }

  func refreshStreamDisplay() {
    guard hdr, preferStream, streaming || streamStarting, streamStartRequirement.isEmpty,
      streamHDRPreference != supportsDisplayHDR
    else { return }
    requestStream()
  }

  // Display capability still matters on RustDesk. Codec and host notes
  // only describe the current Sunshine negotiation.
  var streamNote: String {
    guard hdr else { return negotiationNote }
    let reason: String
    if !supportsDisplayHDR {
      reason = "当前显示屏不支持 HDR"
    } else if streamHDRPreference && !requestedHDR && moon != nil {
      reason = "本机解码器不支持 HDR10"
    } else {
      return negotiationNote
    }
    return negotiationNote.isEmpty ? reason : reason + " · " + negotiationNote
  }

  enum ColorPreference { case hdr, chroma444 }

  @discardableResult
  func selectColor(_ option: ColorPreference, enabled: Bool, defaults: UserDefaults = .standard) -> Bool {
    // A fallback can occur while the picker is still on screen.
    guard streaming, preferStream, streamStartRequirement.isEmpty else { return false }
    switch option {
    case .hdr:
      guard hdr != enabled else { return true }
      hdr = enabled
      defaults.set(enabled, forKey: "sunshineHdr")
      if !supportsDisplayHDR && !requestedHDR { return true }
    case .chroma444:
      guard chroma444 != enabled else { return true }
      chroma444 = enabled
      defaults.set(enabled, forKey: "sunshineTrueColor")
    }
    requestStream()
    return true
  }

  func requestStream() {
    guard wireless == nil else { return }
    portRetries = 0
    requestStreamOffer()
  }
  func retryStreamPort() {
    guard portRetries < 2 else {
      streamEnded("串流端口已被占用，请重试")
      return
    }
    portRetries += 1
    requestStreamOffer()
  }
  func streamEnded(_ reason: String) {
    let restarting = resizeCheck != nil || streamDeadline?.resume == true
    stopStream()
    guard !closed, ready, preferStream else { return }
    if restarting {
      requestStream()
      return
    }
    streamFailed = true
    streamIssue = reason.isEmpty ? "Sunshine 未连接" : reason
    post(.with { $0.misc.refreshVideo = true })
  }
  var currentResolutionIndex: Int? {
    peer.resolutions.resolutions.firstIndex { $0.width == screen.width && $0.height == screen.height }
  }

  func changeResolution(_ size: Hbb_Resolution, on display: Int) -> Bool {
    guard mode == .control, ready, !closed, !commandOnly, pendingDisplay == nil,
      display == index, peer.displays.indices.contains(index),
      (1...16384).contains(size.width), (1...16384).contains(size.height),
      peer.resolutions.resolutions.contains(size)
    else { return false }
    if screen.width == size.width && screen.height == size.height { return true }
    if preferStream {
      stopStream()
      resolutionTimeout = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
        guard let self, !self.closed, self.ready else { return }
        self.requestStream()
      }
    }
    post(
      .with {
        $0.misc.changeDisplayResolution.display = Int32(index)
        $0.misc.changeDisplayResolution.resolution = size
      })
    return true
  }
  private func requestStreamOffer() {
    stopStream()
    guard preferStream, streamStartRequirement.isEmpty else {
      if secure { streamIssue = "Windows 安全桌面 · 由 RustDesk 显示" }
      return
    }
    round = round == .max ? 1 : round + 1
    requestedGamepad = needsGamepad
    streamIssue = "正在启动 Sunshine"
    let id = round
    let check = hdr && supportsDisplayHDR
    streamHDRPreference = check
    streamPreparation = Task { [weak self] in
      let supported = check ? await Task.detached { StreamColor.main10.supported }.value : false
      guard !Task.isCancelled, let self, self.ready, !self.closed, self.round == id else { return }
      self.requestedHDR = supported
      self.sendStreamRequest()
      // The host allows 40 seconds for encoder probing and port setup.
      do { try await Task.sleep(for: .seconds(42)) } catch { return }
      guard self.round == id, self.moon == nil, !self.closed else { return }
      self.streamEnded("等待 Sunshine 串流授权超时")
    }
  }
  private func sendStreamRequest() {
    let request = Hbb_MeetdeskStreamRequest.with {
      $0.id = round
      $0.display = UInt32(index)
      $0.batchVideo = true
      $0.h264Only444 = true
      $0.hdr = requestedHDR
      $0.gamepad = requestedGamepad
      $0.touchscreen = mode == .control
    }
    limitFrameWaitForStream()
    post(.with { $0.misc.meetdeskEmbeddedRequest = request })
  }
  func stopStream() {
    cancelFallbackRefresh()
    queuedStreamUpdate = nil
    pausedStream = nil
    clearStreamDeadline()
    resolutionTimeout?.cancel()
    resolutionTimeout = nil
    streamFailed = false
    streamIssue = ""
    resizeCheck?.cancel()
    resizeCheck = nil
    liveStreamSize = nil
    streamPreparation?.cancel()
    streamPreparation = nil
    streamHDRPreference = false
    requestedHDR = false
    activeColor = .standard
    // The selected input mode can survive a warm switch, its touch IDs cannot.
    surface?.cancelNativeContacts()
    moon?.stop()
    moon = nil
    streamColor = ""
    streamOutput = ""
    hostHDR = false
    negotiationNote = ""
    if streaming {
      if status == "Sunshine" { status = "已连接" }
      streaming = false
      if !closed { resetDesktopDecoder() }
      // The host already requests a RustDesk keyframe on the active-to-zero transition.
      post(.with { $0.misc.meetdeskEmbeddedActive = 0 })
    }
  }
  func launch(_ offer: Hbb_MeetdeskStreamOffer) {
    guard offer.id == round, round != 0, preferStream, streamStartRequirement.isEmpty,
      moon == nil, streamPreparation != nil
    else { return }
    streamPreparation?.cancel()
    streamPreparation = nil
    // An ID-only reply reports host startup failure. RustDesk is still
    // decoding normally, so there is no need to force another keyframe.
    if offer == Hbb_MeetdeskStreamOffer.with({ $0.id = round }) {
      stopStream()
      streamFailed = true
      streamIssue = "主机未能启动 Sunshine，继续使用 RustDesk"
      return
    }
    startMoonlight(offer)
  }
  private func startMoonlight(
    _ offer: Hbb_MeetdeskStreamOffer, resume: Bool = false, reusing previous: SunshineHandshake? = nil
  ) {
    armStreamDeadline(resume: resume)
    do {
      moon = try Moonlight(self, offer, reusing: previous)
      limitFrameWaitForStream()
      moon?.start()
    } catch { streamEnded(error.localizedDescription) }
  }
  var liveProfile: Hbb_MeetdeskStreamProfile {
    let reduce = covered && peer.meetdeskLiveDisplay && streamRate >= minLiveRate
    return .with {
      $0.id = round
      $0.fps = reduce ? 5 : UInt32(fps)
      $0.bitrateKbps = UInt32(reduce ? minLiveRate : streamRate)
      // Leave the RTSP format intact for rate-only updates. Once resized, keep
      // the override on later updates or the host will revert to the RTSP size.
      if let liveStreamSize {
        $0.width = UInt32(liveStreamSize.width)
        $0.height = UInt32(liveStreamSize.height)
        $0.hdr = activeColor == .main10
        $0.trueColor = activeColor == .high444
      }
    }
  }
  // Rates can change while launch/RTSP is in flight. Compare with this
  // connection's snapshot so edits made before launch need no extra message.
  func reconcileStreamRates(launchFPS: Int32, launchRate: Int32) {
    if covered || fps != launchFPS || streamRate != launchRate { profile() }
  }
  func profile() {
    guard streaming, peer.meetdeskLiveDisplay, streamRate >= minLiveRate else { return }
    let p = liveProfile
    post(.with { $0.misc.meetdeskStreamProfile = p })
  }
}

struct DesktopOptions: View {
  let s: Session
  var root = "显示"
  var toggleRelay: () -> Void
  var close: () -> Void
  var returnToPanel: (() -> Void)?
  @State var selected = ""
  @State var password = ""
  @State private var unlockAvailability = HostPassword.Availability.missing
  @State private var savingUnlockPassword: Task<Void, Never>?
  @Environment(\.scenePhase) private var phase
  @State var notice = ""
  @State var rate = ""
  var rateTitle: String { s.streaming ? "目标视频码率" : "参考视频码率" }
  var selectedRate: Int32 { s.streaming ? s.videoPlan.target : s.budget }
  var currentRate: String { selectedRate > 0 ? VideoRate.format(selectedRate) : "自动" }
  var pageTitle: String {
    switch page {
    case "自定义码率": return rateTitle + " · 当前 " + currentRate
    case "输入自定义码率": return rateTitle + " · 0.5–500 Mbps"
    case "串流内核":
      let kernel = s.streaming ? "Sunshine" : "RustDesk"
      let detail = !s.streamIssue.isEmpty ? s.streamIssue : s.streamStartRequirement
      return detail.isEmpty ? kernel : kernel + " · " + detail
    case "分辨率" where !s.peer.resolutions.resolutions.isEmpty && s.currentResolutionIndex == nil:
      return "分辨率 · 当前 \(s.screen.width) × \(s.screen.height)"
    case "HDR": return "Sunshine 动态范围"
    default: return page
    }
  }
  var microphonePinned: Binding<Bool> = .constant(false)
  @State private var showMapping = false
  @AppStorage("hardware") var hardware = false
  var page: String { selected.isEmpty ? root : selected }
  var displays: [String] {
    ["画质与帧率", "显示屏", "串流内核", "自定义码率", "网络状态", "解码方式", "Sunshine 色彩采样", "HDR"]
      + (s.mode == .control ? ["分辨率", "虚拟显示屏"] : [])
  }
  func row(_ title: String, _ active: Bool? = nil, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 14) {
        if let active {
          Image(systemName: active ? "largecircle.fill.circle" : "circle").foregroundStyle(
            active ? Color.accentMD : Color.muted).accessibilityHidden(true)
        }
        Text(title).multilineTextAlignment(.leading)
        Spacer()
      }.frame(minHeight: 48).contentShape(Rectangle())
    }.accessibilityAddTraits(active == true ? .isSelected : [])
  }
  func back() {
    if page == "输入自定义码率" {
      selected = root == "自定义码率" ? "" : "自定义码率"
    } else if selected.isEmpty {
      (returnToPanel ?? close)()
    } else {
      selected = ""
      notice = ""
      password = ""
    }
  }
  func virtual(_ index: Int32, _ on: Bool) {
    s.post(
      .with {
        $0.misc.toggleVirtualDisplay.display = index
        $0.misc.toggleVirtualDisplay.on = on
      })
  }
  func applyBudget(_ value: Int32) {
    s.setVideoRate(value)
    close()
  }
  @ViewBuilder func contents(wideRate: Bool) -> some View {
    switch page {
    case "显示":
      ForEach(displays, id: \.self) { item in
        let unavailable = !s.streaming && (item == "HDR" || item == "Sunshine 色彩采样")
        row(unavailable ? item + "（需使用 Moonlight + Sunshine）" : item) { selected = item }
          .disabled(unavailable).opacity(unavailable ? 0.35 : 1)
      }
      row("刷新画面") {
        s.refreshPicture()
        close()
      }
    case "画质与帧率":
      ForEach(Preset.all) { p in
        row(s.profileTitle(p), p.id == s.preset.id) {
          s.selectPreset(p)
          close()
        }.id(p.id)
      }
    case "显示屏":
      if s.peer.displays.isEmpty { Text("暂无可用显示屏") }
      let displays = s.peer.displays
      ForEach(displays.indices, id: \.self) { i in
        row(s.displayTitle(i), s.index == i) {
          guard s.selectDisplay(i, matching: displays[i]) else {
            notice = "显示器列表已更新，请重新选择"
            return
          }
          close()
        }.id(displays[i])
      }
    case "串流内核":
      row("使用 RustDesk", !s.preferStream) {
        s.selectKernel(false)
        close()
      }.disabled(!s.preferStream)
      let reason = s.streamStarting ? "正在连接" : s.streamStartRequirement
      row(reason.isEmpty ? "连接 Sunshine" : "连接 Sunshine · " + reason, s.streaming) {
        s.selectKernel(true)
        close()
      }.disabled(s.streaming || !reason.isEmpty)
    case "自定义码率":
      ForEach(VideoRate.options.indices, id: \.self) { i in
        let item = VideoRate.options[i]
        let suggested = s.streaming ? s.videoPlan.automatic : s.preset.fixedKbps
        let value = i == 0 ? suggested : item.kbps
        let suffix =
          value > 0 ? " · " + VideoRate.format(value) + "（" + VideoRate.usage(value) + "）" : ""
        row(item.name + suffix, item.kbps == s.customKbps) { applyBudget(item.kbps) }
      }
      let custom = !VideoRate.options.contains { $0.kbps == s.customKbps }
      row("输入自定义码率" + (custom ? " · " + currentRate : ""), custom) {
        rate = VideoRate.input(selectedRate)
        selected = "输入自定义码率"
      }
    case "输入自定义码率":
      let layout = wideRate ? AnyLayout(HStackLayout(spacing: 12))
        : AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
      layout {
        SelectedTextField(text: rate, prompt: "0.5–500 Mbps", identifier: "desktop.bitrate",
          keyboard: .decimalPad, selection: NSRange(location: 0, length: rate.utf16.count),
          change: { rate = $0 }, submit: { if let value = VideoRate.parse($0) { applyBudget(value) } })
          .mdField().frame(width: wideRate ? 126 : nil)
        if let value = VideoRate.parse(rate) {
          Text("预计视频流量 · " + VideoRate.usage(value)).font(.system(size: 14))
        } else {
          Text("请输入 0.5 至 500 Mbps，最多三位小数").font(.system(size: 14)).foregroundStyle(.red)
        }
      }
    case "网络状态":
      VideoReadout(session: s, detailed: true).font(.system(size: 16))
        .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
    case "解码方式":
      ForEach([false, true], id: \.self) { software in
        row(software ? "软件解码" : "自动选择", s.software == software) {
          s.selectDecoder(software: software)
          close()
        }
      }
    case "HDR", "Sunshine 色彩采样":
      let hdr = page == "HDR"
      colorStatus
      if !s.streaming { Text("需使用 Moonlight + Sunshine").foregroundStyle(Color.muted) }
      ForEach([false, true], id: \.self) { enabled in
        row(
          hdr
            ? (enabled ? "优先 HDR10（设备和主机支持时）" : "标准（SDR）")
            : (enabled ? "优先真彩（双方支持时使用 4:4:4）" : "标准（4:2:0）"),
          (hdr ? s.hdr : s.chroma444) == enabled
        ) {
          if s.selectColor(hdr ? .hdr : .chroma444, enabled: enabled) { close() }
        }.disabled(!s.streaming || !s.peer.meetdeskEmbeddedStream)
      }
    case "分辨率":
      let modes = s.peer.resolutions.resolutions
      let display = s.index
      let current = s.currentResolutionIndex
      if modes.isEmpty {
        Text("当前 \(s.screen.width) × \(s.screen.height)，主机没有报告可切换的分辨率")
      }
      ForEach(modes.indices, id: \.self) { i in
        let r = modes[i]
        row("\(r.width) × \(r.height)", current == i) {
          guard s.changeResolution(r, on: display) else {
            notice = "显示器列表已更新，请重新选择"
            return
          }
          close()
        }.id(i)
      }
    case "虚拟显示屏":
      if s.hostControls.virtual {
        row("添加扩展屏") { virtual(0, true) }
        if let id = s.selectedDisplayKey {
          row("移除当前扩展屏") {
            guard s.selectedDisplayKey == id else {
              s.hostControls.error = "显示器列表已更新，请重新选择"
              return
            }
            virtual(-3 - id, false)
          }
        }
        if s.hostControls.extended {
          row("移除本会话的扩展屏") {
            guard s.hostControls.extended else { return }
            virtual(0, false)
          }
        }
      } else {
        Text("被控端未提供虚拟显示屏")
      }
    case "安全": security
    case "自动解锁":
      if s.canUnlock, let credential = s.hostPassword, let os = HostPassword.system(s.peer.platform) {
        Text(verbatim: s.device.name).font(.headline).fixedSize(horizontal: false, vertical: true)
        Text("只在这台电脑登录或锁屏时尝试解锁。密码仅保存在本机钥匙串，每次使用前须验证面容、指纹或本机锁屏密码。")
          .font(.footnote).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
          .padding(.vertical, 6)
          .onAppear {
            do { unlockAvailability = try credential.availability() }
            catch { notice = error.localizedDescription }
          }
        if unlockAvailability == .requiresAuthentication {
          Text("验证本机身份后即可尝试使用已有密码。要更换密码，请在下方输入并保存。")
            .font(.footnote).foregroundStyle(Color.muted)
        }
        if unlockAvailability != .missing {
          row(s.verifyingPassword ? "正在验证…" : "验证并解锁这台电脑") {
            password = ""
            notice = ""
            s.useSavedPassword()
          }.disabled(!s.canUseHostPassword || s.verifyingPassword || savingUnlockPassword != nil)
        }
        SecureField(unlockAvailability == .saved ? "输入新的 \(os) 密码" : "\(os) 登录密码", text: $password)
          .mdField().privacySensitive().submitLabel(.done)
          .onDisappear {
            password = ""
            s.cancelPasswordRequest()
            savingUnlockPassword?.cancel()
            savingUnlockPassword = nil
          }
          .onChange(of: phase) { if phase != .active { password = "" } }
        row(savingUnlockPassword == nil ? "保存并启用" : "正在验证…") {
          guard phase == .active, s.canSaveDesktopHostPassword else { return }
          let value = password
          password = ""
          notice = ""
          let connection = s.wire
          savingUnlockPassword = Task {
            defer { if !Task.isCancelled { savingUnlockPassword = nil } }
            do {
              try await credential.saveAfterAuthentication(
                value, reason: "在本机保存「\(s.device.name)」的登录密码"
              ) {
                guard s.canSaveDesktopHostPassword, s.wire === connection, s.hostPassword == credential
                else { throw Failure("当前远控会话已不可用，请重新连接后保存电脑密码") }
              }
              unlockAvailability = .saved
              notice = "已保存。电脑锁屏时，点远程画面下方的解锁按钮即可验证。"
            } catch {
              if !Task.isCancelled {
                notice = error is CancellationError ? "已取消保存" : error.localizedDescription
              }
            }
          }
        }.disabled(!HostPassword.valid(password) || s.verifyingPassword || phase != .active
          || !s.canSaveDesktopHostPassword || savingUnlockPassword != nil)
        if unlockAvailability != .missing {
          row("关闭并清除") {
            s.cancelPasswordRequest()
            password = ""
            do {
              try credential.remove()
              unlockAvailability = .missing
              notice = "已清除系统密码"
            } catch { notice = error.localizedDescription }
          }.disabled(savingUnlockPassword != nil)
        }
      }
    case "外设":
      PeripheralList(s: s)
      peripheralAction("键盘外设设置") { selected = "键盘外设设置" }
      if s.canCaptureMouse {
        peripheralAction("捕获鼠标 · Esc 释放") {
          guard let surface = s.surface, !GCMouse.mice().isEmpty else {
            notice = "请先连接支持鼠标捕获的外接鼠标。"
            return
          }
          close()
          DispatchQueue.main.async { surface.startCapture() }
        }
      }
      peripheralAction("手柄键盘映射") { showMapping = true }
      peripheralAction("麦克风") { selected = "麦克风" }
      Text("Ctrl + Shift + F6 进入工具栏，Esc 返回远控画面。").font(.system(size: 14)).foregroundStyle(
        Color.muted
      ).padding(.vertical, 6)
      Text(s.controllerStatus).font(.system(size: 14)).foregroundStyle(Color.muted)
    case "键盘外设设置":
      Toggle("外接键盘映射", isOn: $hardware).frame(minHeight: 48)
      Text("开启后，外接键盘输入会发送到当前控制会话。系统保留的快捷键仍由 iOS 处理。").font(.footnote).foregroundStyle(Color.muted)
    case "麦克风":
      Text(s.voiceStatus).font(.system(size: 16)).padding(.bottom, 12)
      if s.voiceID != 0 && s.mic == nil && s.peer.platform.lowercased() == "windows" {
        Text("若长时间没有应答，请检查电脑端「音频」中的虚拟音频设置和驱动。")
          .font(.footnote).foregroundStyle(Color.muted)
      }
      Button {
        microphonePinned.wrappedValue.toggle()
      } label: {
        HStack(spacing: 12) {
          Image(systemName: microphonePinned.wrappedValue ? "checkmark.square.fill" : "square")
            .foregroundStyle(microphonePinned.wrappedValue ? Color(hex: 0x008577) : Color.muted)
          Text("加入操作面板快捷栏")
        }.frame(minHeight: 48)
      }.accessibilityValue(microphonePinned.wrappedValue ? "已选" : "未选")
    case "启动 Windows 应用":
      Text(s.menu.state.message)
      if case .failed = s.menu.state { row("重新读取应用目录") { s.requestApps() } }
    default: EmptyView()
    }
  }
  @ViewBuilder var colorStatus: some View {
    if !s.streamColor.isEmpty { Text("当前串流 · " + s.streamColor).padding(.vertical, 6) }
    if !s.streamOutput.isEmpty { Text(s.streamOutput).foregroundStyle(Color.muted).padding(.vertical, 6) }
    if !s.streamNote.isEmpty {
      Text(s.streamNote).foregroundStyle(Color.muted).padding(.vertical, 6)
    }
  }
  @ViewBuilder var security: some View {
    row(s.clipboard ? "关闭文字剪贴板同步" : "同步文字剪贴板") {
      guard s.canConfigureClipboard else { return }
      s.toggleClipboard()
      close()
    }.disabled(!s.canConfigureClipboard)
    if !s.inputAllowed {
      Text(s.clipboard ? "对方已关闭远程输入，文字剪贴板同步已暂停。恢复输入后将继续同步。"
        : "对方已关闭远程输入。开启同步后，需等对方恢复输入才会生效。")
        .font(.footnote).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
    }
    row(s.autoLock ? "关闭断开后锁屏" : "断开后锁屏") {
      s.autoLock.toggle()
      s.post(.with { $0.misc.option.lockAfterSessionEnd = s.autoLock ? .yes : .no })
      close()
    }
    row(s.blocked ? "恢复被控端本地输入" : "阻止被控端本地输入") {
      s.post(.with { $0.misc.option.blockInput = s.blocked ? .no : .yes })
      close()
    }
    if let muted = s.hostControls.muted {
      row(muted ? "恢复被控端声音" : "被控端静音") {
        s.toggleHostMute()
        close()
      }
    }
    if s.hostControls.curtain {
      row(s.hostControls.privacy ? "关闭防窥模式" : "开启防窥模式") {
        virtual(-2, !s.hostControls.privacy)
        close()
      }
    }
    if s.canUnlock && s.hostPassword != nil { row("自动解锁") { selected = "自动解锁" } }
  }
  func peripheralAction(_ title: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(title).font(.system(size: 14)).foregroundStyle(Color.accentMD).frame(
        maxWidth: .infinity, minHeight: 48
      ).tile(8).shadow(color: .black.opacity(0.13), radius: 1, y: 2)
    }
  }
  private func networkButton(_ title: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(title).lineLimit(1).minimumScaleFactor(0.82)
        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }
  }
  var networkActions: some View {
    HStack(spacing: 4) {
      if s.account.welcome?.transport.forceRelay != true {
        networkButton(s.forceRelay ? "恢复自动连接" : "本次仅使用中继", action: toggleRelay)
      }
      Spacer(minLength: 0)
      networkButton("返回", action: back).keyboardShortcut(.cancelAction)
      if s.canRetryStream {
        networkButton("重试 Sunshine") {
          if s.canRetryStream { s.requestStream() }
        }
      } else {
        networkButton("关闭", action: close)
      }
    }
    .font(.system(size: 14, weight: .medium)).foregroundStyle(Color(hex: 0x008577))
    .frame(height: 52)
  }
  @ViewBuilder var footer: some View {
    HStack(spacing: 18) {
      Spacer()
      Button(
        page == "启动 Windows 应用"
          ? (s.menu.state == .listing || s.menu.state == .loaded ? "取消" : "返回桌面") : "返回"
      ) { back() }.keyboardShortcut(.cancelAction)
      if page == "麦克风" {
        Button(s.voiceAction, action: s.voiceCommand).disabled(s.mode != .control || !s.ready)
      }
      if page == "输入自定义码率" {
        Button("应用") { if let value = VideoRate.parse(rate) { applyBudget(value) } }
          .disabled(VideoRate.parse(rate) == nil).opacity(VideoRate.parse(rate) == nil ? 0.4 : 1)
      }
    }.font(.system(size: 14, weight: .medium)).foregroundStyle(Color(hex: 0x008577)).frame(
      height: 52)
  }
  var body: some View {
    GeometryReader { geo in
      let picker = page == "启动 Windows 应用" && s.menu.state == .loaded
      let compactPicker = picker && geo.size.height < 300
      let wide = !picker && geo.size.width > geo.size.height
      let wideRate = page == "输入自定义码率" && wide && geo.size.width >= 420
      let compactHeader = compactPicker || (wideRate && geo.size.height < 240)
      let width = wideRate ? min(520, geo.size.width) :
        wide ? min(geo.size.width * 0.5, max(300, min(420, geo.size.width * 0.36))) : geo.size.width
      ZStack(alignment: picker || page == "麦克风" ? .center : wide ? .trailing : .bottom) {
        Color.black.opacity(page == "网络状态" ? 0.001 : 0.54).ignoresSafeArea().onTapGesture {
          back()
        }
        VStack(alignment: .leading, spacing: 0) {
          if compactHeader {
            HStack {
              Text(pageTitle).font(.headline)
              footer
            }
          } else {
            Text(pageTitle).font(.system(size: 20, weight: .medium)).lineLimit(2)
              .minimumScaleFactor(0.8)
              .frame(height: 56)
          }
          if picker {
            WindowsAppList(menu: s.menu, action: .launch { s.requestApps($0) })
          } else {
            ScrollViewReader { reader in
              ScrollView {
                VStack(alignment: .leading, spacing: page == "外设" ? 4 : 0) {
                  contents(wideRate: wideRate)
                  if !notice.isEmpty { Text(notice).font(.footnote) }
                }.frame(maxWidth: .infinity, alignment: .leading)
              }.frame(maxHeight: .infinity)
                .onAppear {
                  if page == "分辨率", let index = s.currentResolutionIndex {
                    reader.scrollTo(index)
                  } else if page == "画质与帧率" {
                    reader.scrollTo(s.preset.id)
                  }
                }
            }.id(page)
          }
          if page == "网络状态" {
            networkActions.padding(.horizontal, -10)
          } else if !compactHeader {
            footer
          }
        }.padding(.horizontal, 22).tile(4).padding(compactHeader ? 4 : 16)
          .frame(
            width: page == "麦克风" ? min(geo.size.width, 392) : width,
            height: page == "麦克风"
              ? min(geo.size.height, 280)
              : wide || compactPicker ? geo.size.height : geo.size.height * (picker ? 0.8 : 0.67))
      }
    }.accessibilityAction(.escape, back)
    .buttonStyle(.plain).foregroundStyle(Color.ink).font(.system(size: 16)).environment(
      \.colorScheme, .light
    ).overlay {
      if showMapping {
        GamepadSettings(pad: s.mapping, dismiss: { showMapping = false })
      }
    }.onAppear {
      if root == "启动 Windows 应用" { s.requestApps() }
    }.onChange(of: s.menu.state) {
      if root == "启动 Windows 应用", s.menu.state == .launched { close() }
    }.onDisappear {
      if root == "启动 Windows 应用" { s.cancelAppRequest() }
    }
  }
}
private struct PeripheralList: View {
  let s: Session
  @State var keyboard = ""
  @State var mice = ""
  @State var pads = ""
  func refresh() {
    keyboard = GCKeyboard.coalesced.map { $0.vendorName ?? "已连接" } ?? ""
    mice = GCMouse.mice().map { $0.vendorName ?? "已连接" }.joined(separator: "、")
    pads = GCController.controllers().map { controller in
      let name = controller.vendorName ?? "已连接"
      if let profile = controller.extendedGamepad,
        let slot = s.moon?.slots.players[ObjectIdentifier(profile)]
      {
        return "P" + String(slot + 1) + " · " + name
      }
      return name
    }.joined(separator: "、")
  }
  func device(_ label: String, _ value: String) -> some View {
    HStack {
      Text(label).font(.system(size: 15))
      Spacer(minLength: 12)
      Text(value.isEmpty ? "未连接" : value).font(.system(size: 14)).foregroundStyle(
        value.isEmpty ? Color.muted : Color(hex: 0x17684c)
      ).multilineTextAlignment(.trailing)
    }.frame(minHeight: 40)
  }
  var body: some View {
    VStack(spacing: 0) {
      device("键盘", keyboard)
      device("鼠标 / 触控板", mice)
      device("手柄", pads)
    }.padding(.horizontal, 14).padding(.vertical, 4).tile(12, Color(hex: 0xf1f5fa))
      .onAppear { refresh() }
      .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in
        refresh()
      }
      .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in
        refresh()
      }
      .onReceive(NotificationCenter.default.publisher(for: .GCMouseDidConnect)) { _ in refresh() }
      .onReceive(NotificationCenter.default.publisher(for: .GCMouseDidDisconnect)) { _ in refresh()
      }
      .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidConnect)) { _ in refresh()
      }
      .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidDisconnect)) { _ in
        refresh()
      }
  }
}
