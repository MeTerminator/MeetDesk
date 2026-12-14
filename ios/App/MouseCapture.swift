import GameController
import UIKit

struct MouseDelta {
  private var x: Double = 0
  private var y: Double = 0

  mutating func consume(_ dx: Float, _ dy: Float) -> (Int32, Int32)? {
    guard dx.isFinite, dy.isFinite else { return nil }
    // GameController uses positive Y up. The remote desktop uses positive Y down.
    x = min(32767, max(-32767, x + Double(dx)))
    y = min(32767, max(-32767, y - Double(dy)))
    let horizontal = Int32(x)
    let vertical = Int32(y)
    x -= Double(horizontal)
    y -= Double(vertical)
    return horizontal == 0 && vertical == 0 ? nil : (horizontal, vertical)
  }
}

// Present above the SwiftUI host so UIKit consults this controller for pointer lock.
final class MouseCapture: UIViewController {
  weak var surface: RemoteInput.Surface?
  private var inputs: [GCMouseInput] = []
  private var stopped = false
  private var timeout: Task<Void, Never>?
  override var prefersPointerLocked: Bool { !stopped }
  override var canBecomeFirstResponder: Bool { true }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .clear
    let button = UIButton(type: .system)
    button.configuration = .filled()
    button.configuration?.title = "释放鼠标 · Esc"
    button.configuration?.baseBackgroundColor = .black.withAlphaComponent(0.75)
    button.addTarget(self, action: #selector(stop), for: .touchUpInside)
    button.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(button)
    NSLayoutConstraint.activate([
      button.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
      button.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
    ])
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard !stopped else { return }
    becomeFirstResponder()
    let center = NotificationCenter.default
    center.addObserver(
      self, selector: #selector(lockChanged), name: UIPointerLockState.didChangeNotification,
      object: nil)
    center.addObserver(self, selector: #selector(stop), name: .GCMouseDidDisconnect, object: nil)
    center.addObserver(
      self, selector: #selector(stop), name: UIWindow.didResignKeyNotification, object: view.window)
    timeout = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
      guard let self, inputs.isEmpty, !stopped else { return }
      surface?.s?.hostControls.notice = "系统未允许捕获鼠标，请检查鼠标连接并使用全屏窗口"
      stop()
    }
    setNeedsUpdateOfPrefersPointerLocked()
    lockChanged()
  }

  private var locked: Bool {
    !stopped && view.window?.isKeyWindow == true
      && view.window?.windowScene?.pointerLockState?.isLocked == true
      && surface?.s?.canCaptureMouse == true
  }
  @objc private func lockChanged() {
    guard locked else {
      if !inputs.isEmpty { stop() }
      return
    }
    guard inputs.isEmpty else { return }
    inputs = GCMouse.mice().compactMap { $0.mouseInput }
    surface?.s?.mouseCaptured = !inputs.isEmpty
    for (index, input) in inputs.enumerated() {
      var delta = MouseDelta()
      input.mouseMovedHandler = { [weak self] _, dx, dy in
        guard let self, locked, let (x, y) = delta.consume(dx, dy) else { return }
        surface?.relativeMouse(x, y)
      }
      input.scroll.valueChangedHandler = { [weak self] _, x, y in
        guard let self, locked else { return }
        surface?.scroll(CGPoint(x: CGFloat(x) * 24, y: CGFloat(y) * 24), source: .hardware)
      }
      var buttons: [GCControllerButtonInput?] = [
        input.leftButton, input.rightButton, input.middleButton,
      ]
      buttons += (input.auxiliaryButtons ?? []).prefix(2).map { Optional($0) }
      for (slot, button) in buttons.enumerated() {
        button?.pressedChangedHandler = { [weak self] _, _, down in
          guard let self, locked else { return }
          surface?.updateButtons("capture-\(index)-\(slot)", mask: down ? 1 << slot : 0)
        }
      }
    }
  }

  override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    if presses.contains(where: { $0.key?.keyCode == .keyboardEscape }) {
      stop()
    } else if locked {
      surface?.pressesBegan(presses, with: event)
    }
  }
  override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    surface?.pressesEnded(presses, with: event)
  }
  override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { stop() }
  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    stop()
  }
  @objc func stop() {
    guard !stopped else { return }
    stopped = true
    timeout?.cancel()
    NotificationCenter.default.removeObserver(self)
    for input in inputs {
      input.mouseMovedHandler = nil
      input.scroll.valueChangedHandler = nil
      input.leftButton.pressedChangedHandler = nil
      input.rightButton?.pressedChangedHandler = nil
      input.middleButton?.pressedChangedHandler = nil
      for button in (input.auxiliaryButtons ?? []).prefix(2) { button.pressedChangedHandler = nil }
    }
    inputs.removeAll()
    surface?.s?.mouseCaptured = false
    surface?.capture = nil
    surface?.releaseAll()
    setNeedsUpdateOfPrefersPointerLocked()
    if presentingViewController != nil && !isBeingDismissed {
      dismiss(animated: false) { [weak surface] in
        if let surface, surface.wantsKeyboard, surface.window != nil {
          surface.becomeFirstResponder()
        }
      }
    }
  }
}
