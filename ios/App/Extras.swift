import AVFoundation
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
    let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty
      ? ordered : ordered.filter { $0.name.localizedCaseInsensitiveContains(text) }
  }
}
extension Session {
  func cancelAppRequest() {
    appTimeout?.cancel()
    appTimeout = nil
    if menu.state.pending { menu.state = .idle }
  }
  func requestApps(_ app: WindowsApp? = nil) {
    guard mode == .control, ready, !closed, !menu.state.pending else { return }
    guard peer.meetdeskStartMenuSupported else {
      menu.state = .failed("此主机版本未提供应用目录")
      return
    }
    if let app {
      guard !commandOnly, app.valid, acceptsInput else { return }
      menu.state = .launching(app.name)
    } else {
      menu.state = .listing
    }
    post(.with { $0.misc.meetdeskStartMenuRequest = app?.id ?? "list" })
    appTimeout?.cancel()
    appTimeout = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(22)) } catch { return }
      self?.menu.timeout()
      if self?.catalogOnly == true { self?.finish() }
    }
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
    let resized = next.width != previous.width || next.height != previous.height
    if moon != nil {
      if !streaming || !peer.meetdeskLiveDisplay || next.target < minLiveRate
        || (resized && activeColor != .standard)
      {
        requestStream()
      } else if resized {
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
    configure()
  }
  func display(_ picture: CGImage) {
    image = picture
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
    if !peer.meetdeskEmbeddedStream { return "主机未提供 Sunshine" }
    if secure { return "安全桌面使用 RustDesk" }
    if software { return "请先将解码方式改为自动选择" }
    return ""
  }
  var canRetryStream: Bool {
    streamFailed && preferStream && streamStartRequirement.isEmpty
  }
  func selectKernel(_ enabled: Bool) {
    if enabled {
      guard !streaming, streamStartRequirement.isEmpty else { return }
    } else if !preferStream {
      return
    }
    preferStream = enabled
    requestStream()
  }
  func requestStream() {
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
    let resizing = resizeCheck != nil
    let wasLive = streaming
    stopStream()
    guard !closed, ready, preferStream else { return }
    if resizing {
      requestStream()
      return
    }
    streamFailed = true
    streamIssue = reason.isEmpty ? "Sunshine 未连接" : reason
    if !wasLive { post(.with { $0.misc.refreshVideo = true }) }
  }
  func changeResolution(_ size: Hbb_Resolution) {
    guard mode == .control, ready, !closed, index >= 0 else { return }
    if preferStream && (screen.width != size.width || screen.height != size.height) {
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
  }
  private func requestStreamOffer() {
    stopStream()
    guard preferStream, streamStartRequirement.isEmpty else {
      if secure { streamIssue = "Windows 安全桌面 · 由 RustDesk 显示" }
      return
    }
    round = round == .max ? 1 : round + 1
    streamIssue = "正在启动 Sunshine"
    let id = round
    let screen =
      surface?.window?.screen
      ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first(where: {
        $0.activationState == .foregroundActive
      })?.screen
    let displayHDR = (screen?.potentialEDRHeadroom ?? 1) > 1
    let check = hdr && displayHDR
    streamPreparation = Task { [weak self] in
      let supported = check ? await Task.detached { StreamColor.main10.supported }.value : false
      guard !Task.isCancelled, let self, self.ready, !self.closed, self.round == id else { return }
      self.requestedHDR = supported
      if self.hdr && !supported { self.streamNote = displayHDR ? "本机解码器不支持 HDR10" : "当前显示屏不支持 HDR" }
      self.sendStreamRequest()
      do { try await Task.sleep(for: .seconds(20)) } catch { return }
      guard self.round == id, self.moon == nil, !self.closed else { return }
      self.streamEnded("等待 Sunshine 串流授权超时")
    }
  }
  private func sendStreamRequest() {
    let request = Hbb_MeetdeskStreamRequest.with {
      $0.id = round
      $0.display = UInt32(index)
      $0.batchVideo = true
      $0.hdr = requestedHDR
      $0.gamepad = mode == .control
      $0.touchscreen = mode == .control
    }
    post(.with { $0.misc.meetdeskEmbeddedRequest = request })
  }
  func stopStream() {
    resolutionTimeout?.cancel()
    resolutionTimeout = nil
    streamFailed = false
    streamIssue = ""
    resizeCheck?.cancel()
    resizeCheck = nil
    streamPreparation?.cancel()
    streamPreparation = nil
    requestedHDR = false
    activeColor = .standard
    moon?.stop()
    moon = nil
    streamColor = ""
    hostHDR = false
    streamNote = ""
    if streaming {
      if status == "Sunshine" { status = "已连接" }
      streaming = false
      post(.with { $0.misc.meetdeskEmbeddedActive = 0 })
      post(.with { $0.misc.refreshVideo = true })
    }
  }
  func launch(_ offer: Hbb_MeetdeskStreamOffer) {
    guard offer.id == round, round != 0, preferStream, streamStartRequirement.isEmpty,
      moon == nil, streamPreparation != nil
    else { return }
    streamPreparation?.cancel()
    streamPreparation = nil
    do {
      moon = try Moonlight(self, offer)
      moon?.start()
    } catch { streamEnded(error.localizedDescription) }
  }
  var liveProfile: Hbb_MeetdeskStreamProfile {
    let reduce = covered && peer.meetdeskLiveDisplay && streamRate >= minLiveRate
    return .with {
      $0.id = round
      $0.hdr = activeColor == .main10
      $0.trueColor = activeColor == .high444
      $0.fps = reduce ? 5 : UInt32(fps)
      $0.bitrateKbps = UInt32(reduce ? minLiveRate : streamRate)
      $0.selectedDisplay = UInt32(clamping: index)
      $0.width = UInt32(streamSize.0)
      $0.height = UInt32(streamSize.1)
    }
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
  @State var selected = ""
  @State var password = ""
  @State var notice = ""
  @State var query = ""
  @State var rate = ""
  @FocusState private var enteringRate: Bool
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
    case "HDR": return "Sunshine 动态范围"
    default: return page
    }
  }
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
            active ? Color.accentMD : Color.muted)
        }
        Text(title).multilineTextAlignment(.leading)
        Spacer()
      }.frame(minHeight: 48).contentShape(Rectangle())
    }
  }
  func back() {
    if page == "输入自定义码率" {
      enteringRate = false
      selected = root == "自定义码率" ? "" : "自定义码率"
    } else if selected.isEmpty {
      close()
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
    if page == "输入自定义码率" { back() }
    back()
  }
  @ViewBuilder var contents: some View {
    switch page {
    case "显示":
      ForEach(displays, id: \.self) { item in
        let unavailable = !s.streaming && (item == "HDR" || item == "Sunshine 色彩采样")
        row(unavailable ? item + "（需使用 Moonlight + Sunshine）" : item) { selected = item }
          .disabled(unavailable).opacity(unavailable ? 0.35 : 1)
      }
    case "画质与帧率":
      ForEach(Preset.all) { p in
        row(s.profileTitle(p), p.id == s.preset.id) {
          s.selectPreset(p)
          back()
        }
      }
    case "显示屏":
      if s.peer.displays.isEmpty { Text("暂无可用显示屏") }
      ForEach(s.peer.displays.indices, id: \.self) { i in
        row(s.displayTitle(i), s.index == i) {
          s.selectDisplay(i)
          back()
        }
      }
    case "串流内核":
      row("使用 RustDesk", !s.preferStream) {
        s.selectKernel(false)
        back()
      }
      let reason = s.streamStartRequirement
      row(reason.isEmpty ? "连接 Sunshine" : "连接 Sunshine · " + reason, s.streaming) {
        s.selectKernel(true)
        back()
      }.disabled(!reason.isEmpty)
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
      TextField("0.5–500 Mbps", text: $rate).keyboardType(.decimalPad).mdField()
        .focused($enteringRate).submitLabel(.done)
        .onSubmit { if let value = VideoRate.parse(rate) { applyBudget(value) } }
        .onAppear { enteringRate = true }
      if let value = VideoRate.parse(rate) {
        Text("预计视频流量 · " + VideoRate.usage(value)).font(.system(size: 14))
      } else {
        Text("请输入 0.5 至 500 Mbps，最多三位小数").font(.system(size: 14)).foregroundStyle(.red)
      }
    case "网络状态":
      VideoReadout(session: s, detailed: true).font(.system(size: 16))
        .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
    case "解码方式":
      ForEach([false, true], id: \.self) { software in
        row(software ? "软件解码" : "自动选择", s.software == software) {
          s.software = software
          s.requestStream()
          s.configure()
          s.post(.with { $0.misc.refreshVideo = true })
          back()
        }
      }
    case "HDR", "Sunshine 色彩采样":
      let hdr = page == "HDR"
      colorStatus
      if !s.peer.meetdeskEmbeddedStream { Text("主机未提供 Sunshine").foregroundStyle(Color.muted) }
      ForEach([false, true], id: \.self) { enabled in
        row(
          hdr
            ? (enabled ? "优先 HDR10（设备和主机支持时）" : "标准（SDR）")
            : (enabled ? "优先真彩（双方支持时使用 4:4:4）" : "标准（4:2:0）"),
          (hdr ? s.hdr : s.chroma444) == enabled
        ) {
          if hdr {
            s.hdr = enabled
          } else {
            s.chroma444 = enabled
          }
          UserDefaults.standard.set(s.hdr, forKey: "sunshineHdr")
          UserDefaults.standard.set(s.chroma444, forKey: "sunshineTrueColor")
          s.requestStream()
          back()
        }.disabled(!s.peer.meetdeskEmbeddedStream)
      }
    case "分辨率":
      if s.peer.resolutions.resolutions.isEmpty {
        Text("当前 \(s.screen.width) × \(s.screen.height)，主机没有报告可切换的分辨率")
      }
      ForEach(s.peer.resolutions.resolutions.indices, id: \.self) { i in
        let r = s.peer.resolutions.resolutions[i]
        row("\(r.width) × \(r.height)", r.width == s.screen.width && r.height == s.screen.height) {
          s.changeResolution(r)
          back()
        }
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
      SecureField("Windows 登录密码", text: $password).mdField()
      row("保存并启用") {
        do {
          try Vault.save(s.unlockKey, Data(password.utf8))
          password = ""
          notice = "已启用，下次连接控制桌面时生效"
        } catch { notice = error.localizedDescription }
      }.disabled(password.isEmpty)
      if Vault.get(s.unlockKey) != nil {
        row("关闭并清除") {
          do {
            try Vault.save(s.unlockKey, nil)
            notice = "已关闭自动解锁"
          } catch { notice = "清除解锁密码失败" }
        }
      }
    case "外设":
      PeripheralList(s: s)
      peripheralAction("键盘外设设置") { selected = "键盘外设设置" }
      peripheralAction("手柄键盘映射") { showMapping = true }
      peripheralAction("麦克风") { selected = "麦克风" }
      Text("Ctrl + Shift + F6 进入工具栏，Esc 返回远控画面。").font(.system(size: 14)).foregroundStyle(
        Color.muted
      ).padding(.vertical, 6)
      Text(
        s.mapping.enabled
          ? "手柄输入将按当前映射发送为键盘按键"
          : s.moon?.canForward == true ? "原生手柄透传已就绪 · 最多 4 位玩家" : "当前主机或串流内核未提供原生手柄透传"
      ).font(.system(size: 14)).foregroundStyle(Color.muted)
    case "键盘外设设置":
      Toggle("外接键盘映射", isOn: $hardware).frame(minHeight: 48)
      Text("开启后，外接键盘输入会发送到当前控制会话。系统保留的快捷键仍由 iOS 处理。").font(.footnote).foregroundStyle(Color.muted)
    case "麦克风":
      row(s.voiceID == 0 ? "开启麦克风" : "关闭麦克风") { Task { await s.voice(s.voiceID == 0) } }
      Text(s.status).font(.footnote).foregroundStyle(Color.muted)
    case "启动 Windows 应用":
      if s.menu.state == .loaded {
        TextField("搜索主机应用", text: $query).mdField().autocorrectionDisabled()
        let apps = s.menu.choices(editing: false, query: query)
        if apps.isEmpty { Text("没有匹配的应用").padding(.vertical, 18) }
        ForEach(apps) { app in row(app.name) { s.requestApps(app) } }
      } else {
        Text(s.menu.state.message)
        if case .failed = s.menu.state { row("重新读取应用目录") { s.requestApps() } }
      }
    default: EmptyView()
    }
  }
  @ViewBuilder var colorStatus: some View {
    if !s.streamColor.isEmpty { Text("当前串流 · " + s.streamColor).padding(.vertical, 6) }
    if !s.streamNote.isEmpty {
      Text(s.streamNote).foregroundStyle(Color.muted).padding(.vertical, 6)
    }
  }
  @ViewBuilder var security: some View {
    row(s.clipboard ? "关闭文字剪贴板同步" : "同步文字剪贴板") {
      s.lastPaste = UIPasteboard.general.changeCount
      s.clipboard.toggle()
      s.configure()
    }
    row(s.autoLock ? "关闭断开后锁屏" : "断开后锁屏") {
      s.autoLock.toggle()
      s.post(.with { $0.misc.option.lockAfterSessionEnd = s.autoLock ? .yes : .no })
    }
    row(s.blocked ? "恢复被控端本地输入" : "阻止被控端本地输入") {
      s.post(.with { $0.misc.option.blockInput = s.blocked ? .no : .yes })
    }
    if let muted = s.hostControls.muted {
      row(muted ? "恢复被控端声音" : "被控端静音") { s.toggleHostMute() }
    }
    if s.hostControls.curtain {
      row(s.hostControls.privacy ? "关闭防窥模式" : "开启防窥模式") { virtual(-2, !s.hostControls.privacy) }
    }
    if s.canUnlock { row("自动解锁") { selected = "自动解锁" } }
  }
  func peripheralAction(_ title: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Text(title).font(.system(size: 14)).foregroundStyle(Color.accentMD).frame(
        maxWidth: .infinity, minHeight: 48
      ).tile(8).shadow(color: .black.opacity(0.13), radius: 1, y: 2)
    }
  }
  @ViewBuilder var footer: some View {
    HStack(spacing: 18) {
      if page == "网络状态" && s.account.welcome?.transport.forceRelay != true {
        Button(s.forceRelay ? "恢复自动连接" : "本次仅使用中继") { toggleRelay() }
      }
      Spacer()
      Button(page == "启动 Windows 应用" ? (s.menu.state == .listing ? "取消" : "返回桌面") : "返回") { back() }
      if page == "输入自定义码率" {
        Button("应用") { if let value = VideoRate.parse(rate) { applyBudget(value) } }
          .disabled(VideoRate.parse(rate) == nil).opacity(VideoRate.parse(rate) == nil ? 0.4 : 1)
      }
      if page == "网络状态" {
        if s.canRetryStream {
          Button("重试 Sunshine") { s.requestStream() }
        } else {
          Button("关闭") { close() }
        }
      }
    }.font(.system(size: 14, weight: .medium)).foregroundStyle(Color(hex: 0x008577)).frame(
      height: 52)
  }
  var body: some View {
    GeometryReader { geo in
      let wide = geo.size.width > geo.size.height
      let width =
        wide ? min(geo.size.width * 0.5, max(300, min(420, geo.size.width * 0.36))) : geo.size.width
      ZStack(alignment: wide ? .trailing : .bottom) {
        Color.black.opacity(page == "网络状态" ? 0.001 : 0.54).ignoresSafeArea().onTapGesture {
          close()
        }
        VStack(alignment: .leading, spacing: 0) {
          Text(pageTitle).font(.system(size: 20, weight: .medium)).lineLimit(2).minimumScaleFactor(
            0.8
          )
          .frame(height: 56)
          ScrollView {
            VStack(alignment: .leading, spacing: page == "外设" ? 4 : 0) {
              contents
              if !notice.isEmpty { Text(notice).font(.footnote) }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }.frame(maxHeight: .infinity)
          footer
        }.padding(.horizontal, 22).tile(4).padding(16)
          .frame(width: width, height: wide ? geo.size.height : geo.size.height * 0.67)
      }
    }.buttonStyle(.plain).foregroundStyle(Color.ink).font(.system(size: 16)).environment(
      \.colorScheme, .light
    ).sheet(isPresented: $showMapping) {
      NavigationStack {
        GamepadSettings(pad: s.mapping).toolbar { Button("完成") { showMapping = false } }
      }.preferredColorScheme(.light)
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
final class Microphone {
  private let engine = AVAudioEngine()
  private var installed = false
  private let encoder = opus_encoder_create(48000, 1, OPUS_APPLICATION_VOIP, nil)
  deinit { if let encoder { opus_encoder_destroy(encoder) } }
  func start(_ deliver: @escaping (Data) -> Void) throws {
    let audio = AVAudioSession.sharedInstance()
    try audio.setCategory(
      .playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
    try audio.setActive(true)
    let node = engine.inputNode
    let source = node.outputFormat(forBus: 0)
    guard source.sampleRate > 0, source.channelCount > 0, let encoder,
      let target = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1),
      let converter = AVAudioConverter(from: source, to: target)
    else { throw Failure("麦克风不可用") }
    var samples = [Float]()
    node.installTap(onBus: 0, bufferSize: 1024, format: source) { [weak self] input, _ in
      guard let self,
        let pcm = AVAudioPCMBuffer(
          pcmFormat: target,
          frameCapacity: AVAudioFrameCount(
            ceil(Double(input.frameLength) * 48000 / source.sampleRate)) + 32)
      else { return }
      var consumed = false
      var error: NSError?
      converter.convert(to: pcm, error: &error) { _, state in
        if consumed {
          state.pointee = .noDataNow
          return nil
        }
        consumed = true
        state.pointee = .haveData
        return input
      }
      guard error == nil, let data = pcm.floatChannelData else { return }
      samples.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(pcm.frameLength)))
      while samples.count >= 960 {
        var bytes = [UInt8](repeating: 0, count: 1500)
        let count = opus_encode_float(encoder, samples, 960, &bytes, 1500)
        samples.removeFirst(960)
        if count > 0 { deliver(Data(bytes.prefix(Int(count)))) }
      }
      withExtendedLifetime(self) {}
    }
    installed = true
    try engine.start()
  }
  func stop() {
    if installed {
      engine.inputNode.removeTap(onBus: 0)
      installed = false
    }
    engine.stop()
    try? AVAudioSession.sharedInstance().setCategory(.playback)
  }
}
extension Session {
  func voice(_ on: Bool) async {
    guard mode == .control, ready else { return }
    if on {
      guard await AVAudioApplication.requestRecordPermission() else {
        status = "未允许使用麦克风"
        return
      }
      guard ready, !closed else { return }
    } else {
      mic?.stop()
      mic = nil
    }
    let time = Int64(Date().timeIntervalSince1970 * 1000)
    voiceID = on ? time : 0
    status = on ? "正在等待远端接受麦克风请求" : "麦克风已关闭"
    post(
      .with {
        $0.voiceCallRequest.reqTimestamp = time
        $0.voiceCallRequest.isConnect = on
      })
  }
  func accepted(_ reply: Hbb_VoiceCallResponse) async {
    guard mode == .control, voiceID != 0, voiceID == reply.reqTimestamp, mic == nil else { return }
    guard reply.accepted else {
      voiceID = 0
      status = "远端拒绝了麦克风请求"
      return
    }
    let id = voiceID
    do {
      let microphone = Microphone()
      mic = microphone
      post(
        .with {
          $0.misc.audioFormat.channels = 1
          $0.misc.audioFormat.sampleRate = 48000
        })
      try microphone.start { [weak self] bytes in
        Task { @MainActor in
          guard let self, self.voiceID == id else { return }
          self.post(.with { $0.audioFrame.data = bytes })
        }
      }
      status = "正在发送麦克风声音"
    } catch {
      await voice(false)
      status = error.localizedDescription
    }
  }
}
