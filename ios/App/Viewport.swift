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
  mutating func key(_ usage: Int, picture: CGSize, in view: CGSize) {
    let center = CGPoint(x: view.width / 2, y: view.height / 2)
    var target = center
    var scale: CGFloat = 1
    switch usage {
    case 46, 87, 103: scale = 1.25
    case 45, 86: scale = 0.8
    case 39, 98:
      self = Viewport()
      return
    case 80: target.x += 48
    case 79: target.x -= 48
    case 82: target.y += 48
    case 81: target.y -= 48
    default: return
    }
    move(picture, in: view, from: center, to: target, scale: scale)
  }
}

struct WheelSteps {
  var remainder = CGPoint.zero
  mutating func consume(_ delta: CGPoint, windows: Bool) -> (Int32, Int32, Int32)? {
    let factor: CGFloat = (windows ? 120 : 1) / 24
    guard delta.x.isFinite, delta.y.isFinite else { return nil }
    remainder.x += delta.x * factor
    remainder.y += delta.y * factor
    let x = Int32(max(-32767, min(32767, remainder.x)))
    let y = Int32(max(-32767, min(32767, remainder.y)))
    remainder.x -= CGFloat(x)
    remainder.y -= CGFloat(y)
    return x == 0 && y == 0 ? nil : (windows ? 4 : 3, x, y)
  }
}

/// The small mouse pad shares the desktop cursor, including when both fingers move independently.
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
              owner?.button(right, down: true, source: "virtual")
            }.onEnded { _ in release() }
        )
        .onChange(of: touching) { if !touching { release() } }
        .onDisappear { release() }
        .accessibilityElement(children: .ignore).accessibilityLabel(right ? "右键" : "左键")
        .accessibilityIdentifier(right ? "mouse.right" : "mouse.left").accessibilityAddTraits(
          .isButton
        )
        .accessibilityAction { session.surface?.click(right) }
    }
  }
}
