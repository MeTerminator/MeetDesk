import SwiftUI

struct PadProfile: Codable, Equatable {
  struct Style: Codable, Equatable {
    var x: CGFloat?
    var y: CGFloat?
    var percent = 100
    var lock = false
  }
  static let shortcuts = ["Alt", "Ctrl", "1", "2", "3", "4", "Esc", "空格", "回车", "左键", "右键", "滚轮"]
  var selected = Set<String>()
  var eight = false
  var portrait = [String: Style]()
  var landscape = [String: Style]()
  static func directions(_ x: CGFloat, _ y: CGFloat) -> [Int] {
    guard x * x + y * y >= 0.04 else { return [] }
    var result = [Int]()
    if abs(y) > abs(x) * 0.41421356 { result.append(y < 0 ? 12 : 13) }
    if abs(x) > abs(y) * 0.41421356 { result.append(x < 0 ? 14 : 15) }
    return result
  }
  struct Key: Identifiable {
    var id: String
    var slot: Int?
    var column: Int
    var row: Int
    var joystick: Bool { id == "八向方向盘" }
    var mouse: Bool { ["左键", "右键", "滚轮"].contains(id) }
    @MainActor func title(_ pad: PadMapping) -> String {
      guard let slot else { return id }
      return PadMapping.labels[slot] + " → " + pad.bindings[slot]
    }
    func frame(_ size: CGSize, _ style: Style) -> CGRect {
      let side = min(size.width, size.height, (joystick ? 112 : 40) * CGFloat(style.percent) / 100)
      let w = size.width - side
      let h = size.height - side
      let offset = CGFloat(8 + 44 * column)
      let x = style.x.map { $0 * w } ?? ((slot ?? 12) < 4 ? w - offset : offset)
      let y =
        style.y.map { $0 * h }
        ?? (slot == nil && !joystick ? CGFloat(52 + 44 * row) : h - CGFloat(8 + 44 * row))
      return CGRect(x: max(0, min(w, x)), y: max(0, min(h, y)), width: side, height: side)
    }
  }
  func resetVisibleKeys(in draft: inout [String: Style]) {
    for key in keys { draft.removeValue(forKey: key.id) }
  }
  var keys: [Key] {
    var keys = [Key]()
    if eight {
      keys.append(Key(id: "八向方向盘", column: 0, row: 0))
    } else {
      for (i, label) in ["↑", "↓", "←", "→"].enumerated() {
        keys.append(Key(id: label, slot: 12 + i, column: [1, 1, 0, 2][i], row: i == 0 ? 1 : 0))
      }
    }
    for i in 0..<4 {
      keys.append(
        Key(id: ["A", "B", "X", "Y"][i], slot: i, column: [1, 0, 2, 1][i], row: [0, 1, 1, 2][i]))
    }
    for (i, label) in Self.shortcuts.filter({ selected.contains($0) }).enumerated() {
      keys.append(Key(id: label, column: i % 4, row: i / 4))
    }
    return keys
  }
}

struct ChoiceDialog: View {
  let title: String
  let items: [String]
  var labels: [String: String] = [:]
  let initial: Set<String>
  let save: (Set<String>) -> Void
  let dismiss: () -> Void
  @State var selection = Set<String>()
  var body: some View {
    ZStack {
      Color.black.opacity(0.55).ignoresSafeArea().onTapGesture(perform: dismiss)
      VStack(alignment: .leading, spacing: 0) {
        Text(title).font(.system(size: 20, weight: .medium)).padding(.horizontal, 24).frame(
          height: 56)
        ScrollView {
          VStack(spacing: 0) {
            ForEach(items, id: \.self) { item in
              Button {
                if !selection.insert(item).inserted { selection.remove(item) }
              } label: {
                HStack(spacing: 25) {
                  Image(systemName: selection.contains(item) ? "checkmark.square.fill" : "square")
                    .font(.system(size: 18)).foregroundStyle(
                      selection.contains(item) ? Color(hex: 0x008577) : Color.gray)
                  Text(labels[item] ?? item).font(.system(size: 16))
                  Spacer()
                }.padding(.horizontal, 26).frame(height: 48).contentShape(Rectangle())
              }.accessibilityLabel(labels[item] ?? item).accessibilityIdentifier("choice." + item)
                .accessibilityValue(selection.contains(item) ? "已选" : "未选")
            }
          }
        }.frame(maxHeight: CGFloat(items.count) * 48)
        HStack(spacing: 0) {
          Spacer()
          Button("取消", action: dismiss).frame(width: 64, height: 48)
          Button("保存") {
            save(selection)
            dismiss()
          }.frame(width: 64, height: 48)
        }.padding(.trailing, 12).font(.system(size: 14, weight: .medium)).foregroundStyle(
          Color(hex: 0x008577))
      }.buttonStyle(.plain).foregroundStyle(Color.black).frame(maxWidth: 360).tile(4).padding(
        .horizontal, 24
      ).padding(.vertical, 12)
    }.onAppear { selection = initial }
  }
}

struct ScreenPad: View {
  let pad: PadMapping
  @Binding var editing: Bool
  @State var draft = [String: PadProfile.Style]()
  @State private var discardedEdit: UUID?
  @State var picked: PadProfile.Key?
  @Environment(\.scenePhase) var phase
  var body: some View {
    GeometryReader { geo in
      let wide = geo.size.width > geo.size.height
      let stored = wide ? pad.screen.landscape : pad.screen.portrait
      ZStack(alignment: .top) {
        if editing { Color.black.opacity(0.15).contentShape(Rectangle()).onTapGesture {} }
        ForEach(pad.screen.keys) { key in
          let style = (editing ? draft : stored)[key.id] ?? PadProfile.Style()
          let rect = key.frame(geo.size, style)
          PadButton(
            pad: pad, key: key, style: style, editing: editing, rect: rect, canvas: geo.size,
            move: { draft[key.id] = $0 }, select: { picked = key }
          )
          .frame(width: rect.width, height: rect.height)
          .position(x: rect.midX, y: rect.midY)
        }.id(wide)
        if editing {
          VStack(spacing: 4) {
            HStack {
              Button("重置") { pad.screen.resetVisibleKeys(in: &draft) }
              Button("取消") { editing = false }
              Button("保存") {
                if wide { pad.screen.landscape = draft } else { pad.screen.portrait = draft }
                pad.saveScreen()
                editing = false
              }
            }.buttonStyle(.borderedProminent)
            Text(discardedEdit == nil ? "拖动按键调整位置，轻点设置大小和按压方式" : "已切换布局，未保存的调整已撤销")
              .font(.caption).foregroundStyle(.white).padding(4)
              .background(.black.opacity(0.6)).allowsHitTesting(false)
              .task(id: discardedEdit) {
                guard discardedEdit != nil else { return }
                UIAccessibility.post(notification: .announcement, argument: "已切换布局，未保存的调整已撤销")
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                discardedEdit = nil
              }
          }
        }
      }.frame(width: geo.size.width, height: geo.size.height)
        .onChange(of: editing, initial: true) {
          pad.clearScreen()
          discardedEdit = nil
          draft = stored
        }
        .onChange(of: wide) { wasWide, _ in
          let previous = wasWide ? pad.screen.landscape : pad.screen.portrait
          if editing && draft != previous { discardedEdit = UUID() }
          pad.clearScreen()
          picked = nil
          draft = stored
        }
        .confirmationDialog(
          (picked?.title(pad) ?? "") + " · 按键大小",
          isPresented: Binding(get: { picked != nil }, set: { if !$0 { picked = nil } }),
          titleVisibility: .visible, presenting: picked
        ) { key in
          ForEach([75, 100, 125, 150, 200], id: \.self) { value in
            Button(((draft[key.id]?.percent ?? 100) == value ? "✓ " : "") + String(value) + "%") {
              draft[key.id, default: .init()].percent = value
            }
          }
          if !key.joystick && !key.mouse {
            Button(draft[key.id]?.lock == true ? "改为按住生效" : "改为点按锁定") {
              draft[key.id, default: .init()].lock.toggle()
            }
          }
          Button("取消", role: .cancel) {}
        }
    }.onDisappear {
      pad.clearScreen()
      editing = false
    }
    .onChange(of: phase) { if phase != .active { pad.clearScreen() } }
  }
}

private struct PadButton: View {
  let pad: PadMapping
  let key: PadProfile.Key
  let style: PadProfile.Style
  let editing: Bool
  let rect: CGRect
  let canvas: CGSize
  let move: (PadProfile.Style) -> Void
  let select: () -> Void
  @GestureState var tracking = false
  @State var start: CGRect?
  @State var thumb = CGPoint.zero
  @State private var contact: UUID?
  @State private var previous = CGSize.zero
  var active: Bool { pad.touches[key.id] != nil || pad.mouseDrags[key.id] != nil }
  func dragMouse(_ translation: CGSize) {
    let id = contact ?? UUID()
    if contact == nil {
      contact = id
      pad.beginMouse(key.id, id: id)
    }
    let delta = CGPoint(x: translation.width - previous.width, y: translation.height - previous.height)
    previous = translation
    pad.dragMouse(key.id, id: id, delta: delta)
  }
  func send(_ down: Bool) {
    if let slot = key.slot {
      pad.touch(key.id, [slot], down)
    } else {
      pad.press(key.id, down ? [key.id] : [])
    }
  }
  // Once a drag starts, returning to its origin must not open the tap menu.
  func reposition(_ delta: CGSize) -> Bool {
    let origin = start ?? rect
    guard start != nil || hypot(delta.width, delta.height) > 5 else { return false }
    start = origin
    var next = style
    next.x = max(
      0, min(1, (origin.minX + delta.width) / max(1, canvas.width - origin.width)))
    next.y = max(
      0,
      min(1, (origin.minY + delta.height) / max(1, canvas.height - origin.height)))
    move(next)
    return true
  }
  func end() {
    start = nil
    thumb = .zero
    if let contact {
      pad.endMouse(key.id, id: contact)
      self.contact = nil
      previous = .zero
    }
    if !key.mouse && !editing && !style.lock { send(false) }
  }
  var body: some View {
    ZStack {
      if key.joystick {
        Circle().fill(Color(hex: 0x374351).opacity(0.67))
        ForEach(0..<4, id: \.self) { i in
          Path { p in
            let r = rect.width / 2
            p.move(to: CGPoint(x: r * 0.87, y: r * 0.29))
            p.addLine(to: CGPoint(x: r, y: r * 0.16))
            p.addLine(to: CGPoint(x: r * 1.13, y: r * 0.29))
          }.stroke(Color(hex: 0xdbe4ee), lineWidth: rect.width * 0.02).rotationEffect(
            .degrees(Double(i) * 90))
        }
        Circle().fill(Color(hex: 0xdbe4ee).opacity(0.93)).frame(
          width: rect.width * 0.28, height: rect.height * 0.28
        ).offset(x: thumb.x * rect.width * 0.31, y: thumb.y * rect.height * 0.31)
      } else {
        Circle().fill(active ? Color(hex: 0x1765ac) : Color(hex: 0x515c6a).opacity(0.6))
        Text(key.id).font(.system(size: 14)).foregroundStyle(.white)
      }
    }.contentShape(Circle()).accessibilityElement(children: .ignore).accessibilityLabel(key.title(pad))
      .accessibilityIdentifier("pad." + key.id).accessibilityAddTraits(.isButton)
      .gesture(
        DragGesture(minimumDistance: 0, coordinateSpace: editing ? .global : .local).updating(
          $tracking
        ) { _, state, _ in state = true }.onChanged { v in
          if editing {
            _ = reposition(v.translation)
          } else if key.joystick {
            let x = v.location.x * 2 / max(1, rect.width) - 1
            let y = v.location.y * 2 / max(1, rect.height) - 1
            let slots = PadProfile.directions(x, y)
            let norm = max(1, hypot(x, y))
            thumb = slots.isEmpty ? .zero : CGPoint(x: x / norm, y: y / norm)
            pad.touch(key.id, slots, !slots.isEmpty)
          } else if key.mouse {
            dragMouse(v.translation)
          } else if !style.lock && !active {
            send(true)
          }
        }.onEnded { v in
          if editing {
            if !reposition(v.translation) { select() }
          } else if key.mouse {
            if contact != nil { dragMouse(v.translation) }
          } else if style.lock {
            send(!active)
          }
          end()
        }
      ).onChange(of: tracking) { if !tracking { end() } }
  }
}
