import SwiftUI

/// The rows correspond to the controller keyboard in Android ScreenKeyboard.java.
struct KeyboardState {
  enum Page: String {
    case letters = "ABC"
    case function = "Fn"
    case digits = "数字区"
    case symbols = "符号"
  }
  var page = Page.letters
  var caps = false
  var modifiers = [Hbb_ControlKey]()
  static let letters = [
    ["Esc", "1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
    ["Tab", "q", "w", "e", "r", "t", "y", "u", "i", "o", "p"],
    ["Caps", "a", "s", "d", "f", "g", "h", "j", "k", "l"],
    ["Shift", "z", "x", "c", "v", "b", "n", "m", "退格"], ["Ctrl", "Mod1", "Mod2", "空格", "符号", "回车"],
    ["Fn", "输入法", "←", "↑", "↓", "→", "收起"],
  ]
  static let wide_letters = [
    ["Esc", "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12"],
    ["`", "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "-", "=", "退格"],
    ["Tab", "q", "w", "e", "r", "t", "y", "u", "i", "o", "p", "[", "]", "\\"],
    ["Caps", "a", "s", "d", "f", "g", "h", "j", "k", "l", ";", "'", "回车"],
    ["Shift", "z", "x", "c", "v", "b", "n", "m", ",", ".", "/", "↑"],
    ["Ctrl", "Mod1", "Mod2", "空格", "Fn", "符号", "数字区", "输入法", "←", "↓", "→", "收起"],
  ]
  static let function = [
    ["Esc", "F1", "F2", "F3", "F4", "F5", "F6"], ["Tab", "F7", "F8", "F9", "F10", "F11", "F12"],
    ["Home", "End", "PgUp", "PgDn", "Ins", "Del"], ["PrtSc", "ScrLk", "Pause"],
    ["全选", "剪切", "复制", "粘贴"], ["Ctrl", "Alt", "Shift", "Meta", "←", "↑", "↓", "→"],
    ["ABC", "数字区", "符号", "空格", "退格", "回车", "输入法", "收起"],
  ]
  static let numpad = [
    ["7", "8", "9", "÷"], ["4", "5", "6", "×"], ["1", "2", "3", "−"], ["0", ".", "+", "回车"],
    ["ABC", "Fn", "符号", "退格", "收起"],
  ]
  static let symbols = [
    ["!", "@", "#", "$", "%", "^", "&", "*", "(", ")"],
    ["-", "_", "=", "+", "[", "]", "{", "}", "|", "\\"],
    [";", ":", "'", "\"", ",", ".", "<", ">", "/", "?"],
    ["ABC", "Ctrl", "Mod1", "Mod2", "Fn", "数字区", "`", "~", "空格", "退格", "回车", "收起"],
  ]
  static let modifierCodes: [String: Hbb_ControlKey] = [
    "Ctrl": .control, "Shift": .shift, "Meta": .meta, "Alt": .alt,
  ]
  static let codes: [String: Hbb_ControlKey] = [
    "回车": .return, "退格": .backspace, "Esc": .escape, "空格": .space, "Tab": .tab,
    "PrtSc": .snapshot, "ScrLk": .scroll, "PgUp": .pageUp, "PgDn": .pageDown, "Ins": .insert,
    "Del": .delete,
    "←": .leftArrow, "↑": .upArrow, "↓": .downArrow, "→": .rightArrow, "Home": .home, "End": .end,
    "Pause": .pause,
    "F1": .f1, "F2": .f2, "F3": .f3, "F4": .f4, "F5": .f5, "F6": .f6, "F7": .f7, "F8": .f8,
    "F9": .f9, "F10": .f10, "F11": .f11, "F12": .f12,
  ]
  static let digits: [String: Hbb_ControlKey] = [
    "0": .numpad0, "1": .numpad1, "2": .numpad2, "3": .numpad3, "4": .numpad4, "5": .numpad5,
    "6": .numpad6, "7": .numpad7, "8": .numpad8, "9": .numpad9,
    "÷": .divide, "×": .multiply, "−": .subtract, "+": .add, ".": .decimal, "回车": .numpadEnter,
  ]
  static let shifted = Dictionary(
    uniqueKeysWithValues: zip(Array("1234567890`-=[]\\;',./"), Array("!@#$%^&*()~_+{}|:\"<>?")))
  func rows(wide: Bool, mac: Bool) -> [[String]] {
    let data: [[String]]
    switch page {
    case .letters: data = wide ? Self.wide_letters : Self.letters
    case .digits: data = Self.numpad
    case .function: data = Self.function
    case .symbols: data = Self.symbols
    }
    return data.map {
      $0.map { v in
        switch v {
        case "Mod1": return mac ? "Alt" : "Meta"
        case "Mod2": return mac ? "Meta" : "Alt"
        default: return v
        }
      }
    }
  }
  func code(_ value: String) -> Hbb_ControlKey? {
    if page == .digits, let key = Self.digits[value] { return key }
    return Self.codes[value]
  }
  func latched(_ value: String) -> Bool {
    if let key = Self.modifierCodes[value] { return modifiers.contains(key) }
    return value == "Caps" && caps
  }
  func label(_ value: String, platform: String) -> String {
    let os = platform.lowercased()
    if value == "Meta" { return os.contains("mac") ? "⌘" : os == "linux" ? "Super" : "Win" }
    if value == "Alt" && os.contains("mac") { return "⌥" }
    guard value.count == 1, let ch = value.first, code(value) == nil else { return value }
    let shift = modifiers.contains(.shift)
    if ch.isLetter { return caps != shift ? value.uppercased() : value }
    if shift && page != .symbols, let upper = Self.shifted[ch] { return String(upper) }
    return value
  }
  mutating func press(_ value: String, platform: String) -> Hbb_KeyEvent? {
    if let next = Page(rawValue: value) {
      page = next
      return nil
    }
    if value == "Caps" {
      caps.toggle()
      return nil
    }
    if let key = Self.modifierCodes[value] {
      if let i = modifiers.firstIndex(of: key) {
        modifiers.remove(at: i)
      } else {
        modifiers.append(key)
      }
      return nil
    }
    var event = Hbb_KeyEvent()
    event.press = true
    if let edit = ["剪切": "x", "复制": "c", "粘贴": "v", "全选": "a"][value] {
      event.chr = edit.unicodeScalars.first!.value
      event.modifiers = platform.lowercased().contains("mac") ? [.meta] : [.control]
    } else {
      if let special = code(value) {
        event.controlKey = special
      } else if value.count == 1,
        let character = label(value, platform: platform).unicodeScalars.first
      {
        if page == .symbols && modifiers.isEmpty {
          event.unicode = character.value
        } else {
          event.chr = character.value
        }
      } else {
        return nil
      }
      if caps { event.modifiers.append(.capsLock) }
      if page == .digits { event.modifiers.append(.numLock) }
      event.modifiers += modifiers
    }
    modifiers = []
    return event
  }
}

struct ScreenKeyboard: View {
  let session: Session
  let close: () -> Void
  @State var state = KeyboardState()
  @State var composing = false
  @State var text = ""
  @FocusState var active: Bool
  var platform: String { session.peer.platform }
  func send() {
    guard !text.isEmpty, session.inputAllowed, session.mode == .control else { return }
    session.post(
      .with {
        $0.keyEvent.seq = text
        $0.keyEvent.press = true
      })
    active = false
    text = ""
    close()
  }
  func press(_ value: String) {
    guard session.mode == .control, session.inputAllowed else { return }
    switch value {
    case "收起": close()
    case "输入法": composing = true
    default:
      if let key = state.press(value, platform: platform) {
        session.post(.with { $0.keyEvent = key })
      }
    }
  }
  func key(_ value: String, _ width: CGFloat, _ height: CGFloat) -> some View {
    let latched = state.latched(value)
    let normal = value.count == 1 && (state.code(value) == nil || state.page == .digits)
    let fill = latched ? 0x3866bf : value == "回车" ? 0x345cad : normal ? 0x283749 : 0x1c2939
    return Button {
      press(value)
    } label: {
      Text(state.label(value, platform: platform)).underline(latched).font(
        .system(size: 14, weight: .medium)
      ).lineLimit(1).minimumScaleFactor(0.6)
        .foregroundStyle(Color(hex: 0xf1f5fb)).frame(width: max(1, width - 4), height: height - 4)
        .tile(7, Color(hex: fill)).padding(2).contentShape(Rectangle())
    }.accessibilityIdentifier("remote.key." + value).accessibilityAddTraits(
      latched ? .isSelected : [])
  }
  var composer: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("发送到远程桌面").font(.system(size: 20, weight: .medium))
      TextField("输入要发送的文字", text: $text, axis: .vertical).lineLimit(1...5).focused($active)
        .textInputAutocapitalization(.never).autocorrectionDisabled().padding(8).tile(6, .page)
      HStack(spacing: 24) {
        Spacer()
        Button("取消") {
          active = false
          composing = false
          text = ""
        }.keyboardShortcut(.cancelAction)
        Button("发送", action: send).keyboardShortcut(.return, modifiers: .control).disabled(
          text.isEmpty || !session.inputAllowed)
      }
      .foregroundStyle(Color.accentMD)
    }.padding(20).tile(6).foregroundStyle(Color.ink).frame(maxWidth: 460).padding(20).environment(
      \.colorScheme, .light
    ).onAppear { active = true }
  }
  var body: some View {
    GeometryReader { geo in
      let wide = geo.size.width >= 560 && geo.size.width > geo.size.height
      let rows = state.rows(wide: wide, mac: platform.lowercased().contains("mac"))
      let height = min(48, max(28, floor(geo.size.height * 0.75 / CGFloat(rows.count))))
      let bg = Color(hex: 0x101925)
      ZStack(alignment: .bottom) {
        Color.black.opacity(0.46).ignoresSafeArea().onTapGesture {
          if composing {
            active = false
            composing = false
          } else {
            close()
          }
        }
        if composing {
          composer.frame(maxHeight: .infinity)
        } else {
          VStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { i in
              let row = rows[i]
              let width = (geo.size.width - 4) / CGFloat(row.count + (row.contains("空格") ? 1 : 0))
              HStack(spacing: 0) {
                ForEach(row, id: \.self) { v in key(v, width * (v == "空格" ? 2 : 1), height) }
              }
            }
          }.padding(.vertical, 3).frame(width: geo.size.width).background(
            bg.ignoresSafeArea(edges: .bottom))
        }
      }.buttonStyle(.plain)
    }.onChange(of: session.inputAllowed) { if !session.inputAllowed { close() } }
  }
}
