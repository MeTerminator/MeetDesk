import SwiftUI

/// The offset is a fraction of the scaled picture, so a rotation can preserve the viewing position.
struct Viewport: Equatable {
  private(set) var zoom: CGFloat = 1
  private(set) var pan = CGPoint.zero
  static func fit(_ image: CGSize, in view: CGSize) -> CGSize {
    let scale = min(view.width / max(1, image.width), view.height / max(1, image.height))
    return CGSize(width: max(1, image.width * scale), height: max(1, image.height * scale))
  }
  func frame(_ picture: CGSize, in view: CGSize) -> CGRect {
    func axis(_ length: CGFloat, _ available: CGFloat, _ offset: CGFloat) -> CGFloat {
      let limit = max(0, (length - available) / 2)
      return (available - length) / 2 + min(limit, max(-limit, offset * length))
    }
    let w = picture.width * zoom
    let h = picture.height * zoom
    return CGRect(
      x: axis(w, view.width, pan.x), y: axis(h, view.height, pan.y), width: w, height: h)
  }
  mutating func move(
    _ picture: CGSize, in view: CGSize, from: CGPoint, to: CGPoint, scale: CGFloat = 1
  ) {
    guard scale.isFinite, scale > 0, picture.width > 0, picture.height > 0 else { return }
    let rect = frame(picture, in: view)
    zoom = min(4, max(1, zoom * scale))
    let w = picture.width * zoom
    let h = picture.height * zoom
    func offset(
      _ origin: CGFloat, _ length: CGFloat, _ target: CGFloat, _ extent: CGFloat,
      _ available: CGFloat
    ) -> CGFloat {
      let fraction = (target - available / 2) / extent + 0.5 - origin / length
      let limit = max(0, (extent - available) / (2 * extent))
      return max(-limit, min(limit, fraction))
    }
    pan = CGPoint(
      x: offset(from.x - rect.minX, rect.width, to.x, w, view.width),
      y: offset(from.y - rect.minY, rect.height, to.y, h, view.height))
  }
  enum Navigation: String, CaseIterable {
    case zoomIn = "放大画面", zoomOut = "缩小画面"
    case left = "向左查看", right = "向右查看", up = "向上查看", down = "向下查看"
  }

  func canNavigate(_ action: Navigation, picture: CGSize, in view: CGSize) -> Bool {
    guard picture.width > 0, picture.height > 0, view.width > 0, view.height > 0 else { return false }
    let rect = frame(picture, in: view)
    switch action {
    case .zoomIn: return zoom < 4
    case .zoomOut: return zoom > 1
    case .left: return rect.minX < -0.001
    case .right: return rect.maxX > view.width + 0.001
    case .up: return rect.minY < -0.001
    case .down: return rect.maxY > view.height + 0.001
    }
  }

  mutating func navigate(_ action: Navigation, picture: CGSize, in view: CGSize, step: CGSize) {
    guard canNavigate(action, picture: picture, in: view) else { return }
    let center = CGPoint(x: view.width / 2, y: view.height / 2)
    var target = center
    var scale: CGFloat = 1
    switch action {
    case .zoomIn: scale = 1.25
    case .zoomOut: scale = 0.8
    case .left: target.x += step.width
    case .right: target.x -= step.width
    case .up: target.y += step.height
    case .down: target.y -= step.height
    }
    move(picture, in: view, from: center, to: target, scale: scale)
  }

  mutating func key(_ usage: Int, picture: CGSize, in view: CGSize) {
    let action: Navigation
    switch usage {
    case 46, 87, 103: action = .zoomIn
    case 45, 86: action = .zoomOut
    case 39, 98:
      self = Viewport()
      return
    case 80: action = .left
    case 79: action = .right
    case 82: action = .up
    case 81: action = .down
    default: return
    }
    navigate(action, picture: picture, in: view, step: CGSize(width: 48, height: 48))
  }
}

/// The floating pad shares the canvas cursor. A separate finger can hold either mouse button.
struct VirtualMouse: View {
  let session: Session
  var body: some View {
    VStack(spacing: 0) {
      Text("触控板").font(.system(size: 14)).frame(width: 100, height: 62)
        .overlay { MiniPad(session: session) }
      HStack(spacing: 0) {
        MouseKey(session: session, right: false)
        MouseKey(session: session, right: true)
      }
    }.foregroundStyle(.white).tile(12, Color(hex: 0x293441).opacity(0.73))
  }
  private struct MiniPad: UIViewRepresentable {
    let session: Session
    func makeUIView(context: Context) -> RemoteInput.Surface {
      let v = RemoteInput.Surface()
      v.small = true
      v.trackpad = true
      v.s = session
      v.isAccessibilityElement = true
      v.accessibilityLabel = "虚拟触控板"
      return v
    }
    func updateUIView(_ v: RemoteInput.Surface, context: Context) { v.s = session }
    static func dismantleUIView(_ v: RemoteInput.Surface, coordinator: ()) { v.releaseAll() }
  }
  private struct MouseKey: View {
    let session: Session
    let right: Bool
    @GestureState var touching = false
    @State var owner: RemoteInput.Surface?
    func release() {
      owner?.button(right, down: false, source: "virtual")
      owner = nil
    }
    var body: some View {
      Text(right ? "右键" : "左键").font(.system(size: 14, weight: .medium))
        .frame(width: 44, height: 38).tile(5, Color(hex: touching ? 0x2165b6 : 0x424e5b))
        .frame(width: 50, height: 48).contentShape(Rectangle())
        .gesture(
          DragGesture(minimumDistance: 0).updating($touching) { _, state, _ in state = true }
            .onChanged { _ in
              guard owner == nil else { return }
              owner = session.surface
              owner?.prepareOverlayPress()
              owner?.button(right, down: true, source: "virtual")
            }.onEnded { _ in release() }
        )
        .onChange(of: touching) { if !touching { release() } }
        .onDisappear { release() }
        .accessibilityElement(children: .ignore).accessibilityLabel(right ? "右键" : "左键")
        .accessibilityIdentifier(right ? "mouse.right" : "mouse.left").accessibilityAddTraits(
          .isButton
        )
        .accessibilityAction {
          session.surface?.prepareOverlayPress()
          session.surface?.click(right)
        }
    }
  }
}

enum DisplayGesture: Equatable {
  case choose, previous, next

  static func resolve(_ translation: CGSize) -> Self? {
    let dx = abs(translation.width), dy = abs(translation.height)
    if max(dx, dy) <= 8 { return .choose }
    guard dy >= 28, dy > dx else { return nil }
    return translation.height < 0 ? .next : .previous
  }
}

struct DisplayPageKey {
  private var pressed: Int?

  mutating func begin(_ usage: Int, modified: Bool) {
    if !modified && (usage == 75 || usage == 78) { pressed = usage }
  }

  mutating func end(_ usage: Int, modified: Bool) -> Bool {
    guard pressed == usage else { return false }
    pressed = nil
    return !modified
  }
}

enum DesktopAction: String, Hashable {
  case pointer, back, windows, desktop, keyboard, terminal, tunnel, controls
  static func adjacentDisplay(_ index: Int, count: Int, next: Bool) -> Int? {
    guard count > 1, (0..<count).contains(index) else { return nil }
    return next ? (index + 1) % count : (index == 0 ? count - 1 : index - 1)
  }
  static func items(control: Bool, android: Bool, terminal: Bool, tunnel: Bool, landscape: Bool)
    -> [Self]
  {
    var items: [Self] = []
    if control {
      items.append(.pointer)
      items += android ? [.back] : [.windows, .desktop]
      items.append(.keyboard)
    }
    if terminal { items.append(.terminal) }
    if tunnel { items.append(.tunnel) }
    items.append(.controls)
    return landscape ? Array(items.reversed()) : items
  }
  func label(short: Bool, trackpad: Bool, nativeTouch: Bool) -> String {
    switch self {
    case .pointer:
      if nativeTouch { return short ? "多点" : "多点触控" }
      if trackpad { return short ? "指针" : "鼠标指针" }
      return short ? "触控" : "屏幕触控"
    case .back: return short ? "返回" : "远端返回"
    case .windows: return short ? "窗口" : "窗口总览"
    case .desktop: return short ? "桌面" : "显示桌面"
    case .keyboard: return "键盘"
    case .terminal: return "终端"
    case .tunnel: return short ? "映射" : "端口映射"
    case .controls: return "操作"
    }
  }
  func move(_ step: Int, in items: [Self]) -> Self? {
    guard !items.isEmpty else { return nil }
    let index = items.firstIndex(of: self) ?? 0
    return items[(index + items.count + step % items.count) % items.count]
  }
}
