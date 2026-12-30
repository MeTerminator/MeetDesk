import GameController
import LocalAuthentication
import PhotosUI
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable final class DesktopTools {
  var terminal: Session?
  let tunnels: TunnelSessions
  private let device: String
  var port: Session? { tunnels.existing(for: device) }
  init(tunnels: TunnelSessions? = nil, device: String = "") {
    self.tunnels = tunnels ?? TunnelSessions()
    self.device = device
  }
  var visible: Mode?
  func finish() {
    terminal?.finish()
    terminal = nil
    visible = nil
  }
}

// The terminal stays mounted across desktop switches, including a cancelled
// connection. Its foreground state is independent of the desktop transport.
@MainActor @Observable final class SessionFlow {
  var current: Session
  let tools: DesktopTools
  init(_ session: Session, tunnels: TunnelSessions? = nil) {
    current = session
    tools = DesktopTools(tunnels: tunnels, device: session.device.id)
    if session.mode == .terminal {
      tools.terminal = session
      tools.visible = .terminal
    }
  }
  func showDesktop() {
    guard tools.visible == .terminal else { return }
    tools.terminal?.terminal.web?.endEditing(true)
    if current.mode == .terminal || current.closed {
      current = current.replacement(mode: .control)
    }
    tools.visible = nil
  }
  func leaveDesktop() -> Bool {
    guard current.mode.desktop, let terminal = tools.terminal else { return false }
    current.finish()
    current = terminal
    tools.visible = .terminal
    return true
  }
  func reconnected(_ terminal: Session) {
    tools.terminal = terminal
    if current.mode == .terminal { current = terminal }
  }
}

struct SessionView: View {
  @State private var flow: SessionFlow
  var tools: DesktopTools { flow.tools }
  var session: Session {
    get { flow.current }
    nonmutating set { flow.current = newValue }
  }
  var hide: (() -> Void)?
  var close: (() -> Void)?
  var returnToList: (() -> Void)?
  func exit() {
    if flow.leaveDesktop() { return }
    tools.finish()
    session.finish()
    if let close { close() } else { dismiss() }
  }
  init(
    session: Session, tunnels: TunnelSessions? = nil, hide: (() -> Void)? = nil, close: (() -> Void)? = nil,
    returnToList: (() -> Void)? = nil
  ) {
    self.returnToList = returnToList
    self.hide = hide
    self.close = close

    _flow = State(initialValue: SessionFlow(session, tunnels: tunnels))
  }
  init(flow: SessionFlow) {
    _flow = State(initialValue: flow)
  }
  func retry(toggleRelay: Bool = false, files: Files.Retry = .browse, path: String? = nil) {
    let old = session
    old.finish()
    let next = old.replacement(toggleRelay: toggleRelay)
    if old.mode == .files { next.files.reconnect(from: old.files, choice: files, path: path) }
    session = next
  }
  @Environment(\.dismiss) var dismiss
  @Environment(\.scenePhase) var phase
  var body: some View {
    if session.wireless != nil {
      WirelessScreen(session: session, exit: exit)
        .modifier(DesktopAwake(enabled: !session.closed && phase == .active))
    } else if session.mode == .tunnel {
      TunnelSetup(
        t: session.tunnel, parent: session,
        hide: { if let hide { hide() } else { dismiss() } },
        exit: {
          tools.tunnels.disconnect(session)
          if let close { close() } else { dismiss() }
        },
        retry: { session = tools.tunnels.open(session.replacement()) })
    } else {
      regular
    }
  }
  var regular: some View {
    NavigationStack {
      Group {
        if session.mode == .terminal {
          Color.page.ignoresSafeArea()
        } else if let reason = session.failure, session.mode.desktop {
          RetryDesktop(
            session: session, reason: reason, tools: tools, retry: { retry() },
            leave: {
              if let returnToList { returnToList() } else { exit() }
            }
          ).id(ObjectIdentifier(session))
        } else if let reason = session.failure, session.mode == .files {
          FileRecovery(files: session.files, reason: reason) { choice, path in
            retry(files: choice, path: path)
          }
        } else if let reason = session.failure {
          ContentUnavailableView {
            Label("连接已结束", systemImage: "network.slash")
          } description: {
            Text(reason)
          } actions: {
            Button("重新连接") { retry() }.buttonStyle(.borderedProminent)
          }
        } else if !session.ready && session.mode.desktop {
          DesktopConnecting(session: session, cancel: exit)
            .preferredColorScheme(.dark).statusBarHidden().persistentSystemOverlays(.hidden)
        } else if !session.ready {
          ProgressView(session.status)
        } else {
          switch session.mode {
          case .files: Browser(files: session.files, exit: exit)
          case .terminal: EmptyView()
          case .control, .view:
            Desktop(
              s: session, tools: tools, exit: exit, toggleRelay: { retry(toggleRelay: true) },
              switchRole: {
                tools.visible = nil
                let old = session
                old.finish()
                session = old.replacement(mode: old.mode == .view ? .control : .view)
              }
            ).id(ObjectIdentifier(session))
          case .tunnel: EmptyView()
          }
        }
      }.navigationTitle(session.device.name).navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("关闭") {
              exit()
            }
          }
          ToolbarItem(placement: .primaryAction) {
            Text(session.mode.title).font(.caption).foregroundStyle(.secondary)
          }
        }
        .toolbar(
          session.mode.desktop || session.mode == .terminal
            || (session.failure == nil && session.ready) ? .hidden : .visible,
          for: .navigationBar)
    }
    .allowsHitTesting(tools.visible == nil)
    .accessibilityHidden(tools.visible != nil)
    .overlay {
      if session.mode.desktop || session.mode == .terminal {
        FloatingTools(flow: flow, close: exit).environment(\.colorScheme, .light)
      }
    }
    .task(id: ObjectIdentifier(session)) { [session] in
      if session.mode != .terminal { await session.run() }
    }
    .modifier(
      DesktopAwake(
        enabled: session.mode.desktop && !session.closed && !session.inPip && phase == .active)
    )
    .onDisappear {
      tools.finish()
      session.finish()
    }
    .onChange(of: phase, initial: true) { _, value in
      // TerminalWindow owns the live shell and any pending reconnect. The
      // containing view may initially report background before it is mounted.
      guard session.mode != .terminal else { return }
      session.setForeground(value == .active)
      if value == .background && !session.inPip { session.finish("应用已进入后台") }
    }
  }
}
private struct DesktopAwake: ViewModifier {
  let enabled: Bool
  @State private var previous: Bool?
  func update(_ active: Bool) {
    if active, previous == nil {
      previous = UIApplication.shared.isIdleTimerDisabled
      UIApplication.shared.isIdleTimerDisabled = true
    } else if !active, let previous {
      UIApplication.shared.isIdleTimerDisabled = previous
      self.previous = nil
    }
  }
  func body(content: Content) -> some View {
    content.onChange(of: enabled, initial: true) { update(enabled) }
      .onDisappear { update(false) }
  }
}

struct DesktopConnecting: View {
  let session: Session
  let cancel: () -> Void
  @State private var cancelling = false
  var message: String { Self.message(session, cancelling: cancelling) }
  static func message(_ session: Session, cancelling: Bool = false) -> String {
    if cancelling { return "正在取消连接" }
    if session.displayMissing {
      if session.peer.displays.isEmpty { return "等待主机连接显示屏" }
      return session.pendingDisplay == nil ? "原显示屏已断开" : "正在切换显示屏"
    }
    if session.ready { return "已连接，正在等待首帧" }
    return session.mode == .control ? "正在连接远控桌面" : "正在连接观看会话"
  }
  var body: some View {
    VStack(spacing: 0) {
      ProgressView().tint(.white).frame(width: 28, height: 28).accessibilityHidden(true)
      Text(session.device.name).font(.system(size: 18, weight: .bold))
        .lineLimit(2).padding(.top, 8).padding(.bottom, 4)
      Text(message).font(.system(size: 14)).foregroundStyle(Color(hex: 0xc9d2de))
        .accessibilityIdentifier("desktop.connection.phase")
        .onChange(of: message) {
          UIAccessibility.post(notification: .announcement, argument: message)
        }
      if session.displayMissing && !session.peer.displays.isEmpty && session.pendingDisplay == nil {
        Button("连接可用显示屏") { session.recoverDisplay() }
          .buttonStyle(.bordered).padding(.top, 8).disabled(cancelling)
          .accessibilityIdentifier("desktop.connection.recoverDisplay")
      }
      Button {
        guard !cancelling else { return }
        cancelling = true
        cancel()
      } label: {
        Text("取消连接").font(.system(size: 14, weight: .medium))
          .padding(.horizontal, 16).frame(minHeight: 48).tile(24, Color(hex: 0x34414f))
      }.buttonStyle(.plain).padding(.top, 8).disabled(cancelling)
        .accessibilityIdentifier("desktop.connection.cancel")
        .keyboardShortcut(.cancelAction)
    }.foregroundStyle(.white).multilineTextAlignment(.center)
      .padding(.horizontal, 16).padding(.vertical, 12)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color.black.ignoresSafeArea())
      .overlay(alignment: .top) {
        if !session.ready && !cancelling {
          Text(session.status).font(.system(size: 12)).foregroundStyle(.white).padding(6)
            .allowsHitTesting(false)
        }
      }
  }
}

struct RetryDesktop: View {
  let session: Session
  let reason: String
  let tools: DesktopTools
  let retry: () -> Void
  let leave: () -> Void
  @Environment(\.scenePhase) private var phase
  @State private var unavailable: String?
  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text(
        session.device.name
          + (session.screen.width > 0 || session.image != nil ? " · 连接已断开" : " · 未能连接")
      )
      .font(.system(size: 20, weight: .medium))
      let details = VStack(alignment: .leading, spacing: 16) {
        Text(reason == "MeetDesk session authorization expired" ? "会话授权已过期" : reason)
        if let unavailable { Text(unavailable).foregroundStyle(Color.muted) }
      }.frame(maxWidth: .infinity, alignment: .leading)
      ViewThatFits(in: .vertical) {
        details.fixedSize(horizontal: false, vertical: true)
        ScrollView { details }.frame(maxHeight: 180)
      }
      HStack(spacing: 18) {
        Spacer(minLength: 0)
        if tools.terminal != nil { Button("返回终端") { tools.visible = .terminal } }
        Button("返回设备列表", action: leave).keyboardShortcut(.cancelAction)
        Button(session.mode == .control ? "重新控制" : "重新观看", action: retry)
          .disabled(unavailable != nil)
      }.font(.system(size: 15, weight: .medium)).frame(minHeight: 44)
    }.padding(22).tile(8).foregroundStyle(Color.ink).tint(Color.accentMD)
      .frame(maxWidth: 460).padding(24)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Color.black.opacity(0.4).ignoresSafeArea())
      .preferredColorScheme(.light)
      .task(id: phase) {
        while phase == .active && !Task.isCancelled {
          do {
            try await session.account.pulse()
            let data = try await session.account.call("GET", "devices")
            let list = try JSONDecoder().decode([Device].self, from: data)
            guard !Task.isCancelled else { return }
            unavailable = DeviceGroups.unavailable(session.device.id, in: list, retry: true)
          } catch {
            if !Task.isCancelled { unavailable = nil }
          }
          try? await Task.sleep(for: .seconds(4))
        }
      }
  }
}

struct TunnelSetup: View {
  @Bindable var t: Tunnel
  let parent: Session
  let hide: () -> Void
  let exit: () -> Void
  var retry: (() -> Void)?
  @FocusState private var field: Field?
  private enum Field { case local, host, port }
  var mappings: [Session] { parent.mappings }
  func add() {
    field = nil
    guard t.valid else {
      parent.mappingError = "端口无效或监听失败"
      return
    }
    _ = parent.addMapping()
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("端口映射 · " + parent.device.name).font(.system(size: 17, weight: .bold))
        .lineLimit(1).padding(.bottom, 8)
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          if let failure = parent.failure {
            Text(failure).font(.footnote).foregroundStyle(.red)
            if let retry { Button("重新连接", action: retry).frame(minHeight: 44).foregroundStyle(Color.accentMD) }
          } else {
            Text(
            !parent.ready ? parent.status : mappings.count >= 16 ? "最多可添加 16 个映射" : "选择远端目标后添加映射"
          ).font(.system(size: 14))
          }
          if !parent.mappingError.isEmpty {
            Text(parent.mappingError).font(.footnote).foregroundStyle(.red)
          }
          TextField("本机监听端口（0 表示自动）", text: $t.local).keyboardType(.numberPad).mdField()
            .focused($field, equals: .local).submitLabel(.next).onSubmit { field = .host }
          TextField("远端目标主机", text: $t.host).textInputAutocapitalization(.never)
            .autocorrectionDisabled().mdField()
            .focused($field, equals: .host).submitLabel(.next).onSubmit { field = .port }
          TextField("远端目标端口", text: $t.remote, prompt: Text("远端目标端口").foregroundColor(.secondary))
            .keyboardType(.numberPad).mdField()
            .focused($field, equals: .port).submitLabel(.done)
            .onSubmit { if parent.ready && mappings.count < 16 { add() } }
          Button(action: add) {
            Text("添加映射").mdButton().shadow(color: .black.opacity(0.14), radius: 1, y: 2)
          }.disabled(!parent.ready || mappings.count >= 16)
          ForEach(mappings) { s in
            HStack {
              VStack(alignment: .leading, spacing: 4) {
                let target = s.tunnel.host + ":" + s.tunnel.remote
                if let failure = s.failure {
                  Text(failure).foregroundStyle(.red)
                } else if s.tunnel.bound > 0 {
                  Text("127.0.0.1:\(String(s.tunnel.bound)) → " + target)
                    .textSelection(.enabled)
                  Text("活动连接 \(s.tunnel.channels.count)").foregroundStyle(Color.muted)
                } else {
                  Text("正在连接 " + target)
                }
                if s.tunnel.bound > 0 && s.status != "已连接" { Text(s.status).foregroundStyle(.red) }
              }
              Spacer()
              Button("移除") { parent.removeMapping(s) }.foregroundStyle(Color.accentMD)
                .frame(minWidth: 48, minHeight: 44).accessibilityLabel("移除到 " + s.tunnel.host + ":" + s.tunnel.remote + " 的映射")
            }.padding(.vertical, 10).font(.system(size: 14))
            Divider()
          }
        }
      }.scrollDismissesKeyboard(.interactively)
      HStack(spacing: 1) {
        Button(action: hide) { Text("收起").mdButton() }.keyboardShortcut(.cancelAction)
        Button {
          exit()
        } label: {
          Text("断开").mdButton()
        }
      }
    }.padding(12).background(.white).foregroundStyle(Color.ink).buttonStyle(.plain)
      .accessibilityAction(.escape, hide)
  }
}
extension Session {
  enum TerminalRetry: Equatable {
    case waiting, ready, failed(String)
  }
  var terminalRetry: TerminalRetry {
    guard terminal.pendingReconnect else { return .waiting }
    if closed || terminal.frozen { return .failed(failure ?? "连接已结束") }
    if let reason = terminal.openError { return .failed(reason) }
    if terminal.ids.isEmpty { return .failed(terminal.status) }
    return terminal.active.contains(terminal.selected) ? .ready : .waiting
  }
}

private struct TerminalAuthentication: View {
  let session: Session
  @Environment(\.scenePhase) private var phase
  @State private var password = ""
  @State private var save = false
  @State private var saved = false

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        Label("验证终端访问", systemImage: "lock.shield").font(.title2.bold())
        Text(verbatim: session.device.name).font(.headline)
        Text("这台电脑已锁屏。请验证当前登录用户的系统密码，验证通过后将打开终端，屏幕保持锁定。")
          .font(.callout).foregroundStyle(Color.muted)
        if saved {
          Button {
            password = ""
            session.useSavedPassword()
          } label: {
            Text(session.verifyingPassword ? "正在验证…" : "验证本机身份并使用已保存的密码").mdButton(true)
          }.disabled(session.verifyingPassword || !session.canUseHostPassword)
        }
        SecureField("\(HostPassword.system(session.device.platform) ?? "") 登录密码", text: $password)
          .mdField().privacySensitive().submitLabel(.done)
          .disabled(session.verifyingPassword)
        Toggle("验证成功后仅在本机保存密码", isOn: $save).font(.callout)
        if save {
          Text("下次连接锁屏桌面时也会提示使用此密码，每次使用前须验证面容、指纹或本机锁屏密码。")
            .font(.footnote).foregroundStyle(Color.muted)
        }
        Button {
          let bytes = Data(password.utf8)
          password = ""
          session.replyTerminalPassword(bytes, save: save)
        } label: {
          Text("验证并进入终端").mdButton(!saved)
        }.disabled(!HostPassword.valid(password) || session.verifyingPassword || !session.canUseHostPassword)
        if !session.passwordNotice.isEmpty {
          Text(session.passwordNotice).font(.callout).foregroundStyle(Color.muted)
        }
        HStack {
          Button("取消", role: .cancel) {
            password = ""
            session.cancelPasswordRequest()
            session.replyTerminalPassword(Data(), save: false)
          }
          Spacer()
          if saved, let credential = session.hostPassword {
            Button("清除已保存的密码", role: .destructive) {
              session.cancelPasswordRequest()
              password = ""
              do {
                try credential.remove()
                saved = false
                session.passwordNotice = "已清除系统密码"
              } catch { session.passwordNotice = error.localizedDescription }
            }
          }
        }.frame(minHeight: 44)
      }.frame(maxWidth: 460).padding(20).frame(maxWidth: .infinity)
    }.background(.white).foregroundStyle(Color.ink)
      .onAppear {
        do { saved = try session.hostPassword?.contains() == true }
        catch { session.passwordNotice = "无法访问已保存的密码，请手动输入" }
      }
      .onChange(of: phase) { if phase != .active { password = "" } }
      .onDisappear { password = ""; session.cancelPasswordRequest() }
  }
}

// Keep the original WKWebView mounted until the replacement process really opens.
struct TerminalWindow: View {
  @State var current: Session
  var visible = true
  var hide: (() -> Void)?
  let exit: () -> Void
  let reconnected: (Session) -> Void
  @State private var pending: Session?
  @State private var retryError: String?
  @Environment(\.scenePhase) private var phase
  func retry() {
    guard pending == nil else { return }
    retryError = nil
    let replacement = current.replacement()
    replacement.terminal.pendingReconnect = true
    pending = replacement
  }
  func cancel(_ reason: String) {
    pending?.finish()
    pending = nil
    retryError = reason
  }
  func close() {
    pending?.finish()
    current.finish()
    exit()
  }
  var body: some View {
    ZStack {
      ForEach([current] + [pending].compactMap { $0 }) { session in
        ZStack {
          if session.terminal.owner != nil {
            ShellView(
              t: session.terminal, hide: hide, exit: close, reconnect: retry,
              retryError: retryError)
          } else if session === current {
            VStack(spacing: 16) {
              if let reason = session.failure {
                Text(reason)
                Button("重新连接") { retry() }
              } else {
                ProgressView(session.status)
              }
              Button("关闭") { close() }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(.white)
          }
        }
        .opacity(session === current ? 1 : 0)
        .allowsHitTesting(session === current && pending == nil && !session.terminalVerification.waiting)
        .accessibilityHidden(session !== current || pending != nil || session.terminalVerification.waiting)
        .onChange(of: visible && phase == .active, initial: true) {
          session.setForeground(visible && phase == .active)
        }
        .task { await session.run() }
        .onChange(of: session.terminalRetry) {
          guard session === pending else { return }
          // WebKit and transport callbacks may land in the same SwiftUI update.
          switch session.terminalRetry {
          case .waiting: break
          case .failed(let reason): cancel(reason)
          case .ready:
            session.terminal.activateReconnect()
            current = session
            reconnected(session)
            pending = nil
          }
        }
        .onDisappear { session.finish() }
      }
      if visible && (pending ?? current).terminalVerification.waiting {
        TerminalAuthentication(session: pending ?? current).id((pending ?? current).id)
      } else if let pending, !pending.terminalVerification.waiting {
        VStack(spacing: 12) {
          ProgressView("正在重新连接终端")
          Button("取消") { cancel("已取消重连") }
        }.padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
          .task(id: ObjectIdentifier(pending)) {
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled && self.pending === pending { cancel("重连超时") }
          }
      }
    }
    .environment(\.colorScheme, .light)
    .onChange(of: phase) { _, state in
      if state == .background {
        if pending != nil { cancel("已取消重连") }
        current.finish("应用已进入后台")
      }
    }
  }
}
struct TerminalComposer: View {
  let title: String
  @Binding var line: String
  let previous: String
  let enabled: Bool
  let cancel: () -> Void
  let submit: (Bool) -> Void
  @FocusState private var focused: Bool

  var body: some View {
    GeometryReader { geo in
      let compact = geo.size.height < 240
      let inline = geo.size.height < 120 && geo.size.width >= 480
      let layout = inline ? AnyLayout(HStackLayout(spacing: 8))
        : AnyLayout(VStackLayout(spacing: compact ? 4 : 12))
      let tooLong = line.utf16.count > 1_048_576
      VStack(spacing: compact ? 4 : 12) {
        HStack {
          Text("终端输入 · " + title).font(.headline).lineLimit(1).truncationMode(.middle)
          if !previous.isEmpty {
            Button("上一条命令") { line = previous; focused = true }.fixedSize()
          }
          if tooLong { Text("内容过长").foregroundStyle(.red).fixedSize() }
        }
        layout {
          TextField("输入内容", text: $line, axis: .vertical)
            .lineLimit(compact ? 1...3 : 2...8)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .textFieldStyle(.roundedBorder).focused($focused)
            .accessibilityIdentifier("terminal.draft")
          HStack(spacing: 1) {
            Button(action: cancel) { Text("取消").mdButton() }.keyboardShortcut(.cancelAction)
            Button { submit(false) } label: { Text("仅粘贴").mdButton() }
              .disabled(tooLong || !enabled)
            Button { submit(true) } label: { Text("发送").mdButton() }
              .disabled(tooLong || !enabled)
          }.buttonStyle(.plain).frame(width: inline ? 200 : nil).layoutPriority(1)
        }
      }.padding(compact ? 6 : 16).frame(maxHeight: .infinity)
    }.onAppear { focused = true }
  }
}

struct ShellView: View {
  let t: Terminal
  var hide: (() -> Void)?
  var exit: () -> Void
  var reconnect: (() -> Void)?
  var retryError: String?
  @State var search = ""
  @State var line = ""
  @State var searching = false
  private struct Target: Identifiable {
    let id: Int32
    let title: String
  }
  private var target: Target { Target(id: t.selected, title: sessionName) }
  @State private var composer: Target?
  @State private var prompt: Target?
  @State var title = ""
  @State var renaming = false
  @State var collapsed = false
  @State var previous = ""
  @State var ending = false
  @State private var output: OutputSnapshot?
  @State private var emptyOutput = false
  @State private var chooseFont = false
  func submit(_ enter: Bool, to id: Int32) {
    guard composer?.id == id, t.paste(line, enter: enter, to: id) else { return }
    previous = line
    composer = nil
  }
  func copyOutput() {
    let id = t.selected
    t.web?.evaluateJavaScript("readableOutput(\(id))") { value, _ in
      guard t.selected == id else { return }
      guard let snapshot = value as? [String: Any], let text = snapshot["text"] as? String,
        !text.isEmpty
      else {
        emptyOutput = true
        return
      }
      let suffix = snapshot["truncated"] as? Bool == true ? " · 最近输出" : " · 输出"
      output = OutputSnapshot(title: t.title(id) + suffix, text: text)
    }
  }
  static func compact(_ size: CGSize) -> Bool { size.width > 420 && size.height < 230 }
  var running: Bool { t.accepts(t.selected) }
  var sessionName: String { t.ids.isEmpty ? "新建会话" : t.title(t.selected) }
  func sendKey(_ key: String) {
    guard running else { return }
    if key == "Ctrl+V" {
      if let text = UIPasteboard.general.string { t.paste(text, enter: false, to: t.selected) }
    } else {
      t.key(key)
    }
  }
  @ViewBuilder var sessions: some View {
    let item = target
    ForEach(t.ids, id: \.self) { id in Button(t.sessionLabel(id)) { t.select(id) } }
    if !t.frozen {
      if t.ids.count < 8 { Button("新建会话") { t.create() }.disabled(!t.canCreate) }
      if running {
        Button("重命名会话") {
          guard t.accepts(item.id) else { return }
          title = item.title
          prompt = item
          renaming = true
        }
      }
      if t.canClose(item.id) {
        Button("关闭当前会话", role: .destructive) {
          guard t.canClose(item.id) else { return }
          prompt = item
          ending = true
        }
      }
    }
  }
  @ViewBuilder var tools: some View {
    let item = target
    let keyAction: (String) -> Void = { key in
      if t.accepts(item.id) { t.key(key) }
    }
    if !t.frozen {
      Button("Esc") { keyAction("Esc") }
      Button("Tab") { keyAction("Tab") }
      Menu("更多按键") {
        ForEach(TerminalKeys.extra, id: \.self) { key in Button(key) { keyAction(key) } }
        Section {
          ForEach(TerminalKeys.controls, id: \.self) { key in Button(key) { keyAction(key) } }
        }
      }
    }
    Button("字号") { chooseFont = true }
    Button("搜索输出") {
      searching.toggle(); composer = nil
    }
    if !t.frozen {
      Button("清屏") {
        guard t.accepts(item.id) else { return }
        t.script("if(active && activeId===\(item.id)) active.clear()")
      }
      Button("结束进程", role: .destructive) {
        guard t.accepts(item.id) else { return }
        prompt = item
        ending = true
      }.disabled(!running)
    }
  }
  func compose() {
    line = ""
    composer = target
    searching = false
  }
  var header: some View {
    VStack(spacing: 1) {
      HStack {
        Text("远程终端 · " + (t.owner?.device.name ?? "")).font(.system(size: 15, weight: .bold))
          .lineLimit(1).truncationMode(.middle)
        Spacer(minLength: 2)
        Text(t.owner?.route ?? "").font(.system(size: 14)).fixedSize()
      }.frame(height: 22)
      if t.frozen {
        Text("上次输出只读 · " + (retryError ?? t.owner?.failure ?? "连接已结束"))
          .font(.footnote).lineLimit(3)
      } else if !t.status.isEmpty {
        Text(t.status).font(.footnote).lineLimit(2)
      }
    }
  }
  var disconnectLabel: String { t.resumable ? "保留会话并断开" : "断开" }
  var reconnectLabel: String { t.resumable ? "重新连接终端" : "新建终端连接" }
  var toolbar: some View {
    VStack(spacing: 0) {
      if collapsed && !t.frozen {
        Button("展开终端工具栏") { collapsed = false }.frame(height: 44)
      } else {
        HStack(spacing: 1) {
          Menu {
            sessions
          } label: {
            Text(sessionName).lineLimit(1).mdButton()
          }
          if !t.frozen {
            Button(action: compose) { Text("输入行").mdButton() }.disabled(!running)
          }
          Button(action: copyOutput) { Text("复制输出").mdButton() }
          if t.frozen {
            Button {
              searching.toggle()
            } label: {
              Text("搜索输出").mdButton()
            }
            Button {
              chooseFont = true
            } label: {
              Text("字号").mdButton()
            }
          } else {
            Menu {
              tools
              Button("收起终端工具栏") { collapsed = true }
            } label: {
              Text("更多").mdButton()
            }
          }
        }
        if !t.frozen {
          HStack(spacing: 1) {
            ForEach(TerminalKeys.arrows, id: \.self) { key in
              Button {
                sendKey(key)
              } label: {
                Text(key).font(.system(size: 13, weight: .medium)).minimumScaleFactor(0.7)
                  .foregroundStyle(Color.accentMD).frame(maxWidth: .infinity, minHeight: 48).tile(
                    10)
              }
            }
          }.disabled(!running)
        }
      }
      HStack(spacing: 1) {
        if t.frozen {
          if let reconnect { Button(action: reconnect) { Text(reconnectLabel).mdButton() } }
          Button(action: exit) { Text("关闭").mdButton() }
        } else {
          if let hide { Button(action: hide) { Text("桌面").mdButton() } }
          Button(action: exit) { Text(disconnectLabel).mdButton() }
        }
      }
    }
  }
  var sidebar: some View {
    VStack(spacing: 0) {
      if collapsed {
        Button("展开") { collapsed = false }.accessibilityLabel("展开终端工具栏").frame(
          width: 48, height: 48)
      } else {
        header.foregroundStyle(Color.ink)
        HStack(spacing: 0) {
          if !t.frozen {
            Button("↑") { sendKey("↑") }.accessibilityLabel("上一条命令").frame(width: 52, height: 48)
              .disabled(!running)
            Button("Ctrl+C") { sendKey("Ctrl+C") }.frame(width: 52, height: 48).disabled(!running)
          }
          Menu {
            let item = target
            Menu(sessionName) { sessions }
            if !t.frozen {
              Button("输入行") {
                if t.accepts(item.id) { compose() }
              }.disabled(!running)
            }
            Button("复制输出") {
              if t.selected == item.id { copyOutput() }
            }
            Menu("更多") { tools }
            if t.frozen {
              if let reconnect { Button(reconnectLabel, action: reconnect) }
              Button("关闭", action: exit)
            } else {
              ForEach(TerminalKeys.arrows, id: \.self) { key in
                Button(key) {
                  if t.accepts(item.id) { sendKey(key) }
                }.disabled(!running)
              }
              if let hide { Button("桌面", action: hide) }
              Button(disconnectLabel, action: exit)
            }
          } label: {
            Text("操作").frame(width: 48, height: 48)
          }.accessibilityLabel("终端操作")
          Button("收起") { collapsed = true }.accessibilityLabel("收起终端工具栏").frame(
            width: 48, height: 48)
        }
      }
    }.font(.system(size: 14, weight: .medium)).foregroundStyle(Color.accentMD)
      .frame(width: collapsed ? 48 : 200)
  }
  var body: some View {
    GeometryReader { geo in
      let small = Self.compact(geo.size)
      let layout = small ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
      layout {
        if !small { header }
        VStack(spacing: 0) {
          if searching {
            HStack {
              TextField("搜索输出", text: $search).textInputAutocapitalization(.never)
                .autocorrectionDisabled()
              Button("上一个") { t.find(search, -1) }
              Button("下一个") { t.find(search, 1) }
              Button("关闭") { searching = false }
            }.frame(minHeight: 44)
          }
          Console(terminal: t).overlay(alignment: .top) {
            if !t.frozen && !t.notice.isEmpty {
              Text(t.notice).font(.footnote).lineLimit(2).foregroundStyle(.white)
                .padding(10).tile(10, .black.opacity(0.85)).padding(6)
                .allowsHitTesting(false).accessibilityIdentifier("terminal.notice")
                .task(id: t.notice) {
                  do { try await Task.sleep(for: .seconds(3)) } catch { return }
                  t.notice = ""
                }
            }
          }.alert("重命名会话", isPresented: $renaming, presenting: prompt) { item in
            TextField("名称", text: $title)
            Button("保存") { t.rename(title, in: item.id) }
            Button("取消", role: .cancel) {}
          }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        if small { sidebar } else { toolbar }
      }.padding(.horizontal, small ? 0 : 12).padding(.vertical, small ? 0 : 8)
        .onChange(of: small) { if !small { collapsed = false } }
    }.background(.white).foregroundStyle(Color.ink)
      .buttonStyle(.plain)
      .onChange(of: t.frozen) {
        if t.frozen {
          composer = nil
          ending = false
          renaming = false
        }
      }
      .onChange(of: t.selected) {
        output = nil
        ending = false
        renaming = false
        composer = nil
        line = ""
        previous = ""
      }
      .sheet(item: $composer) { item in
        TerminalComposer(title: item.title, line: $line, previous: previous,
          enabled: t.accepts(item.id), cancel: { composer = nil },
          submit: { submit($0, to: item.id) })
          .presentationDetents([.medium, .large]).preferredColorScheme(.light)
      }
      .sheet(item: $output) { OutputPreview(snapshot: $0) }
      .alert("当前会话暂无可复制的输出", isPresented: $emptyOutput) {
        Button("确定") {}
      }
      .confirmationDialog("终端字号", isPresented: $chooseFont, titleVisibility: .visible) {
        ForEach(Terminal.fontSizes, id: \.self) { size in
          Button(String(size) + (t.font == size ? " ✓" : "")) { t.font = size }
        }
        Button("取消", role: .cancel) {}
      }
      .alert("结束「\(prompt?.title ?? sessionName)」中的终端进程？",
        isPresented: $ending, presenting: prompt) { item in
        Button("取消", role: .cancel) {}
        Button("结束", role: .destructive) { t.endProcess(item.id) }
      }
  }
}
// Keep the native editor mounted while validation and keyboard geometry change.
// Select once on presentation, without reselecting a draft on keyboard resize or rotation.
struct SelectedTextField: UIViewRepresentable {
  let text: String
  let prompt: String
  let identifier: String
  var keyboard: UIKeyboardType = .default
  let selection: NSRange?
  let change: (String) -> Void
  let submit: (String) -> Void

  final class Field: UITextField, UITextFieldDelegate {
    var editor: SelectedTextField?
    private var initialized = false
    override func didMoveToWindow() {
      super.didMoveToWindow()
      guard window != nil, !initialized else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, window != nil, !initialized, becomeFirstResponder() else { return }
        initialized = true
        if let range = editor?.selection,
          let end = position(from: beginningOfDocument, offset: NSMaxRange(range)) {
          selectedTextRange = textRange(from: beginningOfDocument, to: end)
        }
      }
    }
    @objc func changed() { editor?.change(text ?? "") }
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
      if markedTextRange == nil { editor?.submit(text ?? "") }
      return false
    }
  }

  func makeUIView(context: Context) -> Field {
    let field = Field()
    field.delegate = field
    field.text = text
    field.placeholder = prompt
    field.accessibilityLabel = prompt
    field.accessibilityIdentifier = identifier
    field.keyboardType = keyboard
    field.autocorrectionType = .no
    field.autocapitalizationType = .none
    field.smartQuotesType = .no
    field.smartDashesType = .no
    field.returnKeyType = .done
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    field.addTarget(field, action: #selector(Field.changed), for: .editingChanged)
    return field
  }

  func updateUIView(_ field: Field, context: Context) { field.editor = self }
  static func dismantleUIView(_ field: Field, coordinator: ()) {
    field.editor = nil
    field.resignFirstResponder()
  }
}

struct Browser: View {
  @Bindable var files: Files
  @State var importing = false
  typealias Choose = Files.DestinationChoice
  var choosing: Choose? { files.destinationChoice }
  @State var pickMedia = false
  @State var uploadPath = ""
  func choose(_ purpose: Choose) {
    files.browsing = true
    filter = false
    query = ""
    selectedOnly = false
    files.destinationChoice = purpose
    if let path = files.receiveDirectoryPath, !files.directory.path.utf8.elementsEqual(path.utf8) { go(path) }
  }
  func sendFromPhone(_ purpose: Choose) {
    guard let path = files.receiveDirectoryPath else {
      choose(purpose)
      return
    }
    uploadPath = path
    if purpose == .media { pickMedia = true } else { importing = true }
  }
  func useFolder() {
    guard let purpose = choosing, files.canReceiveHere else { return }
    files.receiveDirectoryPath = files.directory.path
    files.browsing = false
    if purpose != .directory { sendFromPhone(purpose) }
  }
  @State var records = false
  @State private var historyRestore: HistoryPosition?
  @State var editing = false
  @State private var copyNotice: UUID?
  private func copyPath(_ path: String) {
    UIPasteboard.general.string = files.hostPath(path)
    copyNotice = UUID()
    UIAccessibility.post(notification: .announcement, argument: "已复制路径")
  }
  @State var editPath = ""
  @State var deleting = false
  @State var name = ""
  var query: String {
    get { files.browser.current.query }
    nonmutating set {
      files.browser.current.query = newValue
      files.browser.current.position.top = nil
      files.browser.current.position.index = 0
      files.browser.current.position.clipped = 0
    }
  }
  @State var entry: Hbb_FileEntry?
  @State var saveAs: Hbb_FileEntry?
  @State var showQueueAfterSelection = false
  func saveElsewhere(_ entry: Hbb_FileEntry) {
    saveAs = entry
    files.selecting = true
  }
  func folder(_ e: Hbb_FileEntry) -> Bool { e.isDirectory }
  @Environment(\.dismiss) var dismiss
  var exit: (() -> Void)? = nil
  @State var queue = false
  @State var details = false
  @State var selectedOnly = false
  var filter: Bool {
    get { files.browser.current.filterOpen }
    nonmutating set { files.browser.current.filterOpen = newValue }
  }
  @State var path = ""
  var editingPath: Bool { !files.loadingDirectory && !path.utf8.elementsEqual(files.directory.path.utf8) }
  var confirmed: Bool { !editingPath && !files.loadingDirectory && !files.directory.path.isEmpty }
  @FocusState private var searchFocused: Bool
  @FocusState private var pathFocused: Bool
  @Environment(\.verticalSizeClass) private var verticalSize
  var compactSearch: Bool { files.browsing && filter && searchFocused && verticalSize == .compact }
  var compactPath: Bool { files.browsing && pathFocused && verticalSize == .compact }
  var needle: String { RemoteSearch(query).text }
  @State var direction: Bool?
  @State var media = [PhotosPickerItem]()
  @State var confirmExit = false
  func leave() { if let exit { exit() } else { dismiss() } }
  func enterPath() {
    let target = Files.enteredDirectory(path, windows: files.separator == "\\")
    pathFocused = false
    go(target, address: choosing == nil)
  }
  func go(_ target: String, address: Bool = false) {
    files.navigate(target, address: address)
  }
  func item(_ title: String, _ asset: String) -> some View {
    VStack(spacing: 8) {
      icon("file_" + asset, 32).frame(width: 56, height: 56).tile(28)
      Text(title).font(.system(size: 14))
    }.frame(maxWidth: .infinity, minHeight: 96).contentShape(Rectangle())
  }
  func record(_ title: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack {
        Text(title).lineLimit(1).truncationMode(.middle)
        Spacer()
        icon("file_page_next", 16)
      }.font(.system(size: 15, weight: .medium)).padding(.horizontal, 16).frame(height: 48).tile(12)
        .shadow(color: .black.opacity(0.1), radius: 1, y: 2)
    }
  }
  var landing: some View {
    VStack(spacing: 0) {
      ScrollView {
        HStack(spacing: 0) {
          Button {
            sendFromPhone(.media)
          } label: {
            item("发照片或视频", "send_media")
          }
          Button {
            sendFromPhone(.documents)
          } label: {
            item("发送文件", "send_document")
          }
          Button {
            files.browsing = true
          } label: {
            item("从电脑下载", "download_to_phone")
          }
        }.disabled(files.occupied)
        Text("传输记录").font(.system(size: 17)).frame(maxWidth: .infinity, alignment: .leading)
          .padding(.top, 18)
        VStack(spacing: 1) {
          record(files.queueTitle) {
            queue = true
          }
          record("已接收 · \(files.history.filter{!$0.upload}.count)") {
            direction = false
            records = true
          }
          record("已发送 · \(files.history.filter{$0.upload}.count)") {
            direction = true
            records = true
          }
        }
      }
      record(files.receiveDirectoryPath.map { "电脑接收目录  ·  " + $0 } ?? "选择电脑接收目录") {
        choose(.directory)
      }
      .disabled(files.occupied)
    }
  }
  var matches: [Hbb_FileEntry] {
    let term = RemoteSearch(query)
    return files.directory.entries.filter {
      (choosing == nil || $0.isDirectory)
        && (!selectedOnly || files.selected.contains($0.fileID))
        && term.matches($0.name)
    }
  }
  var navigation: some View {
    VStack(spacing: 1) {
      TextField("电脑接收目录", text: $path).textInputAutocapitalization(.never).autocorrectionDisabled()
        .mdField().focused($pathFocused).submitLabel(.go).onSubmit { enterPath() }
      HStack(spacing: 1) {
        Button { files.revisit(backward: true) } label: {
          Text("后退").mdButton()
        }.disabled(files.browser.past.isEmpty).opacity(files.browser.past.isEmpty ? 0.45 : 1)
        Button { files.revisit(backward: false) } label: {
          Text("前进").mdButton()
        }.disabled(files.browser.future.isEmpty).opacity(files.browser.future.isEmpty ? 0.45 : 1)
        Button {
          enterPath()
        } label: {
          Text("前往").mdButton()
        }
        Button {
          go(Files.parentDirectory(files.directory.path, windows: files.separator == "\\"))
        } label: {
          Text("上级").mdButton()
        }.disabled(files.directory.path.isEmpty)
        if choosing == nil {
          Button {
            uploadPath = files.directory.path
            importing = true
          } label: {
            Text("上传").mdButton()
          }.disabled(!confirmed || !files.canReceiveHere)
        }
      }
      if !compactPath {
        HStack(spacing: 1) {
          if choosing == nil {
            Button {
              files.selecting = true
            } label: {
              Text("多选下载").mdButton()
            }.disabled(!files.directory.entries.contains(where: DownloadSelection.eligible))
          }
          Button {
            filter = true
            searchFocused = true
          } label: {
            Text(needle.isEmpty ? (choosing == nil ? "筛选文件" : "筛选文件夹") : "筛选 · \(matches.count)")
              .mdButton()
          }
          Menu {
            Picker("排序", selection: Binding(get: { files.browser.current.order }, set: { order in
              files.browser.current.order = order
              UserDefaults.standard.set(order.rawValue, forKey: FileOrder.key)
            })) {
              ForEach(FileOrder.allCases, id: \.self) { order in Text(order.label).tag(order) }
            }
          } label: {
            Text("排序").mdButton()
          }
          Menu {
            Button("刷新目录") { files.refresh() }
            if files.canReceiveHere {
              Button("复制当前目录路径") { copyPath(files.directory.path) }
            }
            if choosing == nil {
              Button("全选匹配项") {
                files.selecting = true
                files.selected.formUnion(
                  matches.filter(DownloadSelection.eligible).map(\.fileID))
              }
              Button("取消全选") {
                files.selected = []
                selectedOnly = false
                files.selecting = false
              }
              Toggle("只看已选", isOn: $selectedOnly).disabled(files.selected.isEmpty)
              Button("传输记录") {
                direction = nil
                records = true
              }
            }
            Button("新建目录") {
              entry = nil
              editPath = files.directory.path
              name = ""
              editing = true
            }
            .disabled(!confirmed || !files.canReceiveHere)
            Button(files.hidden ? "不显示隐藏项" : "显示隐藏项") {
              files.navigate(files.directory.path, hidden: !files.hidden)
            }
            if choosing == nil {
              Button("照片与视频") {
                uploadPath = files.directory.path
                pickMedia = true
              }.disabled(!files.canReceiveHere)
            }
          } label: {
            Text("更多操作").mdButton()
          }
        }.disabled(!confirmed).opacity(confirmed ? 1 : 0.45)
      }
    }.disabled(files.occupied || files.loadingDirectory)
  }
  var searchBar: some View {
    HStack {
      TextField("筛选当前目录", text: Binding(get: { query }, set: { query = $0 })).mdField().focused($searchFocused)
        .autocorrectionDisabled().textInputAutocapitalization(.never)
      Button("清除") { query = "" }
      Button("收起") {
        searchFocused = false; filter = false
      }
    }.foregroundStyle(Color.accentMD).frame(minHeight: 44)
  }
  func entryPage(_ e: Hbb_FileEntry) -> some View {
    let full = files.child(e.name)
    return VStack(alignment: .leading, spacing: 8) {
      Text(e.isDirectory ? "文件夹详情" : "文件详情").font(.system(size: 20)).padding(.vertical, 8)
      ScrollView {
        VStack(spacing: 4) {
          Text(e.metadata(path: full)).font(.system(size: 16)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
          if !e.isDirectory {
            Button {
              details = false
              files.download(e)
            } label: {
              Text("下载到 MeetDesk/Downloads").mdButton(true)
            }
            Button {
              details = false; saveElsewhere(e)
            } label: {
              Text("另存为…").mdButton()
            }
          }
          Button {
            copyPath(full)
          } label: {
            Text("复制路径").mdButton()
          }
          Button {
            editPath = files.directory.path
            name = e.name; editing = true
          } label: {
            Text("重命名").mdButton()
          }
          Button(role: .destructive) {
            editPath = files.directory.path
            deleting = true
          } label: {
            Text("删除").foregroundStyle(.red).frame(maxWidth: .infinity, minHeight: 48).tile(10)
          }
        }.disabled(files.occupied || files.loadingDirectory)
      }
    }
  }
  func actions(_ e: Hbb_FileEntry) -> some View {
    Group {
      if !folder(e) {
        Button("下载到手机") { files.download(e) }
        Button("另存为…") { saveElsewhere(e) }
        Button("多选") {
          files.selected.insert(e.fileID)
          files.selecting = true
        }
      }
      Button("复制路径") { copyPath(files.child(e.name)) }
      Button(folder(e) ? "文件夹详情" : "文件详情") {
        entry = e
        details = true
      }
      Button("重命名") {
        entry = e
        editPath = files.directory.path
        name = e.name
        editing = true
      }
      Button("删除", role: .destructive) {
        entry = e
        editPath = files.directory.path
        deleting = true
      }
    }
  }
  var directory: some View {
    let rows = files.browser.current.order.sorted(matches)
    let folderPath = files.directory.path
    let stored = files.browser.current.position
    let (top, index) = (stored.top, stored.index)
    let (clipped, height) = (stored.clipped, stored.height)
    return GeometryReader { viewport in
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(rows, id: \.fileID) { e in
              let located = files.highlighted?.utf8.elementsEqual(e.name.utf8) == true
              let manage = choosing == nil && e.canManage
              HStack {
                Button {
                  if folder(e) {
                    go(e.browsePath(in: files.directory.path, separator: files.separator))
                  } else {
                    files.download(e)
                  }
                } label: {
                  HStack(spacing: 12) {
                    Image(systemName: folder(e) ? "folder.fill" : "arrow.down.to.line")
                      .foregroundStyle(folder(e) ? Color.accentMD : Color.muted)
                    VStack(alignment: .leading, spacing: 3) {
                      Text(e.name).font(.system(size: 16)).foregroundStyle(
                        located ? Color.accentMD : Color.ink)
                      let detail =
                        folder(e)
                        ? (e.entryType == .dirDrive ? "磁盘" : "文件夹")
                        : "\(fileAmount(e.size)) · 点按保存到手机下载目录"
                      Text((located ? "已定位 · " : "") + detail).font(.system(size: 13))
                        .foregroundStyle(Color.muted)
                    }
                  }.frame(maxWidth: .infinity, minHeight: 58, alignment: .leading).contentShape(
                    Rectangle())
                }.contextMenu { if manage { actions(e) } }
                if manage {
                  Button {
                    entry = e
                    details = true
                  } label: {
                    icon("device_tool_more", 24, .muted).frame(width: 48, height: 48)
                  }.accessibilityLabel(e.name + " · 更多操作")
                }
              }.padding(.horizontal, 10)
                .background(located ? Color.accentMD.opacity(0.14) : Color.clear)
                .id(e.fileID)
                .onGeometryChange(for: CGRect?.self) { geometry in
                  let frame = geometry.frame(in: .scrollView)
                  return frame.minY <= 0.5 && frame.maxY > 0.5 ? frame : nil
                } action: { first in
                  guard let first, folderPath.utf8.elementsEqual(files.directory.path.utf8), !files.loadingDirectory else { return }
                  if stored.top?.utf8.elementsEqual(e.name.utf8) != true || !rows.indices.contains(stored.index)
                    || !rows[stored.index].name.utf8.elementsEqual(e.name.utf8) {
                    guard let index = rows.firstIndex(where: { $0.name.utf8.elementsEqual(e.name.utf8) }) else { return }
                    stored.top = e.name
                    stored.index = index
                  }
                  stored.clipped = max(0, -first.minY)
                  stored.height = first.height
                }
            }
          }
        }
        .onChange(of: files.browser.current.order) {
          if let first = rows.first { proxy.scrollTo(first.fileID, anchor: .top) }
        }
        .onChange(of: RemoteFileID(needle)) {
          if let name = files.highlighted, rows.contains(where: { $0.name.utf8.elementsEqual(name.utf8) }) {
            proxy.scrollTo(RemoteFileID(name), anchor: .center)
          } else if let first = rows.first { proxy.scrollTo(first.fileID, anchor: .top) }
        }
        .id(RemoteFileID(folderPath))
          .onChange(of: RemoteFileID(folderPath), initial: true) {
            guard files.highlighted == nil, let name = top, !rows.isEmpty else { return }
            let target = rows.contains(where: { $0.name.utf8.elementsEqual(name.utf8) }) ? name : rows[min(index, rows.count - 1)].name
            // SwiftUI aligns the same fractional point on the row and the viewport.
            let range = viewport.size.height - height
            let y = target.utf8.elementsEqual(name.utf8) && range > 0 ? -clipped / range : 0
            proxy.scrollTo(RemoteFileID(target), anchor: UnitPoint(x: 0.5, y: y))
          }
          .disabled(files.occupied || !confirmed)
          .opacity(confirmed ? 1 : 0)
          .overlay {
            if files.loadingDirectory {
              ProgressView("正在读取目录")
            } else if editingPath {
              Text("点「前往」打开此路径").foregroundStyle(Color.muted)
            } else if files.directory.path.isEmpty {
              Text("目录读取失败，请输入路径重试").foregroundStyle(Color.muted)
            } else if rows.isEmpty {
              Text(
                choosing != nil
                  ? (needle.isEmpty ? "没有子文件夹" : "没有匹配的子文件夹")
                  : (needle.isEmpty ? "目录为空" : "没有匹配「\(needle)」的文件或文件夹")
              ).foregroundStyle(Color.muted)
            }
          }
          .onChange(of: files.highlighted.map { RemoteFileID($0) }, initial: true) {
            if let name = files.highlighted { proxy.scrollTo(RemoteFileID(name), anchor: .center) }
          }
      }
    }
  }
  private var browserPage: some View {
    VStack(alignment: .leading, spacing: 6) {
      if !compactSearch && !compactPath {
        HStack {
          Button {
            if details {
              details = false
            } else if files.browsing && filter {
              searchFocused = false
              filter = false
            } else if files.browsing && editingPath {
              pathFocused = false
              path = files.directory.path
            } else if files.browsing && choosing == nil && files.backVisitsDirectory {
              files.revisit(backward: true)
            } else if files.browsing, let position = files.returnToHistory() {
              restoreHistory(position)
            } else if files.browsing {
              files.browsing = false
              query = ""
              filter = false
              files.selected = []
              files.selecting = false
            } else if files.pendingCount > 0 {
              confirmExit = true
            } else {
              leave()
            }
          } label: {
            BackChevron().tile(10)
          }.accessibilityLabel("返回")
          Text("文件传输").font(.system(size: 22, weight: .bold))
          Spacer()
          Text(files.owner?.device.name ?? "").font(.system(size: 15))
        }
        Text(files.owner?.route ?? "").font(.system(size: 14))
        if files.busy && !files.needsSaveLocation && files.notice == files.filename {
          Text(files.transferState + " " + files.filename).font(.footnote)
            .lineLimit(1).truncationMode(.middle)
        } else if !files.notice.isEmpty { Text(files.notice).font(.footnote) }
        if let url = files.saved { ShareLink("存储到文件或分享", item: url) }
        if files.needsSaveLocation {
          SaveReceivedFile(files: files, job: files.job).id(files.job)
        } else if files.recovering {
          ProgressView("正在核对原目录")
        } else if files.occupied {
          HStack {
            if files.loadingMedia {
              ProgressView("正在读取所选文件…")
            } else if files.paused && !files.mediaQueue.isEmpty && !files.busy {
              Text("等待发送 · \(files.mediaQueue.count) 项")
            } else if let ratio = files.transferRatio, let percent = files.transferPercent {
              ProgressView(value: ratio)
              Text("\(percent)%")
            } else if !files.paused {
              ProgressView()
            }
            if !files.browsing || files.directoryTransferTitle == nil || details {
              Button(files.paused ? "已暂停" : "查看传输") { queue = true }
            }
          }
        }
      }
      if details, let entry, entry.canManage {
        entryPage(entry)
      } else if files.browsing {
        if !compactSearch { navigation.disabled(files.loadingMedia) }
        if !compactSearch && !compactPath {
          if let status = files.directoryTransferTitle {
            Button { queue = true } label: { Text(status).mdButton() }
          } else if !files.failures.isEmpty && !files.occupied {
            Button { queue = true } label: { Text(files.queueTitle + " · 查看传输").mdButton() }
          }
        }
        let layout = compactSearch ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout())
        layout {
          if filter { searchBar }
          directory.frame(maxWidth: .infinity).disabled(files.loadingMedia)
        }
        if let choosing, !compactSearch && !compactPath {
          Button {
            useFolder()
          } label: {
            Text(choosing == .directory ? "使用此接收目录" : "发送到此目录").mdButton()
          }.disabled(!confirmed || !files.canReceiveHere || files.occupied).opacity(
            confirmed && files.canReceiveHere ? 1 : 0.45)
        }
      } else {
        landing
      }
    }.padding(.horizontal, 16).padding(.vertical, 10).pageStyle()
      .interactiveDismissDisabled(files.pendingCount > 0)
      .onChange(of: files.needsSaveLocation) {
        if files.needsSaveLocation {
          pathFocused = false
          searchFocused = false
        }
      }
      .alert("退出文件传输？", isPresented: $confirmExit) {
        Button("留在此页", role: .cancel) {}
        Button("退出传输", role: .destructive) {
          files.cancel()
          leave()
        }
      } message: {
        Text("退出后，当前传输会中断，等待中的文件也会移出队列。")
      }
      .onChange(of: files.highlighted.map { RemoteFileID($0) }) {
        if files.highlighted != nil { selectedOnly = false }
      }
      .onChange(of: files.selected.isEmpty) {
        if files.selected.isEmpty { selectedOnly = false }
      }
      .onChange(of: RemoteFileID(files.directory.path), initial: true) {
        selectedOnly = false
        path = files.directory.path
        if let position = files.takeHistoryRestore() { restoreHistory(position) }
      }
      .onChange(of: files.loadingDirectory) {
        path = files.browser.pending?.target ?? files.directory.path
        if files.loadingDirectory {
          pathFocused = false
          searchFocused = false
        }
      }
      .onChange(of: files.historyVisit?.record.id) {
        if files.historyVisit != nil {
          selectedOnly = false
          queue = false
          records = false
        }
      }
  }
  private func submitName(_ value: String) {
    guard editing, files.editError(value, replacing: entry?.name) == nil else { return }
    editing = false
    guard entry?.name.utf8.elementsEqual(value.utf8) != true, entry?.canManage != false else { return }
    details = false
    files.submitName(value, replacing: entry, at: editPath)
  }

  private var nameDialog: some View {
    let problem = files.editError(name, replacing: entry?.name)
    let title = entry == nil ? "新建目录" : "重命名"
    return GeometryReader { geo in
      let compact = geo.size.height < 210 && geo.size.width > 380
      let layout = compact ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 8))
      ZStack {
        Color.black.opacity(0.42).ignoresSafeArea().onTapGesture { editing = false }
        VStack(alignment: .leading, spacing: 4) {
          if !compact { Text(title).font(.headline).accessibilityAddTraits(.isHeader) }
          layout {
            SelectedTextField(text: name, prompt: "名称", identifier: "files.name",
              selection: entry?.renameSelection, change: { name = $0 }, submit: submitName)
              .frame(height: 44).overlay(alignment: .bottom) { Color.accentMD.frame(height: 1) }
            HStack(spacing: 8) {
              if !compact { Spacer() }
              Button("取消") { editing = false }.keyboardShortcut(.cancelAction)
                .frame(minWidth: 48, minHeight: 44)
              Button("确定") { submitName(name) }.disabled(problem != nil).opacity(problem == nil ? 1 : 0.45)
                .frame(minWidth: 48, minHeight: 44)
            }.foregroundStyle(Color.accentMD)
          }
          if !name.isEmpty, let problem {
            Text(problem).font(.footnote).foregroundStyle(.red)
          }
        }.padding(.horizontal, 20).padding(.vertical, compact ? 6 : 16)
          .frame(maxWidth: compact ? 600 : 360).tile(14).padding(.horizontal, 16)
      }
    }.accessibilityAction(.escape) { editing = false }
  }

  private func restoreHistory(_ position: HistoryPosition) {
    historyRestore = position
    direction = position.upload
    if position.fromQueue { queue = true } else { records = true }
  }

  var body: some View {
    browserPage
      .photosPicker(
        isPresented: $pickMedia, selection: $media, maxSelectionCount: nil,
        selectionBehavior: .ordered, matching: .any(of: [.images, .videos])
      )
      .onChange(of: media) {
        guard !media.isEmpty else { return }
        let items = media.enumerated().map { index, item in
          Files.MediaSelection(name: "所选文件 " + String(index + 1)) {
            guard let asset = try await item.loadTransferable(type: PickedMedia.self) else {
              throw Failure("照片或视频不可用")
            }
            return asset
          }
        }
        media = []
        files.enqueueMedia(items, to: uploadPath)
        queue = true
      }
      .sheet(
        isPresented: $files.selecting,
        onDismiss: {
          saveAs = nil
          files.activeReview = nil
          if showQueueAfterSelection {
            showQueueAfterSelection = false
            selectedOnly = false
            queue = true
          }
        }
      ) {
        DownloadReview(files: files, single: saveAs, query: query, review: files.activeReview,
          localName: saveAs?.name ?? "") {
          showQueueAfterSelection = true
        }
      }
      .sheet(isPresented: $queue, onDismiss: { historyRestore = nil }) {
        TransferQueue(files: files, history: historyRestore?.fromQueue == true,
          sent: historyRestore?.upload == true, restored: historyRestore)
      }
      .onChange(of: RemoteFileID(files.directory.path)) { details = false }
      .sheet(isPresented: $records, onDismiss: { historyRestore = nil }) {
        HistoryView(files: files, upload: direction, restored: historyRestore)
      }
      .fileImporter(
        isPresented: $importing, allowedContentTypes: [.data], allowsMultipleSelection: true
      ) {
        if files.finishUploadPicker($0, to: uploadPath) { queue = true }
      }
      .overwritePrompt(files, enabled: !queue)
      .disabled(editing).accessibilityHidden(editing)
      .overlay(alignment: .bottom) {
        if copyNotice != nil && !editing {
          Text("已复制路径").foregroundStyle(.white).padding(12).tile(12, .black.opacity(0.8))
            .padding().allowsHitTesting(false).task(id: copyNotice) {
              do { try await Task.sleep(for: .seconds(2)) } catch { return }
              copyNotice = nil
            }
        }
      }
      .onChange(of: editing) { if editing { copyNotice = nil } }
      .overlay { if editing { nameDialog } }
      .alert("删除 \(entry?.name ?? "")？", isPresented: $deleting) {
        Button("删除", role: .destructive) {
          guard let entry, entry.canManage else { return }
          details = false
          files.removeEntry(entry, at: editPath)
        }
        Button("取消", role: .cancel) {}
      }
  }
}
struct FloatingTools: View {
  let flow: SessionFlow
  let close: () -> Void
  var tools: DesktopTools { flow.tools }
  var standalone: Bool { flow.current.mode == .terminal }
  var body: some View {
    GeometryReader { geometry in
      let insets = geometry.safeAreaInsets
      let fullHeight = geometry.size.height + insets.top + insets.bottom
      let height = min(geometry.size.height, (fullHeight * 0.8).rounded())
      ZStack {
        if tools.visible != nil && !standalone {
          Color.black.opacity(0.32).ignoresSafeArea().onTapGesture { tools.visible = nil }
            .accessibilityHidden(true)
        }
        if let terminal = tools.terminal {
          TerminalWindow(
            current: terminal, visible: tools.visible == .terminal, hide: flow.showDesktop,
            exit: {
              if standalone {
                close()
              } else {
                tools.terminal = nil
                tools.visible = nil
              }
            }, reconnected: flow.reconnected
          ).frame(height: standalone ? geometry.size.height : height)
            .clipShape(RoundedRectangle(cornerRadius: standalone ? 0 : 10))
            .opacity(tools.visible == .terminal ? 1 : 0).allowsHitTesting(
              tools.visible == .terminal
            )
            .accessibilityHidden(tools.visible != .terminal)
        }
        if tools.visible == .tunnel, let port = tools.port {
          SessionView(
            session: port, tunnels: tools.tunnels, hide: { tools.visible = nil },
            close: {
              tools.visible = nil
            }
          ).id(port.id).frame(height: max(1, height - 32)).padding(.horizontal, 16)
        }
      }.frame(width: geometry.size.width, height: geometry.size.height)
    }.allowsHitTesting(tools.visible != nil)
      .onChange(of: tools.port?.id) {
        if tools.port == nil, tools.visible == .tunnel { tools.visible = nil }
      }
  }
}

// Match Android's wrap_content + equal weight. Only scroll when the intrinsic
// widths (including each button's minimum tap area) exceed the viewport.
struct ShortcutStrip: SwiftUI.Layout {
  let viewport: CGFloat
  static let gap: CGFloat = 4

  static func widths(_ measured: [CGFloat], in viewport: CGFloat) -> [CGFloat] {
    guard !measured.isEmpty else { return [] }
    let minimums = measured.map { max(60, $0) }
    let occupied = minimums.reduce(0, +) + gap * CGFloat(measured.count - 1)
    let extra = max(0, viewport - occupied) / CGFloat(measured.count)
    return minimums.map { $0 + extra }
  }

  private func widths(_ views: Subviews) -> [CGFloat] {
    Self.widths(views.map { $0.sizeThatFits(.unspecified).width }, in: viewport)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let sizes = widths(subviews)
    return CGSize(width: sizes.reduce(0, +) + Self.gap * CGFloat(max(0, sizes.count - 1)), height: 60)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    var x = bounds.minX
    for (view, width) in zip(subviews, widths(subviews)) {
      view.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: width, height: 60))
      x += width + Self.gap
    }
  }
}

enum OperationGroup: Int {
  case method, settings, tools

  var title: String {
    switch self {
    case .method: "操作方式"
    case .settings: "会话设置"
    case .tools: "工具与连接"
    }
  }

  static func panelSize(in window: CGSize) -> CGSize {
    if window.width > window.height {
      let width = min(window.width / 2, max(300, min(420, (window.width * 0.36).rounded())))
      return CGSize(width: width, height: window.height)
    }
    return CGSize(width: window.width, height: (window.height * 0.67).rounded())
  }
}

private struct DesktopCursor: View {
  let point: CGPoint
  let scale: CGSize
  let shape: CursorBitmap?

  @Environment(\.displayScale) private var density

  var body: some View {
    if let shape {
      let frame = shape.frame(at: point, scale: scale)
      Image(decorative: shape.image, scale: 1).resizable()
        .frame(width: frame.width, height: frame.height)
        .position(x: frame.midX, y: frame.midY)
    } else {
      // Keep a one-pixel minimum but cap the fallback at 18 points tall when zoomed.
      let unit = min(1, max(1 / density, scale.width))
      let arrow = Path { path in
        path.move(to: .zero)
        path.addLine(to: CGPoint(x: 0, y: 16))
        path.addLine(to: CGPoint(x: 4, y: 12))
        path.addLine(to: CGPoint(x: 7, y: 18))
        path.addLine(to: CGPoint(x: 10, y: 17))
        path.addLine(to: CGPoint(x: 7, y: 11))
        path.addLine(to: CGPoint(x: 13, y: 11))
        path.closeSubpath()
      }.applying(CGAffineTransform(scaleX: unit, y: unit))
      arrow.fill(.white).stroke(.black, style: StrokeStyle(lineWidth: unit, lineJoin: .round))
        .frame(width: 13 * unit, height: 18 * unit)
        .position(x: point.x + 6.5 * unit, y: point.y + 9 * unit)
    }
  }
}

struct DesktopPicture: View {
  let image: CGImage
  let hdr: Bool
  let screen: Hbb_DisplayInfo
  let cursor: CGPoint?
  let shape: CursorBitmap?
  let rect: CGRect
  let size: CGSize

  var body: some View {
    ZStack {
      Image(decorative: image, scale: 1).resizable().allowedDynamicRange(
        hdr ? .high : .standard
      )
      .frame(width: rect.width, height: rect.height)
      .overlay(alignment: .topLeading) {
        if let cursor {
          let point = CGPoint(x: rect.width * cursor.x, y: rect.height * cursor.y)
          let scale = CGSize(width: rect.width / CGFloat(max(1, screen.width)),
            height: rect.height / CGFloat(max(1, screen.height)))
          DesktopCursor(point: point, scale: scale, shape: shape)
        }
      }.clipped().position(x: rect.midX, y: rect.midY)
    }.frame(width: size.width, height: size.height).clipped().allowsHitTesting(false)
    // Video and pointer coordinates always start at the physical left edge.
    .environment(\.layoutDirection, .leftToRight)
  }
}

// UIKit owns the external scene. Leave its window hidden until explicitly selected.
@MainActor final class DesktopDisplayDelegate: UIResponder, UIWindowSceneDelegate {
  var window: UIWindow?
  func sceneDidDisconnect(_ scene: UIScene) {
    if let window { DesktopOutput.shared.stop(window: window) }
  }
}

@MainActor @Observable final class DesktopOutput {
  static let shared = DesktopOutput()
  private(set) var window: UIWindow?
  private(set) weak var owner: Session?
  let refresh = DesktopRefresh()

  var screens: [UIWindowScene] {
    UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.filter {
      $0.session.role == .windowExternalDisplayNonInteractive
    }
  }

  func present(_ session: Session, on scene: UIWindowScene) {
    guard session.acceptsInput, session.image != nil, screens.contains(scene),
      let delegate = scene.delegate as? DesktopDisplayDelegate else { return }
    if let window { stop(window: window) }
    let output = UIWindow(windowScene: scene)
    output.rootViewController = UIHostingController(rootView: ExternalPicture(session: session))
    delegate.window = output
    owner = session
    window = output
    output.isHidden = false
    session.refreshStreamDisplay()
  }

  func stop(window output: UIWindow) {
    guard output === window else { return }
    refresh.stop()
    output.isHidden = true
    output.rootViewController = nil
    (output.windowScene?.delegate as? DesktopDisplayDelegate)?.window = nil
    let previous = owner
    owner = nil
    window = nil
    if previous?.acceptsInput == true { previous?.refreshStreamDisplay() }
  }
}

private struct ExternalPicture: View {
  let session: Session
  var body: some View {
    GeometryReader { geo in
      if session.acceptsInput, !session.closed, let image = session.image {
        let size = Viewport.fit(CGSize(width: image.width, height: image.height), in: geo.size)
        DesktopPicture(image: image, hdr: session.hostHDR, screen: session.screen,
          cursor: session.visibleCursor, shape: session.cursorShape,
          rect: CGRect(x: (geo.size.width - size.width) / 2, y: (geo.size.height - size.height) / 2,
            width: size.width, height: size.height), size: geo.size)
      }
    }.background(.black).ignoresSafeArea()
  }
}

private struct DesktopUnlockButton: View {
  let session: Session
  let configure: () -> Void
  @State private var saved = false
  @State private var biometry = LABiometryType.none

  private var label: (String, String) {
    guard saved else { return ("设置电脑解锁密码", "lock.fill") }
    switch biometry {
    case .faceID: return ("使用面容 ID 解锁电脑", "faceid")
    case .touchID: return ("使用触控 ID 解锁电脑", "touchid")
    default: return ("使用本机密码解锁电脑", "lock.open.fill")
    }
  }

  var body: some View {
    Button {
      guard session.showsDesktopUnlock else { return }
      if saved { session.useSavedPassword() } else { configure() }
    } label: {
      HStack(spacing: 10) {
        if session.verifyingPassword {
          ProgressView().tint(.white)
          Text("正在验证…")
        } else {
          Image(systemName: label.1).font(.title3)
          Text(label.0).lineLimit(1).minimumScaleFactor(0.75)
        }
      }
      .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
      .padding(.horizontal, 18).frame(minHeight: 46)
      .background(Color(white: 0.36).opacity(0.95), in: Capsule())
      .overlay(Capsule().strokeBorder(.white.opacity(0.25)))
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .disabled(session.verifyingPassword)
    .accessibilityIdentifier("desktop.unlock")
    .onAppear {
      do { saved = try session.hostPassword?.contains() == true }
      catch { session.hostControls.notice = error.localizedDescription }
      let context = LAContext()
      if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) {
        biometry = context.biometryType
      }
    }
  }
}

struct Desktop: View {
  private var output: DesktopOutput { .shared }
  private var presenting: Bool { output.window != nil && output.owner === s }
  @State private var noDisplay = false
  @State private var externalKeyboard = false

  private func endOutput() {
    if presenting, let window = output.window { output.stop(window: window) }
  }

  private func beginOutput(_ keys: Bool) {
    panel = false
    if let screen = output.screens.first { output.present(s, on: screen) }
    externalKeyboard = keys && presenting
    noDisplay = !presenting
  }

  private var phoneControls: some View {
    VStack(spacing: 0) {
      HStack {
        Button(externalKeyboard ? "切换到触控板" : "切换到键盘") { externalKeyboard.toggle() }
        Spacer()
        Button("退出外屏", action: endOutput)
      }.font(.headline).padding(.horizontal).frame(height: 48)
      if externalKeyboard {
        ScreenKeyboard(session: s, close: { externalKeyboard = false }, draft: $keyboardDraft,
          fullScreen: true)
      } else {
        GeometryReader { geo in
          ZStack {
            Text("单指移动指针 · 轻点左击 · 长按右击\n双指滑动滚动页面")
              .multilineTextAlignment(.center).foregroundStyle(.secondary)
            RemoteInput(session: s, trackpad: true, multitouch: false, forwardKeys: hardware,
              physicalKeys: true, toolbarFocused: false, viewport: .constant(Viewport()),
              picture: geo.size, canvasSize: geo.size, toolbar: endOutput,
              toolbarInput: { _, _, _ in false }, interaction: {})
          }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.background(Color(hex: 0x182333))
      }
    }.background(Color(hex: 0x101925).ignoresSafeArea())
  }

  let s: Session
  var tools = DesktopTools()
  var exit: () -> Void
  var toggleRelay: () -> Void = {}
  var switchRole: () -> Void
  var viewport: Viewport {
    get { s.viewport }
    nonmutating set { s.viewport = newValue }
  }
  @State var showCancelText = false
  @State var keyboard = false
  @State var keyboardDraft = RemoteTextDraft()
  @AppStorage("trackpad") var preferredTrackpad = false
  var trackpad: Bool { s.pointerMode.map { $0 == .trackpad } ?? preferredTrackpad }
  @State private var pointerHint = ""
  @AppStorage("hardware") var hardware = false
  @State var extra = false
  @State var restart = false
  @State var child: Session?
  @State var shutdown = false
  var tabletSelected: Bool { s.pointerMode == .tablet }
  var nativeTouch: Bool { tabletSelected && canTouch }
  func shortcut(_ key: Hbb_ControlKey, _ modifiers: [Hbb_ControlKey]) {
    s.post(
      .with {
        $0.keyEvent.controlKey = key
        $0.keyEvent.modifiers = modifiers
        $0.keyEvent.press = true
      })
  }
  var canvasFocused: Bool {
    !keyboard && !extra && child == nil
      && visible == nil && !panel && !pinEditor && !pickShortcuts && !padOptions && !s.inPip
      && !guidance && !restart && !shutdown && message.isEmpty
  }
  var barTimer: Int? {
    guard autoHide, !hiddenBar, barFocus == nil, canvasFocused, !padLayout,
      !s.closed, s.image != nil else { return nil }
    return barReset
  }
  func canvas(_ image: CGImage, _ size: CGSize) -> some View {
    let picture = Viewport.fit(CGSize(width: image.width, height: image.height), in: size)
    let rect = viewport.frame(picture, in: size)
    let portraitPad = trackpad && control && !nativeTouch && size.height > size.width
    return DesktopPicture(image: image, hdr: s.hostHDR, screen: s.screen, cursor: s.visibleCursor,
      shape: s.cursorShape, rect: rect, size: size)
    .overlay {
      // Relative input belongs to the viewport, including its letterbox bars.
      RemoteInput(
        session: s, trackpad: trackpad && control, multitouch: tabletSelected && control,
        forwardKeys: hardware,
        physicalKeys: canvasFocused,
        toolbarFocused: barFocus != nil,
        viewport: Binding(get: { s.viewport }, set: { s.viewport = $0 }), picture: picture,
        canvasSize: size,
        toolbar: {
          hiddenBar = false
          barFocus = barItems.first
          barReset += 1
        }, toolbarInput: handleBarKey,
        interaction: {
          if barFocus != nil { barFocus = nil }
          if autoHide && !hiddenBar { barReset += 1 }
        })
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .ignoresSafeArea(.container, edges: portraitPad ? .top : [])
    }
  }
  var gestureGuide: String {
    let text: String
    if !control {
      text =
        "双指张开或捏合可缩放画面。放大后，单指拖动画面即可查看其他区域。使用外接触控板时，用双指滑动。\n\n使用鼠标时，滚动滚轮可在指针位置缩放，按住左键拖动可平移画面。点「适应屏幕」恢复全景。\n\n键盘按 + 或 − 缩放，方向键移动视野，0 恢复全景。F6 进入工具栏，Esc 返回画面。"
    } else if tabletSelected && !nativeTouch {
      text = gestureHint
    } else if nativeTouch {
      text = "每个触点都会传给远端。用一根或多根手指操作，手势效果由远端应用决定。"
    } else if trackpad {
      text =
        "单指滑动移动指针，竖屏时也可在画面上下的黑边滑动。轻点左击，长按右击。\n\n拖动窗口时，先将指针移到标题栏，轻点一下，紧接着按住第二下并滑动。抬手松开窗口。原地快速点两下是双击。\n\n长距离拖动时，打开「虚拟鼠标」，一指按住「左键」，另一指可在画面上反复滑动。松开左键即可放下窗口。\n\n双指同向滑动可滚动页面。"
    } else {
      text = gestureHint + "\n\n双指张开或捏合可缩放画面，放大后双指同向滑动可移动视野。"
    }
    let keys = control ? "\n\n外接键盘按 Ctrl + Shift + F6 进入工具栏，方向键选择，回车执行，Esc 返回画面。" : ""
    return text + keys
      + (s.peer.displays.count > 1
        ? "\n\n轻点左侧屏幕编号可选择显示屏，上滑切到下一屏，下滑切到上一屏。进入工具栏后也可按 PgUp 或 PgDn 切屏。" : "")
  }
  func key(_ code: Hbb_ControlKey) {
    s.post(
      .with {
        $0.keyEvent.controlKey = code
        $0.keyEvent.press = true
      })
  }
  @State var optionRoot = "显示"
  @State var panel = false
  @AppStorage("controlMenuGroup") var tab = 0
  @State var pinEditor = false
  var pinStore = UserDefaults.standard
  @State var pins = [String]()
  @State var hiddenBar = false
  @State var barReset = 0
  @AppStorage("hideBar") var autoHide = false
  @State var shortcuts = false
  @AppStorage("showVirtualMouse") var virtualMouse = false
  @AppStorage("virtualMouseLeft") var mouseLeft = false
  @State var padLayout = false
  @State var pickShortcuts = false
  @State var guidance = false
  var visible: Mode? {
    get { tools.visible }
    nonmutating set { tools.visible = newValue }
  }
  @State var message = ""
  @State var padOptions = false
  @State var pip = FloatingVideo()
  @Environment(\.verticalSizeClass) var vertical
  // The session role controls the menu. Live permission controls input actions.
  var controlSession: Bool { s.mode == .control }
  var control: Bool { s.controlEnabled }
  var inputRestricted: Bool { controlSession && !s.inputAllowed }
  var android: Bool { s.peer.platform.lowercased() == "android" }
  var mac: Bool { s.peer.platform.lowercased().contains("mac") }
  @State var barFocus: DesktopAction?
  @State var windowSize = CGSize.zero
  @Environment(\.dynamicTypeSize) var typeSize
  var landscape: Bool {
    windowSize == .zero ? vertical == .compact : windowSize.width > windowSize.height
  }
  var microphonePinned: Binding<Bool> {
    Binding(get: { pins.contains("mic") }, set: { enabled in
      pins.removeAll { $0 == "mic" }
      if enabled { pins.append("mic") }
      pinStore.set(pins, forKey: pinKey)
    })
  }
  func savePins(_ selected: Set<String>) -> [String] {
    let choices = pinChoices
    // The same control shortcuts follow the user between hosts. A hidden
    // Windows launcher cannot be unchecked in another host's editor.
    let saved = pinStore.stringArray(forKey: pinKey) ?? mainKeys
    let next = choices.filter(selected.contains) + saved.filter { !choices.contains($0) }
    pinStore.set(next, forKey: pinKey)
    return next
  }
  var pinKey: String { "pins." + s.mode.rawValue }
  var mainKeys: [String] { ["exit", "rotate", "sound", "watch", "pip"] }
  var pinChoices: [String] {
    let common = ["display", "rotate", "pip", "sound", "watch"]
    if s.mode == .view { return common + ["exit", "auto", "guide"] }
    return common + [
      "pointer", "peripherals", "security", "system", "pad", "tools", "exit", "multi", "mouse",
      "auto", "mic", "files", "terminal", "mapping", "tunnel", "guide", "layout", "direction",
      "shortcuts", "profiles",
    ] + (s.peer.meetdeskStartMenuSupported ? ["apps"] : []) + legacyPins
  }
  // Keep earlier iOS shortcuts usable and removable without adding extra
  // choices to the Android list for new sessions.
  var legacyPins: [String] {
    let saved = pinStore.stringArray(forKey: pinKey) ?? []
    return ["keyboard", "refresh"].filter(saved.contains)
  }
  var labels: [String: String] {
    [
      "exit": s.mode == .control ? "退出远控" : "退出观看", "rotate": "旋转屏幕",
      "sound": s.muted ? "开启声音" : "静音", "watch": s.mode == .control ? "仅观看" : "进入控制模式",
      "pip": "小窗模式", "files": "文件传输", "terminal": "远程终端", "tunnel": "端口映射",
      "mic": s.voiceAction, "keyboard": "键盘",
      "mouse": virtualMouse ? "隐藏虚拟鼠标" : "显示虚拟鼠标", "display": "显示", "refresh": "刷新画面",
      "pointer": trackpad ? "切换到屏幕触控" : "切换到鼠标指针", "peripherals": "外设", "security": "安全",
      "system": "系统快捷操作", "pad": shortcuts ? "隐藏屏幕按键" : "显示屏幕按键", "tools": "会话工具",
      "multi": tabletSelected ? "退出平板触控" : "平板多点触控", "auto": autoHide ? "保持工具栏展开" : "自动隐藏工具栏",
      "mapping": s.mapping.enabled ? "关闭手柄键盘映射" : "启用手柄键盘映射", "guide": "手势指南", "layout": "屏幕按键布局",
      "direction": s.mapping.screen.eight ? "切换为四枚方向键" : "切换为八向方向盘", "shortcuts": "屏幕快捷键",
      "profiles": "屏幕按键方案", "apps": "启动 Windows 应用",
    ]
  }
  var canTouch: Bool { s.supportsNativeTouch }
  var touchTitle: String {
    if inputRestricted || tabletSelected || canTouch { return "平板多点触控" }
    return s.streaming ? "平板多点触控（被控端未提供原生触控）" : "平板多点触控（需使用 Moonlight + Sunshine）"
  }
  var gestureHint: String {
    if !control { return "双指缩放，放大后可单指拖动画面。" }
    if tabletSelected {
      return nativeTouch ? "多根手指可直接操作远端应用。" : "原生触控已中断，轻点画面可退出平板触控。"
    }
    if trackpad { return "拖动窗口时，先将指针移到标题栏，轻点一下，紧接着按住第二下并滑动。" }
    return s.supportsScreenTouch ? "单指直接触控远端，滑动可滚动页面。" : "主机未提供原生触控，请更新 Windows 被控端或切换到鼠标指针。"
  }
  func available(_ id: String) -> Bool {
    if id == "multi" { return control && (tabletSelected || canTouch) }
    return control
      || ![
        "pointer", "system", "pad", "mouse", "mapping", "layout", "direction", "shortcuts",
        "profiles", "keyboard", "apps",
      ].contains(id)
  }
  private func systemButton(_ title: String, action: @escaping () -> Void) -> some View {
    Button(title) {
      guard s.ready, s.acceptsInput else { return }
      panel = false
      action()
    }
  }
  @ViewBuilder var systemActions: some View {
    if !s.ready || s.peer.platform.isEmpty {
      Text("正在获取主机信息")
    } else if android {
      systemButton("远端返回") { key(.escape) }
    } else {
      if s.peer.platform.lowercased() == "windows" {
        systemButton("打开运行窗口 · Win + R") {
          s.post(
            .with {
              $0.keyEvent.chr = 114
              $0.keyEvent.modifiers = [.meta]
              $0.keyEvent.press = true
            })
        }
      }
      systemButton("显示桌面") {
        if mac {
          key(.f11)
        } else {
          s.post(
            .with {
              $0.keyEvent.chr = 100
              $0.keyEvent.modifiers = [.meta]
              $0.keyEvent.press = true
            })
        }
      }
      systemButton("展示所有窗口") { shortcut(mac ? .upArrow : .tab, mac ? [.control] : [.meta]) }
      systemButton("任务管理器") { shortcut(.escape, [.control, .shift]) }
      systemButton("锁定远程桌面") { key(.lockScreen) }
      systemButton("发送 Ctrl+Alt+Del") { key(.ctrlAltDel) }
      systemButton("重启远程电脑") { restart = true }
      if s.peer.meetdeskShutdownSupported { systemButton("关闭远程电脑") { shutdown = true } }
    }
  }
  func openTool(_ mode: Mode) {
    panel = false
    switch mode {
    case .terminal:
      if tools.terminal == nil { tools.terminal = s.replacement(mode: .terminal) }
      visible = mode
    case .tunnel:
      let next = Session(s.account, s.device, mode, s.forceRelay)
      next.tunnel.remote = ""
      tools.tunnels.open(next)
      visible = mode
    default: child = Session(s.account, s.device, mode, s.forceRelay)
    }
  }
  func menuAction(_ id: String) -> () -> Void {
    guard id == "mic" else { return { perform(id) } }
    let command = s.voiceCommand
    return { command(); panel = false }
  }
  func selectPointerMode(trackpad enabled: Bool) {
    guard control else { return }
    if s.pointerMode == .tablet && !enabled {
      // Exiting tablet mode from the selector keeps the other settings accessible.
      s.pointerMode = .screen
      return
    }
    guard trackpad != enabled else { return }
    s.pointerMode = enabled ? .trackpad : .screen
    preferredTrackpad = enabled
    panel = false
    pointerHint = enabled ? "单指移动指针，双指滚动" : gestureHint
    UIAccessibility.post(notification: .announcement, argument: pointerHint)
  }
  func perform(_ action: String) {
    guard available(action) else { return }
    switch action {
    case "sound": s.muted.toggle()
    case "exit": exit()
    case "watch": switchRole()
    case "pip": pip.begin(s) { message = $0 }
    case "rotate":
      if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
        .first(where: { $0.session.role == .windowApplication && $0.activationState == .foregroundActive })
      {
        scene.requestGeometryUpdate(
          .iOS(
            interfaceOrientations: scene.interfaceOrientation.isLandscape
              ? .portrait : .landscapeRight)
        ) { error in message = error.localizedDescription }
      }
    case "peripherals", "security", "apps":
      optionRoot = labels[action]!
      extra = true
    case "pointer": selectPointerMode(trackpad: !trackpad)
    case "pad": shortcuts.toggle()
    case "multi":
      s.pointerMode = tabletSelected ? .screen : .tablet
    case "auto": autoHide.toggle()
    case "mapping": s.mapping.set(!s.mapping.enabled)
    case "guide":
      guidance = true
      return
    case "layout":
      shortcuts = true
      padLayout = true
    case "direction":
      s.mapping.clearScreen()
      s.mapping.screen.eight.toggle()
      s.mapping.saveScreen()
      shortcuts = true
    case "shortcuts": pickShortcuts = true
    case "profiles": padOptions = true
    case "keyboard": keyboard.toggle()
    case "mouse": virtualMouse.toggle()
    case "display":
      optionRoot = "显示"
      extra = true
    case "refresh": s.refreshPicture()
    default: if let mode = Mode(rawValue: action) { openTool(mode) }
    }
    panel = false
  }
  var barItems: [DesktopAction] {
    DesktopAction.items(
      control: control, android: android, terminal: tools.terminal != nil,
      tunnel: tools.port != nil, landscape: landscape)
  }
  func handleBarKey(_ usage: Int, _ shift: Bool, _ released: Bool) -> Bool {
    guard let focus = barFocus else { return false }
    switch usage {
    case 41, 63: barFocus = nil
    case 75, 78:
      if released, s.pendingDisplay == nil,
        let target = DesktopAction.adjacentDisplay(
          s.index, count: s.peer.displays.count, next: usage == 78)
      {
        s.selectDisplay(target)
      }
    case 40, 44, 88: activate(focus)
    case 43: barFocus = focus.move(shift ? -1 : 1, in: barItems)
    case 79, 81: barFocus = focus.move(1, in: barItems)
    case 80, 82: barFocus = focus.move(-1, in: barItems)
    default: break
    }
    barReset += 1
    return true
  }
  func activate(_ item: DesktopAction) {
    barFocus = nil
    barReset += 1
    guard barItems.contains(item) else { return }
    switch item {
    case .pointer: selectPointerMode(trackpad: !trackpad)
    case .back: key(.escape)
    case .windows: shortcut(mac ? .upArrow : .tab, mac ? [.control] : [.meta])
    case .desktop:
      if mac {
        key(.f11)
      } else {
        s.post(
          .with {
            $0.keyEvent.chr = 100
            $0.keyEvent.modifiers = [.meta]
            $0.keyEvent.press = true
          })
      }
    case .keyboard: keyboard.toggle()
    case .terminal: visible = .terminal
    case .tunnel: visible = .tunnel
    case .controls: panel = true
    }
  }
  func barItem(_ item: DesktopAction, short: Bool, inline: Bool = false) -> some View {
    let blue = item == .controls
    let mode = item == .pointer
    let name = item == .tunnel ? "device_tool_tunnel" : "toolbar_" + (mode && !trackpad ? "touch" : item.rawValue)
    let title = item.label(short: short, trackpad: trackpad, nativeTouch: nativeTouch)
    let spoken =
      item == .windows
      ? "展示所有窗口" : item.label(short: false, trackpad: trackpad, nativeTouch: nativeTouch)
    let layout = inline ? AnyLayout(HStackLayout(spacing: 3)) : AnyLayout(VStackLayout(spacing: 3))
    return Button {
      activate(item)
    } label: {
      layout {
        icon(
          name, inline ? 20 : 22,
          mode ? Color(hex: 0xb8d6ff) : blue ? .white : Color(hex: 0xd6e3f2))
        Text(title).font(.caption).lineLimit(1).minimumScaleFactor(0.7).foregroundStyle(.white)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity).tile(
        12, Color(hex: blue ? 0x305bb4 : mode ? 0x293e54 : 0x1b2838)
      )
      .overlay {
        if barFocus == item {
          RoundedRectangle(cornerRadius: 12).strokeBorder(.white, lineWidth: 2)
        }
      }
    }.accessibilityLabel(spoken).accessibilityIdentifier("desktop.toolbar." + item.rawValue)
    .accessibilityHint(mode ? (trackpad ? "切换到屏幕触控" : "切换到鼠标指针") : "")
  }
  var bar: some View {
    let items = barItems
    let count = CGFloat(items.count)
    // A stacked icon and caption need 44 points plus spacing, more for larger type.
    let stackedHeight: CGFloat = typeSize >= .xxLarge ? 52 : 48
    let inline = landscape && (windowSize.height < count * stackedHeight + 4 || typeSize.isAccessibilitySize)
    let short = inline || typeSize >= .xxLarge
      || (landscape ? windowSize.height < 320 : windowSize.width < count * 60 + 4)
    let layout = landscape ? AnyLayout(VStackLayout(spacing: inline ? 2 : 4))
      : AnyLayout(HStackLayout(spacing: 4))
    return Group {
      // Keep all actions visible down to 32 points per row plus 2-point gaps.
      if inline && windowSize.height < count * 34 + 2 {
        ScrollViewReader { proxy in
          ScrollView {
            VStack(spacing: 2) {
              ForEach(items, id: \.self) { item in
                barItem(item, short: true, inline: true).frame(height: 44).id(item)
              }
            }
          }
          .onChange(of: barFocus, initial: true) {
            if let barFocus { proxy.scrollTo(barFocus, anchor: .center) }
          }
          .onChange(of: windowSize) {
            if let barFocus { proxy.scrollTo(barFocus, anchor: .center) }
          }
        }
      } else {
        layout {
          ForEach(items, id: \.self) { item in
            barItem(item, short: short, inline: inline)
          }
        }
      }
    }
    .dynamicTypeSize(...(inline ? DynamicTypeSize.xxxLarge : .accessibility2))
    .frame(width: landscape ? 72 : nil, height: landscape ? nil : typeSize >= .xxLarge ? 64 : 52)
    .padding(.horizontal, 4).padding(.vertical, inline ? 2 : 4)
    .background(Color(hex: 0x0d1620)).buttonStyle(.plain)
  }
  func pinnedTitle(_ id: String) -> String {
    if id == "sound" { return "声音" }
    if id == "watch" && s.mode == .view { return "控制模式" }
    if id == "multi" && !tabletSelected { return touchTitle }
    return labels[id] ?? id
  }
  @ViewBuilder func shortcutLabel(_ id: String) -> some View {
    let on = id == "sound" && !s.muted
    let title = pinnedTitle(id)
    VStack(spacing: 6) {
      if mainKeys.contains(id) {
        icon(
          id == "watch" && s.mode == .view
            ? "toolbar_controls" : "session_" + (id == "sound" && s.muted ? "muted" : id), 22,
          on ? Color.white : Color.ink)
      }
      Text(title).font(.system(size: 12)).lineLimit(1).fixedSize().foregroundStyle(
        on ? Color.white : Color.ink)
    }.padding(.horizontal, 4).frame(minWidth: 60, maxWidth: .infinity, minHeight: 60).tile(8, on ? .accentMD : .page)
  }
  @ViewBuilder func menuButton(_ id: String, pinned: Bool = false) -> some View {
    Menu {
      if id == "system" {
        systemActions
      } else {
        ForEach([Mode.files, .terminal, .tunnel]) { mode in
          Button(mode == .terminal ? "远程终端" : mode.title) { openTool(mode) }
        }
      }
    } label: {
      if pinned {
        shortcutLabel(id)
      } else {
        HStack(spacing: 12) {
          icon(id == "system" ? "toolbar_keyboard" : "device_tool_more", 21, .muted)
          Text(labels[id] ?? id)
          Spacer()
        }.frame(height: 48)
      }
    }.disabled(!available(id)).opacity(available(id) ? 1 : 0.55)
  }
  @ViewBuilder var quick: some View {
    let shown = (mainKeys + pinChoices.filter { !mainKeys.contains($0) }).filter {
      pins.contains($0)
    }
    if !shown.isEmpty {
      GeometryReader { box in
        ScrollView(.horizontal, showsIndicators: false) {
          ShortcutStrip(viewport: box.size.width) {
            ForEach(shown, id: \.self) { id in
              if id == "system" || id == "tools" {
                menuButton(id, pinned: true)
              } else {
                Button(action: menuAction(id)) {
                  shortcutLabel(id)
                }
                .disabled(!available(id)).opacity(available(id) ? 1 : 0.55)
                .accessibilityLabel(id == "sound" ? (s.muted ? "声音已关闭，点按开启" : "声音已开启，点按静音") : id == "multi" ? pinnedTitle(id) : labels[id] ?? id)
                .accessibilityIdentifier("pin." + id)
              }
            }
          }
        }
      }.frame(height: 60)
    }
  }
  func choiceBar(_ items: [String], _ index: Binding<Int>) -> some View {
    HStack(spacing: 0) {
      ForEach(items.indices, id: \.self) { i in
        Button {
          index.wrappedValue = i
        } label: {
          Text(items[i]).font(
            .system(size: 14, weight: i == index.wrappedValue ? .semibold : .regular)
          ).foregroundStyle(i == index.wrappedValue ? Color.accentMD : .muted).frame(
            maxWidth: .infinity, minHeight: 42
          ).tile(10, i == index.wrappedValue ? .white : .clear)
        }.accessibilityAddTraits(i == index.wrappedValue ? .isSelected : [])
      }
    }.padding(3).tile(12, Color(hex: 0xedf2f8))
  }
  func line(_ name: String, _ asset: String? = nil, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 12) {
        if let asset { icon(asset, 21, .muted) }
        Text(name)
        Spacer()
      }.frame(minHeight: 48).contentShape(Rectangle())
    }
  }
  @ViewBuilder var method: some View {
    if !pins.contains("pad") {
      Toggle("启用屏幕按键映射", isOn: $shortcuts).frame(height: 48).disabled(!control)
    }
    if shortcuts {
      if !pins.contains("profiles") {
        line("切换操控方案 · \(s.mapping.current)") { perform("profiles") }.disabled(!control)
      }
      if !pins.contains("layout") { line("编辑当前方案") { perform("layout") }.disabled(!control) }
    }
    choiceBar(
      ["屏幕触控", "鼠标指针"],
      Binding(
        get: { tabletSelected ? -1 : trackpad ? 1 : 0 },
        set: { selectPointerMode(trackpad: $0 == 1) })).disabled(!control).opacity(control ? 1 : 0.55)
    HStack {
      Text(gestureHint).font(.system(size: 13))
        .foregroundStyle(Color.muted)
      Spacer()
      if !pins.contains("guide") {
        Button("手势指南") { guidance = true }.foregroundStyle(Color.accentMD)
      }
    }.frame(minHeight: 54)
    if !pins.contains("multi") {
      Toggle(
        touchTitle,
        isOn: Binding(
          get: { tabletSelected },
          set: { s.pointerMode = $0 ? .tablet : .screen })
      ).font(.system(size: 13)).frame(minHeight: 48).disabled(!available("multi"))
    }
    if virtualMouse && control {
      Toggle("虚拟鼠标靠左显示", isOn: $mouseLeft).frame(height: 48).accessibilityIdentifier("toggle.dock")
    }
    if !pins.contains("mouse") {
      Toggle("虚拟鼠标", isOn: $virtualMouse).frame(minHeight: 48).accessibilityIdentifier(
        "toggle.mouse").disabled(!control)
    }
    options(["mapping", "direction", "shortcuts"])
  }
  @ViewBuilder func options(_ items: [String]) -> some View {
    ForEach(items.filter { !pins.contains($0) }, id: \.self) { id in
      line(labels[id] ?? id, nil, menuAction(id)).disabled(!available(id))
        .opacity(available(id) ? 1 : 0.55)
    }
  }
  var sessionItems: [String] {
    ["display", "rotate", "pip", "sound", "watch"]
      + (controlSession ? ["peripherals", "security", "auto", "mic"] : ["exit", "auto", "guide"])
  }
  var toolItems: [String] {
    ["files", "terminal", "tunnel", "system"]
      + (s.peer.meetdeskStartMenuSupported ? ["apps"] : []) + ["tools", "exit"]
  }
  func groups(excluding pinned: [String]) -> [OperationGroup] {
    guard controlSession else { return [] }
    // The input selector remains available even if its shortcut is pinned.
    var result: [OperationGroup] = [.method]
    if sessionItems.contains(where: { !pinned.contains($0) }) { result.append(.settings) }
    if toolItems.contains(where: { !pinned.contains($0) }) { result.append(.tools) }
    return result
  }
  @ViewBuilder var toolsMenu: some View {
    ForEach(toolItems.filter { !pins.contains($0) }, id: \.self) { id in
      if id == "system" || id == "tools" {
        menuButton(id)
      } else {
        let asset = id == "exit" ? "session_exit" : id == "apps" ? "toolbar_windows" : "device_tool_" + id
        line(labels[id] ?? id, asset, menuAction(id)).disabled(!available(id))
          .opacity(available(id) ? 1 : 0.55)
      }
    }
  }
  var optionsPanel: some View {
    let groups = groups(excluding: pins)
    let index = groups.firstIndex { $0.rawValue == tab } ?? 0
    let size = OperationGroup.panelSize(in: windowSize)
    return VStack(spacing: 5) {
      HStack {
        Text("操作").font(.system(size: 22, weight: .bold))
        if s.hostControls.curtain {
          Text(s.hostControls.privacy ? "防窥已开启" : "防窥已关闭").font(.caption)
        }
        Spacer()
        if control && s.image != nil {
          Menu("外屏") {
            Button("全屏触控板") { beginOutput(false) }
            Button("全屏键盘") { beginOutput(true) }
          }.foregroundStyle(Color.accentMD)
        }
        Button("编辑快捷栏") {
          pinEditor = true
        }.foregroundStyle(Color.accentMD)
      }.frame(height: 43).padding(.trailing, 12)
      if inputRestricted {
        Text("仅观看 · 对方已关闭远程输入").font(.system(size: 14))
          .foregroundStyle(Color(hex: 0x364c68)).padding(.horizontal, 12).padding(.vertical, 6)
          .frame(maxWidth: .infinity, alignment: .leading).tile(8, Color(hex: 0xeef3fa))
      }
      quick
      if !groups.isEmpty {
        choiceBar(groups.map(\.title), Binding(
          get: { index },
          set: { if groups.indices.contains($0) { tab = groups[$0].rawValue } }))
      }
      ScrollView {
        VStack(spacing: 0) {
          switch groups.isEmpty ? .settings : groups[index] {
          case .method: method
          case .settings: options(sessionItems)
          case .tools: toolsMenu
          }
        }.padding(.horizontal, 12)
      }.id(tab)
    }.toggleStyle(AndroidSwitch()).font(.system(size: 15)).foregroundStyle(Color(hex: 0x17283c))
      .padding(.horizontal, 12).padding(.top, 6).frame(
        maxWidth: size.width, maxHeight: size.height
      ).background(alignment: .bottom) {
        Color.white.frame(height: 40).ignoresSafeArea(edges: .bottom)
      }.background(
        .white,
        in: UnevenRoundedRectangle(
          topLeadingRadius: 16, bottomLeadingRadius: landscape ? 16 : 0,
          topTrailingRadius: landscape ? 0 : 16)
      ).buttonStyle(.plain).tint(.accentMD)
  }
  var displaySwitcher: some View {
    let displays = s.peer.displays
    let count = displays.count
    let current = s.index
    let label = s.pendingDisplay.map { "\(current+1)→\($0+1)" } ?? "\(current+1)/\(count)"
    func perform(_ action: DisplayGesture) {
      barReset += 1
      guard current == s.index, displays == s.peer.displays else { return }
      if action == .choose {
        optionRoot = "显示屏"
        extra = true
      } else if let target = DesktopAction.adjacentDisplay(current, count: count, next: action == .next) {
        s.selectDisplay(target)
      }
    }
    return Text(label).font(.system(size: 13)).foregroundStyle(.white)
      .frame(minWidth: 48, minHeight: 58).tile(8, Color(hex: 0x293441).opacity(0.74))
      .contentShape(Rectangle())
      .gesture(DragGesture(minimumDistance: 0).onEnded { value in
        if let action = DisplayGesture.resolve(value.translation) { perform(action) }
      })
      .accessibilityIdentifier("desktop.displays")
      .accessibilityAddTraits(.isButton)
      .accessibilityLabel(
        s.pendingDisplay.map { "正在从显示屏 \(current+1) 切换到 \($0+1)" }
          ?? "显示屏 \(current+1)，共 \(count) 个")
      .accessibilityHint("轻点选择显示屏，上下滑动或按 PgUp / PgDn 切屏")
      .accessibilityAction { perform(.choose) }
      .accessibilityAdjustableAction { direction in
        switch direction {
        case .increment: perform(.next)
        case .decrement: perform(.previous)
        @unknown default: break
        }
      }
      // Replacing or reordering screens during a swipe invalidates that gesture.
      .id(displays).id(current)
  }
  var overlayButtons: some View {
    ZStack {
      if virtualMouse && control && !padLayout {
        VirtualMouse(session: s).padding(.horizontal, 6).frame(
          maxWidth: .infinity, alignment: mouseLeft ? .leading : .trailing)
      }
      if shortcuts && control {
        ScreenPad(pad: s.mapping, editing: $padLayout)
      }
      if !hiddenBar && !s.inPip && s.peer.displays.count > 1
        && s.peer.displays.indices.contains(s.index)
      {
        HStack {
          displaySwitcher
          Spacer()
        }
      }
      if !s.displayNotice.isEmpty {
        Text(s.displayNotice).foregroundStyle(.white).padding(12).tile(10, .black.opacity(0.8))
          .allowsHitTesting(false)
          .task(id: s.displayNotice) {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            s.displayNotice = ""
          }
      }
    }
  }
  var screen: some View {
    GeometryReader { geo in
      if let image = s.image {
        canvas(image, geo.size)
      } else {
        DesktopConnecting(session: s, cancel: exit)
      }
    }.background(.black).overlay(alignment: .top) {
      VideoReadout(session: s, detailed: false)
        .font(.system(size: 12)).lineLimit(1).minimumScaleFactor(0.65).foregroundStyle(.white)
        .padding(6).background(.black.opacity(0.32)).allowsHitTesting(false)
    }.overlay(alignment: .bottomLeading) {
      if viewport.zoom > 1 && !s.inPip {
        Button("\(Int((viewport.zoom*100).rounded()))% · 适应屏幕") {
          if let surface = s.surface { surface.fitDesktop() } else { viewport = Viewport() }
        }
          .font(.system(size: 14)).foregroundStyle(.white).padding(.horizontal, 16).frame(
            height: 48
          ).tile(24, Color(hex: 0x34414f).opacity(0.9)).padding(8)
          .accessibilityIdentifier("remote.fit")
      }
    }.overlay { overlayButtons }
      .overlay(alignment: .bottom) {
        if s.showsDesktopUnlock && !keyboard && !panel && !extra && !padLayout && visible == nil {
          DesktopUnlockButton(session: s) {
            optionRoot = "自动解锁"
            extra = true
          }
          .padding(.horizontal, 16)
          .padding(.bottom, viewport.zoom > 1 || hiddenBar || showCancelText ? 76 : 24)
        }
      }
      .overlay(alignment: .bottom) {
        if !pointerHint.isEmpty && control && !panel && !s.inPip {
          let bottomActions = viewport.zoom > 1 || hiddenBar || showCancelText
          Text(pointerHint).font(.subheadline).foregroundStyle(.white)
            .padding(12).tile(10, .black.opacity(0.8))
            .allowsHitTesting(false).accessibilityIdentifier("desktop.pointer.hint")
            .padding(.bottom, bottomActions ? 68 : 16)
            .task(id: pointerHint) {
              do { try await Task.sleep(for: .seconds(2)) } catch { return }
              pointerHint = ""
            }
        }
      }
      .overlay(alignment: .bottomTrailing) {
        if showCancelText && s.sendingText {
          Button("停止发送文字") { s.cancelText() }.font(.system(size: 14, weight: .medium))
            .foregroundStyle(.white).padding(.horizontal, 16).frame(height: 48)
            .tile(24, Color(hex: 0x34414f).opacity(0.92)).padding(8)
            .accessibilityHint("按 Esc 或点击远端画面也可停止发送")
        }
      }
      .task(id: s.sendingText) {
        showCancelText = false
        if s.sendingText {
          try? await Task.sleep(for: .milliseconds(250))
          if !Task.isCancelled { showCancelText = true }
        }
      }
      .overlay(alignment: .bottomTrailing) {
        if hiddenBar && !s.inPip && !showCancelText {
          Button {
            hiddenBar = false
            barReset += 1
          } label: {
            Text("工具栏").font(.system(size: 15, weight: .medium)).foregroundStyle(Color.accentMD)
              .frame(width: 78, height: 48).tile(10)
          }
        }
      }
  }
  var display: some View {
    let layout =
      landscape ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
    return layout {
      screen
      if !hiddenBar && !s.inPip { bar }
    }
  }
  var body: some View {
    VStack(spacing: 0) {
      if presenting { phoneControls } else { display }
      if inputRestricted && !panel { Text("仅观看 · 对方已关闭远程输入").font(.caption) }
    }.onGeometryChange(for: CGSize.self) {
      $0.size
    } action: {
      windowSize = $0
    }
    .allowsHitTesting(visible == nil)
    .accessibilityHidden(panel || visible != nil || keyboard || extra || pickShortcuts)
    .background(
      Color.black.ignoresSafeArea()
    )
    .preferredColorScheme(.dark).statusBarHidden().persistentSystemOverlays(.hidden)
    .overlay {
      if keyboard && controlSession && !s.inPip && (control || keyboardDraft.composing) {
        ScreenKeyboard(session: s, close: { keyboard = false }, draft: $keyboardDraft)
      }
    }
    .background(VideoAnchor(pip: pip).allowsHitTesting(false))
    .overlay {
      if panel {
        ZStack(alignment: landscape ? .trailing : .bottom) {
          Color.black.opacity(0.55).ignoresSafeArea().onTapGesture { panel = false }
          optionsPanel.environment(\.colorScheme, .light)
        }
      }
    }
    .onAppear { pins = pinStore.stringArray(forKey: pinKey) ?? mainKeys }
    .onDisappear { endOutput(); pip.end() }
    .onChange(of: s.acceptsInput && !s.closed && !s.inPip) {
      if !s.acceptsInput || s.closed || s.inPip { endOutput() }
    }
    .alert("未检测到独立外屏", isPresented: $noDisplay) {
      Button("知道了", role: .cancel) {}
    } message: {
      Text("请先连接支持独立显示的 AirPlay 或有线外屏。仅支持镜像的设备无法分开显示画面和控制区。")
    }
    .onChange(of: s.canSendDesktopPower(shutdown: false)) {
      if !s.canSendDesktopPower(shutdown: false) { restart = false }
    }
    .onChange(of: s.canSendDesktopPower(shutdown: true)) {
      if !s.canSendDesktopPower(shutdown: true) { shutdown = false }
    }
    .onChange(of: control) {
      barFocus = nil
      if !control {
        pointerHint = ""
        if !keyboardDraft.composing { keyboard = false }
        padLayout = false
        padOptions = false
        pickShortcuts = false
        if s.inPip { panel = false }
      }
    }
    .background {
      if panel && !pinEditor {
        Button("返回远控画面") { panel = false }.keyboardShortcut(.cancelAction).opacity(0)
          .accessibilityHidden(true)
      }
    }
    .onChange(of: panel) {
      barFocus = nil
      barReset += 1
      if panel {
        pointerHint = ""
        s.mapping.clearScreen()
      }
    }
    .onChange(of: extra) {
      barFocus = nil
      barReset += 1
    }
    .onChange(of: s.voiceStatus) {
      if !extra && !s.closed { s.hostControls.notice = s.voiceStatus }
    }
    .onChange(of: s.inPip) {
      if s.inPip {
        keyboard = false
        keyboardDraft = RemoteTextDraft()
      }
      barFocus = nil
      barReset += 1
    }
    .task(id: barTimer) {
      guard let generation = barTimer else { return }
      var delay = RemoteInput.Surface.toolbarTimeout
      while delay > .zero {
        do { try await Task.sleep(for: delay) } catch { return }
        guard !Task.isCancelled, barTimer == generation else { return }
        delay = s.surface?.remainingToolbarDelay() ?? .zero
      }
      hiddenBar = true
    }
    .accessibilityHidden(pinEditor)
    .overlay {
      if pinEditor {
        ChoiceDialog(
          title: "编辑快捷栏", items: pinChoices, labels: labels, initial: Set(pins),
          save: { selected in
            pins = savePins(selected)
          }, dismiss: { pinEditor = false })
      }
    }
    .overlay {
      if pickShortcuts {
        ChoiceDialog(
          title: "屏幕快捷键", items: PadProfile.shortcuts, initial: s.mapping.screen.selected,
          save: { selected in
            s.mapping.clearScreen()
            s.mapping.screen.selected = selected
            s.mapping.saveScreen()
            shortcuts = true
          }, dismiss: { pickShortcuts = false })
      }
    }
    .overlay {
      if padOptions {
        GamepadSettings(
          pad: s.mapping, profilesOnly: true, dismiss: { padOptions = false },
          applied: { shortcuts = true })
      }
    }
    .alert("手势指南", isPresented: $guidance) {
      Button("关闭") {}
    } message: {
      Text(gestureGuide)
    }
    .alert(
      "会话提示", isPresented: Binding(get: { !message.isEmpty }, set: { if !$0 { message = "" } })
    ) {
      Button("关闭") { message = "" }
    } message: {
      Text(message)
    }
    .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in
      s.refreshControllers()
    }
    .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in
      s.refreshControllers()
    }
    .overlay {
      if extra {
        DesktopOptions(
          s: s, root: optionRoot, toggleRelay: toggleRelay, close: { extra = false },
          returnToPanel: {
            extra = false
            if ["显示", "外设", "安全"].contains(optionRoot) && !s.inPip && !s.closed { panel = true }
          },
          microphonePinned: microphonePinned)
      }
    }
    .overlay(alignment: .top) {
      if !s.hostControls.notice.isEmpty && !s.inPip {
        Text(s.hostControls.notice).foregroundStyle(.white).padding(12).tile(
          10, .black.opacity(0.8)
        ).padding()
          .allowsHitTesting(false)
          .task(id: s.hostControls.notice) {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            s.hostControls.notice = ""
          }
      }
    }
    .alert(
      "会话设置",
      isPresented: Binding(
        get: { !s.hostControls.error.isEmpty }, set: { if !$0 { s.hostControls.error = "" } })
    ) {
      Button("确定", role: .cancel) {}
    } message: {
      Text(s.hostControls.error)
    }
    .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in
      s.pasteChanged()
    }
    .onChange(of: visible) { _, mode in
      if mode == nil {
        UIApplication.shared.sendAction(
          #selector(UIResponder.resignFirstResponder),
          to: nil, from: nil, for: nil)
      }
    }
    .onChange(of: visible == .terminal || child?.mode == .files, initial: true) { _, covered in
      s.coverVideo(covered)
    }
    .sheet(item: $child) { tool in SessionView(session: tool) }
    .alert("重启远程电脑？", isPresented: $restart) {
      Button("重启", role: .destructive) { s.post(.with { $0.misc.restartRemoteDevice = true }) }
      Button("取消", role: .cancel) {}
    } message: {
      Text("远程电脑将重新启动，当前会话会断开。请先保存远端工作。")
    }
    .alert("关闭远程电脑？", isPresented: $shutdown) {
      Button("关机", role: .destructive) { s.post(.with { $0.misc.meetdeskShutdown = true }) }
      Button("取消", role: .cancel) {}
    } message: {
      Text("远程电脑将关机，当前会话会断开。请先保存远端工作。")
    }
  }
}

private func fileAmount(_ bytes: UInt64) -> String {
  if bytes < 1000 { return "\(bytes) B" }
  return ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

private struct FileRecordPage<Content: View>: View {
  let files: Files
  let title: String
  var compact = false
  @ViewBuilder var content: () -> Content
  @Environment(\.verticalSizeClass) private var vertical
  var body: some View {
    HStack(alignment: .top, spacing: 8) {
      if compact { Back() }
      VStack(alignment: .leading, spacing: 6) {
        if !compact {
          HStack {
            Back()
            Text(vertical == .compact ? title : "文件传输").font(.system(size: 22, weight: .bold))
            Spacer()
            Text(files.owner?.device.name ?? "").font(.system(size: 15)).lineLimit(1)
          }
          if vertical != .compact {
            if let route = files.owner?.route, !route.isEmpty { Text(route).font(.system(size: 14)) }
            Text(title).font(.system(size: 20)).padding(.top, 8).padding(.bottom, 12)
          }
        }
        content()
      }.frame(maxWidth: .infinity, alignment: .leading)
    }.padding(.horizontal, 16).padding(.vertical, 10).pageStyle()
  }
}

struct DownloadReview: View {
  var sort: FileOrder { files.browser.current.order }
  @Bindable var files: Files
  var single: Hbb_FileEntry?
  @State var review: DownloadReviewState

  init(files: Files, single: Hbb_FileEntry? = nil, query: String = "",
    review: DownloadReviewState? = nil, localName: String = "", started: @escaping () -> Void) {
    self.files = files
    self.single = single
    let state = review ?? DownloadReviewState()
    if review == nil { state.query = query }
    _review = State(initialValue: state)
    _localName = State(initialValue: localName)
    self.started = started
  }
  @FocusState private var filtering: Bool
  @Environment(\.verticalSizeClass) private var vertical
  // A hardware keyboard keeps the filter focused without covering the actions.
  @State private var shortViewport = false
  private var compact: Bool { vertical == .compact && shortViewport && filtering }
  @State var localName = ""
  @State private var choosing = false
  @State private var error = ""
  var started: () -> Void
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    FileRecordPage(files: files, title: single == nil ? "选择要下载的文件" : "另存为",
      compact: vertical == .compact) {
      if !compact {
        Text("电脑目录  " + files.directory.path).font(.system(size: 14)).foregroundStyle(Color.muted)
          .lineLimit(1).truncationMode(.middle)
      }
      if let single {
        if !compact { Text(single.name + " · " + fileAmount(single.size)).lineLimit(2) }
        let layout = compact ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 6))
        layout {
          VStack(alignment: .leading, spacing: 2) {
            TextField("文件名", text: $localName).mdField().autocorrectionDisabled()
              .textInputAutocapitalization(.never).focused($filtering).submitLabel(.done)
              .onSubmit { filtering = false }
            if let problem = Files.nameError(localName, windows: false) {
              Text(problem).font(.footnote).foregroundStyle(.red)
            }
          }
          if !compact { Spacer() }
          Button {
            filtering = false
            choosing = true
          } label: {
            Text("选择保存目录").mdButton(true)
          }
          .frame(width: compact ? 152 : nil)
          .disabled(Files.nameError(localName, windows: false) != nil)
        }
      } else {
        choices
      }
      if !error.isEmpty { Text(error).font(.footnote).foregroundStyle(.red) }
    }
    .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
      do {
        let url = try result.get()
        let target = DownloadTarget(folder: url, rename: single == nil ? nil : localName)
        start(target)
      } catch {
        if let message = Files.pickerError(error, folder: true) { self.error = message }
      }
    }
    .onGeometryChange(for: Bool.self) { $0.size.height < 290 } action: { shortViewport = $0 }
    .interactiveDismissDisabled(choosing)
    .onAppear { if single == nil { files.activeReview = review } }
  }
  var choices: some View {
    let list = DownloadSelection(
      entries: sort.sorted(files.directory.entries), selected: files.selected, query: review.query,
      selectedOnly: false)
    return VStack(spacing: 8) {
      if !compact {
        HStack {
          Button {
            filtering = false
            review.selectedOnly.toggle()
          } label: {
            Label("只看已选", systemImage: review.selectedOnly ? "checkmark.square.fill" : "square")
          }.disabled(list.checked.isEmpty)
            .accessibilityAddTraits(review.selectedOnly ? .isSelected : [])
          Spacer()
          if !review.selectedOnly {
            Button(list.actionTitle) { files.selected = list.toggleVisible() }.foregroundStyle(
              Color.accentMD
            )
            .disabled(list.visible.isEmpty)
          }
        }.frame(minHeight: 44)
      }
      GeometryReader { geo in
        let layout = compact ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 6))
        // Preserve the filtered viewport (including its height) under the review list.
        ZStack {
          layout {
            HStack {
              if review.selectedOnly {
                // Preserve the list height without leaving a hidden native text field in focus.
                Color.clear.frame(height: 52)
              } else {
                TextField("按文件名筛选", text: $review.query).mdField().autocorrectionDisabled()
                  .textInputAutocapitalization(.never).focused($filtering).submitLabel(.done)
                  .onSubmit { filtering = false }
                if !review.query.isEmpty {
                  Button("清除") { review.query = ""; filtering = true }.foregroundStyle(Color.accentMD)
                }
              }
            }.frame(width: compact ? geo.size.width / 3 : nil)
            rows(list.visible, top: $review.top)
          }.opacity(review.selectedOnly ? 0 : 1)
            .allowsHitTesting(!review.selectedOnly).accessibilityHidden(review.selectedOnly)
          if review.selectedOnly { rows(list.checked, top: $review.checkedTop) }
        }
      }
      if !compact {
        Text("已选 \(list.checked.count) 项 · \(fileAmount(list.bytes))   保存到 Downloads")
          .font(.system(size: 14)).foregroundStyle(Color.muted)
        HStack(spacing: 4) {
          Button {
            choosing = true
          } label: {
            Text("选择保存目录").mdButton()
          }
          Button {
            start(nil)
          } label: {
            Text("下载到手机").mdButton()
          }
        }.disabled(list.checked.isEmpty).opacity(list.checked.isEmpty ? 0.45 : 1)
      }
    }
  }
  private func rows(_ entries: [Hbb_FileEntry], top: Binding<RemoteFileID?>) -> some View {
    let restore = top.wrappedValue
    return ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 1) {
          ForEach(entries, id: \.fileID) { entry in
            Button {
              if !files.selected.insert(entry.fileID).inserted { files.selected.remove(entry.fileID) }
              if files.selected.isEmpty { review.selectedOnly = false }
            } label: {
              HStack {
                Image(
                  systemName: files.selected.contains(entry.fileID)
                    ? "checkmark.square.fill" : "square"
                )
                .foregroundStyle(Color.accentMD)
                Text(entry.name).lineLimit(2).truncationMode(.middle)
                Spacer()
                Text(fileAmount(entry.size)).font(.footnote).foregroundStyle(Color.muted)
              }.padding(.horizontal, 10).frame(minHeight: 54).contentShape(Rectangle())
            }.accessibilityAddTraits(files.selected.contains(entry.fileID) ? .isSelected : [])
              .id(entry.fileID)
              .onGeometryChange(for: CGRect?.self) { geometry in
                let frame = geometry.frame(in: .scrollView)
                return frame.height > 0 && frame.minY <= 0.5 && frame.maxY > -0.5 ? frame : nil
              } action: { first in
                if first != nil { top.wrappedValue = entry.fileID }
              }
          }
        }
      }
      .onAppear {
        if let restore, entries.contains(where: { $0.fileID == restore }) {
          proxy.scrollTo(restore, anchor: .top)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity).scrollDismissesKeyboard(.interactively).overlay {
        if entries.isEmpty { Text("没有匹配的文件") }
      }
      .onChange(of: RemoteFileID(review.query)) {
        if let first = entries.first { proxy.scrollTo(first.fileID, anchor: .top) }
      }
    }
  }
  func start(_ target: DownloadTarget?) {
    guard !files.occupied, files.pendingCount == 0, files.owner?.ready == true else {
      error = "当前无法开始传输"
      return
    }
    let entries =
      single.map { [$0] }
      ?? DownloadSelection(
        entries: sort.sorted(files.directory.entries), selected: files.selected, query: "", selectedOnly: false
      ).checked
    guard !entries.isEmpty else {
      error = "所选文件已不可用"
      return
    }
    files.enqueueDownloads(entries, to: target)
    files.selected = []
    started()
    dismiss()
  }
}

private struct ReceivedActions: View {
  let record: TransferRecord
  @Binding var preview: URL?
  @State private var url: URL?
  @State private var scoped = false
  @State private var unavailable = false
  var body: some View {
    HStack {
      if let url {
        Button("打开文件") { preview = url }
        ShareLink(item: url)
      } else if unavailable {
        Text("无法读取文件，请检查文件是否已移动或删除").font(.footnote)
      }
    }.buttonStyle(.borderless)
      .onAppear {
        guard url == nil else { return }
        if let target = record.url {
          scoped = target.startAccessingSecurityScopedResource()
          if FileManager.default.fileExists(atPath: target.path) {
            url = target
          } else if scoped {
            target.stopAccessingSecurityScopedResource()
            scoped = false
          }
        }
        unavailable = url == nil
      }.onDisappear {
        if scoped {
          url?.stopAccessingSecurityScopedResource()
          scoped = false
        }
        url = nil
      }
  }
}

struct HistoryView: View {
  let files: Files
  let upload: Bool?
  let fromQueue: Bool
  let restored: HistoryPosition?
  @State private var preview: URL?
  @State private var query: String
  typealias ScrollTracker = HistoryTracker
  @State private var tracker: ScrollTracker
  @State private var shortViewport = false
  @FocusState private var filtering: Bool
  @Environment(\.verticalSizeClass) private var vertical
  @Environment(\.dismiss) private var dismiss

  init(files: Files, upload: Bool? = nil, fromQueue: Bool = false, restored: HistoryPosition? = nil,
    tracker: ScrollTracker = ScrollTracker()) {
    _tracker = State(initialValue: tracker)
    self.files = files
    self.upload = upload
    self.fromQueue = fromQueue
    self.restored = restored
    _query = State(initialValue: restored?.query ?? "")
  }

  var search: some View {
    HStack {
      Image(systemName: "magnifyingglass")
      TextField("按文件名或路径筛选", text: $query).autocorrectionDisabled()
        .textInputAutocapitalization(.never).focused($filtering).submitLabel(.done)
        .onSubmit { filtering = false }
      if !query.isEmpty { Button("清除") { query = "" }.foregroundStyle(Color.accentMD) }
    }.padding(.horizontal, 12).frame(height: 48).tile(10)
  }

  func row(_ item: TransferRecord) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Label(item.name, systemImage: item.upload ? "arrow.up.doc" : "arrow.down.doc").font(.headline)
      Text(fileAmount(item.size) + " · " + item.date.formatted()).font(.caption).foregroundStyle(.secondary)
      if !item.location.isEmpty {
        Text((item.upload ? "电脑目录 · " : "保存位置 · ") + item.location).lineLimit(1)
          .truncationMode(.middle)
      }
      if item.upload {
        if item.path.isEmpty {
          Text("此记录未保存文件位置").font(.footnote)
        } else {
          Button("定位文件") {
            var position = tracker.position
            position.upload = upload
            position.fromQueue = fromQueue
            position.query = query
            if position.top == nil { position.top = item.id }
            if files.locate(item, position: position) { dismiss() }
          }.foregroundStyle(Color.accentMD).disabled(!files.canLocate)
        }
      } else {
        ReceivedActions(record: item, preview: $preview)
      }
    }.padding(12).frame(maxWidth: .infinity, alignment: .leading).tile(12)
      .padding(.bottom, 8)
      .onGeometryChange(for: CGRect?.self) { geometry in
        let frame = geometry.frame(in: .scrollView)
        return frame.minY <= 0.5 && frame.maxY > 0.5 ? frame : nil
      } action: { frame in
        if let frame {
          tracker.position.top = item.id
          tracker.position.clipped = max(0, -frame.minY)
          tracker.position.height = frame.height
        }
      }
  }

  var body: some View {
    let all = files.history.filter { upload == nil || $0.upload == upload }
    let term = RemoteSearch.path(query)
    let matches = all.filter { $0.matches(term) }
    let compact = filtering && shortViewport && vertical == .compact
    let title = upload.map { $0 ? "已发送" : "已接收" } ?? "传输记录"
    return FileRecordPage(files: files, title: title, compact: compact) {
      GeometryReader { geo in
        let layout = compact ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 6))
        layout {
          if !all.isEmpty || !query.isEmpty {
            search.frame(width: compact ? geo.size.width / 3 : nil)
          }
          GeometryReader { viewport in
            ScrollViewReader { proxy in
              ScrollView {
                LazyVStack(spacing: 0) {
                  ForEach(matches) { item in row(item).id(item.id) }
                }
              }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .scrollDismissesKeyboard(.interactively)
                .overlay {
                  if matches.isEmpty {
                    Text(all.isEmpty ? "暂无传输记录" : "没有匹配的传输记录").foregroundStyle(Color.muted)
                  }
                }
                .onAppear {
                  guard !tracker.applied else { return }
                  tracker.applied = true
                  if let restored, let id = restored.top, matches.contains(where: { $0.id == id }) {
                    proxy.scrollTo(id, anchor: restored.anchor(viewHeight: viewport.size.height))
                  }
                }
                .onChange(of: Data(query.utf8)) {
                  tracker.position = HistoryPosition(upload: upload, fromQueue: fromQueue, query: query)
                  if let first = matches.first { proxy.scrollTo(first.id, anchor: .top) }
                }
            }
          }
        }
      }
      .quickLookPreview($preview)
    }
    .onGeometryChange(for: Bool.self) { $0.size.height < 220 } action: { shortViewport = $0 }
    .onAppear {
      tracker.position.upload = upload
      tracker.position.fromQueue = fromQueue
      tracker.position.query = query
      files.activeHistory = tracker
    }
    .onDisappear {
      if files.activeHistory === tracker { files.activeHistory = nil }
    }
  }
}

final class PickedMedia: Transferable {
  let url: URL

  init(copying source: URL) throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    url = folder.appending(path: source.lastPathComponent)
    do {
      try FileManager.default.copyItem(at: source, to: url)
    } catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
  }

  deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(importedContentType: .data) { file in
      try PickedMedia(copying: file.file)
    }
  }
}

private struct SaveReceivedFile: View {
  let files: Files
  let job: Int32
  @State private var choosing = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(files.saveName).lineLimit(1).truncationMode(.middle)
      if files.saving {
        ProgressView("正在保存")
      } else {
        HStack {
          Button { choosing = true } label: { Text("选择保存位置").mdButton(true) }
          Button { files.discardPending(job: job) } label: { Text("取消保存").mdButton() }
        }
      }
    }
    .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
      files.finishSavePicker(result, job: job)
    }
  }
}

struct FileRecovery: View {
  let files: Files
  let reason: String
  let retry: (Files.Retry, String?) -> Void

  var body: some View {
    let groups = files.recoveryGroups
    VStack(alignment: .leading, spacing: 12) {
      Text("文件连接已断开 · " + reason).font(.system(size: 16, weight: .medium))
      if files.needsSaveLocation {
        Text(files.notice).font(.footnote)
        SaveReceivedFile(files: files, job: files.job).id(files.job)
      }
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 16) {
          ForEach(Array(files.interruptedSummary.enumerated()), id: \.offset) { _, line in
            Text(line).textSelection(.enabled)
          }
          ForEach(Array((files.needsSaveLocation ? [] : groups).enumerated()), id: \.offset) { _, group in
            if !group.downloads.isEmpty {
              if groups.count > 1 { Text("下载目录 · " + group.path).font(.footnote) }
              Button {
                retry(.downloads, group.path)
              } label: {
                Text("重选未完成下载 · \(group.downloads.count) 项").mdButton()
              }
            }
            if group.uploadCount > 0 {
              Text("电脑接收目录 · " + group.path)
              Button {
                retry(.uploads, group.path)
              } label: {
                Text("重试未完成上传 · \(group.uploadCount) 项").mdButton()
              }
            }
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
      Button {
        retry(.browse, nil)
      } label: {
        Text("重新连接").mdButton(true)
      }.disabled(files.needsSaveLocation)
    }.font(.system(size: 16)).padding(16).background(Color.page).buttonStyle(.plain)
  }
}

extension View {
  @MainActor fileprivate func overwritePrompt(_ files: Files, enabled: Bool) -> some View {
    let job = files.job
    let offset = files.offset
    let name = files.filename
    return self.alert(
      offset > 0 ? "继续发送" : "覆盖远端同名文件？",
      isPresented: Binding(
        get: { enabled && !files.paused && files.overwrite },
        set: { if enabled && !files.paused && files.job == job { files.overwrite = $0 } })
    ) {
      if offset > 0 {
        Button("继续发送") { if files.job == job { files.confirm(offset) } }
      }
      Button(offset > 0 ? "从头发送" : "覆盖", role: .destructive) {
        if files.job == job { files.confirm() }
      }
      Button("取消", role: .cancel) { files.skipUpload(job: job) }
    } message: {
      if offset > 0 {
        Text("主机已收到 \(offset) / \(files.size) 字节。继续发送 \(name)？完成后将覆盖目标目录中已有的同名文件。")
      } else {
        Text("远端已存在 \(name)，覆盖此文件？")
      }
    }
  }
}

struct TransferQueue: View {
  let files: Files
  @State var cancel = false
  @State var history = false
  @State var sent = false
  @State var restored: HistoryPosition? = nil
  var pausedDownload: Bool { files.paused && !files.busy && !files.downloads.isEmpty }
  var current: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(files.filename).font(.system(size: 17)).foregroundStyle(Color.ink).lineLimit(1)
        .truncationMode(.middle)
      let state = files.transferState
      if let ratio = files.transferRatio, let percent = files.transferPercent {
        ProgressView(value: ratio)
        Text(
          "\(state) · \(fileAmount(files.progress)) / \(fileAmount(files.size)) · \(percent)%"
        )
      } else {
        if !files.paused { ProgressView() }
        Text("\(state) · \(fileAmount(files.progress))")
      }
      if pausedDownload {
        Text(files.resumableProgress ? "继续时核对文件并续传" : "继续时重新传输此文件")
      }
      if files.resumableProgress {
        Text(files.upload ? "断线后，在同一远端目录重新选择原文件，可从主机保留的位置继续发送。" : "断线后，重新连接此设备并下载同一文件可继续传输。")
          .font(.footnote).foregroundStyle(.secondary)
      }
    }.font(.system(size: 14)).foregroundStyle(Color.muted).frame(
      maxWidth: .infinity, alignment: .leading
    ).padding(.horizontal, 16).padding(.vertical, 12).tile(12)
  }
  var queueRows: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 16) {
        if files.needsSaveLocation {
          Text(files.notice).font(.footnote)
          SaveReceivedFile(files: files, job: files.job).id(files.job)
        } else if files.busy || pausedDownload { current } else if files.paused { Text("队列已暂停") }
        ForEach(Array(files.downloads.dropFirst(pausedDownload ? 1 : 0).enumerated()), id: \.offset)
        {
          _, entry in
          Text("等待接收 · " + entry.name)
        }
        ForEach(Array(files.uploads.enumerated()), id: \.offset) { _, url in
          Text("等待发送 · " + url.lastPathComponent)
        }
        ForEach(files.mediaQueue) { item in
          if files.loadingMedia && files.mediaQueue.first?.id == item.id {
            ProgressView("正在读取所选文件… · " + item.name)
          } else {
            Text("等待发送 · " + item.name)
          }
        }
        if files.batchTotal > 0 {
          let complete = files.pendingCount == 0 && files.batchSaved == files.batchTotal
          Text((complete ? "下载完成 · " : "") + files.batchSummary)
        }
        if files.receivedCount > files.batchSaved { Text("本次已接收 \(files.receivedCount) 项") }
        if files.sentCount > 0 { Text("本次已发送 \(files.sentCount) 项") }
        if !files.failures.isEmpty {
          Group {
            Text("本次连接失败的文件 · \(files.failures.count)")
            ForEach(files.failures) { item in
              Button {
                files.retryFailed(item)
              } label: {
                VStack(alignment: .leading) {
                  Text(item.source.retryTitle + " · " + item.source.name)
                  Text(item.path).lineLimit(1).truncationMode(.middle)
                  Text(item.reason).font(.footnote).foregroundStyle(.secondary)
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading).tile(10)
                .foregroundStyle(Color.accentMD)
              }.disabled(files.pendingCount > 0 || files.occupied)
            }
          }
        } else if files.pendingCount == 0 && files.sentCount == 0 && files.receivedCount == 0 {
          Text("暂无进行中的传输")
        }
      }.font(.system(size: 16))
    }
  }
  var body: some View {
    FileRecordPage(files: files, title: "传输队列") {
      queueRows
      if files.pendingCount == 0 {
        HStack {
          ForEach([true, false], id: \.self) { upload in
            if files.history.contains(where: { $0.upload == upload }) {
              Button {
                sent = upload
                history = true
              } label: {
                Text(upload ? "查看已发送文件" : "查看已接收文件").mdButton()
              }
            }
          }
        }
      }
      if files.pendingCount > 0 && !files.saving && !files.needsSaveLocation {
        HStack {
          Button {
            files.pauseQueue()
          } label: {
            Text(files.paused ? "全部继续" : "全部暂停").mdButton()
          }
          Button {
            cancel = true
          } label: {
            Text("全部取消").mdButton()
          }
        }
      }
    }
    .sheet(isPresented: $history, onDismiss: { restored = nil }) {
      HistoryView(files: files, upload: sent, fromQueue: true, restored: restored)
    }
    .overwritePrompt(files, enabled: true)
    .alert("取消当前文件及队列中所有待传文件？", isPresented: $cancel) {
      Button("全部取消", role: .destructive) { files.cancel() }
      Button("返回", role: .cancel) {}
    }
  }
}

struct AndroidSwitch: ToggleStyle {
  @Environment(\.isEnabled) var enabled
  func makeBody(configuration: Configuration) -> some View {
    Button {
      configuration.isOn.toggle()
    } label: {
      HStack {
        // Plain buttons already dim disabled content. Keep the switch visible
        // and dim only the label further, as on the Android operations panel.
        configuration.label.opacity(enabled ? 1 : 0.65)
        Spacer()
        Capsule().fill(
          configuration.isOn ? Color.accentMD.opacity(0.42) : Color.black.opacity(enabled ? 0.25 : 0.15)
        ).frame(width: 34, height: 14).overlay(alignment: configuration.isOn ? .trailing : .leading)
        {
          Circle().fill(configuration.isOn ? Color.accentMD : Color(hex: enabled ? 0xeeeeee : 0x777777)).frame(
            width: 20, height: 20
          ).shadow(color: .black.opacity(0.14), radius: 1, y: 1)
        }
      }.padding(.trailing, 10).frame(minHeight: 48).contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityValue(
      configuration.isOn ? "已开启" : "未开启")
  }
}

struct OutputSnapshot: Identifiable {
  let id = UUID()
  let title: String
  let text: String

  func ranges(_ query: String) -> [NSRange] {
    guard !query.isEmpty else { return [] }
    let value = text as NSString
    var start = 0
    var found = [NSRange]()
    while start < value.length {
      let match = value.range(
        of: query, options: [.caseInsensitive, .literal],
        range: NSRange(location: start, length: value.length - start))
      guard match.location != NSNotFound, match.length > 0 else { break }
      found.append(match)
      start = NSMaxRange(match)
    }
    return found
  }
}

struct SelectableOutput: UIViewRepresentable {
  let text: String
  let match: NSRange?
  func makeUIView(context: Context) -> UITextView {
    let view = UITextView()
    view.isEditable = false
    view.isSelectable = true
    view.alwaysBounceVertical = true
    view.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
    view.text = text
    view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return view
  }
  func updateUIView(_ view: UITextView, context: Context) {
    let storage = view.textStorage
    storage.removeAttribute(.backgroundColor, range: NSRange(location: 0, length: storage.length))
    if let match {
      storage.addAttribute(.backgroundColor, value: UIColor.systemYellow, range: match)
    }
    DispatchQueue.main.async {
      view.scrollRangeToVisible(match ?? NSRange(location: max(0, storage.length - 1), length: 1))
    }
  }
}

struct OutputPreview: View {
  let snapshot: OutputSnapshot
  @Environment(\.dismiss) var dismiss
  @State private var query = ""
  @State private var matches = [NSRange]()
  @State private var index = 0
  func move(_ amount: Int) {
    if !matches.isEmpty { index = (index + amount + matches.count) % matches.count }
  }
  var body: some View {
    VStack(spacing: 8) {
      Text(snapshot.title).font(.headline).lineLimit(1)
      HStack(spacing: 4) {
        TextField("查找终端输出", text: $query)
          .textInputAutocapitalization(.never).autocorrectionDisabled()
          .submitLabel(.search).onSubmit { move(1) }
          .onChange(of: query) { _, value in
            matches = snapshot.ranges(value)
            index = 0
          }
        if !query.isEmpty {
          Text(matches.isEmpty ? "无匹配" : "\(index + 1)/\(matches.count)").font(.footnote)
        }
        if matches.count > 1 {
          Button("↑") { move(-1) }.frame(width: 44, height: 44).accessibilityLabel("上一处匹配")
          Button("↓") { move(1) }.frame(width: 44, height: 44).accessibilityLabel("下一处匹配")
        }
      }.frame(minHeight: 44)
      SelectableOutput(
        text: snapshot.text, match: matches.indices.contains(index) ? matches[index] : nil
      )
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      HStack(spacing: 1) {
        Button {
          dismiss()
        } label: {
          Text("关闭").mdButton()
        }
        Button {
          UIPasteboard.general.string = snapshot.text
          dismiss()
        } label: {
          Text("复制全部").mdButton()
        }
      }.buttonStyle(.plain)
    }.padding(16).preferredColorScheme(.light)
  }
}
