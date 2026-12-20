import SwiftUI

struct WirelessInvitationView: View {
  let invitation: WirelessInvitation
  let answer: (Bool) -> Void

  var body: some View {
    ZStack {
      Color.black.opacity(0.36).ignoresSafeArea()
      GeometryReader { geo in
        ScrollView {
          card(compact: geo.size.height < 420)
            .frame(maxWidth: .infinity, minHeight: geo.size.height)
        }.scrollBounceBehavior(.basedOnSize)
      }
    }.accessibilityAddTraits(.isModal)
  }

  private func card(compact: Bool) -> some View {
    VStack(spacing: 14) {
      if !compact {
        Image(systemName: "display.2").font(.system(size: 35, weight: .medium))
          .foregroundStyle(Color.accentMD).frame(width: 76, height: 76)
          .background(Color(hex: 0xe9f1ff), in: Circle()).accessibilityHidden(true)
      }
      Text("无线副屏邀请").font(.title2.bold())
      VStack(spacing: 4) {
        Text(verbatim: invitation.name).font(.headline).lineLimit(3)
        Text("同账号电脑 · ID \(invitation.device.suffix(6))").font(.caption).foregroundStyle(Color.muted)
      }
      Text("这台电脑想将本机用作扩展屏。接受后，电脑会新建一个显示屏，你在画面上的触控会发送给电脑。")
        .font(.callout).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
      HStack(spacing: 12) {
        Button { answer(false) } label: { Text("拒绝").mdButton() }.keyboardShortcut(.cancelAction)
        Button { answer(true) } label: { Text("接受并连接").mdButton(true) }
      }
    }.multilineTextAlignment(.center).foregroundStyle(Color.ink).buttonStyle(.plain)
      .padding(22).frame(maxWidth: 370).tile(24).padding(16)
  }
}

struct WirelessScreen: View {
  let session: Session
  let exit: () -> Void
  @Environment(\.scenePhase) private var phase

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if let picture = session.image, session.wireless?.connected == true, !session.closed {
        GeometryReader { geo in
          let size = geo.size
          let panel = Viewport.fit(CGSize(width: picture.width, height: picture.height), in: size)
          let rect = Viewport().frame(panel, in: size)
          DesktopPicture(image: picture, hdr: false, screen: session.screen, cursor: session.visibleCursor,
            shape: session.cursorShape, rect: rect, size: size)
          WirelessSurface(session: session, rect: rect).frame(width: size.width, height: size.height)
            .accessibilityLabel("可触控扩展屏")
        }.ignoresSafeArea().privacySensitive()
        VStack {
          HStack {
            Spacer()
            Button(action: exit) {
              Label("断开", systemImage: "xmark.circle.fill").font(.callout.weight(.medium))
                .padding(.horizontal, 14).frame(minHeight: 44)
                .background(.black.opacity(0.65), in: Capsule())
            }
          }.padding(10)
          Spacer()
        }
      } else {
        VStack(spacing: 16) {
          if session.closed {
            Image(systemName: "display.trianglebadge.exclamationmark").font(.largeTitle)
            Text("无线副屏已断开").font(.title2.bold())
          } else {
            ProgressView().tint(.white)
            Text(verbatim: session.device.name).font(.title2.bold())
          }
          Text(session.failure ?? session.status).font(.body).foregroundStyle(.white.opacity(0.86))
          Button(session.closed ? "关闭" : "取消", action: exit)
            .buttonStyle(.borderedProminent).controlSize(.large)
        }.multilineTextAlignment(.center).padding(24)
      }
    }.foregroundStyle(.white).buttonStyle(.plain).statusBarHidden()
      .persistentSystemOverlays(.hidden)
      .task { await session.run() }
      .onChange(of: phase, initial: true) {
        session.setForeground(phase == .active)
        if phase == .background { session.finish("应用已进入后台") }
      }
      .onDisappear { session.finish() }
  }
}

// A dedicated one-contact surface has no keyboard, display cycling, cursor
// capture or shortcuts. A gesture must start inside the fitted image.
private struct WirelessSurface: UIViewRepresentable {
  let session: Session
  let rect: CGRect
  func makeUIView(context: Context) -> Surface { Surface() }
  func updateUIView(_ view: Surface, context: Context) {
    if view.rect != rect || !session.acceptsInput { view.cancel() }
    view.session = session
    view.rect = rect
    session.cancelWirelessTouch = { [weak view] in view?.cancel() }
  }
  static func dismantleUIView(_ view: Surface, coordinator: ()) { view.cancel() }

  final class Surface: UIView {
    weak var session: Session?
    var rect = CGRect.zero
    private var finger: UITouch?
    private var last = CGPoint.zero

    private func send(_ phase: Hbb_MeetDeskTouch.Phase, _ touch: UITouch) {
      last = touch.location(in: self)
      session?.wirelessTouch(phase, at: last, in: rect)
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
      guard finger == nil, let touch = touches.first, session?.acceptsInput == true,
        rect.contains(touch.location(in: self)) else { return }
      finger = touch
      send(.down, touch)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
      guard let finger, touches.contains(finger) else { return }
      send(.move, finger)
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
      guard let touch = finger, touches.contains(touch) else { return }
      send(.up, touch)
      finger = nil
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { cancel() }
    func cancel() {
      guard finger != nil else { return }
      session?.wirelessTouch(.cancel, at: last, in: rect)
      finger = nil
    }
  }
}

extension Session {
  func wirelessTouch(_ phase: Hbb_MeetDeskTouch.Phase, at point: CGPoint, in rect: CGRect) {
    guard wireless != nil, acceptsInput, !rect.isEmpty, phase != .down || rect.contains(point) else { return }
    let position = CGPoint(x: min(1, max(0, (point.x - rect.minX) / rect.width)),
      y: min(1, max(0, (point.y - rect.minY) / rect.height)))
    let x = Int32(clamping: Int(screen.x) + Int((position.x * CGFloat(screen.width - 1)).rounded()))
    let y = Int32(clamping: Int(screen.y) + Int((position.y * CGFloat(screen.height - 1)).rounded()))
    if peer.meetdeskTouchSupported {
      post(.with {
        $0.pointerDeviceEvent.meetdeskTouch = .with { $0.phase = phase; $0.x = x; $0.y = y }
      })
    } else {
      // Hosts without native touch still support direct clicks and dragging.
      if phase != .cancel {
        cursor = position
        post(.with { $0.mouseEvent = .with { $0.mask = 0; $0.x = x; $0.y = y } })
      }
      if phase != .move {
        post(.with { $0.mouseEvent = .with { $0.mask = phase == .down ? 9 : 10; $0.x = x; $0.y = y } })
      }
    }
  }
}
