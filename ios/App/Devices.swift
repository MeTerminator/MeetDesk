import CryptoKit
import SwiftUI

struct Cover: View {
  let a: Account, d: Device
  var detail = false
  @State var wallpaper: UIImage?
  static let cache = NSCache<NSString, UIImage>()
  var body: some View {
    Color(hex: detail ? 0x142b3e : d.online ? 0x344f72 : 0xe9eef4).overlay {
      if let wallpaper {
        Image(uiImage: wallpaper).resizable().scaledToFill()
      } else if !detail {
        Image(
          ["ios", "android"].contains(d.platform.lowercased()) ? "phone_device" : "desktop_device"
        ).resizable().scaledToFit().padding(12)
      }
    }.clipped().task(id: d.wallpaperVersion) {
      wallpaper = nil
      guard let version = d.wallpaperVersion, !version.isEmpty else { return }
      if let image = Self.cache.object(forKey: version as NSString) {
        wallpaper = image
        return
      }
      guard let data = try? await a.call("GET", "devices/" + d.id + "/wallpaper"),
        let bytes = Data(base64Encoded: data),
        SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == version,
        let image = UIImage(data: bytes), max(image.size.width, image.size.height) <= 640,
        !Task.isCancelled
      else { return }
      Self.cache.countLimit = 48
      Self.cache.setObject(image, forKey: version as NSString)
      wallpaper = image
    }
  }
}
struct Card: View {
  let a: Account, d: Device, duplicate: Bool
  var platform: String {
    ["ios": "iOS", "macos": "macOS", "android": "Android", "windows": "Windows", "linux": "Linux"][
      d.platform.lowercased()] ?? d.platform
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
        Text(
          platform + (d.online && !d.sharing ? " · 未开启共享" : "")
            + (duplicate ? " · ID " + d.id.suffix(6) : "")
        ).font(.system(size: 13)).foregroundStyle(d.online ? Color(hex: 0xe4edf9) : .muted)
      }.padding(.leading, d.online ? 18 : 0).padding(.vertical, 10)
      Spacer()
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
  }
}
enum Tool: String, CaseIterable, Identifiable {
  case files, view, terminal, tunnel, restart, shutdown
  var id: String { rawValue }
  var title: String {
    Mode(rawValue: id)?.title ?? (self == .restart ? "重启电脑" : "关机")
  }
  var asset: String { "device_tool_" + id }
  static func order(_ value: String) -> [Tool] {
    var result = [Tool]()
    for t in value.split(separator: ",").compactMap({ Tool(rawValue: String($0)) }) + allCases
    where !result.contains(t) { result.append(t) }
    return result
  }
}
struct DeviceDetails: View {
  let account: Account, d: Device, user: String
  let refresh: () async -> Void
  let start: (Mode, String?) -> Void
  @State var order = Tool.allCases
  @State var name = ""
  @State var notice = ""
  @State var rename = false
  @State var remove = false
  @State var more = false
  @State var power: Tool?
  @State var command: Session?
  @Environment(\.dismiss) var dismiss
  var scope: String { account.base.absoluteString + "|" + user + "|" + d.id }
  func open(_ t: Tool) {
    more = false
    if let mode = Mode(rawValue: t.id) {
      start(mode, nil)
    } else {
      power = t
      let s = Session(account, d, .control, false)
      s.commandOnly = true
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
            Back()
            Text(d.name).font(.system(size: 20, weight: .bold)).lineLimit(2)
            Spacer()
            Text(d.online ? "在线" : "离线").font(.system(size: 14, weight: .medium)).foregroundStyle(
              d.online ? Color(hex: 0x08795d) : .muted
            ).padding(.horizontal, 8).frame(height: 27).tile(
              8, d.online ? Color(hex: 0xddf3e9) : .pill)
          }.contextMenu {
            Button("重命名") {
              name = d.name
              rename = true
            }
            Button("移除设备", role: .destructive) { remove = true }
          }
          if !notice.isEmpty { Text(notice).foregroundStyle(.red) }
          if d.online && d.sharing {
            let wide = geo.size.width >= 640 && geo.size.width > geo.size.height
            let layout =
              wide
              ? AnyLayout(HStackLayout(alignment: .top, spacing: 14))
              : AnyLayout(VStackLayout(spacing: 14))
            layout {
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
                }.frame(
                  height: min(
                    max(0, geo.size.width - 36) * (wide ? 0.3 : 0.5625), geo.size.height * 0.55)
                ).clipShape(RoundedRectangle(cornerRadius: 18))
              }
              VStack(spacing: 14) {
                HStack(spacing: 0) {
                  ForEach(order.prefix(3)) { t in shortcut(t.title, t.asset) { open(t) } }
                  shortcut("更多", "device_tool_more") { more = true }
                }.tile(12)
                if d.platform.lowercased() == "windows" {
                  Launchers(a: account, d: d, scope: scope) { start(.control, $0) }
                }
              }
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
    .overlay {
      if let power, let command {
        powerPrompt(power, command)
      }
    }.onDisappear { endCommand() }
    .alert("重命名设备", isPresented: $rename) {
      TextField("设备名称", text: $name)
      Button("保存") { Task { await edit(false) } }.disabled(name.isEmpty || name.count > 64)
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
      Text(command.failure ?? status)
      HStack {
        Spacer()
        Button("取消") { endCommand() }
        Button(power == .shutdown ? "关机" : "重启") {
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
            notice = command.failure ?? "已发送" + power.title + "请求"
            endCommand()
          }
        }.disabled(!command.ready || unsupported)
      }.foregroundStyle(Color.accentMD)
    }.padding(24).tile(6).padding(28).frame(maxWidth: .infinity, maxHeight: .infinity).background(
      Color.black.opacity(0.38).ignoresSafeArea())
  }
  func endCommand() {
    command?.finish()
    command = nil
    power = nil
  }
  func shortcut(_ name: String, _ asset: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      VStack(spacing: 4) {
        icon(asset, 28)
        Text(name).font(.system(size: 13))
      }.frame(maxWidth: .infinity, minHeight: 69).contentShape(Rectangle())
    }
  }
  func edit(_ deleting: Bool) async {
    do {
      try await account.call(
        deleting ? "DELETE" : "PUT", "devices/" + d.id, deleting ? nil : ["name": name])
      if deleting { dismiss() }
      await refresh()
    } catch { notice = error.localizedDescription }
  }
}
struct MoreTools: View {
  @Binding var order: [Tool]
  let scope: String, open: (Tool) -> Void
  @State var draft = [Tool]()
  @State var moving: Tool?
  var editing: Bool { !draft.isEmpty }
  func move(_ t: Tool, _ index: Int) {
    guard let old = draft.firstIndex(of: t), draft.indices.contains(index) else { return }
    draft.remove(at: old)
    draft.insert(t, at: index)
  }
  var body: some View {
    VStack(spacing: 8) {
      HStack(spacing: 12) {
        if editing {
          Button("取消") { draft = [] }.font(.system(size: 14)).foregroundStyle(Color.accentMD).frame(
            width: 52, height: 48
          ).tile(24)
        } else {
          Back()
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
            Text("前三项显示在设备详情。长按可选位置，也可用 Alt + ↑ / ↓ 移动。").font(.system(size: 14)).foregroundStyle(
              Color.muted
            ).padding(.bottom, 6)
          }
          ForEach([true, false], id: \.self) { top in
            Text(top ? "设备详情快捷工具" : "其他工具").font(.system(size: 15, weight: .bold)).foregroundStyle(
              Color(hex: 0x35485f)
            ).padding(.top, 6)
            let tools = editing ? draft : order
            let items = Array(top ? tools.prefix(3) : tools.dropFirst(3))
            if top && !editing {
              HStack(spacing: 6) {
                ForEach(items) { t in
                  Button {
                    open(t)
                  } label: {
                    VStack(spacing: 18) {
                      icon(t.asset, 22, Color(hex: 0xddeaff))
                      Text(t.title).font(.system(size: 14)).foregroundStyle(.white)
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
                      Text(t.title).font(.system(size: 15))
                      Spacer()
                      icon(editing ? "tool_reorder" : "file_page_next", 16)
                    }.padding(.horizontal, 16).frame(height: 54).contentShape(Rectangle())
                  }.accessibilityLabel(t.title)
                    .contextMenu {
                      if editing {
                        ForEach(draft.indices, id: \.self) { i in
                          Button("移至第 \(i+1) 位") { move(t, i) }
                        }
                      }
                    }
                    .draggable(editing ? t.id : "").dropDestination(for: String.self) { ids, _ in
                      guard editing, let id = ids.first, let tool = Tool(rawValue: id),
                        let i = draft.firstIndex(of: t)
                      else { return false }
                      move(tool, i)
                      return true
                    }
                    .focusable(editing).onKeyPress(phases: .down) { key in
                      guard editing, key.modifiers.contains(.option),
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
      .confirmationDialog(
        "选择位置", isPresented: Binding(get: { moving != nil }, set: { if !$0 { moving = nil } }),
        presenting: moving
      ) { t in
        ForEach(draft.indices, id: \.self) { i in
          Button("第 \(i+1) 位 · " + draft[i].title) { move(t, i) }
        }
      }
  }
}
struct Launchers: View {
  let a: Account, d: Device, scope: String, launch: (String) -> Void
  @State var selected = [WindowsApp]()
  @State var draft = Set<String>()
  @State var editing = false
  @State var query = ""
  @State var catalog: Session?
  func edit(_ fromHost: Bool) {
    draft = Set(selected.map(\.id))
    query = ""
    if fromHost {
      let s = Session(a, d, .control, false)
      s.commandOnly = true
      s.catalogOnly = true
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
      }
    }.onAppear { selected = WindowsApp.load(scope: scope) }
      .sheet(
        isPresented: $editing,
        onDismiss: {
          catalog?.finish()
          catalog = nil
        }
      ) {
        VStack(alignment: .leading, spacing: 10) {
          Text(catalog == nil ? "选择 Windows 快捷应用" : "固定 Windows 应用").font(
            .system(size: 20, weight: .medium))
          if let catalog {
            if catalog.menu.state == .loaded {
              TextField("搜索主机应用", text: $query).mdField().autocorrectionDisabled()
              entries(catalog.menu.choices(editing: true, query: query))
            } else {
              Text(
                catalog.failure
                  ?? (catalog.menu.state == .idle ? catalog.status : catalog.menu.state.message))
              Spacer()
            }
          } else {
            entries(WindowsApp.shortcuts)
          }
          HStack {
            Spacer()
            Button("取消") { editing = false }.padding()
            Button("保存") { save() }.disabled(catalog != nil && catalog?.menu.state != .loaded)
              .padding()
          }.tint(Color(hex: 0x008577))
        }.padding(22).task { await catalog?.run() }
          .presentationDetents(catalog == nil ? [.height(330)] : [.large])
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
                .foregroundStyle(Color.accentMD)
            }.frame(minHeight: 48).contentShape(Rectangle())
          }.buttonStyle(.plain)
        }
      }
    }.scrollDismissesKeyboard(.interactively)
      .overlay { if apps.isEmpty { Text("没有匹配的应用") } }
  }
}
