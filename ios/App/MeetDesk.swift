import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

@main struct MeetDeskApp: App {
  var body: some Scene { WindowGroup { Home().preferredColorScheme(.light) } }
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
struct Back: View {
  @Environment(\.dismiss) var dismiss
  var body: some View {
    Button {
      dismiss()
    } label: {
      Text("‹").font(.system(size: 28)).foregroundStyle(Color.accentMD).frame(width: 48, height: 48)
        .tile(24)
    }.accessibilityLabel("返回")
  }
}
struct Preset: Identifiable {
  let id: Int, quality: Int32, name: String
  var title: String { id == 0 ? name : "\(name) · \(id) FPS" + (id <= 15 ? " · 500 kbps" : "") }
  static let all: [Preset] = [
    (10, 40, "弱网文字"), (15, 10, "极弱网"), (20, 15, "弱网"), (30, 0, "均衡"), (60, 135, "高清"),
    (90, 220, "高刷新率"), (120, 250, "高刷新率"), (144, 250, "高刷新率"), (165, 250, "高刷新率"),
    (180, 250, "高刷新率"), (240, 250, "高刷新率"), (0, 250, "跟随目标显示器"),
  ].map { Preset(id: $0.0, quality: Int32($0.1), name: $0.2) }
  static func get(_ n: Int) -> Preset { all.first { $0.id == n } ?? all[4] }
  @MainActor func apply(_ s: Session) {
    s.followDisplay = id == 0
    s.fps = Int32(id == 0 ? 60 : id)
    s.quality = quality
    s.budget = id == 20 ? 1000 : (id == 10 || id == 15 ? 500 : 0)
  }
}
struct DeviceGroups {
  let search: String
  private(set) var online = [Device]()
  private(set) var offline = [Device]()
  private(set) var hidden = 0
  private var names = [String: Int]()
  var empty: Bool { online.isEmpty && offline.isEmpty }
  init(_ devices: [Device], query: String, onlyOnline: Bool) {
    search = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    for device in devices {
      guard
        search.isEmpty || device.name.lowercased().contains(search)
          || device.id.lowercased().contains(search)
      else { continue }
      if device.online {
        online.append(device)
      } else if onlyOnline {
        hidden += 1
        continue
      } else {
        offline.append(device)
      }
      names[device.name, default: 0] += 1
    }
  }
  func duplicate(_ device: Device) -> Bool { names[device.name, default: 0] > 1 }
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
  @State private var restored = false
  @State private var refreshID: UUID?
  private enum Field { case server, user, password }
  @FocusState private var field: Field?
  @State var pick = false
  @State var profile = false
  @AppStorage("onlyOnline") var onlyOnline = false
  @State var error = ""
  @State var query = ""
  @State var devices = [Device]()
  @State var session: Session?
  @State var folded = Set<Bool>()
  @State private var searchFolded = Set<Bool>()
  @State private var path = [String]()
  @State private var deviceNotice = ""
  @FocusState private var searching: Bool
  @AppStorage("initialFPS") var fps = 60
  @AppStorage("software") var software = false
  @AppStorage("hardware") var hardware = false
  @AppStorage("sunshine") var sunshine = true
  @AppStorage("relay") var relay = false
  @Environment(\.scenePhase) var phase
  @State var choice = ""
  var restore = true
  var body: some View {
    NavigationStack(path: $path) {
      Group { if let account { dashboard(account) } else { signIn } }.pageStyle()
        .accessibilityHidden(session != nil)
    }.task {
      guard restore, !restored, account == nil else { return }
      restored = true
      guard let data = Vault.get("login") else { return }
      guard let saved = try? JSONDecoder().decode(Login.self, from: data) else {
        error = "请重新输入密码"
        return
      }
      login = saved.withoutPassword.normalized
      if !saved.password.isEmpty {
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
    .fullScreenCover(item: $session) { s in
      SessionView(
        session: s,
        returnToList: {
          path.removeAll()
          session = nil
        })
    }
  }
  var signIn: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        Text("MeetDesk").font(.system(size: 26, weight: .bold)).frame(height: 36)
        Text(busy ? (automatic ? "正在自动登录…" : "正在登录…") : "登录自托管账号服务").font(.system(size: 14)).frame(
          height: 22
        ).padding(.top, 4).padding(
          .bottom, 8)
        TextField(
          "账号服务地址",
          text: Binding(
            get: { login.server },
            set: {
              if login.server != $0 {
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
        Button {
          remember.toggle()
          if !remember {
            retrySaved = false
            forgetPassword()
          }
        } label: {
          HStack(spacing: 7) {
            Image(systemName: remember ? "checkmark.square.fill" : "square").font(.system(size: 20))
              .foregroundStyle(remember ? Color.accentMD : .secondary)
            Text("保存密码，下次自动登录").font(.system(size: 14))
          }.padding(.leading, 6).frame(height: 32)
        }
        .accessibilityValue(remember ? "已选中" : "未选中")
        if !error.isEmpty {
          Text(error).foregroundStyle(.red).font(.footnote).padding(.vertical, 8)
        }
        if retrySaved && remember {
          Button {
            Task { await connect(usingSaved: true) }
          } label: {
            Text("使用已保存密码重试").mdButton()
          }.padding(.top, 8)
        }
        Button {
          Task { await connect() }
        } label: {
          Text(busy ? "正在登录…" : "登录").mdButton(true)
        }
        Button {
          retrySaved = false
          if login.ca == nil { pick = true } else { login.ca = nil }
        } label: {
          Text(login.ca == nil ? "选用私有 CA" : "移除私有 CA").mdButton().shadow(
            color: .black.opacity(0.16), radius: 1, y: 2)
        }
      }.disabled(busy).padding(.horizontal, 16).padding(.top, 18).autocorrectionDisabled()
        .textInputAutocapitalization(.never)
    }.scrollDismissesKeyboard(.interactively)
      .fileImporter(isPresented: $pick, allowedContentTypes: [.data]) { result in
        do {
          let url = try result.get()
          let access = url.startAccessingSecurityScopedResource()
          defer { if access { url.stopAccessingSecurityScopedResource() } }
          guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) < 65536 else {
            throw Failure("证书文件过大")
          }
          let data = try Data(contentsOf: url)
          _ = try Trust(data)
          login.ca = data
          error = ""
        } catch { self.error = error.localizedDescription }
      }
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
      if let data = Vault.get("login"),
        let saved = try? JSONDecoder().decode(Login.self, from: data)
      {
        try saved.persist(remember: false) { try Vault.save("login", $0) }
      } else {
        try Vault.save("login", nil)
      }
    } catch { self.error = "清理本机登录密钥失败" }
  }

  func connect(usingSaved: Bool = false) async {
    guard !busy, account == nil, !usingSaved || remember else { return }
    retrySaved = false
    field = nil
    automatic = usingSaved
    busy = true
    error = ""
    defer {
      busy = false
      automatic = false
    }
    do {
      let attempt = usingSaved ? try login.savedAttempt(Vault.get("login")) : login.normalized
      guard !attempt.user.isEmpty, !attempt.password.isEmpty else {
        error = "请填写账号和密码"
        return
      }
      let next = try Account(attempt.server, ca: attempt.ca)
      try await next.login(attempt.user, attempt.password, UIDevice.current.model)
      if Task.isCancelled {
        Task { try? await next.call("POST", "logout") }
        return
      }
      if !usingSaved {
        do {
          try attempt.persist(remember: remember) { try Vault.save("login", $0) }
        } catch {
          remember = false
          deviceNotice = "已登录，但未能保存登录信息"
        }
      }
      login = attempt.withoutPassword
      account = next
    } catch {
      guard !Task.isCancelled else { return }
      self.error = error.localizedDescription
      if usingSaved {
        if error is LoginFailure {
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
    guard self.account === account, phase == .active, session == nil else { return }
    let id = UUID()
    refreshID = id
    defer { if refreshID == id { refreshID = nil } }
    do {
      try await account.pulse()
      guard !Task.isCancelled, refreshID == id, session == nil else { return }
      let list = try JSONDecoder().decode([Device].self, from: await account.call("GET", "devices"))
      guard !Task.isCancelled, self.account === account, refreshID == id, session == nil,
        phase == .active
      else { return }
      devices = list.filter { $0.id != account.welcome?.deviceId }
      if session == nil, let id = path.first, let reason = DeviceGroups.unavailable(id, in: devices)
      {
        path.removeAll()
        deviceNotice = reason
      }
      error = ""
    } catch {
      if !Task.isCancelled, self.account === account, refreshID == id, session == nil,
        phase == .active
      {
        self.error = error.localizedDescription
      }
    }
  }
  func dashboard(_ a: Account) -> some View {
    VStack(spacing: 0) {
      if profile { mine(a) } else { list(a) }
      HStack(spacing: 0) {
        ForEach([false, true], id: \.self) { me in
          Button {
            profile = me
          } label: {
            let tint: Color = profile == me ? .accentMD : .muted
            VStack(spacing: 2) {
              icon(me ? "navigation_profile" : "desktop_device", 21, tint)
              Text(me ? "我的" : "我的设备").font(.system(size: 13)).foregroundStyle(tint)
            }.frame(maxWidth: .infinity, minHeight: 48).tile(
              20, profile == me ? Color(hex: 0xeaf0ff) : .clear)
          }
        }
      }.padding(.horizontal, 5).padding(.vertical, 4).tile(24).padding(.bottom, 10).padding(.top, 6)
    }.padding(.horizontal, 16).padding(.top, 18)
      .navigationDestination(for: String.self) { id in
        if let d = devices.first(where: { $0.id == id }) {
          DeviceDetails(
            account: a, d: d, user: login.user, refresh: { await refresh(a, afterEdit: true) }
          ) { mode, launch in
            let s = Session(a, d, mode, relay)
            if mode == .tunnel { s.tunnel.remote = "" }
            s.preferStream = sunshine
            s.software = software
            s.hdr = UserDefaults.standard.bool(forKey: "sunshineHdr")
            s.chroma444 = UserDefaults.standard.bool(forKey: "sunshineTrueColor")
            Preset.get(fps).apply(s)
            s.menu.pinned = WindowsApp.load(
              scope: a.base.absoluteString + "|" + login.user + "|" + d.id)
            s.launchID = launch
            session = s
          }.pageStyle()
        } else {
          VStack {
            Back()
            Text("设备已移除")
          }.pageStyle()
        }
      }
  }
  func list(_ a: Account) -> some View {
    let groups = DeviceGroups(devices, query: query, onlyOnline: onlyOnline)
    let normal = groups.search.isEmpty
    let collapsed = normal ? $folded : $searchFolded
    return VStack(spacing: 0) {
      HStack(spacing: 6) {
        Text("可控设备").font(.system(size: 26, weight: .bold))
        Spacer()
        Button {
          onlyOnline.toggle()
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
      HStack(spacing: 14) {
        Button {
          searching = true
          DispatchQueue.main.async {
            guard searching, path.isEmpty, session == nil, !profile else { return }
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
          .focused($searching).submitLabel(.search).onSubmit { searching = false }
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
      }.padding(.horizontal, 22).frame(height: 48).tile().padding(.top, 8)
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 0) {
          if !error.isEmpty { Text(error).foregroundStyle(.red) }
          ForEach(onlyOnline ? [true] : [true, false], id: \.self) { online in
            let group = online ? groups.online : groups.offline
            let closed = collapsed.wrappedValue.contains(online)
            if !group.isEmpty {
              Button {
                collapsed.wrappedValue.formSymmetricDifference([online])
              } label: {
                HStack(spacing: 6) {
                  Text("\(online ? "在线设备":"离线设备") · \(group.count)").font(.system(size: 14))
                  Text(closed ? "▸" : "▾").font(.system(size: 10))
                }.foregroundStyle(Color.muted).padding(.leading, 2).frame(
                  maxWidth: .infinity, minHeight: 48, alignment: .leading
                ).contentShape(Rectangle())
              }
              .accessibilityValue(closed ? "已收起" : "已展开")
              if !closed {
                ForEach(group) { d in
                  let card = Card(
                    a: a, d: d, duplicate: groups.duplicate(d))
                  Group {
                    if d.online && d.sharing { NavigationLink(value: d.id) { card } } else { card }
                  }.padding(.bottom, 8)
                }
              }
            }
          }
          if groups.empty {
            if groups.hidden > 0 {
              Text(normal ? "当前设备均已离线" : "匹配的设备均已离线").padding(.vertical, 10)
              Button {
                onlyOnline = false
                collapsed.wrappedValue.remove(false)
              } label: {
                Text("显示离线设备（\(groups.hidden)）").mdButton()
              }
            } else if !normal {
              VStack(alignment: .leading, spacing: 8) {
                Text("没有匹配的设备").font(.system(size: 18, weight: .bold))
                Text("可以输入部分设备名称或 ID。").font(.system(size: 14)).foregroundStyle(Color.muted)
                Button {
                  query = ""
                  searching = true
                } label: {
                  Text("清除搜索").font(.system(size: 15)).foregroundStyle(Color.accentMD).frame(
                    maxWidth: .infinity, minHeight: 48
                  ).tile(12, Color(hex: 0xedf2ff))
                }
              }.padding(16).tile(16).padding(.top, 10)
            } else {
              Text(onlyOnline ? "暂无在线设备" : "在另一台设备登录同一账号后，设备会显示在这里。").font(.system(size: 14))
                .padding(.top, 10)
            }
          }
        }
      }.refreshable { await refresh(a) }.scrollDismissesKeyboard(.interactively)
    }.onChange(of: groups.search) {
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
  func mine(_ a: Account) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        Text("我的").font(.system(size: 26, weight: .bold)).frame(height: 40).padding(.bottom, 14)
        HStack(spacing: 12) {
          icon("navigation_profile", 28, .white).frame(width: 46, height: 46).tile(
            23, Color(hex: 0x405d7e))
          VStack(alignment: .leading, spacing: 5) {
            Text(login.user).font(.system(size: 20, weight: .bold))
            Text(login.server).font(.system(size: 13)).opacity(0.82)
          }
        }.foregroundStyle(.white).padding(.horizontal, 18).frame(
          maxWidth: .infinity, minHeight: 92, alignment: .leading
        ).background(
          LinearGradient(
            colors: [Color(hex: 0x182942), Color(hex: 0x304d70)], startPoint: .leading,
            endPoint: .trailing), in: RoundedRectangle(cornerRadius: 18))
        Text("远控设置").font(.system(size: 16, weight: .bold)).padding(.top, 24).padding(.bottom, 10)
        VStack(spacing: 0) {
          row("画质", Preset.get(fps).title)
          Divider().padding(.leading, 16)
          row("解码方式", software ? "软件解码" : "自动选择")
          Divider().padding(.leading, 16)
          row("键盘外设", hardware ? "已开启" : "未开启")
        }.tile()
        Button {
          login.password = ""
          error = ""
          forgetPassword()
          retrySaved = false
          refreshID = nil
          remember = false
          profile = false
          account = nil
          devices = []
          folded.removeAll()
          searchFolded.removeAll()
          deviceNotice = ""
          path.removeAll()
          query = ""
          Task { try? await a.call("POST", "logout") }
        } label: {
          Text("退出登录").font(.system(size: 15)).foregroundStyle(Color(hex: 0x93514f)).frame(
            maxWidth: .infinity, minHeight: 48)
        }.padding(.top, 16)
      }
    }.overlay {
      if !choice.isEmpty {
        let values =
          choice == "画质"
          ? Preset.all.map(\.title) : choice == "解码方式" ? ["自动选择", "软件解码"] : ["未开启", "已开启"]
        let current =
          choice == "画质"
          ? Preset.get(fps).title : values[(choice == "解码方式" ? software : hardware) ? 1 : 0]
        Choices(title: choice == "画质" ? "远控与观看画质" : choice, values: values, current: current) { i in
          if let i {
            switch choice {
            case "画质": fps = Preset.all[i].id
            case "解码方式": software = i == 1
            default: hardware = i == 1
            }
          }
          choice = ""
        }
      }
    }
  }
  func row(_ title: String, _ value: String) -> some View {
    Button {
      choice = title
    } label: {
      HStack {
        Text(title).font(.system(size: 16))
        Spacer()
        Text(value).font(.system(size: 14)).foregroundStyle(Color.muted)
        icon("file_page_next", 14)
      }.padding(.horizontal, 16).frame(minHeight: 56).contentShape(Rectangle())
    }
  }
}
struct Choices: View {
  let title: String, values: [String], current: String, select: (Int?) -> Void
  var body: some View {
    ZStack {
      Color.black.opacity(0.36).ignoresSafeArea().onTapGesture { select(nil) }
      VStack(alignment: .leading, spacing: 0) {
        Text(title).font(.system(size: 20, weight: .medium)).padding(20)
        ScrollView {
          VStack(spacing: 0) {
            ForEach(values.indices, id: \.self) { i in
              Button {
                select(i)
              } label: {
                HStack(spacing: 16) {
                  Image(systemName: values[i] == current ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(values[i] == current ? Color.accentMD : .muted)
                  Text(values[i]).font(.system(size: 16))
                  Spacer()
                }.padding(.horizontal, 20).frame(minHeight: 48).contentShape(Rectangle())
              }
            }
          }
        }.frame(maxHeight: CGFloat(values.count) * 48)
        Button("取消") { select(nil) }.foregroundStyle(Color.accentMD).padding(16).frame(
          maxWidth: .infinity, alignment: .trailing)
      }.tile(6).frame(maxWidth: 430).padding(12)
    }
  }
}
