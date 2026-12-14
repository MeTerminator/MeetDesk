import GameController
import SwiftUI

struct RemoteInput: UIViewRepresentable {
  let session: Session
  let trackpad: Bool
  let multitouch: Bool
  let forwardKeys: Bool
  let physicalKeys: Bool
  @Binding var viewport: Viewport
  let picture: CGSize
  var toolbar: () -> Void
  var toolbarInput: (Int, Bool) -> Bool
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
    v.multitouch = multitouch
    v.trackpad = trackpad
    v.viewport = viewport
    v.picture = picture
    v.changed = { viewport = $0 }
    v.toolbar = toolbar
    v.toolbarInput = toolbarInput
    v.interaction = interaction
    v.isAccessibilityElement = true
    v.accessibilityIdentifier = "remote.canvas"
    v.accessibilityLabel = watch ? "观看画面" : "远控画面"
    v.accessibilityValue = "\(Int((viewport.zoom*100).rounded()))%"
    v.accessibilityTraits = watch ? [.adjustable, .image] : [.image]
    // Changing focus during updateUIView can re-enter SwiftUI's focused text field.
    if v.isFirstResponder != physicalKeys {
      DispatchQueue.main.async { [weak v] in
        guard let v, v.window != nil, v.wantsKeyboard != v.isFirstResponder else { return }
        if v.wantsKeyboard { v.becomeFirstResponder() } else { _ = v.resignFirstResponder() }
      }
    }
  }
  static func dismantleUIView(_ v: Surface, coordinator: ()) { v.releaseAll() }
  final class Surface: UIView {
    weak var s: Session?
    var forwardKeys = false
    var wantsKeyboard = false, watch = false, small = false, trackpad = false, multitouch = false
    var viewport = Viewport(), picture = CGSize.zero
    var changed: ((Viewport) -> Void)?
    var toolbar: (() -> Void)?
    var toolbarInput: ((Int, Bool) -> Bool)?
    var interaction: (() -> Void)?
    private var lastActivity: TimeInterval = 0
    private func ongoingInteraction() {
      let now = ProcessInfo.processInfo.systemUptime
      guard now - lastActivity > 0.5 else { return }
      lastActivity = now
      interaction?()
    }
    var last = CGPoint(x: 0.5, y: 0.5)
    var contacts = [UITouch: UInt32]()
    var serial: UInt32 = 0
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
    private var distance: CGFloat = 0
    private var moved = false, consumed = false, second = false, relative = false,
      heldStroke = false, indirect = false
    private var holdTask: Task<Void, Never>?, tapTask: Task<Void, Never>?
    private var tapLocation = CGPoint.zero
    private var hoverPoint: CGPoint?
    private var main: Surface { small ? s?.surface ?? self : self }
    var rect: CGRect { picture.width > 0 ? viewport.frame(picture, in: bounds.size) : bounds }
    override var canBecomeFirstResponder: Bool { true }
    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window == nil {
        releaseAll()
      } else if wantsKeyboard && !isFirstResponder {
        becomeFirstResponder()
      }
    }
    init() {
      super.init(frame: .zero)
      isMultipleTouchEnabled = true
      let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrollWheel(_:)))
      scroll.allowedScrollTypesMask = .all
      scroll.allowedTouchTypes = []
      scroll.cancelsTouchesInView = false
      addGestureRecognizer(scroll)
      addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover(_:))))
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
      last = pos
      let x = Int32(
        clamping: Int(s.screen.x) + Int((pos.x * CGFloat(max(1, s.screen.width) - 1)).rounded()))
      let y = Int32(
        clamping: Int(s.screen.y) + Int((pos.y * CGFloat(max(1, s.screen.height) - 1)).rounded()))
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
    private func updateButtons(_ source: String, mask: Int, modifiers: [Hbb_ControlKey]? = nil) {
      guard mask == 0 || (s?.acceptsInput == true && !watch) else { return }
      for event in buttons.update(source, mask: mask) {
        pointer(event, last, modifiers: modifiers)
      }
    }
    func button(_ right: Bool, down: Bool, source: String) {
      let bit = right ? 2 : 1
      updateButtons(source + String(bit), mask: down ? bit : 0)
    }
    func click(_ right: Bool, modifiers: [Hbb_ControlKey]? = nil) {
      updateButtons("click", mask: right ? 2 : 1, modifiers: modifiers)
      updateButtons("click", mask: 0, modifiers: modifiers)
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
      guard let s, s.acceptsInput, !watch,
        let (mask, x, y) = wheel.consume(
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
    func transform(_ from: CGPoint, _ to: CGPoint, _ scale: CGFloat = 1) {
      viewport.move(picture, in: bounds.size, from: from, to: to, scale: scale)
      changed?(viewport)
    }
    func localKey(_ usage: Int) {
      guard watch else { return }
      if usage == 63 {
        toolbar?()
        return
      }
      viewport.key(usage, picture: picture, in: bounds.size)
      changed?(viewport)
    }
    override func accessibilityIncrement() { localKey(46) }
    override func accessibilityDecrement() { localKey(45) }
    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
      guard watch, viewport.zoom > 1 else { return false }
      switch direction {
      case .left: localKey(80)
      case .right: localKey(79)
      case .up: localKey(82)
      case .down: localKey(81)
      default: return false
      }
      return true
    }
    @objc func hover(_ g: UIHoverGestureRecognizer) {
      pointerFlags = g.modifierFlags.remoteKeys
      defer { pointerFlags = [] }
      hoverPoint = g.state == .ended ? nil : g.location(in: self)
      if !watch && !small && !multitouch, let point = hoverPoint, rect.contains(point) {
        pointer(0, normalize(point))
      }
    }
    @objc func scrollWheel(_ g: UIPanGestureRecognizer) {
      ongoingInteraction()
      let delta = g.translation(in: self)
      g.setTranslation(.zero, in: self)
      guard !multitouch else { return }
      if watch {
        let focus = hoverPoint ?? CGPoint(x: bounds.midX, y: bounds.midY)
        if hoverPoint != nil {
          transform(focus, focus, pow(1.25, delta.y / 24))
        } else {
          transform(.zero, delta)
        }
      } else {
        main.pointerFlags = g.modifierFlags.remoteKeys
        main.scroll(delta, source: .hardware)
        main.pointerFlags = []
      }
    }
    private var source: String { small ? "mini" : "canvas" }
    func begin(_ point: CGPoint, mouse: Bool = false, mask: Int = 1, timestamp: TimeInterval = 0) {
      startedAt = timestamp
      previous = point
      start = point
      moved = false
      consumed = false
      indirect = mouse
      second = false
      if watch { return }
      heldStroke = main.buttonHeld && !mouse
      relative = (trackpad && !mouse) || heldStroke
      if !relative && !rect.contains(point) {
        consumed = true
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
      second =
        pending && !heldStroke && hypot(point.x - tapLocation.x, point.y - tapLocation.y) < 60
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
      if !relative { pointer(0, normalize(start)) }
      main.button(false, down: true, source: source)
      moved = true
    }
    func stroke(_ point: CGPoint) {
      guard !consumed else { return }
      if watch {
        transform(previous, point)
        previous = point
        return
      }
      if !moved && !indirect && !heldStroke && hypot(point.x - start.x, point.y - start.y) < 6 {
        return
      }
      holdTask?.cancel()
      if !moved && !indirect && !heldStroke && (!relative || second) { hold() }
      moved = true
      if relative {
        main.movePointer(CGPoint(x: point.x - previous.x, y: point.y - previous.y))
      } else {
        pointer(0, normalize(point))
      }
      previous = point
    }
    func finishStroke(_ point: CGPoint, timestamp: TimeInterval = 0) {
      holdTask?.cancel()
      if !consumed && !watch {
        // A queued lift can arrive before the long-press task runs.
        if second && relative && !moved && !indirect && startedAt > 0
          && timestamp - startedAt >= 0.5
        {
          hold()
        }
        if point != previous { stroke(point) }
        if !moved && !heldStroke && !indirect {
          if !relative {
            pointer(0, normalize(point))
            click(false)
          } else if second {
            main.click(false, modifiers: tapModifiers)
            main.click(false)
          } else {
            tapLocation = point
            tapModifiers = main.mouseModifiers
            tapTask = Task { [weak self] in
              try? await Task.sleep(for: .milliseconds(280))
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
      holdTask?.cancel()
      updateButtons(source, mask: 0)
      main.button(false, down: false, source: source)
      main.button(true, down: false, source: source)
      consumed = true
    }
    private func pair(_ began: Bool) {
      let points = Array(fingers.values)
      guard points.count == 2 else { return }
      let p = points[0]
      let q = points[1]
      let center = CGPoint(x: (p.x + q.x) / 2, y: (p.y + q.y) / 2)
      let span = max(1, hypot(p.x - q.x, p.y - q.y))
      if !began && distance > 0 {
        if trackpad && !watch {
          main.scroll(CGPoint(x: center.x - previous.x, y: center.y - previous.y))
        } else {
          transform(previous, center, span / distance)
        }
      }
      previous = center
      distance = span
    }
    func touch(_ set: Set<UITouch>, _ kind: UInt8) {
      guard multitouch, s?.acceptsInput == true, s?.streaming == true else { return }
      for t in set {
        if kind == 1 {
          serial &+= 1
          contacts[t] = serial
        }
        guard let id = contacts[t] else { continue }
        let p = normalize(t.location(in: self))
        mdTouch(
          kind, id, Float(p.x), Float(p.y),
          t.maximumPossibleForce > 0 ? Float(t.force / t.maximumPossibleForce) : 0.5)
        if kind == 2 || kind == 4 { contacts.removeValue(forKey: t) }
      }
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
      main.pointerFlags = event?.modifierFlags.remoteKeys ?? []
      defer { main.pointerFlags = [] }
      interaction?()
      if multitouch && !watch {
        touch(touches, 1)
        return
      }
      let fresh = fingers.isEmpty
      for t in touches { fingers[t] = t.location(in: self) }
      if fingers.count == 1, fresh, let t = touches.first {
        begin(
          t.location(in: self), mouse: t.type == .indirectPointer,
          mask: event?.buttonMask.rawValue ?? 1, timestamp: t.timestamp)
      } else {
        cancelStroke()
        tapTask?.cancel()
        tapTask = nil
        pair(true)
      }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
      main.pointerFlags = event?.modifierFlags.remoteKeys ?? []
      defer { main.pointerFlags = [] }
      ongoingInteraction()
      if multitouch && !watch {
        touch(touches, 3)
        return
      }
      for t in touches where fingers[t] != nil { fingers[t] = t.location(in: self) }
      if fingers.count == 1, let p = fingers.values.first {
        stroke(p)
        if indirect && !consumed && !watch, let mask = event?.buttonMask.rawValue, mask != 0 {
          updateButtons(source, mask: mask)
        }
      } else if fingers.count == 2 {
        pair(false)
      }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
      main.pointerFlags = event?.modifierFlags.remoteKeys ?? []
      defer { main.pointerFlags = [] }
      if multitouch && !watch {
        touch(touches, 2)
        return
      }
      if fingers.count == 1, let t = touches.first, fingers[t] != nil {
        finishStroke(t.location(in: self), timestamp: t.timestamp)
      }
      for t in touches { fingers.removeValue(forKey: t) }
      if watch, fingers.count == 1, let p = fingers.values.first {
        previous = p
        consumed = false
      }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
      main.pointerFlags = event?.modifierFlags.remoteKeys ?? []
      defer { main.pointerFlags = [] }
      if multitouch && !watch {
        touch(touches, 4)
        return
      }
      fingers.removeAll()
      cancelStroke()
    }
    @objc func releaseAll() {
      cancelStroke()
      tapTask?.cancel()
      tapTask = nil
      fingers.removeAll()
      wheel = WheelSteps()
      for event in buttons.releaseAll() { pointer(event, last) }
      if !contacts.isEmpty, s?.streaming == true { mdTouch(7, 0, 0, 0, 0) }
      contacts.removeAll()
      for key in keyboard.releaseAll() {
        s?.post(.with { $0.keyEvent = key })
      }
      pointerFlags = []
    }
    override func resignFirstResponder() -> Bool {
      releaseAll()
      return super.resignFirstResponder()
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
      for press in presses {
        if let key = press.key,
          toolbarInput?(key.keyCode.rawValue, key.modifierFlags.contains(.shift)) == true
        {
          return
        }
      }
      interaction?()
      if watch {
        for press in presses {
          if let key = press.key,
            key.modifierFlags.intersection([.command, .control, .alternate]).isEmpty
          {
            localKey(key.keyCode.rawValue)
          }
        }
        return
      }
      guard s?.acceptsInput == true else { return }
      for press in presses {
        guard let k = press.key else { continue }
        let n = k.keyCode.rawValue
        if n == 41, s?.sendingText == true {
          s?.cancelText()
          continue
        }
        if n == 63
          && k.modifierFlags.intersection([.control, .shift, .command, .alternate]) == [
            .control, .shift,
          ]
        {
          releaseAll()
          toolbar?()
          continue
        }
        guard forwardKeys else { continue }
        if let key = keyboard.down(
          n, characters: k.charactersIgnoringModifiers,
          flags: k.modifierFlags.remoteKeys, platform: s?.peer.platform ?? "")
        {
          s?.post(.with { $0.keyEvent = key })
        }
      }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
      for press in presses {
        if let k = press.key,
          let key = keyboard.up(k.keyCode.rawValue, flags: k.modifierFlags.remoteKeys)
        {
          s?.post(.with { $0.keyEvent = key })
        }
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
    "空格", "Esc", "E", "Q", "Shift", "Ctrl", "回车", "Tab", "↑", "↓", "←", "→", "W", "S", "A", "D",
    "无", "无", "无", "无", "无", "无", "无", "无", "无",
  ]
  static let special = KeyboardState.codes.merging(KeyboardState.modifierCodes) { a, _ in a }
    .merging(["Delete": Hbb_ControlKey.delete]) { a, _ in a }
  var screen = PadProfile()
  var physical = Set<String>()
  var mouseDown = Set<String>()
  func saveScreen() {
    if let data = try? JSONEncoder().encode(screen) {
      UserDefaults.standard.set(data, forKey: "pad.screen." + current)
    }
  }
  func loadScreen() {
    screen =
      UserDefaults.standard.data(forKey: "pad.screen." + current).flatMap {
        try? JSONDecoder().decode(PadProfile.self, from: $0)
      } ?? PadProfile()
  }
  func clearScreen() {
    touches.removeAll()
    for key in mouseDown { mouse(key, false) }
    update(physical)
  }
  func mouse(_ key: String, _ down: Bool, scroll: Int32 = 0) {
    guard let session else { return }
    if scroll == 0 {
      guard mouseDown.contains(key) != down else { return }
      if down { mouseDown.insert(key) } else { mouseDown.remove(key) }
    }
    if let surface = session.surface {
      if scroll == 0 {
        surface.button(key == "右键", down: down, source: "mapped")
      } else {
        surface.scroll(CGPoint(x: 0, y: CGFloat(scroll) * 24), source: .mapped)
      }
      return
    }
    let point = session.cursor ?? CGPoint(x: 0.5, y: 0.5)
    let modifiers = pressed.sorted().compactMap { KeyboardState.modifierCodes[$0] }
    session.post(
      .with {
        $0.mouseEvent.mask = scroll != 0 ? 3 : (key == "左键" ? 8 : 16) + (down ? 1 : 2)
        $0.mouseEvent.modifiers = modifiers
        $0.mouseEvent.x =
          scroll != 0
          ? 0 : session.screen.x + Int32(point.x * CGFloat(max(1, session.screen.width - 1)))
        $0.mouseEvent.y =
          scroll != 0
          ? scroll : session.screen.y + Int32(point.y * CGFloat(max(1, session.screen.height - 1)))
      })
  }
  func reconcile() {
    update(physical.union(touches.values.flatMap { $0 }).subtracting(["无"]))
  }
  func press(_ name: String, _ keys: Set<String>) {
    touches[name] = keys.isEmpty ? nil : keys
    reconcile()
  }
  static let choices =
    ["无"] + special.keys.sorted() + Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789").map(String.init)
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
  func copyProfile(_ raw: String) {
    guard profileError(raw) == nil else { return }
    physical = []
    clearScreen()
    current = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    saveScreen()
    saveProfile()
  }
  func saveProfile() {
    profiles[current] = bindings
    UserDefaults.standard.set(profiles, forKey: "pad.profiles")
    UserDefaults.standard.set(current, forKey: "pad.current")
  }
  func choose(_ name: String) {
    clearScreen()
    physical = []
    update([])
    current = name
    loadScreen()
    bindings = profiles[name] ?? Self.defaults
    saveProfile()
  }
  func touch(_ name: String, _ indices: [Int], _ active: Bool) {
    press(name, active ? Set(indices.map { bindings[$0] }) : [])
  }
  var enabled = false
  var pressed = Set<String>()
  weak var session: Session?
  var pad: GCExtendedGamepad?
  func start(_ owner: Session) {
    session = owner
    profiles =
      (UserDefaults.standard.dictionary(forKey: "pad.profiles") as? [String: [String]] ?? [:])
      .filter { $0.value.count == Self.labels.count }
    if let saved = UserDefaults.standard.stringArray(forKey: "pad.keys"),
      saved.count == Self.labels.count
    {
      bindings = saved
    }
    if profiles["默认方案"] == nil { profiles["默认方案"] = bindings }
    current = UserDefaults.standard.string(forKey: "pad.current") ?? "默认方案"
    bindings = profiles[current] ?? bindings
    loadScreen()
  }
  func set(_ flag: Bool) {
    release()
    enabled = flag
    if flag { session?.moon?.detachControllers() }
    guard flag else {
      session?.moon?.attachController()
      return
    }
    attach()
  }
  func attach() {
    guard enabled, session?.mode == .control, session?.acceptsInput == true else { return }
    release()
    pad = GCController.controllers().first?.extendedGamepad
    pad?.valueChangedHandler = { [weak self] p, _ in
      let values = [
        p.buttonA, p.buttonB, p.buttonX, p.buttonY, p.leftShoulder, p.rightShoulder, p.buttonMenu,
        p.buttonOptions, p.dpad.up, p.dpad.down, p.dpad.left, p.dpad.right, p.leftThumbstick.up,
        p.leftThumbstick.down, p.leftThumbstick.left, p.leftThumbstick.right, p.leftTrigger,
        p.rightTrigger, p.leftThumbstickButton, p.rightThumbstickButton, p.rightThumbstick.up,
        p.rightThumbstick.down, p.rightThumbstick.left, p.rightThumbstick.right, p.buttonHome,
      ].map { ($0?.value ?? 0) > 0.45 }
      Task { @MainActor in
        guard let self, self.pad === p, self.enabled else { return }
        let keys = Set(zip(self.bindings, values).compactMap { $0.1 && $0.0 != "无" ? $0.0 : nil })
        self.physical = keys
        self.reconcile()
      }
    }
  }
  func update(_ keys: Set<String>) {
    for k in pressed.subtracting(keys).sorted() + keys.subtracting(pressed).sorted() {
      var event = Hbb_KeyEvent()
      if let code = Self.special[k] {
        event.controlKey = code
      } else if let c = k.lowercased().unicodeScalars.first {
        event.chr = c.value
      } else {
        continue
      }
      event.down = keys.contains(k)
      session?.post(.with { $0.keyEvent = event })
    }
    pressed = keys
  }
  func release() {
    physical = []
    clearScreen()
    pad?.valueChangedHandler = nil
    pad = nil
  }
}
struct GamepadSettings: View {
  let pad: PadMapping
  @State var naming = false
  @State var removing = false
  @State var title = ""
  var body: some View {
    Form {
      Section {
        Toggle("映射为键盘", isOn: Binding(get: { pad.enabled }, set: { pad.set($0) }))
      } footer: {
        Text(
          pad.enabled
            ? (pad.pad == nil ? "请先连接手柄" : "已连接手柄，按键映射保存在本机。") : "在支持手柄的 Sunshine 会话中直接转发手柄输入。")
      }
      Section("屏幕按键方案") {
        Picker("当前方案", selection: Binding(get: { pad.current }, set: { pad.choose($0) })) {
          ForEach(pad.profileNames, id: \.self) { Text($0) }
        }
        Button("复制为新方案") {
          title = ""
          naming = true
        }
        if pad.current != "默认方案" { Button("删除当前方案", role: .destructive) { removing = true } }
      }
      Section("手柄键盘映射") {
        ForEach(PadMapping.labels.indices, id: \.self) { i in
          Picker(
            PadMapping.labels[i],
            selection: Binding(
              get: { pad.bindings[i] },
              set: {
                pad.physical = []
                pad.clearScreen()
                pad.bindings[i] = $0
                pad.saveProfile()
              })
          ) {
            ForEach(PadMapping.choices, id: \.self) { Text($0 == "无" ? "不映射" : $0).tag($0) }
          }
        }
        Button("恢复默认") {
          pad.physical = []
          pad.clearScreen()
          pad.bindings = PadMapping.defaults
          pad.saveProfile()
        }
      }
    }.navigationTitle("屏幕按键方案").navigationBarTitleDisplayMode(.inline)
      .alert("复制「\(pad.current)」", isPresented: $naming) {
        TextField("方案名称", text: $title)
        Button("保存") { pad.copyProfile(title) }.disabled(pad.profileError(title) != nil)
        Button("取消", role: .cancel) {}
      } message: {
        if let error = pad.profileError(title) { Text(error) }
      }.alert("删除「\(pad.current)」并切换到默认方案？", isPresented: $removing) {
        Button("删除", role: .destructive) {
          UserDefaults.standard.removeObject(forKey: "pad.screen." + pad.current)
          pad.profiles.removeValue(forKey: pad.current)
          pad.choose("默认方案")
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
