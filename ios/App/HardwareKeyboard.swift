import Foundation

/// Keep the original key identity through repeats, but use current modifiers for each event.
struct HardwareKeyboard {
  private static let codes: [Int: Hbb_ControlKey] = [
    40: .return, 41: .escape, 42: .backspace, 43: .tab, 44: .space, 57: .capsLock, 73: .insert,
    70: .snapshot, 71: .scroll, 72: .pause, 83: .numLock, 84: .divide, 85: .multiply,
    86: .subtract, 87: .add, 88: .numpadEnter,
    89: .numpad1, 90: .numpad2, 91: .numpad3, 92: .numpad4, 93: .numpad5, 94: .numpad6,
    95: .numpad7, 96: .numpad8, 97: .numpad9, 98: .numpad0, 99: .decimal, 101: .apps,
    103: .equals, 133: .separator,
    74: .home, 75: .pageUp, 76: .delete, 77: .end, 78: .pageDown, 79: .rightArrow,
    80: .leftArrow, 81: .downArrow, 82: .upArrow, 224: .control, 225: .shift, 226: .alt,
    227: .meta, 228: .rcontrol, 229: .rshift, 230: .ralt, 231: .rwin,
  ]
  private static let function: [Hbb_ControlKey] = [
    .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12,
  ]

  private var held = [Int: Hbb_KeyEvent]()
  private static let sides: [(Hbb_ControlKey, Hbb_ControlKey)] = [
    (.control, .rcontrol), (.alt, .ralt), (.meta, .rwin), (.shift, .rshift),
  ]
  func mouseModifiers(_ flags: [Hbb_ControlKey]) -> [Hbb_ControlKey] {
    let active = flags + held.values.map { $0.controlKey }
    return [.control, .shift, .alt, .meta].filter { key in
      Self.sides.contains { left, right in
        left == key && (active.contains(left) || active.contains(right))
      }
    }
  }
  private func modifiers(_ flags: [Hbb_ControlKey], usage: Int) -> [Hbb_ControlKey] {
    let active = held.values.map { $0.controlKey }
    var result = [Hbb_ControlKey]()
    let transition = Self.codes[usage]
    for (left, right) in Self.sides {
      // The host synthesizes packet modifiers and releases them after the event.
      // UIKit's generic flag can still describe the key being released.
      let inferred = flags.contains(left) && !active.contains(right) && transition != right
      if transition != left && (active.contains(left) || inferred) { result.append(left) }
      if transition != right && active.contains(right) { result.append(right) }
    }
    if flags.contains(.capsLock) { result.append(.capsLock) }
    if (84...99).contains(usage) || usage == 103 || usage == 133 { result.append(.numLock) }
    return result
  }
  mutating func down(
    _ usage: Int, characters: String, unmodified: String? = nil,
    flags: [Hbb_ControlKey], platform: String
  ) -> Hbb_KeyEvent? {
    if (123...125).contains(usage) {
      guard held[usage] == nil else { return nil }
      let mac = ["mac os", "macos"].contains(platform.lowercased())
      let edit = Hbb_KeyEvent.with {
        $0.chr = [120, 99, 118][usage - 123]
        $0.press = true
        $0.modifiers = [mac ? .meta : .control]
      }
      held[usage] = edit
      return edit
    }
    let current = modifiers(flags, usage: usage)
    var key = Hbb_KeyEvent()
    if let existing = held[usage] {
      if existing.press { return existing }
      key = existing
    } else if let special = Self.codes[usage] {
      key.controlKey = special
    } else if (58...69).contains(usage) {
      key.controlKey = Self.function[usage - 58]
    } else {
      // Legacy hosts expect the layout-resolved character, including Shift and
      // Caps Lock. Shortcuts instead need the key behind the control character.
      let shortcut = current.contains { [.control, .rcontrol, .alt, .ralt, .meta, .rwin].contains($0) }
      let text = shortcut ? (unmodified ?? characters) : characters
      guard !text.isEmpty, !text.unicodeScalars.contains(where: {
        $0.properties.generalCategory == .control
      }) else { return nil }
      let scalars = text.precomposedStringWithCanonicalMapping.unicodeScalars
      if scalars.count == 1, let scalar = scalars.first {
        key.chr = scalar.value
      } else {
        // A composed sequence without a single code point has no key-up identity.
        guard !shortcut else { return nil }
        key.seq = text
        key.press = true
        held[usage] = key
        return key
      }
    }
    let duplicate = held[usage] == nil && held.values.contains(key)
    held[usage] = key
    if duplicate { return nil }
    key.down = true
    key.modifiers = current
    return key
  }
  mutating func up(_ usage: Int, flags: [Hbb_ControlKey]) -> Hbb_KeyEvent? {
    guard var key = held.removeValue(forKey: usage), !key.press, !held.values.contains(key) else {
      return nil
    }
    key.down = false
    key.modifiers = modifiers(flags, usage: usage)
    return key
  }
  mutating func releaseAll() -> [Hbb_KeyEvent] {
    let usages = held.keys.sorted()
    return usages.compactMap { up($0, flags: []) }
  }
}

struct WheelSteps {
  enum Source { case touch, hardware, mapped }
  private var source: Source?
  private var modifiers = [Hbb_ControlKey]()
  private var windows = false
  private var remainder = CGPoint.zero
  mutating func consume(
    _ delta: CGPoint, windows: Bool, source: Source = .touch, modifiers: [Hbb_ControlKey] = []
  ) -> (Int32, Int32, Int32)? {
    let factor: CGFloat = (windows ? 120 : 1) / (source == .mapped ? 32 : 24)
    guard delta.x.isFinite, delta.y.isFinite else { return nil }
    if self.source != source || self.modifiers != modifiers || self.windows != windows {
      remainder = .zero
      self.source = source
      self.modifiers = modifiers
      self.windows = windows
    }
    remainder.x += (source != .touch && windows ? -delta.x : delta.x) * factor
    remainder.y += (source == .mapped ? -delta.y : delta.y) * factor
    let x = Int32(max(-32767, min(32767, remainder.x)))
    let y = Int32(max(-32767, min(32767, remainder.y)))
    remainder.x -= CGFloat(x)
    remainder.y -= CGFloat(y)
    return x == 0 && y == 0 ? nil : (windows ? 4 : 3, x, y)
  }
}

/// UIKit button masks and Android MotionEvent use the same first five button bits.
struct PointerButtons {
  private var sources = [String: Int]()
  var held: Bool { !sources.isEmpty }
  func holds(_ mask: Int) -> Bool { combined & mask != 0 }
  private var combined: Int { sources.values.reduce(0, |) }

  mutating func update(_ source: String, mask: Int) -> [Int32] {
    let before = combined
    let buttons = mask & 31
    sources[source] = buttons == 0 ? nil : buttons
    return changes(before, combined)
  }
  mutating func releaseAll() -> [Int32] {
    let before = combined
    sources.removeAll()
    return changes(before, 0)
  }
  private func changes(_ before: Int, _ after: Int) -> [Int32] {
    var events = [Int32]()
    for bit in [1, 2, 4, 8, 16] where (before ^ after) & bit != 0 {
      events.append(Int32((bit << 3) | (after & bit == 0 ? 2 : 1)))
    }
    return events
  }
}
