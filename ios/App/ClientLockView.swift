import SwiftUI

struct ClientRoot: View {
  let gate: ClientLockController

  var body: some View {
    Group {
      if !gate.ready {
        VStack(spacing: 16) {
          if gate.message.isEmpty { ProgressView() }
          else {
            Text(gate.message)
            Button("重试", action: gate.restore)
          }
        }.pageStyle()
      } else if gate.locked {
        LockedClientView(gate: gate)
      } else {
        // Replacing the entire navigation hierarchy also removes sheets,
        // shortcuts and accessibility elements belonging to the old account.
        Home(login: gate.identity?.login ?? Login(), account: gate.account, gate: gate)
          .id(gate.revision)
      }
    }
  }
}

struct LockedClientView: View {
  let gate: ClientLockController
  @Environment(\.scenePhase) private var phase
  @State private var editing = false
  @State private var password = ""
  @State private var accountPassword = ""
  @State private var request: Task<Void, Never>?
  private enum Field { case account, password }
  @FocusState private var focus: Field?

  private func cancel() {
    request?.cancel()
    request = nil
    focus = nil
    editing = false
    password = ""
    accountPassword = ""
    gate.cancelUnlock()
  }

  private var submitEnabled: Bool {
    !password.isEmpty && (!gate.requiresLogin || !accountPassword.isEmpty)
      && !gate.busy && phase == .active
  }

  private func submit() {
    guard submitEnabled else { return }
    focus = nil
    request = Task { [password, accountPassword] in
      await gate.unlock(password: password, accountPassword: accountPassword)
      if !Task.isCancelled { request = nil }
    }
    password = ""
    accountPassword = ""
  }

  private func shield(_ size: CGFloat) -> some View {
    ZStack {
      Circle().fill(.white.opacity(0.24)).frame(width: size * 1.48)
      Circle().stroke(.white.opacity(0.5)).frame(width: size * 1.68)
      Image(systemName: "shield.fill").resizable().scaledToFit()
        .foregroundStyle(LinearGradient(colors: [.white, Color(hex: 0xf6faff)],
          startPoint: .top, endPoint: .bottom))
        .frame(height: size).shadow(color: Color.accentMD.opacity(0.18), radius: 15, y: 10)
      Image(systemName: "lock.fill").font(.system(size: size * 0.41, weight: .semibold))
        .foregroundStyle(Color.accentMD.gradient).offset(y: -size * 0.045)
    }.frame(height: size * 1.68).accessibilityHidden(true)
  }

  var body: some View {
    GeometryReader { geo in
      let compact = geo.size.height < 510
      ScrollView {
        VStack(spacing: 0) {
          if !editing || !compact { shield(compact || editing ? 72 : 116) }
          Text("客户端已锁定").font(.system(size: compact ? 25 : 30, weight: .bold))
            .foregroundStyle(Color(hex: 0x152b51)).accessibilityAddTraits(.isHeader)
            .padding(.top, editing && compact ? 0 : 16)
          if !editing {
            Text("为防止设置被修改，保障数据安全，\n请先解锁再使用 MeetDesk。")
              .font(.body).lineSpacing(4).foregroundStyle(Color.muted).padding(.top, 12)
          }
          if let identity = gate.identity {
            Label(identity.masked, systemImage: "person.crop.circle")
              .font(.callout.weight(.medium)).foregroundStyle(Color(hex: 0x49617e))
              .padding(.top, compact ? 8 : 18).privacySensitive()
          }
          if editing {
            VStack(spacing: 2) {
              if gate.requiresLogin {
                Text("请先验证原账号，再解锁本机。").font(.footnote).foregroundStyle(.secondary)
                SecureField("原账号密码", text: $accountPassword).mdField().privacySensitive()
                  .focused($focus, equals: .account).submitLabel(.next)
                  .onSubmit { focus = .password }
              }
              SecureField("客户端锁定密码", text: $password).mdField().privacySensitive()
                .focused($focus, equals: .password).submitLabel(.go).onSubmit(submit)
            }.padding(.horizontal, 16).padding(.vertical, 8).tile()
              .multilineTextAlignment(.leading).disabled(gate.busy)
              .padding(.top, compact ? 10 : 24)
          }
          if !gate.message.isEmpty {
            Text(gate.message).font(.callout).foregroundStyle(Color(hex: 0xa63641))
              .padding(.top, 14).accessibilityLabel(gate.message)
          }
          Button {
            if editing { submit() }
            else {
              gate.beginUnlock()
              editing = true
              focus = gate.requiresLogin ? .account : .password
            }
          } label: {
            HStack(spacing: 8) {
              if gate.busy { ProgressView().tint(.white) }
              Text(gate.busy ? "正在确认…" : editing ? "确认解锁" : "立即解锁")
                .font(.headline)
            }.frame(maxWidth: .infinity, minHeight: 52).foregroundStyle(.white)
              .background(Color.accentMD.gradient, in: RoundedRectangle(cornerRadius: 15))
              .shadow(color: Color.accentMD.opacity(0.19), radius: 10, y: 5)
          }.disabled(gate.busy || (editing && !submitEnabled))
            .opacity(editing && !submitEnabled ? 0.55 : 1)
            .padding(.top, editing ? 16 : 32)
          if editing {
            Button("取消", action: cancel).frame(minHeight: 48).foregroundStyle(Color.accentMD)
              .keyboardShortcut(.cancelAction)
          }
        }.multilineTextAlignment(.center).buttonStyle(.plain).frame(maxWidth: 350)
          .padding(24).frame(maxWidth: .infinity, minHeight: geo.size.height)
      }.scrollDismissesKeyboard(.interactively)
    }.background(
      LinearGradient(colors: [Color(hex: 0xd5e7ff), Color(hex: 0xeef5ff), .white],
        startPoint: .top, endPoint: .bottom).ignoresSafeArea()
    )
    .onChange(of: phase) { if phase != .active { cancel() } }
    .onDisappear { cancel() }
  }
}

struct ClientLockSettings: View {
  let gate: ClientLockController
  @State private var edit: Option?
  @State private var notice = ""

  enum Option: Int, Identifiable {
    case lock, change
    var id: Int { rawValue }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("客户端安全").font(.system(size: 16, weight: .bold))
      if let state = gate.state {
        VStack(spacing: 0) {
          action("锁定客户端", icon: "lock.shield", option: .lock)
          Divider().padding(.leading, 48)
          action(state.configured ? "修改锁定密码" : "设置锁定密码", icon: "key", option: .change)
        }.tile()
      } else {
        Text("请升级账号服务以使用客户端锁定。").font(.callout).foregroundStyle(Color.muted)
      }
      if !notice.isEmpty { Text(notice).font(.callout).foregroundStyle(Color.accentMD) }
    }.padding(.top, 24)
      .sheet(item: $edit) { option in
        ClientLockForm(gate: gate, locking: option == .lock) { notice = $0; edit = nil }
      }
  }

  private func action(_ title: String, icon: String, option: Option) -> some View {
    Button {
      notice = ""
      edit = option
    } label: {
      HStack(spacing: 12) {
        Image(systemName: icon).foregroundStyle(Color.accentMD).frame(width: 20)
        Text(title).font(.system(size: 16))
        Spacer()
        Image(systemName: "chevron.right").foregroundStyle(Color.muted).font(.footnote)
      }.padding(.horizontal, 16).frame(minHeight: 54).contentShape(Rectangle())
    }.disabled(gate.busy)
  }
}

private struct ClientLockForm: View {
  let gate: ClientLockController
  let locking: Bool
  let dismiss: (String) -> Void
  @Environment(\.scenePhase) private var phase
  @State private var current = ""
  @State private var password = ""
  @State private var confirmation = ""
  @State private var error = ""

  private var configured: Bool { gate.state?.configured == true }
  private var title: String { locking ? "锁定客户端" : configured ? "修改锁定密码" : "设置锁定密码" }

  private func clear() {
    current = ""
    password = ""
    confirmation = ""
  }

  private func commit() {
    guard !gate.busy, phase == .active, let state = gate.state else { return }
    error = ""
    do {
      _ = try state.change(lock: locking, current: current, password: password, confirmation: confirmation)
    } catch {
      self.error = error.localizedDescription
      return
    }
    Task { [current, password, confirmation] in
      do {
        try await gate.change(lock: locking, current: current, password: password, confirmation: confirmation)
        if !locking { dismiss("锁定密码已更新") }
      } catch { self.error = error.localizedDescription }
    }
    clear()
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          if configured && !locking {
            SecureField("当前锁定密码", text: $current).privacySensitive()
          }
          if !locking || !configured {
            SecureField("新锁定密码", text: $password).privacySensitive()
            SecureField("确认新锁定密码", text: $confirmation).privacySensitive()
              .submitLabel(.done).onSubmit(commit)
          }
        } header: {
          Text(locking ? "仅锁定本机。当前会话和端口映射将关闭，解锁前无法使用客户端。" : "锁定密码只用于解锁本机客户端。")
            .font(.body).textCase(nil).padding(.bottom, 8)
        } footer: {
          if !locking || !configured { Text("请输入 8–128 个字符，不能全为空白或包含控制字符。") }
        }
        if !error.isEmpty { Text(error).foregroundStyle(.red).font(.callout) }
        Button(action: commit) {
          if gate.busy { ProgressView() }
          else { Text(locking ? "确认锁定" : "保存锁定密码").mdButton(true) }
        }.listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
      }.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .disabled(gate.busy)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("取消") { clear(); dismiss("") }.disabled(gate.busy)
          }
        }
    }.interactiveDismissDisabled(gate.busy)
      .onChange(of: phase) { if phase != .active { clear() } }
      .onDisappear(perform: clear)
  }
}
