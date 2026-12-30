import GameController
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
  mutating func restoreFocus(_ key: String, wide: Bool, mac: Bool) -> String {
    if rows(wide: wide, mac: mac).contains(where: { $0.contains(key) }) { return key }
    if page == .letters && !wide {
      if Self.function.contains(where: { $0.contains(key) }) {
        page = .function
        return key
      }
      if Self.symbols.contains(where: { $0.contains(key) }) {
        page = .symbols
        return key
      }
    }
    return page == .letters ? "Fn" : "ABC"
  }
  func spokenLabel(_ value: String, platform: String) -> String {
    let mac = platform.lowercased().contains("mac")
    switch value {
    case "Meta" where mac: return "Command"
    case "Alt" where mac: return "Option"
    case "Esc": return "发送 Esc 到远端"
    case "←": return "向左"
    case "→": return "向右"
    case "↑": return "向上"
    case "↓": return "向下"
    default: return label(value, platform: platform)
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

struct RemoteTextDraft {
  var text = ""
  var composing = false

  @MainActor func canSend(to session: Session) -> Bool {
    composing && !text.isEmpty && session.ready && session.acceptsInput
  }

  @MainActor mutating func send(to session: Session) -> Bool {
    guard canSend(to: session) else { return false }
    session.sendText(text)
    self = RemoteTextDraft()
    return true
  }
}

struct ScreenKeyboard: View {
  let session: Session
  let close: () -> Void
  @State var state = KeyboardState()
  @Binding var draft: RemoteTextDraft
  var fullScreen = false
  @State private var physical = GCKeyboard.coalesced != nil
  @FocusState private var focused: String?
  @FocusState var active: Bool
  var platform: String { session.peer.platform }
  func send() {
    guard draft.send(to: session) else { return }
    active = false
    close()
  }
  func cancel() {
    active = false
    draft = RemoteTextDraft()
    if !session.acceptsInput { close() }
  }
  func press(_ value: String) {
    guard session.acceptsInput else { return }
    switch value {
    case "收起": close()
    case "输入法": draft.composing = true
    default:
      let previous = state.page
      if let key = state.press(value, platform: platform) {
        session.post(.with { $0.keyEvent = key })
      } else if previous != state.page && focused != nil {
        focused = state.page == .letters ? "Fn" : "ABC"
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
        .overlay {
          if focused == value {
            RoundedRectangle(cornerRadius: 7)
              .strokeBorder(Color(hex: latched ? 0xffcf70 : 0xa7caff), lineWidth: 2).padding(2)
          }
        }
    }.focusable().focused($focused, equals: value).focusEffectDisabled()
      .accessibilityLabel(state.spokenLabel(value, platform: platform))
      .accessibilityIdentifier("remote.key." + value).accessibilityAddTraits(
      latched ? .isSelected : [])
  }
  func composer(_ size: CGSize) -> some View {
    let compact = size.height < 280
    let inline = size.height < 100
    let title = session.acceptsInput ? "发送到远程桌面" : "远程输入已关闭"
    let layout = inline ? AnyLayout(HStackLayout(spacing: 8))
      : AnyLayout(VStackLayout(alignment: .leading, spacing: compact ? 4 : 14))
    return layout {
      if !compact {
        Text(title).font(.system(size: 20, weight: .medium))
          .accessibilityIdentifier("remote.text.title")
      }
      TextField(physical ? "Enter 换行，Ctrl + Enter 发送" : "输入要发送的文字",
        text: $draft.text, axis: .vertical)
        .lineLimit(1...(compact ? min(5, max(1, Int((size.height - 68) / 24))) : 5))
        .focused($active).accessibilityIdentifier("remote.text.draft").accessibilityLabel(title)
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .padding(compact ? 6 : 8).tile(6, .page)
      HStack(spacing: compact ? 12 : 24) {
        if compact && !inline {
          Text(title).font(.system(size: 15, weight: .medium)).foregroundStyle(Color.ink)
            .accessibilityIdentifier("remote.text.title")
        }
        if !inline { Spacer(minLength: 0) }
        Button(action: cancel) { Text("取消").frame(minWidth: 44, minHeight: compact ? 40 : 24) }
          .keyboardShortcut(.cancelAction)
        Button(action: send) { Text("发送").frame(minWidth: 44, minHeight: compact ? 40 : 24) }
          .keyboardShortcut(.return, modifiers: .control).disabled(!draft.canSend(to: session))
          .accessibilityIdentifier("remote.text.send")
      }
      .lineLimit(1).foregroundStyle(Color.accentMD)
    }
    .padding(.horizontal, compact ? 12 : 20).padding(.vertical, compact ? 4 : 20)
    .tile(6).foregroundStyle(Color.ink).frame(maxWidth: compact ? 620 : 460)
    .padding(compact ? 4 : 20).environment(\.colorScheme, .light)
    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    .onAppear { active = true }
  }
  func keyRow(_ row: [String], width: CGFloat, height: CGFloat) -> some View {
    let unit = (width - 4) / CGFloat(row.count + (row.contains("空格") ? 1 : 0))
    return HStack(spacing: 0) {
      ForEach(row, id: \.self) { v in key(v, unit * (v == "空格" ? 2 : 1), height) }
    }
  }
  var body: some View {
    GeometryReader { geo in
      let wide = geo.size.width >= 560 && geo.size.width > geo.size.height
      let rows = state.rows(wide: wide, mac: platform.lowercased().contains("mac"))
      let count = CGFloat(rows.count)
      let visibleRows = min(count, max(2, floor((geo.size.height - 6) / 28)))
      let overflow = visibleRows < count
      let height = overflow ? max(28, floor((geo.size.height - 6) / visibleRows))
        : fullScreen ? (geo.size.height - 6) / count : min(48, max(28, floor(geo.size.height * 0.75 / count)))
      let bg = Color(hex: 0x101925)
      ZStack(alignment: .bottom) {
        Color.black.opacity(0.46).ignoresSafeArea().onTapGesture {
          if draft.composing { cancel() } else { close() }
        }
        if draft.composing {
          composer(geo.size).frame(maxHeight: .infinity)
        } else {
          VStack(spacing: 0) {
            // Keep page switching and dismissal reachable while the upper rows scroll.
            ScrollViewReader { proxy in
              ScrollView {
                VStack(spacing: 0) {
                  ForEach(0..<(rows.count - 1), id: \.self) { i in
                    keyRow(rows[i], width: geo.size.width, height: height).id(i)
                  }
                }
              }
              .scrollDisabled(!overflow)
              .frame(height: min(max(0, geo.size.height - height - 6), (visibleRows - 1) * height))
              .onChange(of: state.page) { proxy.scrollTo(0, anchor: .top) }
              .onChange(of: focused) {
                if let focused, let row = rows.dropLast().firstIndex(where: { $0.contains(focused) }) {
                  proxy.scrollTo(row, anchor: .center)
                }
              }
            }
            if let last = rows.last { keyRow(last, width: geo.size.width, height: height) }
          }.padding(.vertical, 3).frame(width: geo.size.width).background(
            bg.ignoresSafeArea(edges: .bottom))
        }
      }.buttonStyle(.plain)
        .onChange(of: wide) {
          if let focused {
            self.focused = state.restoreFocus(focused, wide: wide, mac: platform.lowercased().contains("mac"))
          }
        }
    }
    .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidConnect)) { _ in
      physical = true
    }
    .onReceive(NotificationCenter.default.publisher(for: .GCKeyboardDidDisconnect)) { _ in
      physical = GCKeyboard.coalesced != nil
    }
  }
}
