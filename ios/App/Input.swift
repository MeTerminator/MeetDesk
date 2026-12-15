import GameController
import SwiftUI

// UIKit can keep delivering a gesture after the Sunshine connection changes.
// Track only contacts whose down event belongs to the current stream.
struct NativeContacts<Finger: Hashable> {
  private var active = [Finger: UInt32]()
  private var serial: UInt32 = 0
  var isEmpty: Bool { active.isEmpty }

  func acceptsDown(continuing: Bool) -> Bool { !continuing || !active.isEmpty }

  mutating func id(for finger: Finger, kind: UInt8) -> UInt32? {
    switch kind {
    case 1:
      guard active[finger] == nil else { return nil }
      serial &+= 1
      active[finger] = serial
      return serial
    case 2, 4: return active.removeValue(forKey: finger)
    case 3: return active[finger]
    default: return nil
    }
  }

  mutating func cancel() -> Bool {
    guard !active.isEmpty else { return false }
    active.removeAll()
    return true
  }
}

struct RemoteInput: UIViewRepresentable {
  let session: Session
  let trackpad: Bool
  let multitouch: Bool
  let forwardKeys: Bool
  let physicalKeys: Bool
  let toolbarFocused: Bool
  @Binding var viewport: Viewport
  let picture: CGSize
  let canvasSize: CGSize
  var toolbar: () -> Void
  var toolbarInput: (Int, Bool, Bool) -> Bool
  var interaction: () -> Void
  func makeUIView(context: Context) -> Surface { Surface() }
  func updateUIView(_ v: Surface, context: Context) {
    v.s = session
    session.surface = v
    let watch = !session.acceptsInput
    if v.multitouch != multitouch || v.trackpad != trackpad || v.watch != watch { v.releaseAll() }
    v.watch = watch
    if v.forwardKeys && !forwardKeys { v.releaseAll() }
    v.forwardKeys = forwardKeys
    v.wantsKeyboard = physicalKeys
    v.toolbarFocused = toolbarFocused
    v.multitouch = multitouch
    v.trackpad = trackpad
    v.viewport = viewport
    v.picture = picture
    v.canvasSize = canvasSize
    v.changed = { viewport = $0 }
    v.toolbar = toolbar
    v.toolbarInput = toolbarInput
    v.interaction = interaction
    v.isAccessibilityElement = true
    v.accessibilityIdentifier = "remote.canvas"
    v.accessibilityLabel = watch ? "观看画面" : "远控画面"
    v.refreshNavigation()
    v.accessibilityTraits = watch ? [.adjustable, .image] : [.image]
    // Changing focus during updateUIView can re-enter SwiftUI's focused text field.
    if v.capture == nil && v.isFirstResponder != physicalKeys {
      DispatchQueue.main.async { [weak v] in
        guard let v, v.capture == nil, v.window != nil, v.wantsKeyboard != v.isFirstResponder else { return }
        if v.wantsKeyboard { v.becomeFirstResponder() } else { _ = v.resignFirstResponder() }
      }
    }
  }
  static func dismantleUIView(_ v: Surface, coordinator: ()) {
    v.refresh.stop()
    v.releaseAll()
  }
  final class Surface: UIView {
    let refresh = DesktopRefresh()
    weak var s: Session?
    var forwardKeys = false
    var wantsKeyboard = false, watch = false, small = false, trackpad = false, multitouch = false
    var viewport = Viewport(), picture = CGSize.zero
    var changed: ((Viewport) -> Void)?
    var toolbar: (() -> Void)?
    var toolbarInput: ((Int, Bool, Bool) -> Bool)?
    var toolbarFocused = false
    private var pageKey = DisplayPageKey()
    private var toolbarPending = false
    // nil until the first down. Repeats and the matching up keep that destination.
    private var localEscape: Bool?
    var interaction: (() -> Void)?
    // Sample activity at timer expiry instead of rebuilding SwiftUI for every mouse report.
    static let toolbarTimeout: Duration = .milliseconds(5500)
    private var lastActivity: ContinuousClock.Instant?
    func notePointerActivity() { main.lastActivity = .now }
    func remainingToolbarDelay(at now: ContinuousClock.Instant = .now) -> Duration {
      if pointerActive { return Self.toolbarTimeout }
      guard let lastActivity else { return .zero }
      return max(.zero, now.duration(to: lastActivity + Self.toolbarTimeout))
    }
    var last = CGPoint(x: 0.5, y: 0.5)
    private var contacts = NativeContacts<UITouch>()
    // ID zero belongs to single-finger screen mode. Tablet IDs start at one.
    private enum ScreenChannel { case sunshine, rustDesk }
    private var screenContact: ScreenChannel?

    private func desktopPoint(_ pos: CGPoint, on screen: Hbb_DisplayInfo) -> (Int32, Int32) {
      let x = Int(screen.x) + Int((pos.x * CGFloat(max(1, screen.width) - 1)).rounded())
      let y = Int(screen.y) + Int((pos.y * CGFloat(max(1, screen.height) - 1)).rounded())
      return (Int32(clamping: x), Int32(clamping: y))
    }

    private func sendScreenContact(_ phase: Hbb_MeetDeskTouch.Phase, at point: CGPoint) {
      guard let s, let channel = screenContact else { return }
      let p = normalize(point)
      if channel == .sunshine {
        guard s.streaming else { return }
        let kind: UInt8
        switch phase {
        case .down: kind = 1
        case .up: kind = 2
        case .move: kind = 3
        case .cancel: kind = 7
        default: return
        }
        mdTouch(kind, 0, Float(p.x), Float(p.y), 0.5)
      } else {
        let (x, y) = desktopPoint(p, on: s.screen)
        s.post(.with {
          $0.pointerDeviceEvent.meetdeskTouch = .with {
            $0.phase = phase
            $0.x = x
            $0.y = y
          }
        })
      }
    }

    private var keyboard = HardwareKeyboard()
    private var pointerFlags = [Hbb_ControlKey]()
    private var mouseModifiers: [Hbb_ControlKey] {
      let mapped = s?.mapping.pressed.compactMap { KeyboardState.modifierCodes[$0] } ?? []
      return keyboard.mouseModifiers(forwardKeys ? pointerFlags + mapped : mapped)
    }
    private var buttons = PointerButtons()
    private var tapModifiers = [Hbb_ControlKey]()
    private var startedAt: TimeInterval = 0
    private var wheel = WheelSteps()
    private var fingers = [UITouch: CGPoint]()
    private var start = CGPoint.zero, previous = CGPoint.zero
    private var distance: CGFloat?
    private var scrollCancelled = false
    private var moved = false, consumed = false, second = false, relative = false,
      heldStroke = false, indirect = false
    private var holdTask: Task<Void, Never>?, tapTask: Task<Void, Never>?
    private var tapLocation = CGPoint.zero
    private var tapEndedAt: TimeInterval = 0
    private static let doubleTapMilliseconds = 300
    private weak var trackpadOwner: Surface?
    private var hoverPoint: CGPoint?
    private var main: Surface { small ? s?.surface ?? self : self }
    var canvasSize: CGSize?
    var rect: CGRect {
      guard picture.width > 0 else { return bounds }
      // The portrait trackpad extends above the canvas into the safe area.
      // Its bottom edge is still aligned with the rendered picture's container.
      let size = canvasSize ?? bounds.size
      return viewport.frame(picture, in: size).offsetBy(dx: 0, dy: bounds.height - size.height)
    }
    override var canBecomeFirstResponder: Bool { true }
    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window == nil {
        refresh.stop()
        releaseAll()
      } else {
        displayChanged()
        if wantsKeyboard && !isFirstResponder { becomeFirstResponder() }
      }
    }
    @objc private func displayChanged() {
      // Let SwiftUI finish moving the canvas to its new window first.
      DispatchQueue.main.async { [weak self] in
        guard let self, !small, window != nil, let s, s.surface === self else { return }
        s.refreshStreamDisplay()
      }
    }
    init() {
      super.init(frame: .zero)
      isMultipleTouchEnabled = true
      for kind: UIScrollTypeMask in [.continuous, .discrete] {
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrollWheel(_:)))
        scroll.allowedScrollTypesMask = kind
        scroll.allowedTouchTypes = []
        scroll.cancelsTouchesInView = false
        addGestureRecognizer(scroll)
      }
      addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover(_:))))
      for name in [UIScreen.modeDidChangeNotification,
        UIScreen.referenceDisplayModeStatusDidChangeNotification, UIApplication.didBecomeActiveNotification]
      {
        NotificationCenter.default.addObserver(
          self, selector: #selector(displayChanged), name: name, object: nil)
      }
      NotificationCenter.default.addObserver(
        self, selector: #selector(releaseKeyboard), name: .GCKeyboardDidDisconnect, object: nil)
      NotificationCenter.default.addObserver(
        self, selector: #selector(releaseAll), name: UIApplication.willResignActiveNotification,
        object: nil)
    }
    required init?(coder: NSCoder) { return nil }
    func normalize(_ p: CGPoint) -> CGPoint {
      let r = rect
      return CGPoint(
        x: min(1, max(0, (p.x - r.minX) / max(1, r.width))),
        y: min(1, max(0, (p.y - r.minY) / max(1, r.height))))
    }
    func pointer(_ mask: Int32, _ pos: CGPoint, modifiers snapshot: [Hbb_ControlKey]? = nil) {
      guard let s, s.acceptsInput, !watch else { return }
      notePointerActivity()
      last = pos
      if mask == 0 { s.cursor = pos }
      let (x, y) = desktopPoint(pos, on: s.screen)
      let modifiers = snapshot ?? mouseModifiers
      s.post(
        .with {
          $0.mouseEvent.mask = mask
          $0.mouseEvent.x = x
          $0.mouseEvent.y = y
          $0.mouseEvent.modifiers = modifiers
        })
    }
    var buttonHeld: Bool { buttons.held }
    // A stationary drag produces no move events. Keep the viewport stable until lift.
    var pointerActive: Bool {
      buttonHeld || screenContact != nil || !contacts.isEmpty || !fingers.isEmpty || trackpadOwner?.fingers.isEmpty == false
        || s?.mapping.mouseDrags.isEmpty == false
    }
    func updateButtons(_ source: String, mask: Int, modifiers: [Hbb_ControlKey]? = nil) {
      guard mask == 0 || (s?.acceptsInput == true && !watch) else { return }
      if mask != 0 { cancelPendingTap() }
      for event in buttons.update(source, mask: mask) {
        pointer(event, last, modifiers: modifiers)
      }
    }
    func button(_ right: Bool, down: Bool, source: String) {
      let bit = right ? 2 : 1
      updateButtons(source + String(bit), mask: down ? bit : 0)
    }
    private func cancelPendingTap() {
      // An unconfirmed tap must not click at a new pointer location.
      trackpadOwner?.tapTask?.cancel()
      trackpadOwner?.tapTask = nil
    }
    func prepareOverlayPress() {
      cancelPendingTap()
      anchorPointer()
    }
    func click(_ right: Bool, at position: CGPoint? = nil, modifiers: [Hbb_ControlKey]? = nil) {
      let mask = right ? 2 : 1
      guard !buttons.holds(mask) else { return }
      // The host applies button events at its current cursor, ignoring their x/y.
      pointer(0, position ?? last, modifiers: modifiers)
      updateButtons("click", mask: mask, modifiers: modifiers)
      updateButtons("click", mask: 0, modifiers: modifiers)
    }
    func anchorPointer() {
      guard !buttonHeld, let cursor = s?.cursor,
        (0...1).contains(cursor.x), (0...1).contains(cursor.y) else { return }
      last = cursor
    }
    func movePointer(_ delta: CGPoint) {
      let r = rect
      pointer(
        0,
        CGPoint(
          x: max(0, min(1, last.x + delta.x / max(1, r.width))),
          y: max(0, min(1, last.y + delta.y / max(1, r.height)))))
    }
    func scroll(_ delta: CGPoint, source: WheelSteps.Source = .touch) {
      guard let s, s.acceptsInput, !watch else { return }
      if delta != .zero {
        if source == .hardware { cancelPendingTap() }
        notePointerActivity()
      }
      guard let (mask, x, y) = wheel.consume(
          delta, windows: s.peer.platform.lowercased().contains("windows"), source: source,
          modifiers: mouseModifiers)
      else { return }
      let modifiers = mouseModifiers
      s.post(
        .with {
          $0.mouseEvent.mask = mask
          $0.mouseEvent.x = x
          $0.mouseEvent.y = y
          $0.mouseEvent.modifiers = modifiers
        })
    }
    private var actions = [Viewport.Navigation]()
    func refreshNavigation() {
      let value = "\(Int((viewport.zoom * 100).rounded()))%"
      if accessibilityValue != value { accessibilityValue = value }
      let available = Viewport.Navigation.allCases.filter {
        watch && viewport.canNavigate($0, picture: picture, in: bounds.size)
      }
      guard actions != available else { return }
      actions = available
      accessibilityCustomActions = available.map { action in
        UIAccessibilityCustomAction(name: action.rawValue) { [weak self] _ in
          self?.navigate(action) ?? false
        }
      }
    }
    override func layoutSubviews() {
      super.layoutSubviews()
      if !small { refreshNavigation() }
    }
    private func publishViewport() {
      refreshNavigation()
      changed?(viewport)
    }
    func transform(_ from: CGPoint, _ to: CGPoint, _ scale: CGFloat = 1) {
      viewport.move(picture, in: bounds.size, from: from, to: to, scale: scale)
      publishViewport()
    }
    func fitDesktop() {
      // Discard local pan/pinch contacts but keep remote clicks, drags and scrolling alive.
      if watch || !trackpad {
        distance = nil
        if watch || fingers.count >= 2 {
          fingers.removeAll()
          consumed = true
        }
      }
      viewport = Viewport()
      publishViewport()
    }
    func localKey(_ usage: Int) {
      guard watch else { return }
      if usage == 39 || usage == 98 { return fitDesktop() }
      viewport.key(usage, picture: picture, in: bounds.size)
      publishViewport()
    }
    @discardableResult private func navigate(_ action: Viewport.Navigation) -> Bool {
      let size = bounds.size
      guard watch, viewport.canNavigate(action, picture: picture, in: size) else { return false }
      interaction?()
      viewport.navigate(action, picture: picture, in: size,
        step: CGSize(width: size.width / 2, height: size.height / 2))
      publishViewport()
      return true
    }
    override func accessibilityIncrement() { navigate(.zoomIn) }
    override func accessibilityDecrement() { navigate(.zoomOut) }
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
      let moved: Bool
      switch direction {
      case .left: moved = navigate(.left)
      case .right: moved = navigate(.right)
      case .up: moved = navigate(.up)
      case .down: moved = navigate(.down)
      default: return false
      }
      if moved && UIAccessibility.isVoiceOverRunning {
        UIAccessibility.post(notification: .pageScrolled, argument: accessibilityValue)
      }
      return moved
    }
    @objc func hover(_ g: UIHoverGestureRecognizer) {
      pointerFlags = g.modifierFlags.remoteKeys
      defer { pointerFlags = [] }
      hoverPoint = g.state == .ended ? nil : g.location(in: self)
      if !watch && !small, let point = hoverPoint, rect.contains(point) {
        cancelPendingTap()
        pointer(0, normalize(point))
      }
    }
    @objc func scrollWheel(_ g: UIPanGestureRecognizer) {
      let delta = g.translation(in: self)
      g.setTranslation(.zero, in: self)
      hardwareScroll(delta, discrete: g.allowedScrollTypesMask == .discrete,
        focus: hoverPoint ?? g.location(in: self), modifiers: g.modifierFlags)
    }
    func hardwareScroll(_ delta: CGPoint, discrete: Bool, focus: CGPoint,
      modifiers: UIKeyModifierFlags = []) {
      if watch {
        if delta != .zero { notePointerActivity() }
        if discrete {
          transform(focus, focus, pow(1.25, delta.y / 24))
        } else {
          transform(.zero, delta)
        }
      } else {
        main.pointerFlags = modifiers.remoteKeys
        if !small && rect.contains(focus) {
          cancelPendingTap()
          pointer(0, normalize(focus))
        }
        main.scroll(delta, source: .hardware)
        main.pointerFlags = []
      }
    }
    private var source: String { small ? "mini" : "canvas" }
    // The canvas and floating pad share one cursor and one pending tap.
    private func claimTrackpad() {
      guard trackpad, !watch, main.trackpadOwner !== self else { return }
      main.trackpadOwner?.cancelTrackpad()
      main.trackpadOwner = self
    }
    private func cancelTrackpad() {
      tapTask?.cancel()
      tapTask = nil
      fingers.removeAll()
      cancelStroke()
      if main.trackpadOwner === self { main.trackpadOwner = nil }
    }
    func begin(_ point: CGPoint, mouse: Bool = false, mask: Int = 1, timestamp: TimeInterval = 0) {
      if mouse {
        // An indirect press owns its hardware button until its own release.
        if let owner = main.trackpadOwner, owner !== self { owner.cancelTrackpad() }
        if main.trackpadOwner === self { main.trackpadOwner = nil }
        tapTask?.cancel()
        tapTask = nil
      } else {
        claimTrackpad()
      }
      scrollCancelled = false
      startedAt = timestamp
      previous = point
      start = point
      moved = false
      consumed = false
      indirect = mouse
      second = false
      if watch {
        consumed = mouse && (mask & 1 == 0 || viewport.zoom <= 1)
        return
      }
      heldStroke = main.buttonHeld && !mouse
      relative = (trackpad && !mouse) || heldStroke
      // A host-side move or a re-created canvas can leave last at a stale position.
      // Anchor once per stroke so delayed host updates cannot interrupt a drag.
      if relative && !heldStroke { main.anchorPointer() }
      if !relative && !rect.contains(point) {
        consumed = true
        return
      }
      if !relative && !mouse {
        main.cancelPendingTap()
        guard !small, let s, s.supportsScreenTouch, s.acceptsInput else {
          consumed = true
          return
        }
        s.cancelText()
        screenContact = s.supportsNativeTouch ? .sunshine : .rustDesk
        sendScreenContact(.down, at: point)
        return
      }
      if mouse {
        pointer(0, normalize(point))
        updateButtons(source, mask: mask == 0 ? 1 : mask)
        return
      }
      let pending = tapTask != nil
      tapTask?.cancel()
      tapTask = nil
      let interval = timestamp - tapEndedAt
      let timely = tapEndedAt == 0 || timestamp == 0
        || (0...Double(Self.doubleTapMilliseconds) / 1000).contains(interval)
      second = pending && timely && !heldStroke
        && hypot(point.x - tapLocation.x, point.y - tapLocation.y) < 60
      if pending && !second && !heldStroke { main.click(false, modifiers: tapModifiers) }
      guard !heldStroke else { return }
      holdTask = Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled, let self else { return }
        self.hold()
      }
    }
    func hold() {
      if relative && !second {
        main.click(true)
        consumed = true
        return
      }
      main.pointer(0, main.last)
      main.button(false, down: true, source: source)
      moved = true
    }
    private func outsideTap(_ point: CGPoint) -> Bool {
      hypot(point.x - start.x, point.y - start.y) >= 6
    }
    func stroke(_ point: CGPoint) {
      guard !consumed else { return }
      if screenContact != nil {
        sendScreenContact(.move, at: point)
        previous = point
        return
      }
      if watch {
        transform(previous, point)
        previous = point
        return
      }
      if !moved && !indirect && !heldStroke && !outsideTap(point) {
        return
      }
      holdTask?.cancel()
      if !moved && !indirect && !heldStroke && second { hold() }
      moved = true
      if relative {
        main.movePointer(CGPoint(x: point.x - previous.x, y: point.y - previous.y))
      } else {
        pointer(0, normalize(point))
      }
      previous = point
    }
    func sample(_ point: CGPoint, timestamp: TimeInterval, history: () -> [CGPoint]) {
      guard !consumed else { return }
      if relative && !watch && !moved && !heldStroke && !indirect {
        // UIKit may batch an excursion and its return in one event. Replay only
        // the first crossing to recognize a drag without flooding the host.
        if let crossing = history().first(where: { outsideTap($0) }) {
          stroke(crossing)
        } else if !outsideTap(point), startedAt > 0, timestamp - startedAt >= 0.5 {
          holdTask?.cancel()
          hold()
        }
      }
      if point != previous { stroke(point) }
    }
    func finishStroke(
      _ point: CGPoint, timestamp: TimeInterval = 0, history: () -> [CGPoint] = { [] }
    ) {
      holdTask?.cancel()
      if screenContact != nil {
        sendScreenContact(.up, at: point)
        screenContact = nil
        consumed = true
        return
      }
      if !consumed && !watch {
        sample(point, timestamp: timestamp, history: history)
        if !consumed && !moved && !heldStroke && !indirect {
          if second {
            main.click(false, modifiers: tapModifiers)
            main.click(false)
          } else {
            tapLocation = point
            tapEndedAt = timestamp
            tapModifiers = main.mouseModifiers
            tapTask = Task { [weak self] in
              try? await Task.sleep(for: .milliseconds(Self.doubleTapMilliseconds))
              guard !Task.isCancelled, let self else { return }
              self.tapTask = nil
              self.main.click(false, modifiers: self.tapModifiers)
            }
          }
        }
      }
      cancelStroke()
    }
    func cancelStroke() {
      if screenContact != nil { cancelNativeContacts() }
      holdTask?.cancel()
      updateButtons(source, mask: 0)
      main.button(false, down: false, source: source)
      main.button(true, down: false, source: source)
      consumed = true
    }
    func beginPair(_ points: [CGPoint], fresh: Bool) {
      // Decide before cancelStroke releases the double-tap drag. A separate
      // virtual button can stay held across multiple single-finger strokes.
      if fresh {
        if !watch && !trackpad { main.cancelPendingTap() }
        scrollCancelled = false
        heldStroke = false
      }
      if trackpad && !watch && (main.buttonHeld || heldStroke) {
        scrollCancelled = true
      }
      cancelStroke()
      tapTask?.cancel()
      tapTask = nil
      pair(points, reset: true)
    }
    func pair(_ points: [CGPoint], reset: Bool) {
      guard points.count == 2, !trackpad || watch || !scrollCancelled else {
        distance = nil
        return
      }
      guard reset || distance != nil else { return }
      let p = points[0]
      let q = points[1]
      let center = CGPoint(x: (p.x + q.x) / 2, y: (p.y + q.y) / 2)
      let span = hypot(p.x - q.x, p.y - q.y)
      if !reset, let distance, distance > 0, span > 0 {
        if trackpad && !watch {
          main.scroll(CGPoint(x: center.x - previous.x, y: center.y - previous.y))
        } else {
          transform(previous, center, span / distance)
        }
      }
      previous = center
      distance = span
    }
    // Match Android's first touch after losing the native channel. Consume
    // that contact so a tablet gesture never turns into a desktop click.
    func exitInterruptedTablet() -> Bool {
      guard multitouch, !watch, let s, s.acceptsInput, s.pointerMode == .tablet,
        !s.supportsNativeTouch else { return false }
      s.pointerMode = .screen
      return true
    }
    // Native multitouch applies to the screen. Keep UIKit mouse events on the pointer channel.
    func gestureTouches(_ touches: Set<UITouch>, kind: UInt8, event: UIEvent? = nil) -> Set<UITouch> {
      guard multitouch && !watch else { return touches }
      let pointers = touches.filter { $0.type == .indirectPointer }
      if kind == 1 && touches.count > pointers.count {
        // Check the whole batch once so simultaneous fingers can start together.
        // A mouse held on this same view is independent of native touches.
        let continuing = event?.touches(for: self)?.contains {
          !touches.contains($0) && $0.type != .indirectPointer && $0.phase != .ended
            && $0.phase != .cancelled
        } ?? !contacts.isEmpty
        guard contacts.acceptsDown(continuing: continuing) else { return pointers }
        if !continuing { cancelNativeContacts() }
        if exitInterruptedTablet() { return pointers }
      }
      touch(touches.subtracting(pointers), kind)
      return pointers
    }
    func beginContact(_ location: CGPoint) -> Bool {
      guard rect.contains(location), let s, s.acceptsInput, s.streaming else { return false }
      main.cancelPendingTap()
      s.cancelText()
      return true
    }
    func touch(_ set: Set<UITouch>, _ kind: UInt8) {
      guard multitouch, s?.acceptsInput == true, s?.supportsNativeTouch == true else { return }
      for t in set {
        let location = t.location(in: self)
        if kind == 1 && !beginContact(location) { continue }
        guard let id = contacts.id(for: t, kind: kind) else { continue }
        let p = normalize(location)
        mdTouch(
          kind, id, Float(p.x), Float(p.y),
          t.maximumPossibleForce > 0 ? Float(t.force / t.maximumPossibleForce) : 0.5)
      }
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
      main.pointerFlags = event?.modifierFlags.remoteKeys ?? []
      defer { main.pointerFlags = [] }
      main.interaction?()
      let touches = gestureTouches(touches, kind: 1, event: event)
      guard !touches.isEmpty else { return }
      let fresh = fingers.isEmpty
      if fresh && touches.count > 1 { claimTrackpad() }
      for t in touches { fingers[t] = t.location(in: self) }
      if fingers.count == 1, fresh, let t = touches.first {
        begin(
          t.location(in: self), mouse: t.type == .indirectPointer,
          mask: event?.buttonMask.rawValue ?? 1, timestamp: t.timestamp)
      } else {
        beginPair(Array(fingers.values), fresh: fresh)
      }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
      main.pointerFlags = event?.modifierFlags.remoteKeys ?? []
      defer { main.pointerFlags = [] }
      notePointerActivity()
      let touches = gestureTouches(touches, kind: 3)
      guard !touches.isEmpty else { return }
      for t in touches where fingers[t] != nil { fingers[t] = t.location(in: self) }
      if fingers.count == 1, let t = touches.first, let p = fingers[t] {
        if watch && indirect, let event, !event.buttonMask.contains(.primary) { consumed = true }
        sample(p, timestamp: t.timestamp) {
          event?.coalescedTouches(for: t)?.map { $0.location(in: self) } ?? []
        }
        if indirect && !consumed && !watch, let mask = event?.buttonMask.rawValue, mask != 0 {
          updateButtons(source, mask: mask)
        }
      } else if fingers.count == 2 {
        pair(Array(fingers.values), reset: false)
      }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
      main.pointerFlags = event?.modifierFlags.remoteKeys ?? []
      defer { main.pointerFlags = [] }
      main.interaction?()
      let touches = gestureTouches(touches, kind: 2)
      guard !touches.isEmpty else { return }
      if fingers.count == 1, let t = touches.first, fingers[t] != nil {
        finishStroke(t.location(in: self), timestamp: t.timestamp) {
          event?.coalescedTouches(for: t)?.map { $0.location(in: self) } ?? []
        }
      }
      for t in touches { fingers.removeValue(forKey: t) }
      if !fingers.isEmpty { continueGesture(afterLift: Array(fingers.values)) }
    }
    func continueGesture(afterLift remaining: [CGPoint]) {
      // End a trackpad scroll at the first lift. Pinch and watch gestures can
      // continue from the new midpoint without jumping across the old span.
      if trackpad && !watch { scrollCancelled = true }
      if remaining.count == 2 { pair(remaining, reset: true) }
      if watch, remaining.count == 1, let p = remaining.first {
        previous = p
        consumed = false
      }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
      main.pointerFlags = event?.modifierFlags.remoteKeys ?? []
      defer { main.pointerFlags = [] }
      main.interaction?()
      let touches = gestureTouches(touches, kind: 4)
      guard !touches.isEmpty else { return }
      fingers.removeAll()
      cancelStroke()
    }
    weak var capture: MouseCapture?
    func startCapture() {
      guard let s, s.canCaptureMouse, capture == nil, let window, window.isKeyWindow,
        var presenter = window.rootViewController else { return }
      while let top = presenter.presentedViewController { presenter = top }
      guard isDescendant(of: presenter.view), !presenter.isBeingDismissed,
        window.windowScene?.pointerLockState != nil, !GCMouse.mice().isEmpty else {
        s.hostControls.notice = "当前设备或窗口无法捕获鼠标"
        return
      }
      releaseAll()
      if isFirstResponder { _ = resignFirstResponder() }
      let controller = MouseCapture()
      controller.surface = self
      controller.modalPresentationStyle = .overFullScreen
      capture = controller
      presenter.present(controller, animated: false)
    }
    func stopCapture() { capture?.stop() }
    func relativeMouse(_ x: Int32, _ y: Int32) {
      guard let s, s.canCaptureMouse, !watch else { return }
      cancelPendingTap()
      notePointerActivity()
      let modifiers = mouseModifiers
      s.post(.with {
        $0.mouseEvent.mask = 5
        $0.mouseEvent.x = x
        $0.mouseEvent.y = y
        $0.mouseEvent.modifiers = modifiers
      })
    }
    func cancelNativeContacts() {
      if screenContact != nil {
        sendScreenContact(.cancel, at: previous)
        screenContact = nil
        consumed = true
      }
      if contacts.cancel(), s?.streaming == true { mdTouch(7, 0, 0, 0, 0) }
    }
    @objc func releaseAll() {
      stopCapture()
      if s?.surface === self { s?.mapping.clearMouse() }
      if let owner = trackpadOwner, owner !== self { owner.cancelTrackpad() }
      cancelTrackpad()
      wheel = WheelSteps()
      for event in buttons.releaseAll() { pointer(event, last) }
      cancelNativeContacts()
      releaseKeyboard()
      pointerFlags = []
    }
    @objc private func releaseKeyboard() {
      pageKey = DisplayPageKey()
      toolbarPending = false
      localEscape = nil
      capture?.cancelEscape()
      for key in keyboard.releaseAll() {
        s?.post(.with { $0.keyEvent = key })
      }
    }
    override func resignFirstResponder() -> Bool {
      releaseAll()
      return super.resignFirstResponder()
    }
    // UIKit also invokes these actions from its shortcut menu without a raw key event.
    private enum Shortcut: Int {
      case toolbar = 63, escape = 41, previous = 75, next = 78
      case zoomIn = 46, zoomOut = 45, fit = 39, left = 80, right = 79, up = 82, down = 81
      case cancelText = -1
    }
    override var keyCommands: [UIKeyCommand]? {
      guard wantsKeyboard, !small, capture == nil, let s, s.surface === self,
        s.allowsDesktopShortcuts, watch == !s.controlEnabled else { return nil }
      func command(_ key: Shortcut, _ input: String, _ name: String,
        _ flags: UIKeyModifierFlags = []) -> UIKeyCommand {
        let item = UIKeyCommand(title: name, action: #selector(runShortcut(_:)), input: input,
          modifierFlags: flags, propertyList: key.rawValue, discoverabilityTitle: name)
        item.allowsAutomaticMirroring = false
        return item
      }
      if toolbarFocused {
        var keys = [command(.escape, UIKeyCommand.inputEscape, watch ? "返回观看画面" : "返回远控画面")]
        if s.peer.displays.count > 1, s.peer.displays.indices.contains(s.index), s.pendingDisplay == nil {
          keys.append(command(.previous, UIKeyCommand.inputPageUp, "上一块显示屏"))
          keys.append(command(.next, UIKeyCommand.inputPageDown, "下一块显示屏"))
        }
        return keys
      }
      var keys = [command(.toolbar, UIKeyCommand.f6, "进入工具栏", watch ? [] : [.control, .shift])]
      if watch {
        keys += [
          command(.zoomIn, "=", "放大画面"), command(.zoomOut, "-", "缩小画面"),
          command(.fit, "0", "适应屏幕"),
          command(.left, UIKeyCommand.inputLeftArrow, "放大后向左查看"),
          command(.right, UIKeyCommand.inputRightArrow, "放大后向右查看"),
          command(.up, UIKeyCommand.inputUpArrow, "放大后向上查看"),
          command(.down, UIKeyCommand.inputDownArrow, "放大后向下查看"),
        ]
      } else if s.sendingText {
        keys.append(command(.cancelText, UIKeyCommand.inputEscape, "停止发送文字"))
      }
      return keys
    }

    @objc private func runShortcut(_ sender: UIKeyCommand) {
      // A menu can outlive a focus change, permission change or display removal.
      guard isFirstResponder, let usage = sender.propertyList as? Int, let key = Shortcut(rawValue: usage),
        keyCommands?.contains(where: {
          $0.propertyList as? Int == usage && $0.modifierFlags == sender.modifierFlags
            && $0.input == sender.input
        }) == true else { return }
      switch key {
      case .toolbar:
        invokeToolbarShortcut(flags: sender.modifierFlags)
      case .escape, .previous, .next:
        _ = toolbarInput?(usage, false, true)
      case .cancelText:
        s?.cancelText()
      default:
        interaction?()
        localKey(usage)
      }
    }

    func invokeToolbarShortcut(flags: UIKeyModifierFlags) {
      let usage = Shortcut.toolbar.rawValue
      guard !toolbarPending, beginToolbarKey(usage, flags: flags) else { return }
      _ = endToolbarKey(usage)
    }
    func beginToolbarKey(_ usage: Int, flags: UIKeyModifierFlags) -> Bool {
      guard usage == 63 else { return false }
      if toolbarPending { return true }
      let modifiers = flags.intersection([.command, .control, .alternate, .shift])
      guard watch ? modifiers.isEmpty : (s?.acceptsInput == true && modifiers == [.control, .shift])
      else { return false }
      toolbarPending = true
      return true
    }
    func endToolbarKey(_ usage: Int) -> Bool {
      guard usage == 63, toolbarPending else { return false }
      toolbarPending = false
      if !watch { releaseAll() }
      toolbar?()
      return true
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
      for press in presses {
        if let key = press.key,
          toolbarInput?(key.keyCode.rawValue, key.modifierFlags.contains(.shift), false) == true
        {
          pageKey.begin(key.keyCode.rawValue, modified: hasShortcutModifier(key))
          return
        }
      }
      interaction?()
      if watch {
        for press in presses {
          guard let key = press.key else { continue }
          let usage = key.keyCode.rawValue
          if beginToolbarKey(usage, flags: key.modifierFlags) { continue }
          let modifiers = key.modifierFlags.intersection([.command, .control, .alternate, .shift])
          if modifiers.isEmpty || (usage == 46 && modifiers == .shift) { localKey(usage) }
        }
        return
      }
      guard s?.acceptsInput == true else { return }
      for press in presses {
        guard let k = press.key else { continue }
        let n = k.keyCode.rawValue
        if beginToolbarKey(n, flags: k.modifierFlags) { continue }
        forwardKeyDown(n, characters: k.characters, unmodified: k.charactersIgnoringModifiers,
          flags: k.modifierFlags)
      }
    }
    func forwardKeyDown(_ usage: Int, characters: String, unmodified: String? = nil,
      flags: UIKeyModifierFlags) {
      guard let s, s.acceptsInput else { return }
      if usage == 41 {
        if localEscape == nil {
          let plain = flags.intersection([.command, .control, .alternate, .shift]).isEmpty
          let cancel = plain && s.sendingText
          localEscape = cancel || !forwardKeys
          if cancel { s.cancelText() }
        }
        if localEscape == true { return }
      }
      guard forwardKeys, let key = keyboard.down(
          usage, characters: characters, unmodified: unmodified, flags: flags.remoteKeys,
          platform: s.peer.platform)
      else { return }
      s.post(.with { $0.keyEvent = key })
    }
    private func hasShortcutModifier(_ key: UIKey) -> Bool {
      !key.modifierFlags.intersection([.command, .control, .alternate, .shift]).isEmpty
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
      for press in presses {
        if let key = press.key, endToolbarKey(key.keyCode.rawValue) { continue }
        if let key = press.key, pageKey.end(key.keyCode.rawValue, modified: hasShortcutModifier(key)) {
          _ = toolbarInput?(key.keyCode.rawValue, false, true)
          continue
        }
        if let k = press.key { forwardKeyUp(k.keyCode.rawValue, flags: k.modifierFlags) }
      }
    }
    func forwardKeyUp(_ usage: Int, flags: UIKeyModifierFlags) {
      if usage == 41 { localEscape = nil }
      if let key = keyboard.up(usage, flags: flags.remoteKeys) {
        s?.post(.with { $0.keyEvent = key })
      }
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
      releaseAll()
    }
  }
}

@MainActor @Observable final class PadMapping {
  static let labels = [
    "A", "B", "X", "Y", "LB", "RB", "Start", "Select", "方向上", "方向下", "方向左", "方向右", "左摇杆上", "左摇杆下",
    "左摇杆左", "左摇杆右", "LT", "RT", "左摇杆按下", "右摇杆按下", "右摇杆上", "右摇杆下", "右摇杆左", "右摇杆右", "Guide",
  ]
  static let defaults = [
    "空格", "Esc", "E", "R", "Shift", "Ctrl", "回车", "Tab", "↑", "↓", "←", "→", "W", "S", "A", "D",
    "无", "无", "无", "无", "无", "无", "无", "无", "无",
  ]
  static let special = KeyboardState.codes.merging(KeyboardState.modifierCodes) { a, _ in a }
    .merging(["Delete": Hbb_ControlKey.delete]) { a, _ in a }
  var screen = PadProfile()
  private var sources = [ObjectIdentifier: Set<String>]()
  private var pads = [ObjectIdentifier: GCExtendedGamepad]()
  private var generations = [ObjectIdentifier: UUID]()
  var connectedCount: Int { pads.count }
  var physical: Set<String> { Set(sources.values.joined()) }
  func clearMapped() {
    sources.removeAll()
    clearScreen()
  }
  func changeBinding(_ index: Int, to key: String) {
    guard bindings.indices.contains(index), Self.choices.contains(key) else { return }
    clearMapped()
    bindings[index] = key
    // Layouts from earlier iOS builds may contain distinct bindings. Keep untouched slots.
    for name in profiles.keys { profiles[name]?[index] = key }
    saveProfile()
  }
  func resetBindings() {
    clearMapped()
    bindings = Self.defaults
    for name in profiles.keys { profiles[name] = Self.defaults }
    saveProfile()
  }
  private(set) var mouseDrags = [String: UUID]()
  func saveScreen() {
    if let data = try? JSONEncoder().encode(screen) {
      preferences.set(data, forKey: "pad.screen." + current)
    }
  }
  func loadScreen() {
    screen =
      preferences.data(forKey: "pad.screen." + current).flatMap {
        try? JSONDecoder().decode(PadProfile.self, from: $0)
      } ?? PadProfile()
  }
  func clearScreen() {
    touches.removeAll()
    clearMouse()
    update(physical)
  }
  func clearMouse() {
    for (key, id) in mouseDrags { endMouse(key, id: id) }
  }

  // A layout or session change can cancel an overlay while SwiftUI still
  // delivers the last events from its drag. Only the current contact may act.
  func beginMouse(_ key: String, id: UUID) {
    guard let session, session.acceptsInput, let surface = session.surface,
      !surface.watch, mouseDrags[key] == nil else { return }
    mouseDrags[key] = id
    if key != "滚轮" {
      surface.prepareOverlayPress()
      surface.button(key == "右键", down: true, source: "mapped")
    }
  }
  func dragMouse(_ key: String, id: UUID, delta: CGPoint) {
    guard mouseDrags[key] == id, let session, session.acceptsInput,
      let surface = session.surface, !surface.watch, delta != .zero else { return }
    if key == "滚轮" {
      surface.scroll(delta, source: .mapped)
    } else {
      surface.movePointer(delta)
    }
  }
  func endMouse(_ key: String, id: UUID) {
    guard mouseDrags[key] == id else { return }
    mouseDrags[key] = nil
    session?.surface?.notePointerActivity()
    if key != "滚轮" { session?.surface?.button(key == "右键", down: false, source: "mapped") }
  }
  func reconcile() {
    update(physical.union(touches.values.flatMap { $0 }).subtracting(["无"]))
  }
  func press(_ name: String, _ keys: Set<String>) {
    touches[name] = keys.isEmpty ? nil : keys
    reconcile()
  }
  static let choices: [String] = {
    var keys = [
      "空格", "Esc", "回车", "Tab", "Shift", "Ctrl", "↑", "↓", "←", "→", "W", "A", "S", "D", "E", "Q",
      "R", "F",
    ]
    for c in "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" where !keys.contains(String(c)) {
      keys.append(String(c))
    }
    keys += (1...12).map { "F" + String($0) }
    keys += ["Alt", "Meta", "退格", "Delete", "无"]
    return keys
  }()
  var profiles = [String: [String]]()
  var current = "默认方案"
  var bindings = defaults
  var touches = [String: Set<String>]()
  var profileNames: [String] { ["默认方案"] + profiles.keys.filter { $0 != "默认方案" }.sorted() }
  func profileError(_ raw: String) -> String? {
    let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if name.isEmpty { return "请输入方案名称" }
    return name == "默认方案" || profiles[name] != nil ? "该名称已使用" : nil
  }
  func removeProfile() {
    guard current != "默认方案" else { return }
    preferences.removeObject(forKey: "pad.screen." + current)
    profiles.removeValue(forKey: current)
    choose("默认方案")
  }
  func copyProfile(_ raw: String) {
    guard profileError(raw) == nil else { return }
    clearScreen()
    current = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    saveScreen()
    saveProfile()
  }
  func saveProfile() {
    profiles[current] = bindings
    preferences.set(profiles, forKey: "pad.profiles")
    preferences.set(current, forKey: "pad.current")
  }
  func choose(_ name: String) {
    guard let saved = profiles[name] else { return }
    if saved != bindings { clearMapped() } else { clearScreen() }
    current = name
    loadScreen()
    bindings = saved
    saveProfile()
  }
  func touch(_ name: String, _ indices: [Int], _ active: Bool) {
    press(name, active ? Set(indices.map { bindings[$0] }) : [])
  }
  var enabled = false
  var pressed = Set<String>()
  weak var session: Session?
  private let preferences: UserDefaults
  init(preferences: UserDefaults = .standard) { self.preferences = preferences }
  func start(_ owner: Session) {
    session = owner
    profiles =
      (preferences.dictionary(forKey: "pad.profiles") as? [String: [String]] ?? [:])
      .filter { $0.value.count == Self.labels.count }
    if let saved = preferences.stringArray(forKey: "pad.keys"),
      saved.count == Self.labels.count
    {
      bindings = saved
    }
    if profiles["默认方案"] == nil { profiles["默认方案"] = bindings }
    current = preferences.string(forKey: "pad.current") ?? "默认方案"
    bindings = profiles[current] ?? bindings
    loadScreen()
    enabled = preferences.bool(forKey: "pad.enabled")
    owner.controllerConnected = GCController.controllers().contains { $0.extendedGamepad != nil }
    if enabled { attach() }
  }
  func set(_ flag: Bool) {
    release()
    enabled = flag
    preferences.set(flag, forKey: "pad.enabled")
    if flag { session?.moon?.detachControllers() }
    guard flag else {
      session?.refreshControllers()
      return
    }
    attach()
  }
  func attach() {
    guard UIApplication.shared.applicationState == .active else { return }
    attach(GCController.controllers().compactMap(\.extendedGamepad))
  }

  // A device may reconnect while callbacks from its previous attachment are still queued.
  func attach(_ connected: [GCExtendedGamepad]) {
    guard enabled, session?.acceptsInput == true else { return }
    let alive = Set(connected.map(ObjectIdentifier.init))
    for (id, pad) in pads where !alive.contains(id) {
      pad.valueChangedHandler = nil
      pads[id] = nil
      generations[id] = nil
      sources[id] = nil
    }
    for pad in connected {
      let id = ObjectIdentifier(pad)
      guard pads[id] == nil else { continue }
      let token = UUID()
      generations[id] = token
      pads[id] = pad
      pad.valueChangedHandler = { [weak self] p, _ in
        let slots = Self.activeSlots(p)
        Task { @MainActor in
          guard let self, self.generations[id] == token, self.enabled,
            self.session?.acceptsInput == true
          else { return }
          self.sources[id] = self.targets(slots)
          self.reconcile()
        }
      }
      sources[id] = targets(Self.activeSlots(pad))
    }
    reconcile()
  }
  private func targets(_ slots: [Int]) -> Set<String> {
    Set(slots.map { bindings[$0] }).subtracting(["无"])
  }
  nonisolated static func activeSlots(_ p: GCExtendedGamepad) -> [Int] {
    let buttons: [GCControllerButtonInput?] = [
      p.buttonA, p.buttonB, p.buttonX, p.buttonY, p.leftShoulder, p.rightShoulder, p.buttonMenu,
      p.buttonOptions, p.dpad.up, p.dpad.down, p.dpad.left, p.dpad.right, p.leftThumbstick.up,
      p.leftThumbstick.down, p.leftThumbstick.left, p.leftThumbstick.right, p.leftTrigger,
      p.rightTrigger, p.leftThumbstickButton, p.rightThumbstickButton, p.rightThumbstick.up,
      p.rightThumbstick.down, p.rightThumbstick.left, p.rightThumbstick.right, p.buttonHome,
    ]
    return buttons.enumerated().compactMap { i, button in
      guard let button else { return nil }
      switch i {
      case 12...15, 20...23: return button.value > 0.45 ? i : nil
      case 16, 17: return PadState.trigger(button.value) > 127 ? i : nil
      case 8...11: return button.value > 0.5 ? i : nil
      default: return button.isPressed ? i : nil
      }
    }
  }
  static func events(from previous: Set<String>, to keys: Set<String>) -> [Hbb_KeyEvent] {
    let modifiers = ["Ctrl", "Alt", "Meta", "Shift"]
    let released = previous.subtracting(keys)
    let added = keys.subtracting(previous)
    let ups = released.subtracting(modifiers).sorted() + modifiers.filter(released.contains)
    let downs = modifiers.filter(added.contains) + added.subtracting(modifiers).sorted()
    var held = previous
    return (ups + downs).compactMap { k in
      guard k != "无" else { return nil }
      var event = Hbb_KeyEvent()
      if let code = special[k] {
        event.controlKey = code
      } else if k.count == 1, let c = k.lowercased().unicodeScalars.first {
        event.chr = c.value
      } else {
        return nil
      }
      event.down = keys.contains(k)
      if event.down { held.insert(k) } else { held.remove(k) }
      event.modifiers = modifiers.compactMap {
        $0 != k && held.contains($0) ? KeyboardState.modifierCodes[$0] : nil
      }
      return event
    }
  }
  func update(_ keys: Set<String>) {
    guard keys != pressed else { return }
    for event in Self.events(from: pressed, to: keys) {
      session?.post(.with { $0.keyEvent = event })
    }
    pressed = keys
  }
  func release() {
    for pad in pads.values { pad.valueChangedHandler = nil }
    generations.removeAll()
    pads.removeAll()
    clearMapped()
  }
}
struct GamepadSettings: View {
  let pad: PadMapping
  var profilesOnly = false
  var dismiss: () -> Void
  var applied: () -> Void = {}
  @State var slot: Int?
  @State var naming = false
  @State var removing = false
  @State var title = ""
  private var heading: String {
    if let slot { return PadMapping.labels[slot] }
    return profilesOnly ? "屏幕按键方案" : "手柄键盘映射"
  }
  private func back() {
    if slot != nil { slot = nil } else { dismiss() }
  }
  private func label(_ key: String) -> String { key == "无" ? "不映射" : key }
  private func row(_ text: String, selected: Bool? = nil, action: @escaping () -> Void) -> some View
  {
    Button(action: action) {
      HStack(spacing: 18) {
        if let selected {
          Image(systemName: selected ? "largecircle.fill.circle" : "circle")
            .foregroundStyle(selected ? Color(hex: 0x008577) : Color.gray)
        }
        Text(text).multilineTextAlignment(.leading)
        Spacer()
      }.padding(.horizontal, 24).frame(minHeight: 48).contentShape(Rectangle())
    }.accessibilityAddTraits(selected == true ? .isSelected : [])
  }
  @ViewBuilder private var rows: some View {
    if let slot {
      let current = pad.bindings[slot]
      let choices = PadMapping.choices + (PadMapping.choices.contains(current) ? [] : [current])
      ForEach(choices, id: \.self) { key in
        row(label(key), selected: current == key) {
          if key != current { pad.changeBinding(slot, to: key) }
          self.slot = nil
        }.id(key)
      }
    } else if profilesOnly {
      ForEach(pad.profileNames, id: \.self) { name in
        row(name, selected: name == pad.current) {
          pad.choose(name)
          applied()
          dismiss()
        }.id(name)
      }
    } else {
      row(pad.enabled ? "关闭手柄键盘映射" : "启用手柄键盘映射") { pad.set(!pad.enabled) }
      ForEach(PadMapping.labels.indices, id: \.self) { i in
        row(PadMapping.labels[i] + "  →  " + label(pad.bindings[i])) { slot = i }
      }
    }
  }
  var body: some View {
    ZStack {
      Color.black.opacity(0.55).ignoresSafeArea().onTapGesture(perform: back)
      VStack(alignment: .leading, spacing: 0) {
        Text(heading).font(.system(size: 20, weight: .medium)).padding(.horizontal, 24).frame(
          height: 56)
        ScrollViewReader { proxy in
          ScrollView {
            VStack(spacing: 0) { rows }
          }.onAppear {
            if let slot {
              proxy.scrollTo(pad.bindings[slot], anchor: .center)
            } else if profilesOnly {
              proxy.scrollTo(pad.current, anchor: .center)
            }
          }
        }.id(slot).frame(maxHeight: profilesOnly ? CGFloat(pad.profileNames.count) * 48 : nil)
        HStack(spacing: 14) {
          if profilesOnly && pad.current != "默认方案" {
            Button("删除当前方案", role: .destructive) { removing = true }
          }
          Spacer(minLength: 0)
          if !profilesOnly && slot == nil { Button("恢复默认") { pad.resetBindings() } }
          Button(slot == nil ? "关闭" : "返回", action: back)
          if profilesOnly {
            Button("复制为新方案") {
              title = ""; naming = true
            }
          }
        }.frame(minHeight: 52).padding(.horizontal, 18).font(.system(size: 14, weight: .medium))
          .foregroundStyle(Color(hex: 0x008577))
      }.font(.system(size: 16)).buttonStyle(.plain).foregroundStyle(Color.ink)
        .frame(maxWidth: 360).tile(4).padding(.horizontal, 24).padding(.vertical, 12)
    }.environment(\.colorScheme, .light).accessibilityAction(.escape, back)
      .alert("复制「\(pad.current)」", isPresented: $naming) {
        TextField("方案名称", text: $title)
        Button("保存") {
          pad.copyProfile(title)
          applied()
          dismiss()
        }.disabled(pad.profileError(title) != nil)
        Button("取消", role: .cancel) {}
      } message: {
        if let error = pad.profileError(title) { Text(error) }
      }.alert("删除「\(pad.current)」并切换到默认方案？", isPresented: $removing) {
        Button("删除", role: .destructive) {
          pad.removeProfile()
          applied()
          dismiss()
        }
        Button("取消", role: .cancel) {}
      }
  }
}

extension UIKeyModifierFlags {
  fileprivate var remoteKeys: [Hbb_ControlKey] {
    var keys = [Hbb_ControlKey]()
    if contains(.command) { keys.append(.meta) }
    if contains(.control) { keys.append(.control) }
    if contains(.alternate) { keys.append(.alt) }
    if contains(.shift) { keys.append(.shift) }
    if contains(.alphaShift) { keys.append(.capsLock) }
    return keys
  }
}
