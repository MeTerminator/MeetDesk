import SwiftUI

struct Cover: View {
  let a: Account, d: Device
  var detail = false
  @State private var wallpaper: (WallpaperStore.Key, UIImage)?
  private var key: WallpaperStore.Key { .init(device: d.id, version: d.wallpaperVersion ?? "") }
  var body: some View {
    Color(hex: detail ? 0x142b3e : d.online ? 0x344f72 : 0xe9eef4).overlay {
      if let wallpaper, wallpaper.0 == key {
        Image(uiImage: wallpaper.1).resizable().scaledToFill()
      } else if !detail {
        Image(
          ["ios", "android"].contains(d.platform.lowercased()) ? "phone_device" : "desktop_device"
        ).resizable().scaledToFit().padding(12)
      }
    }.clipped().accessibilityHidden(true).task(id: key) {
      let requested = key
      wallpaper = nil
      guard
        let image = await a.wallpapers.image(
          requested,
          fetch: { [a] in
            try await a.wallpaper(requested.device)
          }), !Task.isCancelled
      else { return }
      wallpaper = (requested, UIImage(cgImage: image))
    }
  }
}
struct Card: View {
  let a: Account, d: Device, duplicate: Bool
  var detail: String {
    platform + (d.online && !d.sharing ? " · 未开启共享" : "")
      + (duplicate ? " · ID " + d.id.suffix(6) : "")
  }
  var platform: String {
    let names = ["ios": "iOS", "mac os": "macOS", "macos": "macOS", "android": "Android",
                 "windows": "Windows", "linux": "Linux", "linux-headless": "Linux Headless",
                 "macos-headless": "macOS Headless", "windows-headless": "Windows Headless"]
    return names[d.platform.lowercased()] ?? d.platform
  }
  var body: some View {
    HStack(spacing: 0) {
      if !d.online {
        Cover(a: a, d: d).frame(width: 56, height: 48).clipShape(RoundedRectangle(cornerRadius: 10))
          .padding(.leading, 10).padding(.trailing, 12)
      }
      VStack(alignment: .leading, spacing: 2) {
        if d.online {
          Text("在线").font(.system(size: 11, weight: .bold)).foregroundStyle(Color(hex: 0xb2f3dd))
            .padding(.horizontal, 8).frame(height: 20).tile(10, Color(hex: 0x214b49)).padding(
              .bottom, 5)
        }
        Text(d.name).font(.system(size: d.online ? 21 : 16, weight: .bold)).lineLimit(2)
          .foregroundStyle(d.online ? .white : Color.ink)
        Text(detail).font(.system(size: 13)).foregroundStyle(
          d.online ? Color(hex: 0xe4edf9) : .muted)
      }.padding(.leading, d.online ? 18 : 0).padding(.vertical, 10)
      Spacer(minLength: d.online && d.sharing ? 2 : 46)
      if d.online && d.sharing {
        icon("file_page_next", 16, .white).padding(8).tile(
          18, Color(hex: 0x314259).opacity(0.44)
        ).padding(.trailing, 12)
      }
    }.frame(maxWidth: .infinity, minHeight: d.online ? 122 : 70).background {
      if d.online {
        Cover(a: a, d: d).overlay {
          LinearGradient(
            colors: [
              Color(hex: 0x112033).opacity(0.94), Color(hex: 0x112037).opacity(0.8),
              Color(hex: 0x132036).opacity(0.25),
            ], startPoint: .leading, endPoint: .trailing)
        }
      } else {
        Color.white
      }
    }.clipShape(RoundedRectangle(cornerRadius: 18, style: .circular)).contentShape(Rectangle())
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(
        d.name + "，" + (d.online ? "在线" : "离线") + "，" + detail
          + (d.online && d.sharing ? "，已开启共享" : "")
      )
      .accessibilityHint(d.online && d.sharing ? "打开设备操作" : "")
  }
}
extension Tool {
  var title: String {
    Mode(rawValue: id)?.title ?? (self == .restart ? "重启电脑" : "关机")
  }
  var asset: String { "device_tool_" + id }

}
struct DeviceDetails: View {
  let account: Account, d: Device, user: String
  let refresh: () async -> Void
  let start: (Mode, String?) -> Void
  @ScaledMetric(relativeTo: .footnote) private var toolFont: CGFloat = 13
  @State var order = Tool.allCases
  @State var name = ""
  @State var notice = ""
  @State var rename = false
  @State var remove = false
  @State var more = false
  @State var power: Tool?
  @State var command: Session?
  @State private var sendingPower = false
  @State private var sentNotice = ""
  @Environment(\.dismiss) var dismiss
  var headless: Bool { d.platform.hasSuffix("-headless") }
  var scope: String { account.base.absoluteString + "|" + user + "|" + d.id }
  func open(_ t: Tool) {
    guard command == nil else { return }
    more = false
    if let mode = Mode(rawValue: t.id) {
      start(mode, nil)
    } else {
      power = t
      let s = Session(account, d, .control, false)
      s.deviceCommand = .power
      command = s
      Task { await s.run() }
    }
  }
  var body: some View {
    content
  }
  var content: some View {
    GeometryReader { geo in
      ScrollView {
        VStack(spacing: 12) {
          HStack {
            Back().accessibilityLabel("返回我的设备")
            Text(d.name).font(.system(size: 21, weight: .bold)).lineLimit(2)
            Spacer()
            Text(d.online ? "在线" : "离线").font(.system(size: 14, weight: .medium)).foregroundStyle(
              d.online ? Color(hex: 0x176b51) : .muted
            ).padding(.horizontal, 8).frame(height: 27).tile(
              8, d.online ? Color(hex: 0xdef2e8) : .pill)
          }.contextMenu {
            Button("重命名") {
              name = d.name
              rename = true
            }
            Button("移除设备", role: .destructive) { remove = true }
          }
          if !notice.isEmpty { Text(notice).foregroundStyle(.red) }
          if d.online && d.sharing {
            let metrics = DeviceLayout(geo.size)
            let layout =
              metrics.wide
              ? AnyLayout(HStackLayout(alignment: .top, spacing: 12))
              : AnyLayout(VStackLayout(spacing: 14))
            layout {
              if !headless {
                Button {
                  start(.control, nil)
                } label: {
                  Cover(a: account, d: d, detail: true).overlay {
                    LinearGradient(
                      colors: [
                        .clear, Color(hex: 0x102030).opacity(0.06),
                        Color(hex: 0x0c1828).opacity(0.74),
                      ], startPoint: .top, endPoint: .bottom)
                  }.overlay(alignment: .bottomLeading) {
                    Text("进入桌面").font(.system(size: 15, weight: .bold)).foregroundStyle(
                      Color(hex: 0x15283d)
                    ).frame(minWidth: 132, minHeight: 44).tile(24).padding(16)
                  }.frame(width: metrics.cover.width, height: metrics.cover.height)
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                }.accessibilityLabel("进入桌面")
              }
              VStack(spacing: 14) {
                let tools = headless ? order.filter { [.files, .terminal, .tunnel].contains($0) } : order
                let labels = tools.prefix(3).map(\.title) + (headless ? [] : ["更多"])
                let longest =
                  labels.map {
                    ($0 as NSString).size(withAttributes: [
                      .font: UIFont.systemFont(ofSize: toolFont)
                    ]).width
                  }.max() ?? 0
                let count = DeviceLayout.columns(width: metrics.cover.width, label: longest)
                LazyVGrid(
                  columns: Array(
                    repeating: GridItem(.flexible(minimum: 0), spacing: 0), count: count),
                  spacing: 0
                ) {
                  ForEach(tools.prefix(3)) { t in shortcut(t.title, t.asset) { open(t) } }
                  if !headless { shortcut("更多", "device_tool_more") { more = true } }
                }.tile(12)
                if d.platform.lowercased() == "windows" {
                  Launchers(a: account, d: d, scope: scope) { start(.control, $0) }
                }
              }.frame(width: metrics.cover.width)
            }
          }
        }.padding(18)
      }.refreshable { await refresh() }
    }.onAppear {
      order = Tool.order(UserDefaults.standard.string(forKey: "tools." + scope) ?? "")
    }
    .navigationDestination(isPresented: $more) {
      MoreTools(order: $order, scope: scope, open: open).pageStyle()
    }
    .disabled(command != nil)
    .accessibilityHidden(command != nil)
    .overlay(alignment: .bottom) {
      if !sentNotice.isEmpty {
        Text(sentNotice).foregroundStyle(.white).padding(12).tile(12, .black.opacity(0.8)).padding()
          .allowsHitTesting(false).task(id: sentNotice) {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            sentNotice = ""
          }
      }
    }
    .overlay {
      if let power, let command {
        powerPrompt(power, command)
      }
    }.onDisappear { endCommand() }
    .alert("重命名设备", isPresented: $rename) {
      TextField("设备名称", text: $name)
      Button("保存") { Task { await edit(false) } }.disabled(!DeviceLayout.validName(name))
      Button("取消", role: .cancel) {}
    }
    .alert("移除“\(d.name)”并撤销其会话？", isPresented: $remove) {
      Button("移除", role: .destructive) { Task { await edit(true) } }
      Button("取消", role: .cancel) {}
    }
  }
  func powerPrompt(_ power: Tool, _ command: Session) -> some View {
    VStack(alignment: .leading, spacing: 20) {
      Text(power.title + " · " + d.name).font(.title3.bold())
      let unsupported =
        power == .shutdown && command.ready && !command.peer.meetdeskShutdownSupported
      let action: String = power == .shutdown ? "关机。" : "重新启动。"
      let message: String = "请先保存远端工作。确认后，" + d.name + " 将" + action
      let status: String = !command.ready ? "正在连接主机…" : (unsupported ? "此主机版本未提供关机功能" : message)
      Text(command.failure ?? (sendingPower ? "正在发送请求…" : status))
      HStack {
        Spacer()
        Button("取消") { endCommand() }
        Button(power == .shutdown ? "关机" : "重启") {
          guard self.command === command, !sendingPower, command.ready, !unsupported else { return }
          sendingPower = true
          command.post(
            .with {
              if power == .shutdown {
                $0.misc.meetdeskShutdown = true
              } else {
                $0.misc.restartRemoteDevice = true
              }
            })
          Task {
            await command.writer?.value
            guard self.command === command else { return }
            sendingPower = false
            guard command.failure == nil, !command.closed else { return }
            sentNotice = "已发送" + power.title + "请求"
            endCommand()
          }
        }.disabled(!command.ready || unsupported || sendingPower)
      }.foregroundStyle(Color.accentMD)
    }.padding(24).tile(6).padding(28).frame(maxWidth: .infinity, maxHeight: .infinity).background(
      Color.black.opacity(0.38).ignoresSafeArea())
  }
  func endCommand() {
    command?.finish()
    command = nil
    sendingPower = false
    power = nil
  }
  func shortcut(_ name: String, _ asset: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      VStack(spacing: 4) {
        icon(asset, 28)
        Text(name).font(.system(size: toolFont))
      }.padding(.vertical, 9).frame(maxWidth: .infinity, minHeight: 69).contentShape(Rectangle())
    }
  }
  func edit(_ deleting: Bool) async {
    do {
      try await account.editDevice(d.id, name: deleting ? nil : name)
      if deleting { dismiss() }
      await refresh()
    } catch { notice = error.localizedDescription }
  }
}
private struct ToolDrag: ViewModifier {
  let editing: Bool
  let tool: Tool
  @Binding var target: Tool?
  let move: (Tool) -> Void
  func body(content: Content) -> some View {
    if editing {
      content.draggable(tool.id).dropDestination(for: String.self) { ids, _ in
        guard let id = ids.first, let item = Tool(rawValue: id) else { return false }
        target = nil
        move(item)
        return true
      } isTargeted: { over in
        if over { target = tool } else if target == tool { target = nil }
      }
    } else {
      content
    }
  }
}
struct MoreTools: View {
  @Environment(\.dismiss) private var dismiss
  @Binding var order: [Tool]
  let scope: String, open: (Tool) -> Void
  @State var draft = [Tool]()
  @State var moving: Tool?
  @FocusState private var focused: Tool?
  @AccessibilityFocusState private var spokenFocus: Tool?
  @State private var dropTarget: Tool?
  @State private var pageWidth: CGFloat = 0
  @ScaledMetric(relativeTo: .subheadline) private var rowFont: CGFloat = 15
  var editing: Bool { !draft.isEmpty }
  private func back() {
    if !Tool.cancelEdit(moving: &moving, draft: &draft) { dismiss() }
  }
  func move(_ t: Tool, _ index: Int) {
    let keyboard = focused == t
    let spoken = spokenFocus == t
    guard Tool.move(t, to: index, in: &draft) else { return }
    DispatchQueue.main.async {
      guard editing else { return }
      if keyboard { focused = t }
      if spoken { spokenFocus = t }
    }
  }
  var body: some View {
    VStack(spacing: 8) {
      HStack(spacing: 12) {
        if editing {
          Button("取消", action: back).font(.system(size: 14)).foregroundStyle(Color.accentMD).frame(
            width: 52, height: 48
          ).tile(24).accessibilityLabel("取消调整顺序").keyboardShortcut(.cancelAction)
        } else {
          Back().accessibilityLabel("返回设备详情").keyboardShortcut(.cancelAction)
        }
        Text("更多工具").font(.system(size: 19, weight: .bold))
        Spacer()
        Button {
          if editing {
            order = draft
            UserDefaults.standard.set(
              order.map(\.id).joined(separator: ","), forKey: "tools." + scope)
            draft = []
          } else {
            draft = order
          }
        } label: {
          Text(editing ? "保存" : "调整顺序").font(.system(size: 15)).foregroundStyle(
            editing ? .white : Color.muted
          ).frame(width: 88, height: 48).tile(24, editing ? .accentMD : .pill)
        }
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 8) {
          if !editing { Color.clear.frame(height: 4) }
          if editing {
            Text("前三项显示在设备详情。点按可选位置，也可用 Alt + ↑ / ↓ 移动。").font(.system(size: 14)).foregroundStyle(
              Color.muted
            ).padding(.bottom, 6)
          }
          ForEach([true, false], id: \.self) { top in
            Text(top ? "设备详情快捷工具" : "其他工具").font(.system(size: 15, weight: .bold)).foregroundStyle(
              Color(hex: 0x35485f)
            ).padding(.top, 6).accessibilityAddTraits(.isHeader)
            let tools = editing ? draft : order
            let items = Array(top ? tools.prefix(3) : tools.dropFirst(3))
            if top && !editing && pageWidth >= 300 * rowFont / 15 {
              HStack(spacing: 6) {
                ForEach(items) { t in
                  Button {
                    open(t)
                  } label: {
                    VStack(spacing: 8) {
                      icon(t.asset, 22, Color(hex: 0xddeaff))
                      Text(t.title).font(.system(size: rowFont * 14 / 15)).foregroundStyle(.white)
                    }.frame(maxWidth: .infinity, minHeight: 84).tile(14, Color(hex: 0x243c58))
                  }
                }
              }
            } else {
              VStack(spacing: 0) {
                ForEach(items) { t in
                  if t != items.first { Divider().padding(.leading, 52) }
                  Button {
                    if editing { moving = t } else { open(t) }
                  } label: {
                    HStack(spacing: 12) {
                      icon(t.asset, 22, Color(hex: 0x48638a))
                      Text(t.title).font(.system(size: rowFont))
                      Spacer()
                      icon(editing ? "tool_reorder" : "file_page_next", 16)
                    }.padding(.horizontal, 16).padding(.vertical, 6).frame(minHeight: 54)
                      .contentShape(Rectangle())
                  }.accessibilityLabel(t.title)
                    .accessibilityValue(editing ? Tool.position(draft.firstIndex(of: t) ?? 0) : "")
                    .accessibilityHint(editing ? "点按选位置或长按拖动" : "")
                    .accessibilityFocused($spokenFocus, equals: t)
                    .opacity(dropTarget == t ? 0.65 : 1)
                    .modifier(
                      ToolDrag(editing: editing, tool: t, target: $dropTarget) { tool in
                        if let index = draft.firstIndex(of: t) { move(tool, index) }
                      }
                    )
                    .focusable(editing).focused($focused, equals: t).onKeyPress(phases: [
                      .down, .repeat,
                    ]) { key in
                      guard editing,
                        key.modifiers.intersection([.option, .control, .command, .shift])
                          == .option,
                        let i = draft.firstIndex(of: t),
                        [KeyEquivalent.upArrow, .downArrow].contains(key.key)
                      else { return .ignored }
                      move(t, i + (key.key == .upArrow ? -1 : 1))
                      return .handled
                    }
                }
              }.tile()
            }
          }
        }
      }
    }.padding(.horizontal, 16).padding(.top, 10)
      .onGeometryChange(for: CGFloat.self) {
        $0.size.width
      } action: {
        pageWidth = $0
      }
      .accessibilityAction(.escape, back)
      .onChange(of: editing) {
        if !editing {
          dropTarget = nil
          moving = nil
        }
      }
      .confirmationDialog(
        moving?.title ?? "选择位置",
        isPresented: Binding(get: { moving != nil }, set: { if !$0 { moving = nil } }),
        titleVisibility: .visible, presenting: moving
      ) { t in
        ForEach(draft.indices, id: \.self) { i in
          Button(Tool.position(i) + (draft[i] == t ? " · 当前" : "")) { move(t, i) }
        }
      }
  }
}
struct WindowsAppList: View {
  let menu: StartMenu
  enum Action {
    case pin(Binding<Set<String>>)
    case launch((WindowsApp) -> Void)
  }
  let action: Action
  @State var query = ""

  var selection: Binding<Set<String>>? {
    if case .pin(let draft) = action { return draft }
    return nil
  }
  var body: some View {
    let apps = menu.choices(editing: selection != nil, query: query)
    GeometryReader { geo in
      // Keep the native text field focused as the keyboard reduces the available height.
      let split = geo.size.height < 175 && geo.size.width >= 460
      let layout =
        split ? AnyLayout(HStackLayout(alignment: .top, spacing: 16))
        : AnyLayout(VStackLayout(spacing: 0))
      layout {
        TextField("搜索主机应用", text: $query).mdField().autocorrectionDisabled()
          .textInputAutocapitalization(.never).submitLabel(.search)
          .frame(width: split ? geo.size.width * 0.35 : nil)
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(apps) { app in
              Button {
                switch action {
                case .pin(let draft): draft.wrappedValue.formSymmetricDifference([app.id])
                case .launch(let launch): launch(app)
                }
              } label: {
                HStack {
                  Text(app.name).multilineTextAlignment(.leading)
                  Spacer()
                  if let selection {
                    Image(
                      systemName: selection.wrappedValue.contains(app.id)
                        ? "checkmark.square.fill" : "square"
                    )
                    .foregroundStyle(Color.accentMD).accessibilityHidden(true)
                  }
                }.frame(minHeight: 48).contentShape(Rectangle())
              }.accessibilityIdentifier("windows.catalog." + app.id)
                .accessibilityAddTraits(
                  selection?.wrappedValue.contains(app.id) == true ? .isSelected : [])
            }
          }
        }.id(Data(query.utf8)).scrollDismissesKeyboard(.interactively)
          .overlay { if apps.isEmpty { Text("没有匹配的应用") } }
      }
    }.buttonStyle(.plain)
  }
}

struct Launchers: View {
  let a: Account, d: Device, scope: String, launch: (String) -> Void
  @State var selected = [WindowsApp]()
  @State var draft = Set<String>()
  @State var editing = false
  @State var catalog: Session?
  func edit(_ fromHost: Bool) {
    draft = Set(selected.map(\.id))
    if fromHost {
      let s = Session(a, d, .control, false)
      s.deviceCommand = .catalog
      s.menu.pinned = selected
      catalog = s
    }
    editing = true
  }
  func save() {
    if let catalog {
      selected =
        selected.filter { !$0.valid }
        + catalog.menu.choices(editing: true).filter { draft.contains($0.id) }
    } else {
      selected = WindowsApp.shortcuts.filter { draft.contains($0.id) } + selected.filter(\.valid)
    }
    if let data = try? JSONEncoder().encode(selected) {
      UserDefaults.standard.set(data, forKey: "apps." + scope)
    }
    editing = false
  }
  var body: some View {
    VStack(spacing: 6) {
      HStack {
        Text("快速启动").font(.system(size: 18, weight: .bold))
        Spacer()
        Button("编辑") { edit(false) }.foregroundStyle(Color.accentMD).accessibilityLabel("编辑快速启动")
      }
      ForEach(selected) { app in
        Button {
          launch(app.id)
        } label: {
          Text(app.name).mdButton()
        }
      }
      Button {
        edit(true)
      } label: {
        Text("＋   从主机添加应用").padding(.leading, 16).frame(
          maxWidth: .infinity, minHeight: 48, alignment: .leading
        ).tile(14)
      }.accessibilityLabel("从主机添加应用")
    }.onAppear { selected = WindowsApp.load(scope: scope) }
      .sheet(
        isPresented: $editing,
        onDismiss: {
          catalog?.finish()
          catalog = nil
        }
      ) {
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 8) {
            Button("取消") { editing = false }.frame(minWidth: 44, minHeight: 44)
            Spacer(minLength: 0)
            Text(catalog == nil ? "选择 Windows 快捷应用" : "固定 Windows 应用")
              .font(.headline).lineLimit(1).minimumScaleFactor(0.75)
            Spacer(minLength: 0)
            Button("保存") { save() }.disabled(catalog != nil && catalog?.menu.state != .loaded)
              .frame(minWidth: 44, minHeight: 44)
          }.tint(Color(hex: 0x008577))
          if let catalog {
            if catalog.menu.state == .loaded {
              WindowsAppList(menu: catalog.menu, action: .pin($draft))
            } else {
              Text(
                catalog.failure
                  ?? (catalog.menu.state == .idle ? catalog.status : catalog.menu.state.message))
              if catalog.closed {
                Button("重新读取应用目录") { edit(true) }.foregroundStyle(Color.accentMD)
              }
              Spacer()
            }
          } else {
            entries(WindowsApp.shortcuts)
          }
        }.padding(.horizontal, 18).padding(.vertical, 6)
          .task(id: catalog?.id) { await catalog?.run() }
          .presentationDetents(catalog == nil ? [.height(330)] : [.fraction(0.8)])
      }
  }
  func entries(_ apps: [WindowsApp]) -> some View {
    ScrollView {
      LazyVStack {
        ForEach(apps) { app in
          Button {
            if !draft.insert(app.id).inserted { draft.remove(app.id) }
          } label: {
            HStack {
              Text(app.name).multilineTextAlignment(.leading)
              Spacer()
              Image(systemName: draft.contains(app.id) ? "checkmark.square.fill" : "square")
                .foregroundStyle(Color.accentMD).accessibilityHidden(true)
            }.frame(minHeight: 48).contentShape(Rectangle())
          }.buttonStyle(.plain)
            .accessibilityAddTraits(draft.contains(app.id) ? .isSelected : [])
        }
      }
    }.scrollDismissesKeyboard(.interactively)
      .overlay { if apps.isEmpty { Text("没有匹配的应用") } }
  }
}
