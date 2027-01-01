import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

@main struct MeetDeskApp: App {
  @Environment(\.scenePhase) private var phase
  @State private var checkedLegacy = false
  @State private var removedLegacy = false
  @State private var gate = ClientLockController()
  var body: some Scene {
    WindowGroup {
      ClientRoot(gate: gate).preferredColorScheme(.light)
        .onChange(of: phase, initial: true) { gate.setActive(phase == .active) }
        .task(id: phase) {
          guard phase == .active, gate.ready, !gate.locked, !checkedLegacy else { return }
          let removed = await Task.detached { try? HostPassword.removeLegacyPasswords() }.value
          if let removed {
            checkedLegacy = true
            removedLegacy = removed > 0
          }
        }
        .alert("系统密码保护已升级", isPresented: $removedLegacy) {
          Button("知道了", role: .cancel) {}
        } message: {
          Text("旧版保存的 Windows 解锁密码已清除。请在控制桌面的「安全 → 自动解锁」中重新保存。")
        }
    }
  }
}
extension Color {
  init(hex n: Int) {
    self.init(
      red: Double(n >> 16) / 255, green: Double((n >> 8) & 255) / 255, blue: Double(n & 255) / 255)
  }
  static let page = Color(hex: 0xf2f5f8), ink = Color(hex: 0x1b1f25), muted = Color(hex: 0x536273),
    accentMD = Color(hex: 0x275edf), pill = Color(hex: 0xe5ebf3)
}
func icon(_ name: String, _ size: CGFloat, _ tint: Color? = nil) -> some View {
  Image(name).renderingMode(tint == nil ? .original : .template).resizable().scaledToFit().frame(
    width: size, height: size
  ).foregroundStyle(tint ?? .ink)
}
extension View {
  func tile(_ radius: CGFloat = 16, _ color: Color = .white) -> some View {
    background(color, in: RoundedRectangle(cornerRadius: radius, style: .circular))
  }
  func mdButton(_ primary: Bool = false) -> some View {
    font(.system(size: 15, weight: .medium)).foregroundStyle(primary ? .white : Color.accentMD)
      .frame(maxWidth: .infinity, minHeight: 48).tile(10, primary ? .accentMD : .white)
  }
  func mdField() -> some View {
    font(.system(size: 18)).frame(height: 52).overlay(alignment: .bottom) {
      Color.gray.frame(height: 1).padding(.bottom, 8)
    }.padding(.horizontal, 4)
  }
  func pageStyle() -> some View {
    frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(
      Color.page.ignoresSafeArea()
    ).foregroundStyle(Color.ink).buttonStyle(.plain).tint(.accentMD).toolbar(
      .hidden, for: .navigationBar)
  }
}
struct BackChevron: View {
  var body: some View {
    Path { path in
      path.move(to: CGPoint(x: 7, y: 0))
      path.addLine(to: CGPoint(x: 0, y: 6))
      path.addLine(to: CGPoint(x: 7, y: 12))
    }
    .stroke(Color.accentMD, style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
    .frame(width: 7, height: 12)
    .frame(width: 48, height: 48)
  }
}

struct Back: View {
  @Environment(\.dismiss) var dismiss
  var body: some View {
    Button {
      dismiss()
    } label: {
      BackChevron().tile(24)
    }.accessibilityLabel("返回")
  }
}
extension Preset {
  @MainActor func apply(_ s: Session) {
    if s.preset.id != id && fixedKbps > 0 { s.customKbps = 0 }
    s.preset = self
  }
}
struct DeviceSearchLayout {
  let compact: Bool
  let searchWidth: CGFloat?

  init(size: CGSize, searching: Bool) {
    compact = searching && size.height < 300
    searchWidth = compact && size.width >= 600 ? (size.width - 32) / 3 : nil
  }
}

enum DeviceFocus: Hashable {
  case search, revealOffline, heading(Bool), card(String)
}

struct DeviceGroups {
  let search: String
  private(set) var online = [Device]()
  private(set) var offline = [Device]()
  private(set) var hidden = 0
  private var names = [Data: Int]()
  var empty: Bool { online.isEmpty && offline.isEmpty }
  init(_ devices: [Device], query: String, onlyOnline: Bool) {
    let term = RemoteSearch(query)
    search = term.lower
    for device in devices {
      guard term.matches(device.name) || term.matches(device.id) else { continue }
      if device.online {
        online.append(device)
      } else if onlyOnline {
        hidden += 1
        continue
      } else {
        offline.append(device)
      }
      names[Data(device.name.utf8), default: 0] += 1
    }
  }
  // Only changes visible in the results should reopen manually folded search groups.
  struct SearchResults: Equatable {
    struct Row: Equatable {
      let id, platform: String
      let name: Data
      let wallpaper: String?
      let online, sharing: Bool
    }
    let query: Data
    let rows: [Row]
    let hiddenCount: Int
  }
  var searchResults: SearchResults? {
    guard !search.isEmpty else { return nil }
    let rows = (online + offline).map {
      SearchResults.Row(
        id: $0.id, platform: $0.platform, name: Data($0.name.utf8), wallpaper: $0.wallpaperVersion,
        online: $0.online, sharing: $0.sharing)
    }
    return SearchResults(query: Data(search.utf8), rows: rows, hiddenCount: empty ? hidden : 0)
  }
  func firstCard(collapsed: Set<Bool>) -> DeviceFocus? {
    guard !collapsed.contains(true), let device = online.first(where: { $0.sharing }) else {
      return nil
    }
    return .card(device.id)
  }
  // If a host disappears, Return must not activate its replacement.
  func restored(_ focus: DeviceFocus?, collapsed: Set<Bool>) -> DeviceFocus? {
    switch focus {
    case .card(let id)
    where !collapsed.contains(true) && online.contains(where: { $0.id == id && $0.sharing }):
      return focus
    case .heading(let connected) where !(connected ? online : offline).isEmpty:
      return focus
    case .revealOffline where empty && hidden > 0:
      return focus
    case .card, .heading, .revealOffline:
      return empty ? nil : .heading(!online.isEmpty)
    default: return focus
    }
  }
  func duplicate(_ device: Device) -> Bool { names[Data(device.name.utf8), default: 0] > 1 }
  static func unavailable(_ id: String, in devices: [Device], retry: Bool = false) -> String? {
    guard let device = devices.first(where: { $0.id == id }) else { return "设备已从列表中移除" }
    if !device.online { return retry ? "设备当前离线" : device.name + " 已离线" }
    if !device.sharing { return retry ? "设备当前未开启共享" : device.name + " 已停止共享" }
    return nil
  }
}

struct Home: View {
  @State var login = Login()
  @State var account: Account?
  @State var busy = false
  @State var remember = false
  @State var retrySaved = false
  @State private var automatic = false
  @State private var loginSubmission = 0
  @State private var restored = false
  @State private var refreshID: UUID?
  private enum Field { case server, user, password }
  @FocusState private var field: Field?
  @State var pick = false
  @State private var certificateTask: Task<Void, Never>?
  @State var profile = false
  @State private var scanningLogin = false
  @State var onlyOnline = false
  @State var error = ""
  @State var query = ""
  // nil until the first successful response, including while retrying.
  @State var devices: [Device]?
  @State var session: Session?
  @State private var sceneID = UUID()
  @State private var tunnels = TunnelSessions()
  @State var folded = Set<Bool>()
  @State private var searchFolded = Set<Bool>()
  @State private var path = [String]()
  @State private var deviceNotice = ""
  @FocusState private var deviceFocus: DeviceFocus?
  @Environment(\.layoutDirection) private var direction
  @State var choosingDevices = false
  @AppStorage("initialFPS") var fps = 60
  @AppStorage("software") var software = false
  @AppStorage("hardware") var hardware = false
  @AppStorage("sunshine") var sunshine = true
  @AppStorage("relay") var relay = false
  @Environment(\.scenePhase) var phase
  @State var choice: ProfileSetting?
  var restore = true
  var gate: ClientLockController?
  private var canReceiveDisplay: Bool {
    phase == .active && !busy && gate?.locked == false && gate?.busy == false
      && account?.idle == true && session == nil && path.isEmpty && !profile
      && !choosingDevices && choice == nil
  }
  private var displayInvitation: WirelessInvitation? {
    canReceiveDisplay ? gate?.wirelessInbox.offer(in: sceneID) : nil
  }
  private func answer(_ invite: WirelessInvitation, accepting: Bool) {
    guard let account, canReceiveDisplay, gate?.account === account,
      gate?.wirelessInbox.dismiss(invite, in: sceneID) == true else { return }
    guard accepting else {
      Task {
        _ = try? await account.call("POST", "wireless-display",
          ["action": "decline", "id": invite.id])
      }
      return
    }
    let receiver = Session(account, invite.host, .control, relay, wireless: WirelessDisplay(invite))
    receiver.preferSoftware = software
    Preset.get(fps).apply(receiver)
    session = receiver
  }
  var body: some View {
    NavigationStack(path: $path) {
      Group { if let account { dashboard(account) } else { signIn } }.pageStyle()
        .accessibilityHidden(session != nil)
    }
    .disabled(displayInvitation != nil)
    .allowsHitTesting(displayInvitation == nil)
    .accessibilityHidden(displayInvitation != nil)
    .overlay {
      if let invite = displayInvitation {
        WirelessInvitationView(invitation: invite) { answer(invite, accepting: $0) }
          .onAppear { deviceFocus = nil }
          .task(id: invite.id) {
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            gate?.wirelessInbox.dismiss(invite, in: sceneID)
          }
      }
    }
    .onChange(of: canReceiveDisplay) {
      if !canReceiveDisplay { gate?.wirelessInbox.refresh(nil, in: sceneID) }
    }
    .task {
      guard restore, !restored, account == nil else { return }
      restored = true
      let data: Data
      do {
        guard let saved = try Vault.get("login") else { return }
        data = saved
      } catch {
        self.error = error.localizedDescription
        return
      }
      guard let saved = try? JSONDecoder().decode(Login.self, from: data) else {
        error = "请重新输入密码"
        return
      }
      login = saved.withoutPassword.normalized
      if !saved.password.isEmpty { forgetPassword() }
      if saved.refreshToken != nil && saved.password.isEmpty {
        remember = true
        await connect(usingSaved: true)
      }
    }
    .task(id: phase == .active && session == nil ? account.map(ObjectIdentifier.init) : nil) {
      guard restore, phase == .active, session == nil, let current = account else { return }
      while !Task.isCancelled {
        await refresh(current)
        try? await Task.sleep(for: .seconds(4))
      }
    }
    .onChange(of: phase) { _, newPhase in
      if newPhase == .background { tunnels.finishAll("应用已进入后台") }
    }
    .onDisappear {
      gate?.wirelessInbox.refresh(nil, in: sceneID)
      guard account?.blocked == true else { return }
      session?.finish("客户端已锁定")
      tunnels.finishAll("客户端已锁定")
      cancelCertificate()
    }
    .fullScreenCover(item: $session) { s in
      SessionView(
        session: s, tunnels: tunnels,
        returnToList: {
          path.removeAll()
          session = nil
        })
    }
  }
  private var loginStatus: String {
    if busy { return automatic ? "正在自动登录…" : "正在登录…" }
    return error.isEmpty ? "登录自托管账号服务" : error
  }
  var signIn: some View {
    ScrollViewReader { reader in
      loginForm
        // Validation can finish synchronously with the same error as the last attempt.
        .onChange(of: loginSubmission) { reader.scrollTo("login.top", anchor: .top) }
        .onChange(of: error) {
          guard !error.isEmpty else { return }
          reader.scrollTo("login.top", anchor: .top)
          UIAccessibility.post(notification: .announcement, argument: error)
        }
    }
  }
  private var loginForm: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        Text("MeetDesk").font(.system(size: 26, weight: .bold)).frame(height: 36)
          .accessibilityAddTraits(.isHeader)
        Text(loginStatus).font(.system(size: 14)).foregroundStyle(error.isEmpty ? Color.ink : .red)
          .fixedSize(horizontal: false, vertical: true).frame(minHeight: 22)
          .padding(.top, 4).padding(.bottom, 8)
        TextField(
          "账号服务地址",
          text: Binding(
            get: { login.server },
            set: {
              if !login.server.utf8.elementsEqual($0.utf8) {
                cancelCertificate()
                login.ca = nil
                retrySaved = false
              }
              login.server = $0
            }), prompt: Text("账号服务地址").foregroundColor(.secondary)
        ).keyboardType(.URL).focused($field, equals: .server).submitLabel(.next).onSubmit {
          field = .user
        }.mdField()
        TextField("账号", text: credential(\.user), prompt: Text("账号").foregroundColor(.secondary))
          .textContentType(.username).focused($field, equals: .user).submitLabel(.next).onSubmit {
            field = .password
          }.mdField()
        SecureField(
          "密码", text: credential(\.password), prompt: Text("密码").foregroundColor(.secondary)
        )
        .textContentType(.password).focused($field, equals: .password).submitLabel(.go).onSubmit {
          Task { await connect() }
        }
        .mdField()
        if retrySaved && remember && certificateTask == nil {
          Button {
            Task { await connect(usingSaved: true) }
          } label: {
            Text("重试自动登录").mdButton()
          }.padding(.top, 8)
        }
        Button {
          Task { await connect() }
        } label: {
          Text(busy ? "正在登录…" : "登录").mdButton(true)
        }.disabled(certificateTask != nil)
        Button {
          if certificateTask != nil {
            cancelCertificate()
          } else if login.ca == nil {
            field = nil
            pick = true
          } else {
            retrySaved = false
            login.ca = nil
            error = ""
          }
        } label: {
          Text(certificateTask != nil ? "正在读取 CA 证书，点按取消" : login.ca == nil ? "选用私有 CA" : "移除私有 CA").mdButton().shadow(
            color: .black.opacity(0.16), radius: 1, y: 2)
        }
      }.disabled(busy).padding(.horizontal, 16).padding(.top, 18).autocorrectionDisabled()
        .textInputAutocapitalization(.never).id("login.top")
    }.scrollDismissesKeyboard(.interactively)
      .fileImporter(isPresented: $pick, allowedContentTypes: [.data]) { result in
        do {
          let url = try result.get()
          cancelCertificate()
          error = ""
          certificateTask = Task { @MainActor in
            defer { if !Task.isCancelled { certificateTask = nil } }
            do {
              let data = try await Login.importCertificate(url)
              try Task.checkCancellation()
              login.ca = data
              retrySaved = false
            } catch CocoaError.userCancelled {
              return
            } catch {
              if !Task.isCancelled { self.error = error.localizedDescription }
            }
          }
        } catch CocoaError.userCancelled {
          return
        } catch { self.error = error.localizedDescription }
      }
  }
  private func cancelCertificate() {
    certificateTask?.cancel()
    certificateTask = nil
  }
  private func credential(_ key: WritableKeyPath<Login, String>) -> Binding<String> {
    Binding(
      get: { login[keyPath: key] },
      set: {
        retrySaved = false
        login[keyPath: key] = $0
      })
  }

  func forgetPassword() {
    do {
      if let data = try Vault.get("login"),
        let saved = try? JSONDecoder().decode(Login.self, from: data)
      {
        try saved.persist(remember: false) { try Vault.save("login", $0) }
      } else {
        try Vault.save("login", nil)
      }
    } catch { self.error = "清理本机登录密钥失败" }
  }

  func connect(usingSaved: Bool = false) async {
    guard !busy, certificateTask == nil, account == nil, !usingSaved || remember else { return }
    guard gate?.locked != true, gate?.signingIn != true, gate?.account == nil else { return }
    gate?.signingIn = true
    loginSubmission += 1
    retrySaved = false
    field = nil
    automatic = usingSaved
    busy = true
    error = ""
    defer {
      gate?.signingIn = false
      busy = false
      automatic = false
    }
    do {
      let attempt = usingSaved ? try login.savedAttempt(Vault.get("login")) : login.normalized
      guard !attempt.user.isEmpty, usingSaved || !attempt.password.isEmpty else {
        error = "请填写账号和密码"
        return
      }
      let next = try Account(attempt.server, ca: attempt.ca)
      if let id = attempt.deviceId, let secret = attempt.refreshToken {
        try await next.resume(id, secret)
      } else {
        try await next.login(attempt.user, attempt.password, UIDevice.current.model)
      }
      if Task.isCancelled || gate?.locked == true || gate?.account != nil {
        Task { try? await next.call("POST", "disconnect") }
        return
      }
      if !usingSaved {
        do {
          var session = attempt.withoutPassword
          session.deviceId = next.welcome?.deviceId
          session.refreshToken = next.welcome?.refreshToken
          try session.persist(remember: true) { try Vault.save("login", $0) }
        } catch {
          remember = false
          deviceNotice = "已登录，但未能保存登录信息"
        }
      }
      login = attempt.withoutPassword
      account = next
      gate?.attach(next, login: login)
    } catch {
      guard !Task.isCancelled else { return }
      self.error = error.localizedDescription
      if usingSaved {
        if error is LoginFailure || (error as? Account.ServiceError)?.status == 401 {
          remember = false
          forgetPassword()
        } else {
          retrySaved = remember
        }
      }
    }
  }
  func refresh(_ account: Account, afterEdit: Bool = false) async {
    guard refreshID == nil || afterEdit else { return }
    guard self.account === account, !account.blocked, phase == .active, session == nil else { return }
    let id = UUID()
    refreshID = id
    defer { if refreshID == id { refreshID = nil } }
    do {
      let advertise = canReceiveDisplay
      try await account.pulse(wirelessDisplay: advertise)
      guard !Task.isCancelled, refreshID == id, session == nil else { return }
      if advertise, canReceiveDisplay, gate?.account === account {
        gate?.wirelessInbox.refresh(account.invitation, in: sceneID)
      }
      let list = try JSONDecoder().decode([Device].self, from: await account.call("GET", "devices"))
      guard !Task.isCancelled, self.account === account, refreshID == id, session == nil,
        phase == .active
      else { return }
      let visible = list.filter { $0.id != account.welcome?.deviceId }
      if path.isEmpty, !profile, let focus = deviceFocus {
        let groups = DeviceGroups(visible, query: query, onlyOnline: onlyOnline)
        let target = groups.restored(
          focus, collapsed: groups.search.isEmpty ? folded : searchFolded)
        if focus != target { deviceFocus = target }
      }
      devices = visible
      if session == nil, let id = path.first, let reason = DeviceGroups.unavailable(id, in: visible)
      {
        path.removeAll()
        deviceNotice = reason
      }
      error = ""
    } catch {
      if !Task.isCancelled, self.account === account, refreshID == id, session == nil,
        phase == .active
      {
        gate?.wirelessInbox.refresh(nil, in: sceneID)
        if (error as? Account.ServiceError)?.status == 401, let welcome = account.welcome {
          do {
            try await account.resume(welcome.deviceId, welcome.refreshToken)
          } catch {
            guard self.account === account, refreshID == id else { return }
            if (error as? Account.ServiceError)?.status == 401 { clearSession(account) }
            self.error = error.localizedDescription
          }
          return
        }
        self.error = error.localizedDescription
      }
    }
  }
  func dashboard(_ a: Account) -> some View {
    GeometryReader { geo in
      let layout = DeviceSearchLayout(size: geo.size, searching: !profile && deviceFocus == .search)
      VStack(spacing: 0) {
        // Keep the device scroll view mounted across tab changes.
        ZStack {
          list(a, layout).opacity(profile ? 0 : 1).disabled(profile)
            .allowsHitTesting(!profile).accessibilityHidden(profile)
          if profile { mine(a) }
        }
        if !layout.compact {
          HStack(spacing: 0) {
            ForEach([false, true], id: \.self) { me in
              Button {
                if me { deviceFocus = nil }
                profile = me
              } label: {
                let tint: Color = profile == me ? .accentMD : .muted
                VStack(spacing: 2) {
                  icon(me ? "navigation_profile" : "desktop_device", 21, tint)
                  Text(me ? "我的" : "我的设备").font(.system(size: 13)).foregroundStyle(tint)
                }.frame(maxWidth: .infinity, minHeight: 48).tile(
                  20, profile == me ? Color(hex: 0xeaf0ff) : .clear)
              }.accessibilityAddTraits(profile == me ? .isSelected : [])
            }
          }.padding(.horizontal, 5).padding(.vertical, 4).tile(24).padding(.bottom, 10).padding(
            .top, 6)
        }
      }.padding(.horizontal, 16).padding(.top, layout.compact ? 2 : 18)
        .padding(.bottom, layout.compact ? 2 : 0)
        .disabled(choosingDevices || choice != nil)
        .accessibilityHidden(choosingDevices || choice != nil)
    }.overlay {
      if let choice {
        profileDialog(choice)
      } else if choosingDevices {
        ZStack(alignment: .bottom) {
          Button {
            choosingDevices = false
          } label: {
            Color.black.opacity(0.36).ignoresSafeArea()
          }.accessibilityLabel("取消").keyboardShortcut(.cancelAction)
          VStack(alignment: .leading, spacing: 0) {
            Text("显示设备").font(.system(size: 20, weight: .medium))
              .padding(.horizontal, 24).padding(.top, 18).padding(.bottom, 8)
            ForEach([false, true], id: \.self) { online in
              Button {
                onlyOnline = online
                choosingDevices = false
              } label: {
                Text(online ? "在线设备" : "全部设备").font(.system(size: 16))
                  .padding(.horizontal, 24).frame(
                    maxWidth: .infinity, minHeight: 48, alignment: .leading
                  )
                  .contentShape(Rectangle())
              }.accessibilityAddTraits(online == onlyOnline ? .isSelected : [])
            }
          }.padding(.bottom, 12).tile(20).frame(maxWidth: 430).padding(.horizontal, 16)
            .padding(.bottom, 10)
        }.accessibilityAction(.escape) { choosingDevices = false }
      }
    }
    .navigationDestination(for: String.self) { id in
      if let d = devices?.first(where: { $0.id == id }) {
        DeviceDetails(
          account: a, d: d, user: login.user, refresh: { await refresh(a, afterEdit: true) }
        ) { mode, launch in
          guard self.account === a, !a.blocked, gate?.locked != true else { return }
          let s = Session(a, d, mode, relay)
          if mode == .tunnel { s.tunnel.remote = "" }
          s.preferStream = sunshine
          s.preferSoftware = software
          s.hdr = UserDefaults.standard.bool(forKey: "sunshineHdr")
          s.chroma444 = UserDefaults.standard.bool(forKey: "sunshineTrueColor")
          Preset.get(fps).apply(s)
          s.menu.pinned = WindowsApp.load(
            scope: a.base.absoluteString + "|" + login.user + "|" + d.id)
          s.launchID = launch
          session = mode == .tunnel ? tunnels.open(s) : s
        }.pageStyle()
      } else {
        VStack {
          Back()
          Text("设备已移除")
        }.pageStyle()
      }
    }
  }
  func deviceHeading(_ a: Account) -> some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 6) {
        Text("可控设备").font(.system(size: 26, weight: .bold)).fixedSize()
        Spacer(minLength: 0)
        deviceFilters(a)
      }
      VStack(alignment: .leading, spacing: 4) {
        Text("可控设备").font(.system(size: 26, weight: .bold))
        deviceFilters(a)
      }.frame(maxWidth: .infinity, alignment: .leading)
    }
  }
  func deviceFilters(_ a: Account) -> some View {
    HStack(spacing: 6) {
      Button {
        deviceFocus = nil
        choosingDevices = true
      } label: {
        Text(onlyOnline ? "在线设备" : "全部设备").font(.system(size: 14)).foregroundStyle(Color.muted)
          .frame(width: 88, height: 48).tile(24, .pill)
      }
      Button {
        Task { await refresh(a) }
      } label: {
        icon("device_refresh", 22).frame(width: 48, height: 48).tile(24)
      }.accessibilityLabel("刷新设备列表").disabled(refreshID != nil)
    }
  }
  func searchBar(_ groups: DeviceGroups, collapsed: Set<Bool>) -> some View {
    HStack(spacing: 14) {
      Button {
        deviceFocus = .search
        DispatchQueue.main.async {
          guard deviceFocus == .search, path.isEmpty, session == nil, !profile else { return }
          UIApplication.shared.sendAction(
            #selector(UIResponderStandardEditActions.selectAll(_:)), to: nil, from: nil, for: nil)
        }
      } label: {
        Image(systemName: "magnifyingglass").font(.system(size: 18, weight: .medium))
          .foregroundStyle(.secondary).frame(height: 44).contentShape(Rectangle())
      }.accessibilityLabel("查找设备").keyboardShortcut("f", modifiers: .control)
        .disabled(!path.isEmpty || session != nil)
      TextField(
        "查找设备名称或 ID", text: $query, prompt: Text("查找设备名称或 ID").foregroundColor(.secondary)
      ).font(.system(size: 18)).autocorrectionDisabled().textInputAutocapitalization(.never)
        .focused($deviceFocus, equals: .search).submitLabel(.search).onSubmit {
          if let target = groups.firstCard(collapsed: collapsed) {
            deviceFocus = target
          } else {
            DispatchQueue.main.async { deviceFocus = .search }
          }
        }
        .onKeyPress(.escape, phases: .down) { event in
          guard event.modifiers.isEmpty, !query.isEmpty else { return .ignored }
          query = ""
          return .handled
        }
      if !query.isEmpty {
        Button {
          query = ""
        } label: {
          Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            .frame(width: 32, height: 44).contentShape(Rectangle())
        }.accessibilityLabel("清空设备搜索")
      }
    }.padding(.horizontal, 22).frame(height: 48).tile()
  }
  func list(_ a: Account, _ layout: DeviceSearchLayout) -> some View {
    let groups = DeviceGroups(devices ?? [], query: query, onlyOnline: onlyOnline)
    let collapsed = groups.search.isEmpty ? $folded : $searchFolded
    let stack =
      layout.searchWidth == nil
      ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(alignment: .top, spacing: 0))
    return VStack(spacing: 0) {
      if !layout.compact { deviceHeading(a).padding(.bottom, 8) }
      stack {
        if profile {
          // Remove the native text field from the focus chain without shifting the list.
          Color.clear.frame(height: 48)
        } else {
          searchBar(groups, collapsed: collapsed.wrappedValue).frame(width: layout.searchWidth)
        }
        ScrollViewReader { reader in
          results(a, groups, collapsed).onChange(of: deviceFocus) {
            if let target = deviceFocus, target != .search { reader.scrollTo(target) }
          }
        }
      }
    }.onChange(of: groups.searchResults) {
      searchFolded.removeAll()
    }.overlay(alignment: .bottom) {
      if !deviceNotice.isEmpty {
        Text(deviceNotice).foregroundStyle(.white).padding(12).tile(12, .black.opacity(0.8))
          .task(id: deviceNotice) {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { deviceNotice = "" }
          }
      }
    }
  }
  func results(_ a: Account, _ groups: DeviceGroups, _ collapsed: Binding<Set<Bool>>) -> some View {
    let normal = groups.search.isEmpty
    return
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 0) {
          if !error.isEmpty {
            Text(error).foregroundStyle(.red).padding(.top, 10)
          } else if devices == nil {
            Text("正在读取设备…").font(.system(size: 14)).padding(.top, 10)
          }
          ForEach(onlyOnline ? [true] : [true, false], id: \.self) { online in
            let group = online ? groups.online : groups.offline
            let closed = collapsed.wrappedValue.contains(online)
            if !group.isEmpty {
              let title = "\(online ? "在线设备":"离线设备") · \(group.count)"
              Button {
                collapsed.wrappedValue.formSymmetricDifference([online])
              } label: {
                HStack(spacing: 6) {
                  Text(title).font(.system(size: 14))
                  Text(closed ? "▸" : "▾").font(.system(size: 10))
                }.foregroundStyle(Color.muted).padding(.leading, 2).frame(
                  maxWidth: .infinity, minHeight: 48, alignment: .leading
                ).contentShape(Rectangle())
              }
              .accessibilityLabel(title)
              .accessibilityValue(closed ? "已收起" : "已展开")
              .focusable().focused($deviceFocus, equals: .heading(online))
              .id(DeviceFocus.heading(online))
              .onKeyPress(keys: [.leftArrow, .rightArrow], phases: .down) { key in
                guard key.modifiers.isEmpty else { return .ignored }
                let forward = key.key == (direction == .rightToLeft ? .leftArrow : .rightArrow)
                if forward == closed {
                  collapsed.wrappedValue.formSymmetricDifference([online])
                } else if forward, online,
                  let target = groups.firstCard(collapsed: collapsed.wrappedValue)
                {
                  deviceFocus = target
                }
                return .handled
              }
              if !closed {
                ForEach(group) { d in
                  let card = Card(
                    a: a, d: d, duplicate: groups.duplicate(d))
                  Group {
                    if d.online && d.sharing {
                      Button {
                        // Resign before the push so UIKit won't restore the search
                        // keyboard over the bottom tabs when popping the detail.
                        if deviceFocus == .search {
                          UIApplication.shared.sendAction(
                            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                          deviceFocus = nil
                        }
                        path.append(d.id)
                      } label: { card }
                        .focusable().focused($deviceFocus, equals: .card(d.id))
                        .id(DeviceFocus.card(d.id))
                        .onKeyPress(
                          direction == .rightToLeft ? .rightArrow : .leftArrow, phases: .down
                        ) { key in
                          guard key.modifiers.isEmpty else { return .ignored }
                          deviceFocus = .heading(true)
                          return .handled
                        }
                    } else {
                      card
                    }
                  }.padding(.bottom, 8)
                }
              }
            }
          }
          if devices != nil, error.isEmpty, groups.empty {
            if groups.hidden > 0 {
              Text(normal ? "当前设备均已离线" : "匹配的设备均已离线").padding(.vertical, 10)
              Button {
                let restoreHeading = deviceFocus == .revealOffline
                onlyOnline = false
                collapsed.wrappedValue.remove(false)
                if restoreHeading {
                  DispatchQueue.main.async {
                    guard !profile, path.isEmpty, !onlyOnline, session == nil else { return }
                    let current = DeviceGroups(devices ?? [], query: query, onlyOnline: false)
                    guard current.search.utf8.elementsEqual(groups.search.utf8), !current.offline.isEmpty else { return }
                    deviceFocus = .heading(false)
                  }
                }
              } label: {
                Text("显示离线设备（\(groups.hidden)）").mdButton()
              }.focusable().focused($deviceFocus, equals: .revealOffline)
                .id(DeviceFocus.revealOffline)
            } else if !normal {
              VStack(spacing: 0) {
                Text("没有匹配的设备").font(.system(size: 18, weight: .bold))
                Text("可以输入部分设备名称或 ID。").font(.system(size: 14)).foregroundStyle(Color.muted)
                  .padding(.top, 4).padding(.bottom, 10)
                Button {
                  query = ""
                  deviceFocus = .search
                } label: {
                  Text("清除搜索").font(.system(size: 15)).foregroundStyle(Color.accentMD).frame(
                    maxWidth: .infinity, minHeight: 48
                  ).tile(12, Color(hex: 0xedf2ff))
                }
              }.padding(.horizontal, 16).padding(.top, 22).padding(.bottom, 18)
                .tile(16).padding(.top, 10)
            } else {
              Text(onlyOnline ? "暂无在线设备" : "在另一台设备登录同一账号后，设备会显示在这里。").font(.system(size: 14))
                .padding(.top, 10)
            }
          }
        }
      }.refreshable { await refresh(a) }.scrollDismissesKeyboard(.interactively)
  }
  func mine(_ a: Account) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        Text("我的").font(.system(size: 26, weight: .bold)).frame(height: 40).padding(.bottom, 14)
        HStack(spacing: 12) {
          icon("navigation_profile", 28, .white).frame(width: 46, height: 46).tile(
            23, Color(hex: 0x405d7e))
          VStack(alignment: .leading, spacing: 5) {
            Text(login.user).font(.system(size: 20, weight: .bold))
            Text(login.server).font(.system(size: 13)).foregroundStyle(Color(hex: 0xcfdeed))
          }
        }.foregroundStyle(.white).padding(.horizontal, 18).frame(
          maxWidth: .infinity, minHeight: 92, alignment: .leading
        ).background(
          LinearGradient(
            colors: [Color(hex: 0x182942), Color(hex: 0x304d70)], startPoint: .leading,
            endPoint: .trailing), in: RoundedRectangle(cornerRadius: 18))
        Button { scanningLogin = true } label: {
          Label("扫码登录电脑", systemImage: "qrcode.viewfinder")
            .font(.headline).frame(maxWidth: .infinity, minHeight: 48).tile(14)
        }.padding(.top, 12)
          .sheet(isPresented: $scanningLogin) { LoginScanner(account: a, login: login) }
        Text("远控设置").font(.system(size: 16, weight: .bold)).padding(.top, 24).padding(.bottom, 10)
        VStack(spacing: 0) {
          row(.quality)
          Divider().padding(.leading, 16)
          row(.decoder)
          Divider().padding(.leading, 16)
          row(.keyboard)
        }.tile()
        if let gate { ClientLockSettings(gate: gate) }
        if !error.isEmpty { Text(error).foregroundStyle(.red).font(.footnote).padding(.top, 8) }
        Button {
          Task { await signOut(a) }
        } label: {
          Text("退出登录").font(.system(size: 15)).foregroundStyle(Color(hex: 0x93514f)).frame(
            maxWidth: .infinity, minHeight: 48)
        }.padding(.top, 16).disabled(busy || gate?.busy == true)
      }
    }
  }
  private func signOut(_ a: Account) async {
    guard account === a, !busy, !a.blocked, gate?.busy != true else { return }
    busy = true
    defer { busy = false }
    do {
      try await a.call("POST", "logout")
    } catch {
      guard !a.blocked else { return }
      if a.clientLock != nil && (error as? Account.ServiceError)?.status != 401 {
        self.error = "无法确认客户端锁定状态，请联网后重试"
        return
      }
    }
    guard self.account === a, !a.blocked, gate?.locked != true else { return }
    clearSession(a)
  }
  private func clearSession(_ a: Account) {
    login.password = ""
    error = ""
    forgetPassword()
    retrySaved = false
    refreshID = nil
    remember = false
    profile = false
    onlyOnline = false
    tunnels.finishAll()
    account = nil
    devices = nil
    folded.removeAll()
    searchFolded.removeAll()
    deviceNotice = ""
    path.removeAll()
    query = ""
    gate?.signOut(a)
  }
  func current(_ setting: ProfileSetting) -> String {
    switch setting {
    case .quality: Preset.get(fps).title
    case .decoder: software ? "软件解码" : "自动选择"
    case .keyboard: hardware ? "已开启" : "未开启"
    }
  }
  func profileDialog(_ setting: ProfileSetting) -> some View {
    Choices(setting: setting, current: current(setting)) { index in
      defer { choice = nil }
      guard let index else { return }
      switch setting {
      case .quality: fps = Preset.all[index].id
      case .decoder: software = index == 1
      case .keyboard: hardware = index == 1
      }
    }
  }
  func row(_ setting: ProfileSetting) -> some View {
    let value = current(setting)
    return Button {
      choice = setting
    } label: {
      HStack(spacing: 8) {
        Text(setting.rawValue).font(.system(size: 16))
        Spacer(minLength: 0)
        Text(value).font(.system(size: 14)).foregroundStyle(Color.muted)
        icon("file_page_next", 14)
      }.padding(.leading, 16).padding(.trailing, 14).padding(.vertical, 8)
        .frame(minHeight: 56).contentShape(Rectangle())
    }.accessibilityLabel(setting.rawValue).accessibilityValue(value)
  }
}

enum ProfileSetting: String {
  case quality = "画质", decoder = "解码方式", keyboard = "键盘外设"
  var title: String { self == .quality ? "远控与观看画质" : rawValue }
  var values: [String] {
    switch self {
    case .quality: Preset.all.map(\.title)
    case .decoder: ["自动选择", "软件解码"]
    case .keyboard: ["未开启", "已开启"]
    }
  }
}

struct Choices: View {
  let setting: ProfileSetting
  let current: String
  let select: (Int?) -> Void
  var body: some View {
    let values = setting.values
    ZStack {
      Button { select(nil) } label: {
        Color.black.opacity(0.36).ignoresSafeArea()
      }.accessibilityLabel("取消").keyboardShortcut(.cancelAction)
        .accessibilityHidden(setting != .decoder)
      VStack(alignment: .leading, spacing: 0) {
        Text(setting.title).font(.system(size: 20, weight: .medium))
          .padding(.horizontal, 24).padding(.top, 18).padding(.bottom, 8)
          .accessibilityAddTraits(.isHeader)
        ScrollViewReader { reader in
          ScrollView {
            VStack(alignment: .leading, spacing: 0) {
              if setting == .keyboard {
                Text("开启后，控制桌面时会将外接键盘输入发送到远端。系统保留的快捷键仍由 iOS 处理。")
                  .font(.system(size: 14)).foregroundStyle(Color.muted)
                  .padding(.horizontal, 24).padding(.vertical, 6)
              }
              ForEach(values.indices, id: \.self) { i in
                let selected = values[i] == current
                Button {
                  select(i)
                } label: {
                  HStack(spacing: 16) {
                    Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                      .foregroundStyle(selected ? Color.accentMD : .muted)
                      .accessibilityHidden(true)
                    Text(values[i]).font(.system(size: 16))
                    Spacer(minLength: 0)
                  }.padding(.horizontal, 24).frame(minHeight: 48).contentShape(Rectangle())
                }.accessibilityAddTraits(selected ? .isSelected : []).id(i)
              }
            }
          }.onAppear {
            if setting == .quality, let index = values.firstIndex(of: current) {
              reader.scrollTo(index)
            }
          }
        }.frame(maxHeight: CGFloat(values.count) * 48 + (setting == .keyboard ? 64 : 0))
        if setting != .decoder {
          Button("取消") { select(nil) }.foregroundStyle(Color.accentMD)
            .frame(minWidth: 64, minHeight: 48).padding(.horizontal, 12)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
      }.padding(.bottom, 8).tile(12).frame(maxWidth: 430).padding(.horizontal, 26).padding(.vertical, 8)
    }.accessibilityAction(.escape) { select(nil) }
  }
}
